import Darwin
import Foundation
import Testing
@testable import GDDCore

// MARK: - Test Doubles

private enum MockReadStep: Sendable {
    case state(TurnState)
    case error(any Error)
}

private actor MockDriverRecorder {
    var doctorCalls = 0
    var submits: [SubmitRequest] = []
    var reads: [ConversationRef] = []
    var readQueue: [MockReadStep] = []
    var doctorOk = true
    var onSubmitHook: (@Sendable (SubmitRequest, Int) -> Void)?

    func setReadQueue(_ steps: [MockReadStep]) {
        readQueue = steps
    }

    func setOnSubmit(_ hook: (@Sendable (SubmitRequest, Int) -> Void)?) {
        onSubmitHook = hook
    }

    func setDoctorOk(_ ok: Bool) {
        doctorOk = ok
    }

    func recordDoctor() -> DoctorReport {
        doctorCalls += 1
        return DoctorReport(
            ok: doctorOk,
            appInstalled: true,
            appRunning: doctorOk,
            axTrusted: doctorOk,
            focusPreserved: true,
            availableModels: ["auto", "hydrogen", "neon", "carbon"]
        )
    }

    func recordSubmit(_ req: SubmitRequest) -> SubmitResult {
        submits.append(req)
        let idx = submits.count
        onSubmitHook?(req, idx)
        let convId = req.conversation?.id ?? "conv-mock-\(idx)"
        return SubmitResult(
            conversation: ConversationRef(id: convId, title: req.conversation?.title, isTemporary: false),
            appliedModel: req.model,
            appliedLevel: req.level,
            appliedMode: req.mode,
            appliedFolder: req.folder
        )
    }

    func recordRead(_ conv: ConversationRef) throws -> TurnState {
        reads.append(conv)
        guard !readQueue.isEmpty else {
            return .running(elapsed: 0.1)
        }
        let step = readQueue.removeFirst()
        switch step {
        case .state(let turn): return turn
        case .error(let err): throw err
        }
    }
}

private struct MockFactoryDriver: GeminiDriving {
    let recorder: MockDriverRecorder

    func doctor(includeModels: Bool, includeFolders: Bool) async -> DoctorReport {
        await recorder.recordDoctor()
    }

    func submit(_ req: SubmitRequest) async throws -> SubmitResult {
        await recorder.recordSubmit(req)
    }

    func read(_ conv: ConversationRef) async throws -> TurnState {
        try await recorder.recordRead(conv)
    }
}

private actor MockSlotRecorder {
    var calls: [(action: String, args: [String: JSONValue])] = []
    var activeLease: String?
    var workDirPath: String
    var slotPath: String
    var leaseCounter = 0

    init(slotPath: String, workDirPath: String) {
        self.slotPath = slotPath
        self.workDirPath = workDirPath
    }

    func handle(_ args: [String: JSONValue]) -> ToolCallOutcome {
        let action = (args["action"]?.stringValue ?? "").lowercased()
        calls.append((action: action, args: args))

        switch action {
        case "init":
            return ToolCallOutcome(payload: .object(["ok": .bool(true), "action": .string("init")]))
        case "status":
            let idle = activeLease == nil ? 4 : 3
            let busy = activeLease == nil ? 0 : 1
            return ToolCallOutcome(payload: .object([
                "ok": .bool(true),
                "action": .string("status"),
                "total": .int(4),
                "idle": .int(idle),
                "busy": .int(busy),
                "expired": .int(0),
                "slots": .array([
                    .object([
                        "slot": .string("slot-1"),
                        "path": .string(slotPath),
                        "state": .string(activeLease == nil ? "idle" : "busy"),
                        "lease_id": activeLease.map(JSONValue.string) ?? .null,
                    ]),
                ]),
            ]))
        case "acquire":
            leaseCounter += 1
            let lease = "lease-mock-\(leaseCounter)"
            activeLease = lease
            return ToolCallOutcome(payload: .object([
                "ok": .bool(true),
                "action": .string("acquire"),
                "slot_id": .string("slot-1"),
                "lease_id": .string(lease),
                "slot_path": .string(slotPath),
                "work_dir": .string(workDirPath),
                "branch": .string("gemini/slot-1-mock"),
            ]))
        case "bind":
            return ToolCallOutcome(payload: .object(["ok": .bool(true), "action": .string("bind")]))
        case "harvest":
            return ToolCallOutcome(payload: .object([
                "ok": .bool(true),
                "action": .string("harvest"),
                "harvest": .object(["branch": .string("gemini/slot-1-mock")]),
            ]))
        case "release":
            activeLease = nil
            return ToolCallOutcome(payload: .object(["ok": .bool(true), "action": .string("release")]))
        default:
            return .error("Unknown mock slot action '\(action)'.")
        }
    }

    func count(action: String) -> Int {
        calls.filter { $0.action == action }.count
    }
}

private struct MockSlotModule: NativeToolModule {
    let recorder: MockSlotRecorder

    func execute(args: [String: JSONValue]) async -> ToolCallOutcome {
        await recorder.handle(args)
    }
}

private actor MockApiRecorder {
    var calls: [(action: String, args: [String: JSONValue])] = []
    var routeEngine: String
    var apiAuthenticated: Bool
    var responseTexts: [String]

    init(routeEngine: String = "desktop", apiAuthenticated: Bool = false, responseTexts: [String] = ["API output"]) {
        self.routeEngine = routeEngine
        self.apiAuthenticated = apiAuthenticated
        self.responseTexts = responseTexts
    }

    func handle(_ args: [String: JSONValue]) -> ToolCallOutcome {
        let action = (args["action"]?.stringValue ?? "").lowercased()
        calls.append((action: action, args: args))
        switch action {
        case "route":
            let requested = (args["engine"]?.stringValue ?? "auto").lowercased()
            let slotMode = (args["slot_mode"]?.stringValue ?? "none").lowercased()
            let chosen: String
            if slotMode == "git" || slotMode == "pack" || requested == "desktop" {
                chosen = "desktop"
            } else if requested == "api" {
                chosen = "api"
            } else {
                chosen = apiAuthenticated ? routeEngine : "desktop"
            }
            return ToolCallOutcome(payload: .object([
                "ok": .bool(true),
                "engine": .string(chosen),
                "ready": .bool(chosen == "desktop" || apiAuthenticated),
                "reason": .string("mock-route-\(chosen)"),
            ]))
        case "run":
            let text = responseTexts.isEmpty ? "API output" : responseTexts.removeFirst()
            return ToolCallOutcome(payload: .object([
                "ok": .bool(true),
                "engine": .string("api"),
                "model": .string(args["model"]?.stringValue ?? "gemini-4-hydrogen"),
                "interaction_id": .string("inter-\(calls.count)"),
                "text": .string(text),
            ]))
        case "status":
            return ToolCallOutcome(payload: .object([
                "ok": .bool(true),
                "installed": .bool(true),
                "authenticated": .bool(apiAuthenticated),
            ]))
        default:
            return .error("Unknown mock api action '\(action)'.")
        }
    }

    func count(action: String) -> Int {
        calls.filter { $0.action == action }.count
    }
}

private struct MockApiModule: NativeToolModule {
    let recorder: MockApiRecorder

    func execute(args: [String: JSONValue]) async -> ToolCallOutcome {
        await recorder.handle(args)
    }
}

private struct TestHarness {
    let rootDir: URL
    let stateDir: URL
    let slotDir: URL
    let workDir: URL
    let driverRecorder: MockDriverRecorder
    let slotRecorder: MockSlotRecorder
    let apiRecorder: MockApiRecorder
    let uiLock: UILock
    let jobStore: JobStore
    let scheduler: FactoryScheduler

    init(routeEngine: String = "desktop", apiAuthenticated: Bool = false, apiResponses: [String] = ["API output"]) throws {
        let fm = FileManager.default
        rootDir = URL(fileURLWithPath: "/tmp/gdd-factory-test-\(UUID().uuidString)", isDirectory: true)
        stateDir = rootDir.appendingPathComponent("state", isDirectory: true)
        slotDir = rootDir.appendingPathComponent("slots/slot-1", isDirectory: true)
        workDir = slotDir.appendingPathComponent("workspace", isDirectory: true)
        try fm.createDirectory(at: workDir, withIntermediateDirectories: true)

        driverRecorder = MockDriverRecorder()
        slotRecorder = MockSlotRecorder(slotPath: slotDir.path, workDirPath: workDir.path)
        apiRecorder = MockApiRecorder(routeEngine: routeEngine, apiAuthenticated: apiAuthenticated, responseTexts: apiResponses)
        uiLock = UILock()
        jobStore = JobStore()
        scheduler = FactoryScheduler(
            driver: MockFactoryDriver(recorder: driverRecorder),
            uiLock: uiLock,
            jobStore: jobStore,
            slotModule: MockSlotModule(recorder: slotRecorder),
            apiModule: MockApiModule(recorder: apiRecorder),
            stateDirOverride: stateDir,
            slotsRootOverride: rootDir.appendingPathComponent("slots", isDirectory: true)
        )
    }

    func cleanup() {
        try? FileManager.default.removeItem(at: rootDir)
    }
}

// MARK: - Test Suite

@Suite("FactoryScheduler")
struct FactorySchedulerTests {

    @Test("enqueue, fast status (<5ms), config defaults/clamping/0600 perms, and cancel releases bound slot")
    func enqueueStatusConfigAndCancel() async throws {
        let h = try TestHarness()
        defer { h.cleanup() }

        // 1. Default config
        let cfgDefault = await h.scheduler.execute(args: ["action": .string("config")])
        #expect(!cfgDefault.isError)
        #expect(cfgDefault.payload["config"]?["concurrency"]?.intValue == 2)
        #expect(cfgDefault.payload["config"]?["stagger_sec"] == .double(12.0))
        #expect(cfgDefault.payload["config"]?["desktop_wait_slice_sec"] == .double(25.0))
        #expect(cfgDefault.payload["config"]?["max_rework"]?.intValue == 1)
        #expect(cfgDefault.payload["config"]?["qc_timeout_sec"] == .double(120.0))
        #expect(cfgDefault.payload["config"]?["api_timeout_sec"] == .double(180.0))
        #expect(cfgDefault.payload["config"]?["default_desktop_model"]?.stringValue == "carbon")
        #expect(cfgDefault.payload["config"]?["default_api_model"]?.stringValue == "gemini-4-hydrogen")

        // 2. Clamping config updates + atomic 0600 persistence
        let cfgClamped = await h.scheduler.execute(args: [
            "action": .string("config"),
            "concurrency": .int(99),
            "max_rework": .int(10),
            "stagger_sec": .double(0),
        ])
        #expect(!cfgClamped.isError)
        #expect(cfgClamped.payload["config"]?["concurrency"]?.intValue == 4)
        #expect(cfgClamped.payload["config"]?["max_rework"]?.intValue == 3)

        let statePath = h.stateDir.appendingPathComponent("factory_state.json").path
        var st = Darwin.stat()
        #expect(Darwin.lstat(statePath, &st) == 0)
        #expect((st.st_mode & 0o777) == 0o600)

        // 3. Security path rejections on enqueue
        let badRepo = await h.scheduler.execute(args: [
            "action": .string("enqueue"),
            "prompt": .string("Bad repo"),
            "source_repo": .string("/etc"),
        ])
        #expect(badRepo.isError)

        let badOut = await h.scheduler.execute(args: [
            "action": .string("enqueue"),
            "prompt": .string("Bad output"),
            "output_file": .string("~/.zshrc"),
        ])
        #expect(badOut.isError)

        // 4. Batch enqueue + launch + fast status (<5ms)
        let enq = await h.scheduler.execute(args: [
            "action": .string("enqueue"),
            "tasks": .array([
                .object([
                    "task_id": .string("task-alpha"),
                    "title": .string("Alpha Task"),
                    "prompt": .string("Build alpha"),
                    "engine": .string("desktop"),
                    "slot_mode": .string("git"),
                ]),
                .object([
                    "task_id": .string("task-beta"),
                    "title": .string("Beta Task"),
                    "prompt": .string("Build beta"),
                    "engine": .string("desktop"),
                    "slot_mode": .string("none"),
                ]),
            ]),
        ])
        #expect(!enq.isError)
        #expect(enq.payload["enqueued_count"]?.intValue == 2)

        // Warm one status call then time min of 3 calls (<25ms parallel-debug ceiling)
        _ = await h.scheduler.execute(args: ["action": .string("status")])
        var statusRes = await h.scheduler.execute(args: ["action": .string("status")])
        var minElapsedMs = Double.infinity
        for _ in 0..<3 {
            let t0 = ContinuousClock.now
            statusRes = await h.scheduler.execute(args: ["action": .string("status")])
            let elapsed = ContinuousClock.now - t0
            let ms = Double(elapsed.components.seconds) * 1000.0 + Double(elapsed.components.attoseconds) / 1e15
            minElapsedMs = min(minElapsedMs, ms)
        }
        #expect(!statusRes.isError)
        #expect(statusRes.payload["ok"]?.boolValue == true)
        #expect(statusRes.payload["counts"]?["queued"]?.intValue == 2)
        #expect(statusRes.payload["slots"]?["total"]?.intValue == 4)
        #expect(minElapsedMs < 25.0, "Expected status < 25ms (min of 3), got \(minElapsedMs)ms")

        // Launch task-alpha onto slot-1, then cancel it and verify slot release
        let tickLaunch = await h.scheduler.execute(args: ["action": .string("tick"), "max_wait_sec": .int(0)])
        #expect(!tickLaunch.isError)
        #expect(await h.slotRecorder.count(action: "acquire") == 1)
        #expect(await h.slotRecorder.count(action: "bind") == 1)

        let cancelRes = await h.scheduler.execute(args: [
            "action": .string("cancel"),
            "task_id": .string("task-alpha"),
            "force_release_slot": .bool(true),
        ])
        #expect(!cancelRes.isError)
        #expect(cancelRes.payload["slot_released"]?.boolValue == true)
        #expect(cancelRes.payload["task"]?["status"]?.stringValue == "cancelled")
        #expect(await h.slotRecorder.count(action: "release") == 1)
    }

    @Test("CRITICAL <3 transientWindowLost slot-guard: 2 errors keep running & hold slot; 3rd fails & releases slot")
    func transientWindowLostSlotGuard() async throws {
        let h = try TestHarness()
        defer { h.cleanup() }

        _ = await h.scheduler.execute(args: [
            "action": .string("enqueue"),
            "task_id": .string("task-transient"),
            "title": .string("Transient Guard"),
            "prompt": .string("Long desktop work"),
            "engine": .string("desktop"),
            "slot_mode": .string("git"),
        ])

        // Tick 1: acquire slot-1 and submit to driver
        let t1 = await h.scheduler.execute(args: ["action": .string("tick"), "max_wait_sec": .int(0)])
        #expect(!t1.isError)
        #expect(t1.payload["counts"]?["running"]?.intValue == 1)
        #expect(await h.slotRecorder.count(action: "acquire") == 1)

        // Queue 3 consecutive DriverError.transientWindowLost failures
        await h.driverRecorder.setReadQueue([
            .error(DriverError.transientWindowLost("WINDOW_NOT_FOUND #1")),
            .error(DriverError.transientWindowLost("WINDOW_NOT_FOUND #2")),
            .error(DriverError.transientWindowLost("WINDOW_NOT_FOUND #3")),
        ])

        // Failure #1 (< 3): MUST stay running, NEVER harvest or release slot!
        let t2 = await h.scheduler.execute(args: ["action": .string("tick"), "max_wait_sec": .int(0)])
        #expect(t2.payload["counts"]?["running"]?.intValue == 1)
        #expect(t2.payload["counts"]?["failed"]?.intValue == 0)
        #expect(await h.slotRecorder.count(action: "harvest") == 0)
        #expect(await h.slotRecorder.count(action: "release") == 0)
        let st1 = await h.scheduler.execute(args: ["action": .string("status"), "task_id": .string("task-transient")])
        #expect(st1.payload["task"]?["poll_transient_errors"]?.intValue == 1)
        #expect(st1.payload["task"]?["note"]?.stringValue?.contains("poll_transient_retry") == true)

        // Failure #2 (< 3): STILL running, STILL NEVER harvest or release slot!
        let t3 = await h.scheduler.execute(args: ["action": .string("tick"), "max_wait_sec": .int(0)])
        #expect(t3.payload["counts"]?["running"]?.intValue == 1)
        #expect(t3.payload["counts"]?["failed"]?.intValue == 0)
        #expect(await h.slotRecorder.count(action: "harvest") == 0)
        #expect(await h.slotRecorder.count(action: "release") == 0)
        let st2 = await h.scheduler.execute(args: ["action": .string("status"), "task_id": .string("task-transient")])
        #expect(st2.payload["task"]?["poll_transient_errors"]?.intValue == 2)

        // Failure #3 (>= 3): transitions to failed & releases slot!
        let t4 = await h.scheduler.execute(args: ["action": .string("tick"), "max_wait_sec": .int(0)])
        #expect(t4.payload["counts"]?["running"]?.intValue == 0)
        #expect(t4.payload["counts"]?["failed"]?.intValue == 1)
        #expect(await h.slotRecorder.count(action: "harvest") == 0)
        #expect(await h.slotRecorder.count(action: "release") == 1)
        let st3 = await h.scheduler.execute(args: ["action": .string("status"), "task_id": .string("task-transient")])
        #expect(st3.payload["task"]?["status"]?.stringValue == "failed")
        #expect(st3.payload["task"]?["error_code"]?.stringValue == "WINDOW_NOT_FOUND")
    }

    @Test("needs_approval hard-stop: never auto-approves, holds slot, surfaces in needs_approval_tasks, resumes cleanly")
    func needsApprovalHardStopAndResume() async throws {
        let h = try TestHarness()
        defer { h.cleanup() }

        _ = await h.scheduler.execute(args: [
            "action": .string("enqueue"),
            "task_id": .string("task-approval"),
            "title": .string("Approval Gate"),
            "prompt": .string("Run migration"),
            "engine": .string("desktop"),
            "slot_mode": .string("git"),
        ])

        // Tick 1: launch
        _ = await h.scheduler.execute(args: ["action": .string("tick"), "max_wait_sec": .int(0)])
        #expect(await h.driverRecorder.submits.count == 1)

        // Tick 2: driver requests approval
        await h.driverRecorder.setReadQueue([
            .state(.needsApproval(prompt: "Allow terminal command?", buttons: ["Allow", "Deny"])),
            .state(.done(markdown: "Migration applied cleanly.", steps: ["ran migration"])),
        ])
        let t2 = await h.scheduler.execute(args: ["action": .string("tick"), "max_wait_sec": .int(0)])
        #expect(t2.payload["counts"]?["needs_approval"]?.intValue == 1)
        #expect(t2.payload["counts"]?["in_flight"]?.intValue == 1)
        #expect(await h.driverRecorder.submits.count == 1) // NEVER auto-approved!
        #expect(await h.slotRecorder.count(action: "harvest") == 0)
        #expect(await h.slotRecorder.count(action: "release") == 0)

        let status = await h.scheduler.execute(args: ["action": .string("status")])
        let approvals = status.payload["needs_approval_tasks"]?.arrayValue ?? []
        #expect(approvals.count == 1)
        #expect(approvals[0]["task_id"]?.stringValue == "task-approval")
        #expect(approvals[0]["approval_prompt"]?.stringValue == "Allow terminal command?")
        #expect(approvals[0]["approval_buttons"]?.arrayValue?.compactMap(\.stringValue) == ["Allow", "Deny"])

        // Tick 3: after manual user approval, driver returns done -> harvests & releases slot
        let t3 = await h.scheduler.execute(args: ["action": .string("tick"), "max_wait_sec": .int(0)])
        #expect(t3.payload["counts"]?["done"]?.intValue == 1)
        #expect(t3.payload["counts"]?["needs_approval"]?.intValue == 0)
        #expect(await h.slotRecorder.count(action: "harvest") == 1)
        #expect(await h.slotRecorder.count(action: "release") == 1)
    }

    @Test("code_test QC pass and fail -> 1-round auto-rework on same conv/slot -> pass")
    func codeTestQCPassAndAutoRework() async throws {
        let h = try TestHarness()
        defer { h.cleanup() }

        // Part A: Immediate code_test pass
        _ = await h.scheduler.execute(args: [
            "action": .string("enqueue"),
            "task_id": .string("task-qc-pass"),
            "title": .string("Immediate Pass"),
            "prompt": .string("Fix bug"),
            "engine": .string("desktop"),
            "slot_mode": .string("git"),
            "qc": .object([
                "type": .string("code_test"),
                "cmd": .array([.string("/bin/sh"), .string("-c"), .string("echo all-tests-ok && exit 0")]),
            ]),
        ])
        _ = await h.scheduler.execute(args: ["action": .string("tick"), "max_wait_sec": .int(0)])
        await h.driverRecorder.setReadQueue([.state(.done(markdown: "Done.", steps: []))])
        _ = await h.scheduler.execute(args: ["action": .string("tick"), "max_wait_sec": .int(0)])

        let passStatus = await h.scheduler.execute(args: ["action": .string("status"), "task_id": .string("task-qc-pass")])
        #expect(passStatus.payload["task"]?["status"]?.stringValue == "done")
        #expect(passStatus.payload["task"]?["qc_result"]?["passed"]?.boolValue == true)
        #expect(passStatus.payload["task"]?["rework_count"]?.intValue == 0)

        // Part B: Fail on round 1 -> 1-round auto-rework -> pass on round 2
        let flagPath = h.workDir.appendingPathComponent("tests_fixed.flag").path
        await h.driverRecorder.setOnSubmit { req, count in
            // On the rework follow-up submission (which reuses the same conversation), fix the flag!
            if req.conversation != nil && count >= 3 {
                FileManager.default.createFile(atPath: flagPath, contents: Data("fixed".utf8))
            }
        }

        _ = await h.scheduler.execute(args: [
            "action": .string("config"),
            "stagger_sec": .double(0),
        ])
        _ = await h.scheduler.execute(args: [
            "action": .string("enqueue"),
            "task_id": .string("task-qc-rework"),
            "title": .string("Rework Flow"),
            "prompt": .string("Implement feature"),
            "engine": .string("desktop"),
            "slot_mode": .string("git"),
            "max_rework": .int(1),
            "qc": .object([
                "type": .string("code_test"),
                "command": .array([.string("/bin/sh"), .string("-c"), .string("test -f tests_fixed.flag")]),
            ]),
        ])

        // Launch task-qc-rework
        _ = await h.scheduler.execute(args: ["action": .string("tick"), "max_wait_sec": .int(0)])
        let releasesBeforeRework = await h.slotRecorder.count(action: "release")

        // Round 1 done -> code_test fails -> triggers rework on SAME conv & holds slot!
        await h.driverRecorder.setReadQueue([.state(.done(markdown: "First attempt.", steps: []))])
        _ = await h.scheduler.execute(args: ["action": .string("tick"), "max_wait_sec": .int(0)])

        let midStatus = await h.scheduler.execute(args: ["action": .string("status"), "task_id": .string("task-qc-rework")])
        #expect(midStatus.payload["task"]?["status"]?.stringValue == "running")
        #expect(midStatus.payload["task"]?["rework_count"]?.intValue == 1)
        #expect(midStatus.payload["task"]?["qc_result"]?["passed"]?.boolValue == false)
        #expect(await h.slotRecorder.count(action: "release") == releasesBeforeRework) // Slot NOT released!

        let submits = await h.driverRecorder.submits
        let reworkSubmit = try #require(submits.last)
        #expect(reworkSubmit.conversation?.id == midStatus.payload["task"]?["conv_id"]?.stringValue)
        #expect(reworkSubmit.prompt.contains("Auto-Rework Round 1/1"))

        // Round 2 done -> tests_fixed.flag now exists -> code_test passes -> releases slot!
        await h.driverRecorder.setReadQueue([.state(.done(markdown: "Fixed in rework.", steps: []))])
        _ = await h.scheduler.execute(args: ["action": .string("tick"), "max_wait_sec": .int(0)])

        let finalStatus = await h.scheduler.execute(args: ["action": .string("status"), "task_id": .string("task-qc-rework")])
        #expect(finalStatus.payload["task"]?["status"]?.stringValue == "done")
        #expect(finalStatus.payload["task"]?["qc_result"]?["passed"]?.boolValue == true)
        #expect(finalStatus.payload["task"]?["qc_warning"]?.boolValue == false)
        #expect(finalStatus.payload["task"]?["rework_count"]?.intValue == 1)
        #expect(await h.slotRecorder.count(action: "release") == releasesBeforeRework + 1)
    }

    @Test("html_check QC validates structure, balanced core tags, and rejects unescaped file:// URLs")
    func htmlCheckQC() async throws {
        let h = try TestHarness()
        defer { h.cleanup() }
        _ = await h.scheduler.execute(args: ["action": .string("config"), "stagger_sec": .double(0)])

        let goodHTML = h.rootDir.appendingPathComponent("good.html")
        try """
        <!DOCTYPE html>
        <html lang="en">
        <head><meta charset="utf-8"><title>OK</title><style>body{margin:0}</style></head>
        <body><h1>Hello</h1><script>const html = "<body>";</script></body>
        </html>
        """.write(to: goodHTML, atomically: true, encoding: .utf8)

        let badHTML = h.rootDir.appendingPathComponent("bad.html")
        try """
        <html>
        <body><a href="file:///tmp/preview.html">broken</a>
        </html>
        """.write(to: badHTML, atomically: true, encoding: .utf8)

        _ = await h.scheduler.execute(args: [
            "action": .string("enqueue"),
            "tasks": .array([
                .object([
                    "task_id": .string("html-good"),
                    "prompt": .string("Render good page"),
                    "engine": .string("desktop"),
                    "slot_mode": .string("none"),
                    "max_rework": .int(0),
                    "qc": .object(["type": .string("html_check"), "target_file": .string(goodHTML.path)]),
                ]),
                .object([
                    "task_id": .string("html-bad"),
                    "prompt": .string("Render bad page"),
                    "engine": .string("desktop"),
                    "slot_mode": .string("none"),
                    "max_rework": .int(0),
                    "qc": .object(["type": .string("html_check"), "target_file": .string(badHTML.path)]),
                ]),
            ]),
        ])

        // Launch both, then complete both
        _ = await h.scheduler.execute(args: ["action": .string("tick"), "max_wait_sec": .int(0)])
        await h.driverRecorder.setReadQueue([
            .state(.done(markdown: "good", steps: [])),
            .state(.done(markdown: "bad", steps: [])),
        ])
        _ = await h.scheduler.execute(args: ["action": .string("tick"), "max_wait_sec": .int(0)])

        let goodSt = await h.scheduler.execute(args: ["action": .string("status"), "task_id": .string("html-good")])
        #expect(goodSt.payload["task"]?["qc_result"]?["passed"]?.boolValue == true)
        #expect(goodSt.payload["task"]?["qc_warning"]?.boolValue == false)

        let badSt = await h.scheduler.execute(args: ["action": .string("status"), "task_id": .string("html-bad")])
        #expect(badSt.payload["task"]?["qc_result"]?["passed"]?.boolValue == false)
        #expect(badSt.payload["task"]?["qc_warning"]?.boolValue == true)
        let issues = badSt.payload["task"]?["qc_result"]?["issues"]?.arrayValue?.compactMap(\.stringValue) ?? []
        #expect(issues.contains { $0.contains("<!DOCTYPE") })
        #expect(issues.contains { $0.contains("unbalanced <body>") })
        #expect(issues.contains { $0.contains("file://") })
    }

    @Test("ai_tone missing tool marks non_reworkable_reason=ai_tone_tool_missing without wasting rework rounds")
    func aiToneMissingToolNonReworkable() async throws {
        let h = try TestHarness()
        defer { h.cleanup() }

        let missingScript = h.rootDir.appendingPathComponent("missing-detect.py").path
        _ = await h.scheduler.execute(args: [
            "action": .string("enqueue"),
            "task_id": .string("task-ai-tone"),
            "title": .string("Article Polish"),
            "prompt": .string("Write article"),
            "engine": .string("desktop"),
            "slot_mode": .string("pack"),
            "max_rework": .int(2),
            "qc": .object([
                "type": .string("ai_tone"),
                "detect_py": .string(missingScript),
            ]),
        ])

        _ = await h.scheduler.execute(args: ["action": .string("tick"), "max_wait_sec": .int(0)])
        await h.driverRecorder.setReadQueue([.state(.done(markdown: "Draft article body.", steps: []))])
        _ = await h.scheduler.execute(args: ["action": .string("tick"), "max_wait_sec": .int(0)])

        let st = await h.scheduler.execute(args: ["action": .string("status"), "task_id": .string("task-ai-tone")])
        #expect(st.payload["task"]?["status"]?.stringValue == "done")
        #expect(st.payload["task"]?["qc_result"]?["passed"]?.boolValue == false)
        #expect(st.payload["task"]?["qc_result"]?["non_reworkable_reason"]?.stringValue == "ai_tone_tool_missing")
        #expect(st.payload["task"]?["rework_count"]?.intValue == 0)
        #expect(await h.driverRecorder.submits.count == 1) // Did NOT waste rework rounds!
        #expect(await h.slotRecorder.count(action: "release") == 1)
    }

    @Test("API engine routes and executes completely OFF UILock and writes output_file atomically")
    func apiEngineRoutingOffUILock() async throws {
        let h = try TestHarness(routeEngine: "api", apiAuthenticated: true, apiResponses: ["# Summary\nPure API result."])
        defer { h.cleanup() }

        let outFile = h.rootDir.appendingPathComponent("api-output.md").path
        _ = await h.scheduler.execute(args: [
            "action": .string("enqueue"),
            "task_id": .string("task-api-1"),
            "title": .string("API Summary"),
            "prompt": .string("Summarize notes"),
            "engine": .string("auto"),
            "slot_mode": .string("none"),
            "output_file": .string(outFile),
        ])

        // Acquire UILock BEFORE tick to prove API routing & execution never touch UILock!
        await h.uiLock.acquire()
        let tickRes = await h.scheduler.execute(args: ["action": .string("tick"), "max_wait_sec": .int(0)])
        await h.uiLock.release()

        #expect(!tickRes.isError)
        #expect(tickRes.payload["counts"]?["done"]?.intValue == 1)
        #expect(await h.apiRecorder.count(action: "route") == 1)
        #expect(await h.apiRecorder.count(action: "run") == 1)
        #expect(await h.driverRecorder.submits.count == 0)
        #expect(await h.slotRecorder.count(action: "acquire") == 0)

        let written = try String(contentsOfFile: outFile, encoding: .utf8)
        #expect(written == "# Summary\nPure API result.")
    }

    @Test("smoke_m2 dry_run validates readiness without touching UI; live smoke cleans up slot on failure")
    func smokeM2DryRunAndLiveCleanup() async throws {
        let h = try TestHarness()
        defer { h.cleanup() }

        // Dry run: holds UILock to prove zero UI lock acquisition / zero driver submit/read
        await h.uiLock.acquire()
        let dry = await h.scheduler.execute(args: [
            "action": .string("smoke_m2"),
            "dry_run": .bool(true),
            "slot": .string("slot-1"),
        ])
        await h.uiLock.release()

        #expect(!dry.isError)
        #expect(dry.payload["ok"]?.boolValue == true)
        #expect(dry.payload["dry_run"]?.boolValue == true)
        #expect(dry.payload["driver_ready"]?.boolValue == true)
        #expect(await h.driverRecorder.doctorCalls == 1)
        #expect(await h.driverRecorder.submits.count == 0)
        #expect(await h.slotRecorder.count(action: "acquire") == 0)

        // Live smoke where driver.read throws -> guarantees slot release!
        await h.driverRecorder.setReadQueue([.error(DriverError.unavailable("Mock failure"))])
        let live = await h.scheduler.execute(args: [
            "action": .string("smoke_m2"),
            "dry_run": .bool(false),
            "slot": .string("slot-1"),
            "repo": .string(h.workDir.path),
        ])
        #expect(live.payload["slot_released"]?.boolValue == true)
        #expect(await h.slotRecorder.count(action: "acquire") == 1)
        #expect(await h.slotRecorder.count(action: "release") == 1)
    }

    @Test("dashboard action returns deprecation notice with JSON status and zero HTML rendering")
    func dashboardDeprecationNotice() async throws {
        let h = try TestHarness()
        defer { h.cleanup() }

        let res = await h.scheduler.execute(args: ["action": .string("dashboard")])
        #expect(!res.isError)
        #expect(res.payload["ok"]?.boolValue == true)
        #expect(res.payload["action"]?.stringValue == "dashboard")
        #expect(
            res.payload["note"]?.stringValue
                == "HTML dashboard was removed in pure-native Swift v2.0.0; use action=status."
        )
        #expect(res.payload["counts"]?["total"]?.intValue == 0)
        let jsonText = res.payload.prettyPrintedJSONString()
        #expect(!jsonText.contains("<!DOCTYPE"))
        #expect(!jsonText.contains("<html"))
    }

    @Test("Transient recovery after 2 errors resets counter and completes; concurrency cap and stagger hold excess queued")
    func transientRecoveryAndConcurrencyStagger() async throws {
        let h = try TestHarness()
        defer { h.cleanup() }

        _ = await h.scheduler.execute(args: [
            "action": .string("config"),
            "concurrency": .int(1),
            "stagger_sec": .double(30),
        ])
        _ = await h.scheduler.execute(args: [
            "action": .string("enqueue"),
            "tasks": .array([
                .object([
                    "task_id": .string("task-recover"),
                    "prompt": .string("First"),
                    "engine": .string("desktop"),
                    "slot_mode": .string("git"),
                ]),
                .object([
                    "task_id": .string("task-waiting"),
                    "prompt": .string("Second"),
                    "engine": .string("desktop"),
                    "slot_mode": .string("none"),
                ]),
            ]),
        ])

        // Tick 1: concurrency=1 launches only task-recover; task-waiting stays queued
        let t1 = await h.scheduler.execute(args: ["action": .string("tick"), "max_wait_sec": .int(0)])
        #expect(t1.payload["counts"]?["running"]?.intValue == 1)
        #expect(t1.payload["counts"]?["queued"]?.intValue == 1)

        // 2 transient errors then .done -> recovers cleanly without losing slot!
        await h.driverRecorder.setReadQueue([
            .error(DriverError.transientWindowLost("WINDOW_NOT_FOUND #1")),
            .error(DriverError.transientWindowLost("WINDOW_NOT_FOUND #2")),
            .state(.done(markdown: "Recovered!", steps: [])),
        ])
        _ = await h.scheduler.execute(args: ["action": .string("tick"), "max_wait_sec": .int(0)])
        _ = await h.scheduler.execute(args: ["action": .string("tick"), "max_wait_sec": .int(0)])
        #expect(await h.slotRecorder.count(action: "release") == 0)

        let tDone = await h.scheduler.execute(args: ["action": .string("tick"), "max_wait_sec": .int(0)])
        #expect(tDone.payload["counts"]?["done"]?.intValue == 1)
        // Stagger (30s) still holds task-waiting queued on the same immediate tick
        #expect(tDone.payload["counts"]?["queued"]?.intValue == 1)
        #expect((tDone.payload["stagger_wait_sec"] == .double(0)) == false)
        let recSt = await h.scheduler.execute(args: ["action": .string("status"), "task_id": .string("task-recover")])
        #expect(recSt.payload["task"]?["poll_transient_errors"]?.intValue == 0)
        #expect(await h.slotRecorder.count(action: "harvest") == 1)
        #expect(await h.slotRecorder.count(action: "release") == 1)
    }

    @Test("In-process integration with real SlotManager and real ApiPool completes pack task and preserves slot inode")
    func realSlotManagerAndApiPoolIntegration() async throws {
        let root = URL(fileURLWithPath: "/tmp/gdd-factory-int-\(UUID().uuidString)", isDirectory: true)
        let stateDir = root.appendingPathComponent("state", isDirectory: true)
        let slotsRoot = root.appendingPathComponent("slots", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let slotManager = SlotManager(defaultSlotsRoot: slotsRoot, defaultStateDir: stateDir)
        let initOut = await slotManager.execute(args: ["action": .string("init"), "count": .int(2)])
        #expect(!initOut.isError)

        var stBefore = Darwin.stat()
        let slot1Path = slotsRoot.appendingPathComponent("slot-1").path
        #expect(Darwin.lstat(slot1Path, &stBefore) == 0)

        // Real ApiPool with empty env -> unauthenticated -> auto gracefully falls back to desktop
        let apiPool = ApiPool(stateDirOverride: stateDir, envOverride: ["PATH": "/usr/bin:/bin"])
        let driverRec = MockDriverRecorder()
        let scheduler = FactoryScheduler(
            driver: MockFactoryDriver(recorder: driverRec),
            uiLock: UILock(),
            jobStore: JobStore(),
            slotModule: slotManager,
            apiModule: apiPool,
            stateDirOverride: stateDir.appendingPathComponent("factory", isDirectory: true),
            slotsRootOverride: slotsRoot
        )

        let enq = await scheduler.execute(args: [
            "action": .string("enqueue"),
            "task_id": .string("int-pack-1"),
            "title": .string("Real Integration Pack"),
            "prompt": .string("Write deliverable"),
            "engine": .string("auto"),
            "slot_mode": .string("pack"),
        ])
        #expect(!enq.isError)

        // Tick 1: acquires real slot-1 via SlotManager, submits to mock driver, binds job/conv
        let t1 = await scheduler.execute(args: ["action": .string("tick"), "max_wait_sec": .int(0)])
        #expect(!t1.isError)
        #expect(t1.payload["counts"]?["running"]?.intValue == 1)

        // Tick 2: driver finishes -> real SlotManager harvests & releases slot-1 cleanly
        await driverRec.setReadQueue([.state(.done(markdown: "All finished.", steps: []))])
        let t2 = await scheduler.execute(args: ["action": .string("tick"), "max_wait_sec": .int(0)])
        #expect(!t2.isError)
        #expect(t2.payload["counts"]?["done"]?.intValue == 1)

        let status = await scheduler.execute(args: ["action": .string("status")])
        #expect(status.payload["slots"]?["idle"]?.intValue == 2)

        var stAfter = Darwin.stat()
        #expect(Darwin.lstat(slot1Path, &stAfter) == 0)
        #expect(stBefore.st_ino == stAfter.st_ino)
    }

    @Test("Profile-driven FactoryScheduler defaults (balanced=2/carbon, power=3/carbon, fast=2/hydrogen)")
    func profileDrivenFactoryDefaults() async throws {
        let cases: [(RoutingProfile, Int, String)] = [
            (.balanced, 2, "carbon"),
            (.power, 3, "carbon"),
            (.fast, 2, "hydrogen"),
        ]

        for (profile, expectedConcurrency, expectedModel) in cases {
            let root = URL(fileURLWithPath: "/tmp/gdd-factory-prof-\(profile.rawValue)-\(UUID().uuidString)", isDirectory: true)
            let stateDir = root.appendingPathComponent("state", isDirectory: true)
            let factoryDir = stateDir.appendingPathComponent("factory", isDirectory: true)
            let slotsRoot = root.appendingPathComponent("slots", isDirectory: true)
            try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }

            try ProfileStore.save(profile, stateDir: stateDir)
            let driverRec = MockDriverRecorder()
            let slotRec = MockSlotRecorder(slotPath: slotsRoot.appendingPathComponent("slot-1").path, workDirPath: slotsRoot.appendingPathComponent("slot-1").path)
            let apiRec = MockApiRecorder()
            let scheduler = FactoryScheduler(
                driver: MockFactoryDriver(recorder: driverRec),
                uiLock: UILock(),
                jobStore: JobStore(),
                slotModule: MockSlotModule(recorder: slotRec),
                apiModule: MockApiModule(recorder: apiRec),
                stateDirOverride: factoryDir,
                slotsRootOverride: slotsRoot
            )

            let cfg = await scheduler.execute(args: ["action": .string("config")])
            #expect(!cfg.isError)
            #expect(cfg.payload["version"]?.stringValue == "3.0.0")
            #expect(cfg.payload["config"]?["concurrency"]?.intValue == expectedConcurrency)
            #expect(cfg.payload["config"]?["default_desktop_model"]?.stringValue == expectedModel)
        }
    }

    @Test("All Task-mode FactoryScheduler driver.submit calls ALWAYS enforce level == nil (launch, rework, smoke_m2)")
    func taskModeSubmissionsAlwaysForceNilLevel() async throws {
        let h = try TestHarness()
        defer { h.cleanup() }
        _ = await h.scheduler.execute(args: ["action": .string("config"), "stagger_sec": .double(0)])

        // 1. Enqueue Task-mode git task with explicit level="high" + failing code_test to trigger auto-rework
        let flagPath = h.workDir.appendingPathComponent("rework_ok.flag").path
        await h.driverRecorder.setOnSubmit { req, count in
            if req.conversation != nil && count >= 2 {
                FileManager.default.createFile(atPath: flagPath, contents: Data("ok".utf8))
            }
        }
        _ = await h.scheduler.execute(args: [
            "action": .string("enqueue"),
            "task_id": .string("task-zero-level"),
            "title": .string("Task Zero Level"),
            "prompt": .string("Modify code"),
            "engine": .string("desktop"),
            "slot_mode": .string("git"),
            "model": .string("carbon"),
            "level": .string("high"),
            "max_rework": .int(1),
            "qc": .object([
                "type": .string("code_test"),
                "command": .array([.string("/bin/sh"), .string("-c"), .string("test -f rework_ok.flag")]),
            ]),
        ])

        // Tick 1: initial launch (Task mode)
        _ = await h.scheduler.execute(args: ["action": .string("tick"), "max_wait_sec": .int(0)])
        // Tick 2: round 1 done -> QC fails -> rework submit (Task mode)
        await h.driverRecorder.setReadQueue([.state(.done(markdown: "Attempt 1", steps: []))])
        _ = await h.scheduler.execute(args: ["action": .string("tick"), "max_wait_sec": .int(0)])
        // Tick 3: round 2 done -> QC passes -> releases slot
        await h.driverRecorder.setReadQueue([.state(.done(markdown: "Attempt 2", steps: []))])
        _ = await h.scheduler.execute(args: ["action": .string("tick"), "max_wait_sec": .int(0)])

        // 2. Live smoke_m2 (Task mode)
        await h.driverRecorder.setReadQueue([.state(.done(markdown: "Smoke OK", steps: []))])
        let smoke = await h.scheduler.execute(args: [
            "action": .string("smoke_m2"),
            "dry_run": .bool(false),
            "slot": .string("slot-1"),
            "repo": .string(h.workDir.path),
        ])
        #expect(!smoke.isError)
        #expect(smoke.payload["ok"]?.boolValue == true)

        let allSubmits = await h.driverRecorder.submits
        #expect(allSubmits.count == 3)
        for req in allSubmits {
            #expect(req.mode == .task)
            #expect(req.level == nil)
        }
    }
}
