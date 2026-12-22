@preconcurrency import AppKit
@preconcurrency import ApplicationServices
import CoreGraphics
import Foundation
import ImageIO
import Testing
import os
@testable import GDDCore
@testable import GeminiAX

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
    }

    @Test("driveComposerAttachmentRemoval bypasses non-success custom action on pass 1")
    func composerAttachmentRemovalCustomActionFallback() async {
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
}
