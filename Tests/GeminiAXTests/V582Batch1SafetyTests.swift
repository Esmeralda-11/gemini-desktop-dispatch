@preconcurrency import AppKit
@preconcurrency import ApplicationServices
@preconcurrency import CoreFoundation
import CoreGraphics
import Foundation
import GDDCore
import Testing
import os

@testable import GeminiAX

/// Simulates a live macOS `AXUIElement` whose IPC probe succeeds on odd calls (1, 3, 5...)
/// and returns `nil` on even calls (2, 4, 6...) when an animating sheet or button vanishes mid-scan.
///
/// Under Swift's `.lazy.compactMap(...).first`, `LazyFilterSequence` invoked the transform twice on the
/// winning element (odd call -> non-nil during `startIndex`, even call -> `nil` on subscript force-unwrap),
/// crashing `gdd gc` with `SIGTRAP`. Plain early-returning `for` loops evaluate each candidate at most once.
private final class JitteryFlipFlopAXElement: Sendable {
    let label: String
    private let alwaysNil: Bool
    private let callCounter = OSAllocatedUnfairLock<Int>(initialState: 0)

    init(label: String, alwaysNil: Bool = false) {
        self.label = label
        self.alwaysNil = alwaysNil
    }

    var invocations: Int {
        callCounter.withLock { $0 }
    }

    func queryConfirmButton() -> String? {
        let callIndex = callCounter.withLock { count -> Int in
            count += 1
            return count
        }
        guard !alwaysNil else { return nil }
        return (callIndex % 2 == 1) ? "confirm:\(label)" : nil
    }
}

@Suite("v5.8.2 Batch 1 AX Memory, Thread & Crash Safety Hardening")
struct V582Batch1SafetyTests {
    @Test("JitteryFlipFlopAXElement odd-hit / even-nil lookup returns safely in single evaluation without SIGTRAP")
    func jitteryFlipFlopAXElementSinglePassRegression() {
        let emptyModal = JitteryFlipFlopAXElement(label: "empty", alwaysNil: true)
        let jitteryDeleteModal = JitteryFlipFlopAXElement(label: "sidebar_delete_sheet")
        let trailingModal = JitteryFlipFlopAXElement(label: "trailing_unused")

        let firstHit = GeminiDriver.firstResolvedCandidate(
            in: [emptyModal, jitteryDeleteModal, trailingModal]
        ) { candidate in
            candidate.queryConfirmButton()
        }
        #expect(firstHit == "confirm:sidebar_delete_sheet")
        #expect(emptyModal.invocations == 1)
        #expect(jitteryDeleteModal.invocations == 1)
        #expect(trailingModal.invocations == 0)

        // Second pass hits the even invocation (returns nil) and advances cleanly to trailingModal without trapping.
        let secondHit = GeminiDriver.firstResolvedCandidate(
            in: [emptyModal, jitteryDeleteModal, trailingModal]
        ) { candidate in
            candidate.queryConfirmButton()
        }
        #expect(secondHit == "confirm:trailing_unused")
        #expect(jitteryDeleteModal.invocations == 2)
        #expect(trailingModal.invocations == 1)

        // Verify GeminiSelectors.parseModelSelectorDescription (formerly multi-line .lazy.compactMap) still parses.
        let parsed = GeminiSelectors.parseModelSelectorDescription("当前模式为 4 Carbon 高，选择模型")
        #expect(parsed.model == "carbon")
        #expect(parsed.level == "high")
    }

    @Test("cfSafeCast verifies CoreFoundation TypeID before bit-casting and rejects mismatched or nil values")
    func coreFoundationSinglePointSafeCast() throws {
        #expect(cfSafeCast(nil, expectedTypeID: CFStringGetTypeID(), as: CFString.self) == nil)
        #expect(cfSafeCast(kCFNull, expectedTypeID: CFStringGetTypeID(), as: CFString.self) == nil)
        #expect(cfSafeCast(kCFBooleanTrue, expectedTypeID: CFStringGetTypeID(), as: CFString.self) == nil)

        let cfBool = try #require(
            cfSafeCast(kCFBooleanTrue, expectedTypeID: CFBooleanGetTypeID(), as: CFBoolean.self)
        )
        #expect(CFBooleanGetValue(cfBool) == true)

        var rect = CGRect(x: 12, y: 34, width: 640, height: 480)
        let axValRaw: CFTypeRef? = AXValueCreate(.cgRect, &rect)
        #expect(cfSafeCast(axValRaw, expectedTypeID: AXUIElementGetTypeID(), as: AXUIElement.self) == nil)
        let axVal = try #require(
            cfSafeCast(axValRaw, expectedTypeID: AXValueGetTypeID(), as: AXValue.self)
        )
        #expect(AXValueGetType(axVal) == .cgRect)
    }

    @Test("CallbackTokenRegistry 1-based non-zero wraparound, concurrent stress, weak expiry & reentrant unregister")
    func callbackTokenRegistryConcurrencyAndReentrancy() async {
        final class CallbackTarget: Sendable {
            let id: Int
            init(id: Int) { self.id = id }
        }

        // 1. Nil safety, 1-based non-zero token start, and UInt.max -> 1 wraparound skipping 0.
        let zeroInitRegistry = CallbackTokenRegistry<CallbackTarget>(startingToken: 0)
        let t1 = CallbackTarget(id: 101)
        let p1 = zeroInitRegistry.register(t1)
        #expect(UInt(bitPattern: p1) == 1)
        #expect(zeroInitRegistry.lookup(nil) == nil)
        zeroInitRegistry.unregister(nil)
        #expect(zeroInitRegistry.lookup(p1)?.id == 101)

        let wrapRegistry = CallbackTokenRegistry<CallbackTarget>(startingToken: UInt.max)
        let maxTarget = CallbackTarget(id: 201)
        let wrappedTarget = CallbackTarget(id: 202)
        let pMax = wrapRegistry.register(maxTarget)
        let pWrapped = wrapRegistry.register(wrappedTarget)
        #expect(UInt(bitPattern: pMax) == UInt.max)
        #expect(UInt(bitPattern: pWrapped) == 1)
        #expect(wrapRegistry.lookup(pMax)?.id == 201)
        #expect(wrapRegistry.lookup(pWrapped)?.id == 202)

        // 2. Weak reference expiry returns nil without dangling pointer UAF.
        var ephemeralPtr: UnsafeMutableRawPointer?
        do {
            let ephemeral = CallbackTarget(id: 303)
            ephemeralPtr = wrapRegistry.register(ephemeral)
            #expect(wrapRegistry.lookup(ephemeralPtr)?.id == 303)
        }
        #expect(wrapRegistry.lookup(ephemeralPtr) == nil)

        // 3. Reentrant unregister inside simulated C callback (after leaf lock release) never deadlocks.
        final class ReentrantSession: @unchecked Sendable {
            let registry: CallbackTokenRegistry<ReentrantSession>
            var tokenPtr: UnsafeMutableRawPointer?
            var callbackCount = 0

            init(registry: CallbackTokenRegistry<ReentrantSession>) {
                self.registry = registry
            }

            func teardownFromCallback() {
                callbackCount += 1
                registry.unregister(tokenPtr)
                tokenPtr = nil
            }
        }
        let reentrantRegistry = CallbackTokenRegistry<ReentrantSession>()
        let session = ReentrantSession(registry: reentrantRegistry)
        let sessionPtr = reentrantRegistry.register(session)
        session.tokenPtr = sessionPtr
        if let hit = reentrantRegistry.lookup(sessionPtr) {
            hit.teardownFromCallback()
        }
        #expect(session.callbackCount == 1)
        #expect(reentrantRegistry.lookup(sessionPtr) == nil)

        // 4. Multithreaded concurrent register / lookup / unregister across 16 tasks x 150 iterations.
        let stressRegistry = CallbackTokenRegistry<CallbackTarget>()
        await withTaskGroup(of: Bool.self) { group in
            for worker in 0..<16 {
                group.addTask {
                    for step in 0..<150 {
                        let expectedId = worker * 10_000 + step
                        let obj = CallbackTarget(id: expectedId)
                        let raw = stressRegistry.register(obj)
                        let rawBits = UInt(bitPattern: raw)
                        guard rawBits != 0 else { return false }
                        guard stressRegistry.lookup(raw)?.id == expectedId else { return false }
                        stressRegistry.unregister(raw)
                        guard stressRegistry.lookup(raw) == nil else { return false }
                    }
                    return true
                }
            }
            for await ok in group {
                #expect(ok == true)
            }
        }
    }

    @Test("AXClient bounded async press work pool enforces concurrency <= 4 without blocking cooperative threads")
    func axBoundedWorkPoolCapsConcurrencyAtFourWithoutDeadlock() async {
        #expect(AXClient.maxConcurrentAsyncPresses == 4)
        #expect(AXClient.asyncPressPool.maxConcurrency == 4)

        let pool = AXBoundedWorkPool(label: "com.gdd.test.bounded-press-pool", maxConcurrency: 4)
        let totalJobs = 28
        let stats = OSAllocatedUnfairLock<(active: Int, peak: Int, completed: Int)>(
            initialState: (0, 0, 0)
        )

        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            for _ in 0..<totalJobs {
                pool.enqueue {
                    stats.withLock { state in
                        state.active += 1
                        if state.active > state.peak {
                            state.peak = state.active
                        }
                    }
                    Thread.sleep(forTimeInterval: 0.012)
                    let finishedAll = stats.withLock { state -> Bool in
                        state.active -= 1
                        state.completed += 1
                        return state.completed == totalJobs
                    }
                    if finishedAll {
                        done.resume()
                    }
                }
            }
        }

        let finalStats = stats.withLock { $0 }
        #expect(finalStats.completed == totalJobs)
        #expect(finalStats.active == 0)
        #expect(finalStats.peak <= 4)
        #expect(finalStats.peak >= 2)
    }

    @Test("SystemPasteboardAccess main-thread reentrancy, atomic restoreIfChangeCountMatches & off-main disk read")
    func systemPasteboardMainThreadReentrancyAndAtomicConditionalRestore() async throws {
        let isolatedPB = NSPasteboard.withUniqueName()
        defer { isolatedPB.releaseGlobally() }

        final class AuditedMainThreadPasteboardState: @unchecked Sendable {
            var simulatedChangeCount: Int = 10
            var items: [NSPasteboardItem] = []
            var totalCalls: Int = 0
            var offMainViolations: Int = 0

            func auditMainThread() {
                totalCalls += 1
                if !Thread.isMainThread {
                    offMainViolations += 1
                }
            }
        }
        let state = AuditedMainThreadPasteboardState()
        let access = SystemPasteboardAccess(
            pasteboard: isolatedPB,
            changeCountFn: { _ in
                state.auditMainThread()
                return state.simulatedChangeCount
            },
            clearContentsFn: { _ in
                state.auditMainThread()
                state.simulatedChangeCount += 1
                state.items.removeAll()
                return state.simulatedChangeCount
            },
            pasteboardItemsFn: { _ in
                state.auditMainThread()
                return state.items
            },
            prepareContentsFn: { _, _ in
                state.auditMainThread()
                state.simulatedChangeCount += 1
                state.items.removeAll()
                return state.simulatedChangeCount
            },
            writeObjectsFn: { _, objs in
                state.auditMainThread()
                var next: [NSPasteboardItem] = []
                for obj in objs {
                    if let item = obj as? NSPasteboardItem {
                        next.append(item)
                    } else if let nsURL = obj as? NSURL, let url = nsURL as URL? {
                        let item = NSPasteboardItem()
                        _ = item.setData(url.standardizedFileURL.dataRepresentation, forType: .fileURL)
                        next.append(item)
                    }
                }
                state.items = next
                return !next.isEmpty
            }
        )

        // 1. Direct & nested reentrant `onMainThreadSync` from MainActor AND background tasks never deadlock.
        let mainThreadDirect = await MainActor.run { () -> Bool in
            SystemPasteboardAccess.onMainThreadSync {
                Thread.isMainThread && SystemPasteboardAccess.onMainThreadSync { Thread.isMainThread }
            }
        }
        #expect(mainThreadDirect == true)

        let bgDispatchedToMain = await Task.detached { () -> Bool in
            SystemPasteboardAccess.onMainThreadSync {
                Thread.isMainThread
            }
        }.value
        #expect(bgDispatchedToMain == true)

        // 2. Atomic `restoreIfChangeCountMatches` succeeds on exact changeCount and aborts on external race.
        let textType = NSPasteboard.PasteboardType.string.rawValue
        let initialData = Data("initial-user-secret".utf8)
        let initialSnap = PasteboardSnapshot(
            items: [PasteboardItemSnapshot(typesAndData: [(textType, initialData)])],
            totalBytes: initialData.count
        )

        let clearedCount = await MainActor.run { access.clearContents() }
        let restoredOnMatch = await Task.detached {
            access.restoreIfChangeCountMatches(clearedCount, snapshot: initialSnap)
        }.value
        #expect(restoredOnMatch == true)
        let restoredSnap = access.snapshotItems(maxTotalBytes: 1024 * 1024)
        #expect(restoredSnap.items.first?.typesAndData.first?.data == initialData)

        // Simulate concurrent external clipboard write bumping `changeCount` right before conditional restore.
        let stagedCount = access.clearContents()
        let externalData = Data("concurrent-user-copy".utf8)
        SystemPasteboardAccess.onMainThreadSync {
            state.auditMainThread()
            state.simulatedChangeCount += 1
            let item = NSPasteboardItem()
            _ = item.setData(externalData, forType: .string)
            state.items = [item]
        }
        #expect(access.changeCount != stagedCount)
        let rejectedOnMismatch = await Task.detached {
            access.restoreIfChangeCountMatches(stagedCount, snapshot: initialSnap)
        }.value
        #expect(rejectedOnMismatch == false)
        let preservedUserSnap = access.snapshotItems(maxTotalBytes: 1024 * 1024)
        #expect(preservedUserSnap.items.first?.typesAndData.first?.data == externalData)

        // 3. `readImageData()` resolves `.fileURL` candidate cleanly from a background thread while keeping
        //    all `NSPasteboard` calls strictly on the main thread (0 off-main-thread violations).
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent(
            "gdd-pb-img-\(UUID().uuidString)", isDirectory: true
        )
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let pngURL = tmpDir.appendingPathComponent("sample.png")
        let minimalPNG = Data([
            0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A,
            0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52,
        ])
        try minimalPNG.write(to: pngURL)
        _ = access.writeFileURL(pngURL)
        let loadedFromBG = await Task.detached {
            access.readImageData()
        }.value
        #expect(loadedFromBG == minimalPNG)

        let audited = SystemPasteboardAccess.onMainThreadSync {
            (state.totalCalls, state.offMainViolations)
        }
        #expect(audited.0 >= 10)
        #expect(audited.1 == 0)
    }
}
