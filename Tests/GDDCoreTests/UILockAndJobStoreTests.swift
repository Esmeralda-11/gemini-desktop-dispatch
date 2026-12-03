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

@Suite("UILock and JobStore")
struct UILockAndJobStoreTests {
    @Test("UILock enforces mutual exclusion and strict FIFO ordering")
    func uiLockFIFO() async throws {
        let lock = UILock()
        let recorder = OrderRecorder()

        // Acquire lock on main task first so queued tasks line up deterministically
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
            // Wait until this task is actually queued in waiters before spawning the next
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
