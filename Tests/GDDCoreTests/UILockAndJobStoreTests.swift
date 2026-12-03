import Darwin
import Foundation
import Testing
@testable import GDDCore

private actor OrderRecorder {
    var active = 0
    var maxConcurrent = 0
    var acquisitionOrder: [Int] = []

    func enter(_ id: Int) {
        active += 1
        if active > maxConcurrent {
            maxConcurrent = active
        }
        acquisitionOrder.append(id)
    }

    func exit() {
        active -= 1
    }
}

private actor ApprovalResumingDriverState {
    var readCount = 0
    let states: [TurnState]

    init(states: [TurnState]) {
        self.states = states
    }

    func nextRead() -> TurnState {
        let idx = min(readCount, states.count - 1)
        readCount += 1
        return states[idx]
    }
}

private struct ApprovalResumingDriver: GeminiDriving {
    let state: ApprovalResumingDriverState

    func doctor(includeModels: Bool, includeFolders: Bool) async -> DoctorReport {
        DoctorReport(ok: true, appInstalled: true, appRunning: true, axTrusted: true)
    }

    func submit(_ req: SubmitRequest) async throws -> SubmitResult {
        SubmitResult(conversation: ConversationRef(id: "conv-approval", isTemporary: false), appliedModel: req.model)
    }

    func read(_ conv: ConversationRef) async throws -> TurnState {
        await state.nextRead()
    }
}

@Suite("UILock and JobStore")
struct UILockAndJobStoreTests {
    @Test("UILock enforces mutual exclusion and strict FIFO ordering")
    func uiLockFIFO() async throws {
        let lock = UILock()
        let recorder = OrderRecorder()

        await lock.acquire()

        var tasks: [Task<Void, Never>] = []
        for idx in 1...5 {
            let task = Task {
                await lock.withLock {
                    await recorder.enter(idx)
                    try? await Task.sleep(nanoseconds: 5_000_000)
                    await recorder.exit()
                }
            }
            tasks.append(task)
            while await lock.pendingCount < idx {
                try await Task.sleep(nanoseconds: 500_000)
            }
        }

        await lock.release()
        for task in tasks {
            await task.value
        }

        let order = await recorder.acquisitionOrder
        let maxConcurrent = await recorder.maxConcurrent
        #expect(maxConcurrent == 1)
        #expect(order == [1, 2, 3, 4, 5])
    }

    @Test("UILock POSIX flock serializes separate UILock instances sharing ui.lock without blocking cooperative threads")
    func uiLockCrossInstanceFlock() async throws {
        let stateDir = "/tmp/gdd-flock-test-\(UUID().uuidString)"
        let lockPath = "\(stateDir)/ui.lock"
        defer { try? FileManager.default.removeItem(atPath: stateDir) }

        let lockA = UILock(lockFilePath: lockPath, retryIntervalNanoseconds: 5_000_000)
        let lockB = UILock(lockFilePath: lockPath, retryIntervalNanoseconds: 5_000_000)
        let recorder = OrderRecorder()

        await lockA.acquire()
        await recorder.enter(1)

        let taskB = Task {
            await lockB.withLock {
                await recorder.enter(2)
                try? await Task.sleep(nanoseconds: 10_000_000)
                await recorder.exit()
            }
        }

        // Give lockB time to hit EWOULDBLOCK and sleep asynchronously while lockA holds flock.
        try await Task.sleep(nanoseconds: 30_000_000)
        #expect(await recorder.acquisitionOrder == [1])

        await recorder.exit()
        await lockA.release()
        await taskB.value

        #expect(await recorder.maxConcurrent == 1)
        #expect(await recorder.acquisitionOrder == [1, 2])
    }

    @Test("JobStore clamps wait seconds between 15 and 120 with default 100")
    func waitSecondsClamping() {
        #expect(JobStore.clampWaitSeconds(nil) == 100)
        #expect(JobStore.clampWaitSeconds(-5) == 15)
        #expect(JobStore.clampWaitSeconds(14) == 15)
        #expect(JobStore.clampWaitSeconds(15) == 15)
        #expect(JobStore.clampWaitSeconds(75) == 75)
        #expect(JobStore.clampWaitSeconds(120) == 120)
        #expect(JobStore.clampWaitSeconds(999) == 120)
    }

    @Test("JobStore bounded ring buffer evicts oldest metrics and scrubs secrets")
    func ringBufferAndRedaction() async {
        let store = JobStore(maxMetrics: 5)
        for i in 1...12 {
            await store.recordMetric(
                SessionMetric(
                    jobId: "job-\(i)",
                    model: "neon",
                    level: "high",
                    mode: .ask,
                    status: .done,
                    elapsedSeconds: Double(i),
                    keepHistory: false,
                    redactedNote: "note-\(i) key=AIzaSyDummySecret1234567890"
                )
            )
        }

        let summary = await store.summary(limit: 20)
        #expect(summary.recordedTurnsCount == 12)
        #expect(summary.maxMetricsCapacity == 5)
        #expect(summary.recentMetrics.count == 5)
        #expect(summary.recentMetrics.map(\.jobId) == ["job-8", "job-9", "job-10", "job-11", "job-12"])
        for metric in summary.recentMetrics {
            #expect(metric.redactedNote?.contains("AIzaSyDummySecret") == false)
            #expect(metric.redactedNote?.contains("[REDACTED]") == true)
        }
    }

    @Test("JobStore atomic disk persistence uses 0600 perms, stores zero prompt text, and shares state across instances")
    func persistentJobStoreRoundTrip() async throws {
        let stateDir = URL(fileURLWithPath: "/tmp/gdd-jobs-test-\(UUID().uuidString)", isDirectory: true)
        let jobsDir = stateDir.appendingPathComponent("jobs", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: stateDir) }

        let store1 = JobStore(persistenceDirectory: jobsDir)
        let created = await store1.createJob(
            jobId: "job-persist-001",
            conversation: ConversationRef(id: "conv-persist-1", title: "Session", isTemporary: false),
            model: "carbon",
            level: "high",
            mode: .task,
            keepHistory: true,
            note: "secret=sk-proj-1234567890abcdef123456",
            folder: "/private/tmp/slot-1",
            outputFile: "/private/tmp/out-persist.md",
            title: "Build Feature"
        )

        // Check file exists with 0600 permissions and no leaked secret / no prompt field
        let jobFile = jobsDir.appendingPathComponent("job-persist-001.json").path
        var st = Darwin.stat()
        #expect(Darwin.lstat(jobFile, &st) == 0)
        #expect((st.st_mode & 0o777) == 0o600)

        let rawJSON = try String(contentsOfFile: jobFile, encoding: .utf8)
        #expect(!rawJSON.contains("sk-proj-123456"))
        #expect(!rawJSON.contains("\"prompt\""))

        // Second JobStore instance (simulating separate CLI `gdd wait` / `gdd followup` process) loads it cleanly
        let store2 = JobStore(persistenceDirectory: jobsDir)
        let loaded = try #require(await store2.getJob(created.jobId))
        #expect(loaded.conversation.id == "conv-persist-1")
        #expect(loaded.mode == .task)
        #expect(loaded.folder == "/private/tmp/slot-1")
        #expect(loaded.outputFile == "/private/tmp/out-persist.md")

        let foundByConv = try #require(await store2.findJob(byConversationId: "conv-persist-1"))
        #expect(foundByConv.jobId == "job-persist-001")
    }

    @Test("JobWaiter polls driver.read on needs_approval so manual approval resumes and completes")
    func waitForTurnResumesAfterNeedsApproval() async throws {
        let store = JobStore()
        let uiLock = UILock()
        let job = await store.createJob(
            jobId: "job-approval-1",
            conversation: ConversationRef(id: "conv-approval", isTemporary: false),
            model: "carbon",
            level: "high",
            mode: .task,
            keepHistory: true
        )
        _ = try await store.applyTurnState(
            jobId: job.jobId,
            state: .needsApproval(prompt: "Run command?", buttons: ["Allow", "Deny"])
        )

        // Driver transitions from running -> done after user manually clicked Allow in Gemini.app
        let driver = ApprovalResumingDriver(
            state: ApprovalResumingDriverState(states: [
                .running(elapsed: 1.0),
                .done(markdown: "Completed after manual approval!", steps: ["Executed"]),
            ])
        )

        let resumed = try await JobWaiter.waitForTurn(
            jobId: job.jobId,
            jobStore: store,
            driver: driver,
            uiLock: uiLock,
            waitSeconds: 15,
            pollIntervalNanoseconds: 1_000_000,
            deadlineOverrideSeconds: 1.0
        )
        #expect(resumed.status == .done)
        #expect(resumed.markdown == "Completed after manual approval!")
        #expect(resumed.approvalPrompt == nil)
        #expect(resumed.approvalButtons.isEmpty)
        #expect(await driver.state.readCount == 2)
    }

    @Test("JobStore formats concise footer for task, temporary, and kept chats")
    func footerFormatting() {
        let task = JobStore.formatFooter(model: "hydrogen", level: "low", elapsedSeconds: 2.36, isTemporary: false, mode: .task)
        #expect(task == "— Gemini · Hydrogen · Low · 2.4s · task")

        let temp = JobStore.formatFooter(model: "hydrogen", level: "low", elapsedSeconds: 2.36, isTemporary: true)
        #expect(temp == "— Gemini · Hydrogen · Low · 2.4s · temporary chat")

        let kept = JobStore.formatFooter(model: "carbon", level: "high", elapsedSeconds: 12.0, isTemporary: false)
        #expect(kept == "— Gemini · Carbon · High · 12.0s · kept")
    }
}
