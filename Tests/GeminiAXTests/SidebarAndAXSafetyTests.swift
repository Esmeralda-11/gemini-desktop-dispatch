@preconcurrency import AppKit
@preconcurrency import ApplicationServices
@preconcurrency import CoreFoundation
import CoreGraphics
import Foundation
import ImageIO
import Testing
import os

@testable import GDDCore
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


private final class C1MockPasteboard: PasteboardAccessing, @unchecked Sendable {
    private struct State {
        var changeCount: Int = 10
        var snapshot: PasteboardSnapshot = PasteboardSnapshot(
            items: [PasteboardItemSnapshot(typesAndData: [("public.utf8-plain-text", Data("user-text".utf8))])],
            totalBytes: 9,
            capturedChangeCount: 10
        )
        var restoreCalls: Int = 0
        var lastRestored: PasteboardSnapshot?
    }

    private let lock = OSAllocatedUnfairLock<State>(initialState: State())

    var changeCount: Int { lock.withLock { $0.changeCount } }
    var restoreCalls: Int { lock.withLock { $0.restoreCalls } }

    func snapshotItems(maxTotalBytes: Int) -> PasteboardSnapshot {
        lock.withLock {
            var snap = $0.snapshot
            snap.capturedChangeCount = $0.changeCount
            return snap
        }
    }

    @discardableResult
    func clearContents() -> Int {
        lock.withLock {
            $0.changeCount += 1
            $0.snapshot = PasteboardSnapshot(items: [], totalBytes: 0, capturedChangeCount: $0.changeCount)
            return $0.changeCount
        }
    }

    @discardableResult
    func writeFileURL(_ url: URL) -> Int {
        lock.withLock {
            $0.changeCount += 1
            let data = url.standardizedFileURL.dataRepresentation
            $0.snapshot = PasteboardSnapshot(
                items: [PasteboardItemSnapshot(typesAndData: [(NSPasteboard.PasteboardType.fileURL.rawValue, data)])],
                totalBytes: data.count,
                capturedChangeCount: $0.changeCount
            )
            return $0.changeCount
        }
    }

    @discardableResult
    func writeTransientReferenceImage(data: Data, imageUTI: String, fileURL: URL, nonce: String) -> Int {
        lock.withLock {
            $0.changeCount += 1
            let pairs: [(String, Data)] = [
                (SystemPasteboardAccess.stagedPasteNonceType, Data(nonce.utf8)),
                (imageUTI, data),
                (NSPasteboard.PasteboardType.fileURL.rawValue, fileURL.standardizedFileURL.dataRepresentation),
            ]
            $0.snapshot = PasteboardSnapshot(
                items: [PasteboardItemSnapshot(typesAndData: pairs)],
                totalBytes: data.count,
                capturedChangeCount: $0.changeCount
            )
            return $0.changeCount
        }
    }

    func readImageData() -> Data? { nil }

    @discardableResult
    func restore(_ snapshot: PasteboardSnapshot) -> Bool {
        lock.withLock {
            $0.changeCount += 1
            $0.snapshot = snapshot
            $0.restoreCalls += 1
            $0.lastRestored = snapshot
            return true
        }
    }
}

private func makeMinimalPNGFile(at url: URL) throws -> Data {
    let width = 8
    let height = 8
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    guard let ctx = CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
        space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ), let cgImage = ctx.makeImage() else {
        throw DriverError.submissionFailed("Failed to allocate test PNG")
    }
    let data = NSMutableData()
    guard let dest = CGImageDestinationCreateWithData(data as CFMutableData, "public.png" as CFString, 1, nil) else {
        throw DriverError.submissionFailed("Failed to create PNG destination")
    }
    CGImageDestinationAddImage(dest, cgImage, nil)
    guard CGImageDestinationFinalize(dest) else {
        throw DriverError.submissionFailed("Failed to finalize PNG")
    }
    let raw = data as Data
    try raw.write(to: url)
    return raw
}

@Suite("v5.9.0 Batch C1 AX -25200, Overflow, ClipboardGuard & SubprocessRunner Tests")
struct V590BatchC1AXAndClipboardTests {
    @Test("AXClient.isActionPotentiallyDelivered 4-code whitelist & AXAsyncPressToken overflow flag")
    func axWhitelistAndOverflowToken() {
        #expect(AXClient.isActionPotentiallyDelivered(.success) == true)
        #expect(AXClient.isActionPotentiallyDelivered(.cannotComplete) == true)
        #expect(AXClient.isActionPotentiallyDelivered(.failure) == true)
        #expect(AXClient.isActionPotentiallyDelivered(.attributeUnsupported) == true)
        #expect(AXClient.isActionPotentiallyDelivered(.invalidUIElement) == false)
        #expect(AXClient.isActionPotentiallyDelivered(.notImplemented) == false)
        #expect(AXClient.isActionPotentiallyDelivered(.actionUnsupported) == false)
        #expect(AXClient.isActionPotentiallyDelivered(.illegalArgument) == false)

        let okToken = AXAsyncPressToken()
        okToken.complete(with: .failure, didOverflow: false)
        #expect(okToken.isFinished == true)
        #expect(okToken.didOverflow == false)
        #expect(okToken.isPotentiallyDelivered == true)

        let overflowToken = AXAsyncPressToken()
        overflowToken.complete(with: .cannotComplete, didOverflow: true)
        #expect(overflowToken.didOverflow == true)
        #expect(overflowToken.isPotentiallyDelivered == false)
    }

    @Test("driveVerifiedPopupMenuSelection: overflow throws transient submissionFailed, never notFoundError")
    func popupSelectionOverflowThrowsTransientSubmissionFailed() async throws {
        let pollCounter = OSAllocatedUnfairLock<Int>(initialState: 0)
        var threwSubmissionFailed = false
        var threwNotFound = false
        do {
            _ = try await GeminiDriver.driveVerifiedPopupMenuSelection(
                initialButton: "btn",
                maxAttempts: 2,
                pollIntervalsNanoseconds: [5_000_000, 5_000_000, 5_000_000],
                settleNanoseconds: 0,
                mouseClickBackoffNanoseconds: 0,
                refreshButton: { "btn" },
                openMenu: { _ in
                    let tok = AXAsyncPressToken()
                    tok.complete(with: .cannotComplete, didOverflow: true)
                    return tok
                },
                pollMenu: { _ in
                    pollCounter.withLock { $0 += 1 }
                    return (0, Optional<String>.none)
                },
                pressItem: { _ in .success },
                verifyEffect: nil,
                cleanupAttempt: { _, _ in },
                notFoundError: { DriverError.unauthorizedFolder("wrong_not_found") },
                pressFailedMessage: { "press failed \($0.rawValue)" }
            )
        } catch DriverError.submissionFailed(let msg) {
            threwSubmissionFailed = msg.contains("overflow")
        } catch DriverError.unauthorizedFolder {
            threwNotFound = true
        }
        #expect(threwSubmissionFailed == true)
        #expect(threwNotFound == false)
        #expect(pollCounter.withLock { $0 } == 0)
    }

    @Test("driveVerifiedPopupMenuSelection: -25200 fails closed when verifyEffect is nil, fast-probes when provided")
    func popupSelectionMinus25200FastProbeAndNilVerify() async throws {
        // 1. verifyEffect == nil -> -25200 MUST fail closed (never accept as success)
        var nilVerifyFailed = false
        do {
            _ = try await GeminiDriver.driveVerifiedPopupMenuSelection(
                initialButton: "btn",
                maxAttempts: 2,
                pollIntervalsNanoseconds: [0],
                settleNanoseconds: 0,
                mouseClickBackoffNanoseconds: 0,
                refreshButton: { "btn" },
                openMenu: { _ in
                    let tok = AXAsyncPressToken()
                    tok.complete(with: .success)
                    return tok
                },
                pollMenu: { _ in (1, "item") },
                pressItem: { _ in .failure },
                verifyEffect: nil,
                cleanupAttempt: { _, _ in },
                notFoundError: { DriverError.unavailable("not_found") },
                pressFailedMessage: { "failed \($0.rawValue)" }
            )
        } catch DriverError.submissionFailed {
            nilVerifyFailed = true
        }
        #expect(nilVerifyFailed == true)

        // 2. verifyEffect != nil + fastVerifyEffect -> -25200 succeeds via fast probe without heavy verifyEffect
        let heavyVerifyCalls = OSAllocatedUnfairLock<Int>(initialState: 0)
        let fastVerifyCalls = OSAllocatedUnfairLock<Int>(initialState: 0)
        _ = try await GeminiDriver.driveVerifiedPopupMenuSelection(
            initialButton: "btn",
            maxAttempts: 2,
            pollIntervalsNanoseconds: [0],
            settleNanoseconds: 0,
            fastProbeTimeoutSeconds: 0.08,
            fastProbePollNanoseconds: 10_000_000,
            mouseClickBackoffNanoseconds: 0,
            refreshButton: { "btn" },
            openMenu: { _ in
                let tok = AXAsyncPressToken()
                tok.complete(with: .success)
                return tok
            },
            pollMenu: { _ in (1, "item") },
            pressItem: { _ in .failure },
            verifyEffect: {
                heavyVerifyCalls.withLock { $0 += 1 }
                return true
            },
            fastVerifyEffect: {
                let n = fastVerifyCalls.withLock { val -> Int in
                    val += 1
                    return val
                }
                return n >= 2
            },
            isMenuStillOpen: { _ in true },
            cleanupAttempt: { _, _ in },
            notFoundError: { DriverError.unavailable("not_found") },
            pressFailedMessage: { "failed \($0.rawValue)" }
        )
        #expect(fastVerifyCalls.withLock { $0 } >= 2)
        #expect(heavyVerifyCalls.withLock { $0 } == 0)

        // 3. -25200 with menu still open & fastVerifyEffect false -> retries immediately without calling verifyEffect
        let attemptCount = OSAllocatedUnfairLock<Int>(initialState: 0)
        let slowVerifyCalls = OSAllocatedUnfairLock<Int>(initialState: 0)
        _ = try await GeminiDriver.driveVerifiedPopupMenuSelection(
            initialButton: "btn",
            maxAttempts: 2,
            pollIntervalsNanoseconds: [0],
            settleNanoseconds: 0,
            fastProbeTimeoutSeconds: 0.03,
            fastProbePollNanoseconds: 10_000_000,
            mouseClickBackoffNanoseconds: 0,
            refreshButton: { "btn" },
            openMenu: { _ in
                let tok = AXAsyncPressToken()
                tok.complete(with: .success)
                return tok
            },
            pollMenu: { _ in (1, "item") },
            pressItem: { _ in
                let n = attemptCount.withLock { val -> Int in
                    val += 1
                    return val
                }
                return n == 1 ? .failure : .success
            },
            verifyEffect: {
                slowVerifyCalls.withLock { $0 += 1 }
                return attemptCount.withLock { $0 >= 2 }
            },
            fastVerifyEffect: { false },
            isMenuStillOpen: { _ in true },
            cleanupAttempt: { _, _ in },
            notFoundError: { DriverError.unavailable("not_found") },
            pressFailedMessage: { "failed \($0.rawValue)" }
        )
        #expect(attemptCount.withLock { $0 } == 2)
        #expect(slowVerifyCalls.withLock { $0 } >= 1)
    }

    @Test("Context-menu paste: 0ms overflow abort, <=80ms fast probe, and exact +1 double-paste guard")
    func contextMenuPasteOverflowFastProbeAndDoublePasteGuard() async throws {
        // 1. 0ms overflow abort
        let inspected = OSAllocatedUnfairLock<Int>(initialState: 0)
        let polled = await GeminiDriver.pollContextMenuPasteOutcome(
            timeout: 0.35,
            pollNanoseconds: 10_000_000,
            isTokenOverflowed: { true },
            isTokenFinished: { false },
            inspectMenus: {
                inspected.withLock { $0 += 1 }
                return (1, "Paste")
            }
        )
        #expect(polled == .aborted)
        #expect(inspected.withLock { $0 } == 0)

        // 2. evaluateContextMenuPastePress fast probe
        let dSuccess = await GeminiDriver.evaluateContextMenuPastePress(.success, probeStepNanoseconds: 0) { true }
        #expect(dSuccess == .accepted)
        let dInvalid = await GeminiDriver.evaluateContextMenuPastePress(
            .invalidUIElement, probeStepNanoseconds: 0) { false }
        #expect(dInvalid == .failed)
        let dClosed = await GeminiDriver.evaluateContextMenuPastePress(
            .failure, probeStepNanoseconds: 1_000_000, probeRounds: 2) { false }
        #expect(dClosed == .acceptedSlowFallback)
        let dOpen = await GeminiDriver.evaluateContextMenuPastePress(
            .failure, probeStepNanoseconds: 1_000_000, probeRounds: 2) { true }
        #expect(dOpen == .failed)

        // 3. reconcilePostPasteAttachmentCount exact +1 passes, >+1 cleans up or throws
        try await GeminiDriver.reconcilePostPasteAttachmentCount(
            beforeCount: 0, imagePath: "a.png", readCount: { 1 }, removeExtraAttachment: {}
        )
        let liveCount = OSAllocatedUnfairLock<Int>(initialState: 2)
        try await GeminiDriver.reconcilePostPasteAttachmentCount(
            beforeCount: 0,
            imagePath: "a.png",
            readCount: { liveCount.withLock { $0 } },
            removeExtraAttachment: { liveCount.withLock { $0 -= 1 } }
        )
        #expect(liveCount.withLock { $0 } == 1)

        var threwDup = false
        do {
            try await GeminiDriver.reconcilePostPasteAttachmentCount(
                beforeCount: 0, imagePath: "a.png", readCount: { 2 }, removeExtraAttachment: {}
            )
        } catch DriverError.submissionFailed(let msg) {
            threwDup = msg.contains("Duplicate reference image paste")
        }
        #expect(threwDup == true)

        // Underflow during cleanup (e.g. accidental full wipe to 0) MUST throw instead of returning success.
        let wipedCount = OSAllocatedUnfairLock<Int>(initialState: 3)
        var threwUnderflow = false
        do {
            try await GeminiDriver.reconcilePostPasteAttachmentCount(
                beforeCount: 1,
                imagePath: "b.png",
                readCount: { wipedCount.withLock { $0 } },
                removeExtraAttachment: { wipedCount.withLock { $0 = 0 } }
            )
        } catch DriverError.submissionFailed(let msg) {
            threwUnderflow = msg.contains("dropped below target")
        }
        #expect(threwUnderflow == true)
    }

    @Test("driveComposerAttachmentRemoval honors targetRemainingCount and bypasses non-success custom action")
    func composerAttachmentRemovalCustomActionFallback() async {
        // 1. Target floor stops strictly at targetRemainingCount without wiping prior attachments.
        let multiCount = OSAllocatedUnfairLock<Int>(initialState: 4)
        let customMulti = OSAllocatedUnfairLock<Int>(initialState: 0)
        await GeminiDriver.driveComposerAttachmentRemoval(
            maxPasses: 8,
            targetRemainingCount: 2,
            countAttachments: { multiCount.withLock { $0 } },
            tryCustomAction: {
                customMulti.withLock { $0 += 1 }
                multiCount.withLock { $0 -= 1 }
                return .success
            },
            tryExplicitRemoveButton: { nil },
            awaitCountDrop: { before in multiCount.withLock { $0 < before } }
        )
        #expect(multiCount.withLock { $0 } == 2)
        #expect(customMulti.withLock { $0 } == 2)

        // 2. Non-success custom action falls back to explicit remove button on pass 1.
        let count = OSAllocatedUnfairLock<Int>(initialState: 1)
        let customCalls = OSAllocatedUnfairLock<Int>(initialState: 0)
        let explicitCalls = OSAllocatedUnfairLock<Int>(initialState: 0)

        await GeminiDriver.driveComposerAttachmentRemoval(
            maxPasses: 4,
            countAttachments: { count.withLock { $0 } },
            tryCustomAction: {
                customCalls.withLock { $0 += 1 }
                return .failure
            },
            tryExplicitRemoveButton: {
                explicitCalls.withLock { $0 += 1 }
                count.withLock { $0 = 0 }
                return .success
            },
            awaitCountDrop: { before in count.withLock { $0 < before } }
        )
        #expect(customCalls.withLock { $0 } == 1)
        #expect(explicitCalls.withLock { $0 } == 1)
        #expect(count.withLock { $0 } == 0)
    }

    @Test("confirmCopyImagePressDelivery confirms menu close or changeCount advance within <=100ms")
    func copyImagePressDeliveryConfirmation() async {
        #expect(await GeminiDriver.confirmCopyImagePressDelivery(
            .success, prePressChangeCount: 5, probeStepNanoseconds: 0,
            isMenuStillOpen: { true }, currentChangeCount: { 5 }
        ) == true)
        #expect(await GeminiDriver.confirmCopyImagePressDelivery(
            .failure, prePressChangeCount: 5, probeStepNanoseconds: 1_000_000, probeRounds: 2,
            isMenuStillOpen: { true }, currentChangeCount: { 5 }
        ) == false)
        #expect(await GeminiDriver.confirmCopyImagePressDelivery(
            .failure, prePressChangeCount: 5, probeStepNanoseconds: 1_000_000, probeRounds: 2,
            isMenuStillOpen: { false }, currentChangeCount: { 5 }
        ) == true)
        #expect(await GeminiDriver.confirmCopyImagePressDelivery(
            .failure, prePressChangeCount: 5, probeStepNanoseconds: 1_000_000, probeRounds: 2,
            isMenuStillOpen: { true }, currentChangeCount: { 6 }
        ) == true)
        #expect(await GeminiDriver.confirmCopyImagePressDelivery(
            .invalidUIElement, prePressChangeCount: 5, probeStepNanoseconds: 0,
            isMenuStillOpen: { false }, currentChangeCount: { 6 }
        ) == false)
    }

    @Test("dismissSingleDeleteModalWithFallback falls through to ax.cancel(modal) when -25200 leaves modal open")
    func deleteModalCancelFallback() async {
        let fallbackCalls = OSAllocatedUnfairLock<Int>(initialState: 0)
        let okWithFallback = await GeminiDriver.dismissSingleDeleteModalWithFallback(
            confirmTimeoutSeconds: 0.03,
            pollNanoseconds: 10_000_000,
            pressCancelButton: { .failure },
            isModalGone: { false },
            fallbackCancelModal: {
                fallbackCalls.withLock { $0 += 1 }
                return .success
            }
        )
        #expect(okWithFallback == true)
        #expect(fallbackCalls.withLock { $0 } == 1)

        let skippedFallback = OSAllocatedUnfairLock<Int>(initialState: 0)
        let okWithoutFallback = await GeminiDriver.dismissSingleDeleteModalWithFallback(
            confirmTimeoutSeconds: 0.03,
            pollNanoseconds: 10_000_000,
            pressCancelButton: { .failure },
            isModalGone: { true },
            fallbackCancelModal: {
                skippedFallback.withLock { $0 += 1 }
                return .success
            }
        )
        #expect(okWithoutFallback == true)
        #expect(skippedFallback.withLock { $0 } == 0)
    }

    @Test("driveApprovalPressAndConfirm never swallows -25200 when approval button stays visible")
    func approvalPressAndConfirmThrowsWhenStillVisible() async throws {
        var threw = false
        do {
            try await GeminiDriver.driveApprovalPressAndConfirm(
                buttonName: "Allow",
                confirmTimeout: 0.03,
                pollNanoseconds: 10_000_000,
                pressButton: { .failure },
                isApprovalDismissedOrRunning: { false }
            )
        } catch DriverError.submissionFailed(let msg) {
            threw = msg.contains("remained visible")
        }
        #expect(threw == true)

        try await GeminiDriver.driveApprovalPressAndConfirm(
            buttonName: "Allow",
            confirmTimeout: 0.03,
            pollNanoseconds: 10_000_000,
            pressButton: { .failure },
            isApprovalDismissedOrRunning: { true }
        )
    }

    @Test("driveStopTurn performs 1 idempotent re-press at 400ms after non-success potentially delivered press")
    func stopTurnIdempotentRepress() async {
        let presses = OSAllocatedUnfairLock<Int>(initialState: 0)
        let clock = OSAllocatedUnfairLock<TimeInterval>(initialState: 0.0)
        let stopped = await GeminiDriver.driveStopTurn(
            conversationId: "c_stop_1",
            timeout: 1.5,
            pollNanoseconds: 100_000_000,
            repressDelaySeconds: 0.40,
            now: { clock.withLock { $0 } },
            sleep: { ns in
                clock.withLock { $0 += Double(ns) / 1_000_000_000.0 }
            },
            selectConversation: { _ in .selected },
            hasStopButton: { presses.withLock { $0 < 2 } },
            pressStopButtonWithError: {
                let n = presses.withLock { val -> Int in
                    val += 1
                    return val
                }
                return n == 1 ? .failure : .success
            }
        )
        #expect(stopped == true)
        #expect(presses.withLock { $0 } == 2)
    }

    @Test("ClipboardGuard withStagedReferencePasteSession: reentrancy guard, defer restore, and staged file lifecycle")
    func clipboardPasteSessionReentrancyAndLifecycle() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("gdd-c1-clip-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let imgURL = dir.appendingPathComponent("ref.png")
        _ = try makeMinimalPNGFile(at: imgURL)

        let pb = C1MockPasteboard()
        let guardActor = ClipboardGuard(
            pasteboard: pb,
            idleThresholdSeconds: 0,
            maxIdleBackoffSeconds: 0,
            stagingDirectory: dir,
            idleTimeProvider: { 10.0 },
            mouseIdleTimeProvider: { 10.0 },
            sleepFn: { _ in }
        )

        // 1. Reentrant call inside active scope throws ScopeError.reentrantLockDetected
        let threwReentrant = OSAllocatedUnfairLock<Bool>(initialState: false)
        let stagedOnSuccess: URL? = try await guardActor.withStagedReferencePasteSession(
            imagePath: imgURL.path, skipIdleWait: true
        ) { session in
            _ = session.writeStagedPayload()
            do {
                _ = try await guardActor.withStagedReferencePasteSession(
                    imagePath: imgURL.path, skipIdleWait: true
                ) { _ in true }
            } catch ClipboardGuard.ScopeError.reentrantLockDetected {
                threwReentrant.withLock { $0 = true }
            }
            return session.stagedFileURL
        }
        #expect(threwReentrant.withLock { $0 } == true)
        #expect(pb.restoreCalls == 1)
        if let stagedOnSuccess {
            #expect(FileManager.default.fileExists(atPath: stagedOnSuccess.path) == true)
            try? FileManager.default.removeItem(at: stagedOnSuccess)
        }

        // 2. Thrown error inside body cleans up staged file and still restores clipboard
        let capturedStagedOnError = OSAllocatedUnfairLock<URL?>(initialState: nil)
        do {
            _ = try await guardActor.withStagedReferencePasteSession(
                imagePath: imgURL.path, skipIdleWait: true
            ) { session -> Bool in
                capturedStagedOnError.withLock { $0 = session.stagedFileURL }
                _ = session.writeStagedPayload()
                throw DriverError.submissionFailed("simulated_failure")
            }
        } catch DriverError.submissionFailed {}
        #expect(pb.restoreCalls == 2)
        if let stagedErr = capturedStagedOnError.withLock({ $0 }) {
            #expect(FileManager.default.fileExists(atPath: stagedErr.path) == false)
        }
    }

    @Test("ClipboardGuard.isSameOriginStagedEcho 5-guard pure-image fallback")
    func pureImageEchoFiveGuards() {
        var bytes = Data(repeating: 0xAB, count: 256)
        bytes[128] = 0x42
        let stagedURL = URL(fileURLWithPath: "/tmp/gdd-ref-echo.png")
        let spec = ClipboardGuard.StagedPasteOwnershipSpec(
            nonce: "nonce-123", imageData: bytes, imageUTI: "public.png", stagedURL: stagedURL)
        let pureSnap = PasteboardSnapshot(
            items: [PasteboardItemSnapshot(typesAndData: [("public.png", bytes)])],
            totalBytes: bytes.count
        )

        // All 5 guards satisfied -> true
        #expect(ClipboardGuard.isSameOriginStagedEcho(
            pureSnap, spec: spec, keyboardIdleSeconds: 1.0, minKeyboardIdleSeconds: 0.6,
            mouseIdleSeconds: 1.0, verifiedCount: 12, expectedCount: 11, elapsedSinceSelfWriteSeconds: 0.4
        ) == true)

        // Guard 1: rich type (public.html) present -> false
        let richSnap = PasteboardSnapshot(
            items: [PasteboardItemSnapshot(typesAndData: [
                ("public.png", bytes), ("public.html", Data("<img/>".utf8)),
            ])],
            totalBytes: bytes.count + 6
        )
        #expect(ClipboardGuard.isSameOriginStagedEcho(
            richSnap, spec: spec, keyboardIdleSeconds: 1.0, minKeyboardIdleSeconds: 0.6,
            mouseIdleSeconds: 1.0, verifiedCount: 12, expectedCount: 11, elapsedSinceSelfWriteSeconds: 0.4
        ) == false)

        // Guard 2: mouse recently active -> false
        #expect(ClipboardGuard.isSameOriginStagedEcho(
            pureSnap, spec: spec, keyboardIdleSeconds: 1.0, minKeyboardIdleSeconds: 0.6,
            mouseIdleSeconds: 0.1, verifiedCount: 12, expectedCount: 11, elapsedSinceSelfWriteSeconds: 0.4
        ) == false)

        // Guard 3: verifiedCount != expectedCount + 1 -> false
        #expect(ClipboardGuard.isSameOriginStagedEcho(
            pureSnap, spec: spec, keyboardIdleSeconds: 1.0, minKeyboardIdleSeconds: 0.6,
            mouseIdleSeconds: 1.0, verifiedCount: 13, expectedCount: 11, elapsedSinceSelfWriteSeconds: 0.4
        ) == false)

        // Guard 4: elapsed > 1.5s -> false
        #expect(ClipboardGuard.isSameOriginStagedEcho(
            pureSnap, spec: spec, keyboardIdleSeconds: 1.0, minKeyboardIdleSeconds: 0.6,
            mouseIdleSeconds: 1.0, verifiedCount: 12, expectedCount: 11, elapsedSinceSelfWriteSeconds: 1.6
        ) == false)

        // Guard 5: middle byte differs (head64 & tail64 still equal) -> false
        var altered = bytes
        altered[128] = 0x99
        let alteredSnap = PasteboardSnapshot(
            items: [PasteboardItemSnapshot(typesAndData: [("public.png", altered)])],
            totalBytes: altered.count
        )
        #expect(ClipboardGuard.isSameOriginStagedEcho(
            alteredSnap, spec: spec, keyboardIdleSeconds: 1.0, minKeyboardIdleSeconds: 0.6,
            mouseIdleSeconds: 1.0, verifiedCount: 12, expectedCount: 11, elapsedSinceSelfWriteSeconds: 0.4
        ) == false)
    }

    @Test("SubprocessRunner.run handles stdin, stdout, stderr, exit codes, and timeouts cleanly after decomposition")
    func subprocessRunnerDecomposedVerification() async throws {
        let echoRes = try await SubprocessRunner.run(
            executable: "/bin/sh",
            arguments: ["-c", "cat; echo err-line >&2; exit 3"],
            stdinData: Data("hello-c1".utf8),
            timeoutSeconds: 5.0
        )
        #expect(echoRes.timedOut == false)
        #expect(echoRes.exitCode == 3)
        #expect(echoRes.stdoutString == "hello-c1")
        #expect(echoRes.stderrString.trimmingCharacters(in: .whitespacesAndNewlines) == "err-line")

        let timeoutRes = try await SubprocessRunner.run(
            executable: "/bin/sleep",
            arguments: ["5"],
            timeoutSeconds: 0.5
        )
        #expect(timeoutRes.timedOut == true)
    }

    @Test("P0-3.4.6: generation probe detects compact inline approval card without relaxing exact button match")
    func p0GenerationProbeDetectsCompactInlineApprovalCard() {
        let cnInlineApprovalRow = AXNode(
            role: "AXRow",
            children: [
                AXNode(
                    role: "AXGroup",
                    children: [
                        AXNode(role: "AXStaticText", value: "允许 Gemini 在此文件夹中运行本地命令？"),
                        AXNode(role: "AXButton", title: "允许一次", enabled: true),
                        AXNode(role: "AXButton", title: "拒绝", enabled: true),
                    ]
                )
            ]
        )
        let enInlineApprovalRow = AXNode(
            role: "AXRow",
            children: [
                AXNode(
                    role: "AXGroup",
                    children: [
                        AXNode(role: "AXStaticText", value: "Allow Gemini to run this command?"),
                        AXNode(role: "AXButton", title: "Allow once", enabled: true),
                        AXNode(role: "AXButton", title: "Deny", enabled: true),
                    ]
                )
            ]
        )
        let plainFinishedRow = AXNode(
            role: "AXRow",
            children: [
                AXNode(
                    role: "AXGroup",
                    children: [
                        AXNode(role: "AXStaticText", value: "已完成代码检查，无新增错误。"),
                        AXNode(role: "AXButton", identifier: "copy_button", title: "复制", enabled: true),
                    ]
                )
            ]
        )

        // 1. Post-selection hydrated pane with no stop button + compact inline approval -> indeterminate!
        #expect(
            GeminiDriver.classifyHydratedPaneProbe(
                paneHydrated: { true }, hasStopButton: { false }, trailingRows: { [cnInlineApprovalRow] }
            ) == .indeterminate(reason: "inline_approval_pending")
        )
        #expect(
            GeminiDriver.classifyHydratedPaneProbe(
                paneHydrated: { true }, hasStopButton: { false }, trailingRows: { [enInlineApprovalRow] }
            ) == .indeterminate(reason: "inline_approval_pending")
        )

        // 2. Pre-selection already-selected main pane also detects inline approval card!
        let selectedCtx = GeminiDriver.GenerationProbeContext(
            conversationId: "c_inline_appr_p0", axTrusted: true, appRunning: true,
            windowAccessible: true, hasBlockingModal: false, windowHydrated: true,
            alreadySelectedInMainPane: true, deferredForegroundOrDraft: true
        )
        #expect(
            GeminiDriver.evaluatePreSelectionGenerationProbe(
                selectedCtx, paneHydrated: { true }, hasStopButton: { false },
                trailingRows: { [cnInlineApprovalRow] }
            ) == .indeterminate(reason: "inline_approval_pending")
        )

        // 3. Normal finished turn returns .notGenerating, stop button returns .generating,
        //    and matchesExactApprovalButton remains strict (no fuzzy substring matching).
        #expect(
            GeminiDriver.classifyHydratedPaneProbe(
                paneHydrated: { true }, hasStopButton: { false }, trailingRows: { [plainFinishedRow] }
            ) == .notGenerating
        )
        #expect(
            GeminiDriver.classifyHydratedPaneProbe(
                paneHydrated: { true }, hasStopButton: { true }, trailingRows: { [cnInlineApprovalRow] }
            ) == .generating
        )
        #expect(
            GeminiSelectors.matchesExactApprovalButton(
                candidateLabel: "允许一次并查看详情文档", requestedLabel: "允许一次"
            ) == false
        )
    }
}
