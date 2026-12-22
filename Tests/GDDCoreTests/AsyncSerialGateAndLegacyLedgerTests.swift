import Darwin
import Foundation
import SQLite3
import Testing
import os

@testable import GDDCore

private final class CustomQueueExecutor: SerialExecutor, @unchecked Sendable {
    let queue: DispatchQueue
    let key: DispatchSpecificKey<String>
    let tag: String

    init(tag: String) {
        self.tag = tag
        self.key = DispatchSpecificKey<String>()
        self.queue = DispatchQueue(label: "com.gdd.tests.\(tag)")
        self.queue.setSpecific(key: self.key, value: tag)
    }

    func enqueue(_ job: consuming ExecutorJob) {
        let unowned = UnownedJob(job)
        let ref = asUnownedSerialExecutor()
        queue.async {
            unowned.runSynchronously(on: ref)
        }
    }

    func asUnownedSerialExecutor() -> UnownedSerialExecutor {
        UnownedSerialExecutor(ordinary: self)
    }

    var isOnQueue: Bool {
        DispatchQueue.getSpecific(key: key) == tag
    }
}

private actor PinnedIsolationProbeActor {
    nonisolated let customExecutor: CustomQueueExecutor
    nonisolated var unownedExecutor: UnownedSerialExecutor {
        customExecutor.asUnownedSerialExecutor()
    }

    private var counter: Int = 0

    init(tag: String) {
        self.customExecutor = CustomQueueExecutor(tag: tag)
    }

    func runCancellable(through gate: AsyncSerialGate, holdNs: UInt64 = 0) async throws -> (Int, Bool) {
        try await gate.withCancellableLock {
            self.assertIsolated()
            let onPinnedBefore = customExecutor.isOnQueue
            if holdNs > 0 {
                try await Task.sleep(nanoseconds: holdNs)
            }
            self.assertIsolated()
            let onPinnedAfter = customExecutor.isOnQueue
            counter += 1
            return (counter, onPinnedBefore && onPinnedAfter)
        }
    }

    func runUninterruptible(through gate: AsyncSerialGate, holdNs: UInt64 = 0) async -> (Int, Bool) {
        await gate.withUninterruptibleLock {
            self.assertIsolated()
            let onPinnedBefore = customExecutor.isOnQueue
            if holdNs > 0 {
                try? await Task.sleep(nanoseconds: holdNs)
            }
            self.assertIsolated()
            let onPinnedAfter = customExecutor.isOnQueue
            counter += 1
            return (counter, onPinnedBefore && onPinnedAfter)
        }
    }
}

@Suite("v5.9 Batch A1: AsyncSerialGate Concurrency, SE-0420 Isolation & LegacyKeys Regression")
struct AsyncSerialGateAndLegacyLedgerTests {
    private func makeTempDir(_ prefix: String) throws -> URL {
        let dir = URL(fileURLWithPath: "/tmp", isDirectory: true)
            .appendingPathComponent(
                "\(prefix)-\(UUID().uuidString.prefix(10).lowercased())",
                isDirectory: true
            )
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func waitUntil(
        timeoutNs: UInt64 = 3_000_000_000,
        stepNs: UInt64 = 2_000_000,
        _ predicate: @Sendable () -> Bool
    ) async -> Bool {
        let start = DispatchTime.now().uptimeNanoseconds
        while !predicate() {
            if DispatchTime.now().uptimeNanoseconds - start > timeoutNs {
                return false
            }
            try? await Task.sleep(nanoseconds: stepNs)
        }
        return true
    }

    @Test("AsyncSerialGate preserves strict FIFO ordering across mixed waiters and tracks hasPendingWaiters")
    func strictFIFOOrderingAndHasPendingWaiters() async throws {
        let gate = AsyncSerialGate()
        let order = OSAllocatedUnfairLock<[Int]>(initialState: [])
        let holderEntered = OSAllocatedUnfairLock<Bool>(initialState: false)
        let releaseHolder = AsyncSerialGate()

        // Lock `releaseHolder` first so Task 0 parks inside `gate` until we release it.
        let controllerTask = Task {
            await releaseHolder.withUninterruptibleLock {
                let holder = Task {
                    try await gate.withCancellableLock {
                        order.withLock { $0.append(0) }
                        holderEntered.withLock { $0 = true }
                        await releaseHolder.withUninterruptibleLock {}
                    }
                }

                let entered = await waitUntil { holderEntered.withLock { $0 } }
                #expect(entered == true)
                #expect(gate.hasPendingWaiters == false)

                var waiters: [Task<Void, Error>] = []
                for idx in 1...5 {
                    let t = Task {
                        if idx.isMultiple(of: 2) {
                            await gate.withUninterruptibleLock {
                                order.withLock { $0.append(idx) }
                            }
                        } else {
                            try await gate.withCancellableLock {
                                order.withLock { $0.append(idx) }
                            }
                        }
                    }
                    waiters.append(t)
                    // Give each task a brief deterministic window to enqueue in order 1..5.
                    try? await Task.sleep(nanoseconds: 12_000_000)
                    #expect(gate.hasPendingWaiters == true)
                }

                return (holder, waiters)
            }
        }

        let (holder, waiters) = await controllerTask.value
        try await holder.value
        for w in waiters {
            try await w.value
        }

        #expect(gate.hasPendingWaiters == false)
        #expect(order.withLock { $0 } == [0, 1, 2, 3, 4, 5])
    }

    @Test("withUninterruptibleLock resists pre-cancellation and mid-queue cancellation")
    func uninterruptibleLockResistsCancellation() async throws {
        let gate = AsyncSerialGate()
        let executed = OSAllocatedUnfairLock<[String]>(initialState: [])
        let holderStarted = OSAllocatedUnfairLock<Bool>(initialState: false)
        let unblockHolder = OSAllocatedUnfairLock<Bool>(initialState: false)

        let holder = Task {
            await gate.withUninterruptibleLock {
                holderStarted.withLock { $0 = true }
                while !unblockHolder.withLock({ $0 }) {
                    try? await Task.sleep(nanoseconds: 2_000_000)
                }
                executed.withLock { $0.append("holder") }
            }
        }
        #expect(await waitUntil { holderStarted.withLock { $0 } })

        let midCancelled = Task {
            await gate.withUninterruptibleLock {
                executed.withLock { $0.append("uninterruptible-waiter") }
            }
        }
        #expect(await waitUntil { gate.hasPendingWaiters })
        midCancelled.cancel()

        // Even after cancel(), uninterruptible waiter MUST stay queued and run once holder finishes.
        try? await Task.sleep(nanoseconds: 10_000_000)
        #expect(gate.hasPendingWaiters == true)

        unblockHolder.withLock { $0 = true }
        await holder.value
        await midCancelled.value

        // Pre-cancelled task calling withUninterruptibleLock must also acquire and execute its body.
        let preCancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await gate.withUninterruptibleLock {
                executed.withLock { $0.append("pre-cancelled") }
                return 42
            }
        }
        let val = await preCancelled.value
        #expect(val == 42)
        #expect(executed.withLock { $0 } == ["holder", "uninterruptible-waiter", "pre-cancelled"])
        #expect(gate.hasPendingWaiters == false)
    }

    @Test("withCancellableLock handles mid-queue cancellation and cancel-before-register / handoff races")
    func cancellableLockMidQueueAndCancelRaceSafety() async throws {
        let gate = AsyncSerialGate()
        let log = OSAllocatedUnfairLock<[String]>(initialState: [])
        let holderStarted = OSAllocatedUnfairLock<Bool>(initialState: false)
        let unblockHolder = OSAllocatedUnfairLock<Bool>(initialState: false)

        let holder = Task {
            try await gate.withCancellableLock {
                holderStarted.withLock { $0 = true }
                while !unblockHolder.withLock({ $0 }) {
                    try? await Task.sleep(nanoseconds: 2_000_000)
                }
                log.withLock { $0.append("H") }
            }
        }
        #expect(await waitUntil { holderStarted.withLock { $0 } })

        let waiterA = Task {
            try await gate.withCancellableLock { log.withLock { $0.append("A") } }
        }
        try? await Task.sleep(nanoseconds: 12_000_000)

        let waiterB = Task {
            try await gate.withCancellableLock { log.withLock { $0.append("B") } }
        }
        try? await Task.sleep(nanoseconds: 12_000_000)

        let waiterC = Task {
            try await gate.withCancellableLock { log.withLock { $0.append("C") } }
        }
        try? await Task.sleep(nanoseconds: 12_000_000)

        // Cancel waiter B while holder still holds the gate: B must throw CancellationError promptly.
        waiterB.cancel()
        await #expect(throws: CancellationError.self) {
            try await waiterB.value
        }

        unblockHolder.withLock { $0 = true }
        try await holder.value
        try await waiterA.value
        try await waiterC.value

        #expect(log.withLock { $0 } == ["H", "A", "C"])
        #expect(gate.hasPendingWaiters == false)

        // Tight race storm: exercise pendingRegistration -> cancelledBeforeRegistration and handoff-vs-cancel.
        for round in 0..<120 {
            let pacer = Task {
                await gate.withUninterruptibleLock {
                    try? await Task.sleep(nanoseconds: UInt64((round % 4) * 50_000))
                }
            }
            var racers: [Task<Int, Error>] = []
            for idx in 0..<4 {
                let r = Task {
                    try await gate.withCancellableLock { idx }
                }
                racers.append(r)
            }
            for (idx, r) in racers.enumerated() where (round + idx) % 2 == 0 {
                r.cancel()
            }
            await pacer.value
            for r in racers {
                _ = try? await r.value
            }
        }

        #expect(gate.hasPendingWaiters == false)
        let probeAfterStorm = try await gate.withCancellableLock { "clean" }
        #expect(probeAfterStorm == "clean")
    }

    @Test("High-concurrency stress test guarantees mutual exclusion, zero deadlock, and zero waiter leaks")
    func highConcurrencyStressZeroDeadlockZeroLeak() async throws {
        let gate = AsyncSerialGate()
        let inCriticalSection = OSAllocatedUnfairLock<Int>(initialState: 0)
        let maxObservedConcurrency = OSAllocatedUnfairLock<Int>(initialState: 0)
        let completedUninterruptible = OSAllocatedUnfairLock<Int>(initialState: 0)
        let completedCancellable = OSAllocatedUnfairLock<Int>(initialState: 0)

        let totalTasks = 72
        var tasks: [Task<Void, Never>] = []
        tasks.reserveCapacity(totalTasks)

        for i in 0..<totalTasks {
            let isUninterruptible = (i % 3 == 0)
            let t = Task {
                if isUninterruptible {
                    await gate.withUninterruptibleLock {
                        let cur = inCriticalSection.withLock { count -> Int in
                            count += 1
                            return count
                        }
                        maxObservedConcurrency.withLock { $0 = max($0, cur) }
                        await Task.yield()
                        inCriticalSection.withLock { $0 -= 1 }
                        completedUninterruptible.withLock { $0 += 1 }
                    }
                } else {
                    do {
                        try await gate.withCancellableLock {
                            let cur = inCriticalSection.withLock { count -> Int in
                                count += 1
                                return count
                            }
                            maxObservedConcurrency.withLock { $0 = max($0, cur) }
                            await Task.yield()
                            inCriticalSection.withLock { $0 -= 1 }
                            completedCancellable.withLock { $0 += 1 }
                        }
                    } catch is CancellationError {
                        // Expected for cancelled tasks.
                    } catch {
                        Issue.record("Unexpected error: \(error)")
                    }
                }
            }
            tasks.append(t)
            if !isUninterruptible && (i % 4 == 1) {
                t.cancel()
            }
        }

        for t in tasks {
            await t.value
        }

        #expect(maxObservedConcurrency.withLock { $0 } == 1)
        #expect(inCriticalSection.withLock { $0 } == 0)
        #expect(completedUninterruptible.withLock { $0 } == 24)
        #expect(completedCancellable.withLock { $0 } > 0)
        #expect(gate.hasPendingWaiters == false)
    }

    @Test("SE-0420 actor isolation inheritance executes closures on caller serial executor without hopping")
    func se0420ActorIsolationNoHop() async throws {
        let gate = AsyncSerialGate()
        let actorA = PinnedIsolationProbeActor(tag: "actor-A")
        let actorB = PinnedIsolationProbeActor(tag: "actor-B")

        // 1. Uncontended fast path stays pinned to each actor's serial queue.
        let (cntA1, pinnedA1) = try await actorA.runCancellable(through: gate)
        let (cntB1, pinnedB1) = await actorB.runUninterruptible(through: gate)
        #expect(cntA1 == 1)
        #expect(pinnedA1 == true)
        #expect(cntB1 == 1)
        #expect(pinnedB1 == true)

        // 2. Contended slow path resumes back onto each caller actor's exact serial queue.
        async let slowA = actorA.runCancellable(through: gate, holdNs: 20_000_000)
        async let slowB = actorB.runUninterruptible(through: gate, holdNs: 10_000_000)
        let (resA, resB) = try await (slowA, slowB)
        #expect(resA.0 == 2 && resA.1 == true)
        #expect(resB.0 == 2 && resB.1 == true)
    }

    @Test("MonotonicLeaseStore preserves shared process table by default and supports isolated test injection")
    func monotonicLeaseStoreSharedDefaultAndIsolatedInjection() async throws {
        let root = try makeTempDir("gdd-mono-store")
        defer { try? FileManager.default.removeItem(at: root) }
        let stateDir = root.appendingPathComponent("state", isDirectory: true)
        let slotsDir = root.appendingPathComponent("slots", isDirectory: true)
        let runsDir = root.appendingPathComponent("runs", isDirectory: true)

        let clock = OSAllocatedUnfairLock<(wall: Double, up: Double)>(initialState: (1_700_000_000, 500))
        let ledger = try LedgerStore.persistent(stateDir: stateDir)

        // Default WorkspaceEngine instances share MonotonicLeaseStore.shared.
        let wsDefaultA = WorkspaceEngine(
            ledger: ledger, slotsRoot: slotsDir, runsRoot: runsDir,
            wallNowProvider: { clock.withLock { $0.wall } },
            uptimeProvider: { clock.withLock { $0.up } }
        )
        let wsDefaultB = WorkspaceEngine(
            ledger: ledger, slotsRoot: slotsDir, runsRoot: runsDir,
            wallNowProvider: { clock.withLock { $0.wall } },
            uptimeProvider: { clock.withLock { $0.up } }
        )
        let slots = try wsDefaultA.initSlots(count: 1)
        let auth = slots.map { AuthorizedFolderEntry(path: $0.path, name: $0.slotId) }
        _ = try await wsDefaultA.acquireSlot(
            mode: "pack", runId: "job-shared-mono", runNonce: "nonce-shared-mono",
            brief: "Shared monotonic table test", preferredSlot: "slot-1", ttlSec: 600,
            authorizedFolders: auth
        )
        let leasedSlot = try #require(ledger.loadAllSlots().first { $0.slotId == "slot-1" })
        #expect(wsDefaultB.isMonotonicLeaseActive(for: leasedSlot, at: clock.withLock { $0.wall }) == true)

        // Isolated injected MonotonicLeaseStore simulates a clean daemon restart without shared memory entries.
        let isolatedStore = MonotonicLeaseStore()
        let wsRestarted = WorkspaceEngine(
            ledger: ledger, slotsRoot: slotsDir, runsRoot: runsDir,
            wallNowProvider: { clock.withLock { $0.wall } },
            uptimeProvider: { clock.withLock { $0.up } },
            monotonicLeaseStore: isolatedStore
        )
        #expect(wsRestarted.remainingMonotonicLeaseSeconds(for: leasedSlot) == nil)
        #expect(wsRestarted.isMonotonicLeaseActive(for: leasedSlot) == false)
        _ = try wsDefaultA.releaseSlot("slot-1")
    }

    @Test("LedgerStore RunRecord LegacyKeys decodes pre-v5.4 SQLite payload_json and round-trips all CodingKeys")
    func legacyKeysFullPayloadJSONBidirectionalDecodeAndRoundTrip() throws {
        let root = try makeTempDir("gdd-legacy-ledger")
        defer { try? FileManager.default.removeItem(at: root) }
        let ledger = try LedgerStore.persistent(stateDir: root)
        let dbPath = ledger.databaseURL.path

        // Insert raw historical pre-v5.4 payload_json rows (no `deliveryState`, with legacy `LegacyKeys`
        // plus defunct `keepHistory` / `isTemporary` keys) directly into SQLite `runs`.
        var rawDB: OpaquePointer?
        #expect(sqlite3_open_v2(dbPath, &rawDB, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK)
        defer { if let rawDB { sqlite3_close(rawDB) } }

        let legacyRows: [(id: String, status: String, strategy: String, json: String, expected: DeliveryState)] = [
            (
                "job-leg-notified",
                "done",
                "ask",
                """
                {"runId":"job-leg-notified","conversationId":"c_leg_1","mode":"ask","strategy":"ask",\
                "model":"carbon","status":"done","notifiedStop":true,"backgroundCompleted":true,\
                "keepHistory":true,"isTemporary":false,"markdown":"Delivered legacy answer",\
                "createdAt":1700000010,"updatedAt":1700000020}
                """,
                .delivered
            ),
            (
                "job-leg-bg",
                "done",
                "ask",
                """
                {"runId":"job-leg-bg","conversationId":"c_leg_2","mode":"ask","strategy":"ask",\
                "model":"neon","status":"done","notifiedStop":false,"backgroundCompleted":true,\
                "detach":true,"markdown":"Pending background answer",\
                "createdAt":1700000030,"updatedAt":1700000040}
                """,
                .pendingDelivery
            ),
            (
                "job-leg-slot-unharvested",
                "done",
                "slot_git",
                """
                {"runId":"job-leg-slot-unharvested","conversationId":"c_leg_3","mode":"task",\
                "strategy":"slot_git","model":"carbon","status":"done","harvested":false,\
                "slotId":"slot-2","branch":"gemini/slot-2-leg","createdAt":1700000050,"updatedAt":1700000060}
                """,
                .pendingDelivery
            ),
            (
                "job-leg-slot-inferred-done",
                "done",
                "slot_pack",
                """
                {"runId":"job-leg-slot-inferred-done","conversationId":"c_leg_4","mode":"task",\
                "strategy":"slot_pack","model":"carbon","status":"done",\
                "harvestJSON":"{\\"slot_id\\":\\"slot-1\\"}","createdAt":1700000070,"updatedAt":1700000080}
                """,
                .delivered
            ),
            (
                "job-leg-detach-not-notified",
                "done",
                "ask",
                """
                {"runId":"job-leg-detach-not-notified","conversationId":"c_leg_5","mode":"ask",\
                "strategy":"ask","model":"hydrogen","status":"done","detach":true,"notifiedStop":false,\
                "createdAt":1700000090,"updatedAt":1700000100}
                """,
                .pendingDelivery
            ),
            (
                "job-leg-running-ignore-explicit",
                "running",
                "ask",
                """
                {"runId":"job-leg-running-ignore-explicit","conversationId":"c_leg_6","mode":"ask",\
                "strategy":"ask","model":"carbon","status":"running","deliveryState":"delivered",\
                "notifiedStop":true,"createdAt":1700000110,"updatedAt":1700000120}
                """,
                .running
            ),
        ]

        let insertSQL =
            "INSERT INTO runs(run_id, conversation_id, session_id, batch_id, status, delivery_state, "
            + "strategy, model, created_at, updated_at, payload_json) "
            + "VALUES(?, 'c_leg', 'sess-leg', NULL, ?, 'running', ?, 'carbon', 1700000000, 1700000100, ?)"
        let dbHandle = try #require(rawDB)
        let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for row in legacyRows {
            var stmt: OpaquePointer?
            #expect(sqlite3_prepare_v2(dbHandle, insertSQL, -1, &stmt, nil) == SQLITE_OK)
            let s = try #require(stmt)
            row.id.withCString { _ = sqlite3_bind_text(s, 1, $0, -1, sqliteTransient) }
            row.status.withCString { _ = sqlite3_bind_text(s, 2, $0, -1, sqliteTransient) }
            row.strategy.withCString { _ = sqlite3_bind_text(s, 3, $0, -1, sqliteTransient) }
            row.json.withCString { _ = sqlite3_bind_text(s, 4, $0, -1, sqliteTransient) }
            #expect(sqlite3_step(s) == SQLITE_DONE)
            sqlite3_finalize(s)
        }

        for row in legacyRows {
            let decoded = try #require(ledger.getRun(row.id))
            #expect(decoded.deliveryState == row.expected)
        }

        // Mutate and re-persist a decoded legacy record, then verify full CodingKeys bidirectional round-trip.
        var fullRecord = try #require(ledger.getRun("job-leg-bg"))
        fullRecord.deliveryState = .delivered
        fullRecord.batchId = "batch-rt-1"
        fullRecord.batchOutputDir = "/tmp/out-dir"
        fullRecord.trackIndex = 2
        fullRecord.level = "high"
        fullRecord.connectedApp = "Google Workspace"
        fullRecord.imageGenerated = true
        fullRecord.imageWidth = 1024
        fullRecord.imageHeight = 1024
        fullRecord.imageByteCount = 65_536
        fullRecord.imageSha256Prefix = "abcdef012345"
        fullRecord.aspectRatio = "1:1"
        fullRecord.beforeImageCardCount = 1
        fullRecord.sidebarCleanedAt = 1_700_000_999
        fullRecord.sidebarCleanupState = "deleted"
        try ledger.upsertRun(fullRecord)

        let roundTripped = try #require(ledger.getRun("job-leg-bg"))
        #expect(roundTripped.deliveryState == .delivered)
        #expect(roundTripped.batchId == "batch-rt-1")
        #expect(roundTripped.batchOutputDir == "/tmp/out-dir")
        #expect(roundTripped.trackIndex == 2)
        #expect(roundTripped.level == "high")
        #expect(roundTripped.connectedApp == "Google Workspace")
        #expect(roundTripped.imageGenerated == true)
        #expect(roundTripped.imageWidth == 1024)
        #expect(roundTripped.imageHeight == 1024)
        #expect(roundTripped.imageByteCount == 65_536)
        #expect(roundTripped.imageSha256Prefix == "abcdef012345")
        #expect(roundTripped.aspectRatio == "1:1")
        #expect(roundTripped.beforeImageCardCount == 1)
        #expect(roundTripped.sidebarCleanedAt == 1_700_000_999)
        #expect(roundTripped.sidebarCleanupState == "deleted")
        #expect(roundTripped.markdown == "Pending background answer")
    }
}
