import AppKit
import CoreGraphics
import Darwin
import Foundation
import GDDCore
@testable import GeminiAX
import ImageIO
import os
import Testing
import UniformTypeIdentifiers

private final class MockPasteboardAccess: PasteboardAccessing, @unchecked Sendable {
    struct State {
        var changeCount: Int = 10
        var snapshot: PasteboardSnapshot = PasteboardSnapshot()
        var imageData: Data? = nil
        var restoreCalls: Int = 0
        var lastRestored: PasteboardSnapshot? = nil
    }
    let lock = OSAllocatedUnfairLock<State>(initialState: State())
    var onClear: (@Sendable () -> Void)?

    var changeCount: Int { lock.withLock { $0.changeCount } }

    func snapshotItems(maxTotalBytes: Int) -> PasteboardSnapshot {
        lock.withLock { $0.snapshot }
    }

    @discardableResult
    func clearContents() -> Int {
        let count = lock.withLock { s -> Int in
            s.changeCount += 1
            s.imageData = nil
            return s.changeCount
        }
        onClear?()
        return count
    }

    @discardableResult
    func writeFileURL(_ url: URL) -> Int {
        lock.withLock { s in
            s.changeCount += 1
            s.imageData = url.dataRepresentation
            return s.changeCount
        }
    }

    func readImageData() -> Data? {
        lock.withLock { $0.imageData }
    }

    @discardableResult
    func restore(_ snapshot: PasteboardSnapshot) -> Bool {
        lock.withLock { s in
            s.restoreCalls += 1
            s.lastRestored = snapshot
            s.changeCount += 1
        }
        return true
    }
}

@Suite("v5.4.0 Daily Audit AX Bug Fixes: Clipboard Security, Magic Bytes, Retry Cap & Empty-Turn Backoff")
struct AuditAXBugFixesTests {
    private func makeEncodedImageData(width: Int, height: Int, utType: UTType) throws -> Data {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue
        let ctx = try #require(
            CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: colorSpace, bitmapInfo: bitmapInfo))
        ctx.setFillColor(red: 0.22, green: 0.52, blue: 0.34, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let cgImage = try #require(ctx.makeImage())
        let buffer = NSMutableData()
        let dest = try #require(CGImageDestinationCreateWithData(buffer, utType.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, cgImage, nil)
        #expect(CGImageDestinationFinalize(dest))
        return buffer as Data
    }

    @Test("[Neon P0-2 + P1-2 + P2-3] Clipboard 3.0s timeout, P0-2 bypass block, magic bytes & copy restore guard")
    func clipboardHardeningMagicBytesBypassBlockAndRestoreGuard() async throws {
        #expect(ClipboardGuard.defaultCopyPollTimeoutSeconds == 3.0)
        #expect(SystemPasteboardAccess.maxClipboardFileURLBytes == 50 * 1024 * 1024)

        let fm = FileManager.default
        let root = URL(fileURLWithPath: "/tmp", isDirectory: true)
            .appendingPathComponent("gdd-ax-audit-clip-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let jpegBytes = try makeEncodedImageData(width: 1024, height: 1024, utType: .jpeg)
        let pngBytes = try makeEncodedImageData(width: 1024, height: 1024, utType: .png)

        // 1. Direct JPEG, WebP, HEIC pasteboard types & transcodeAndSaveImage.
        #expect(SystemPasteboardAccess.extractImageData(
            readType: { $0.rawValue == "public.jpeg" ? jpegBytes : nil }) == jpegBytes)
        let fakeWebP = Data("RIFFxxxxWEBPVP8 ".utf8)
        #expect(SystemPasteboardAccess.extractImageData(
            readType: { $0.rawValue == "org.webmproject.webp" ? fakeWebP : nil }) == fakeWebP)
        let fakeHEIC = Data([0x00, 0x00, 0x00, 0x18, 0x66, 0x74, 0x79, 0x70, 0x68, 0x65, 0x69, 0x63])
        #expect(SystemPasteboardAccess.extractImageData(
            readType: { $0.rawValue == "public.heic" ? fakeHEIC : nil }) == fakeHEIC)

        let outPNG = root.appendingPathComponent("from-jpeg.png").path
        let transcoded = try ImageTranscoder.transcodeAndSaveImage(
            rawData: jpegBytes, outputPath: outPNG, minShortEdge: 1024)
        #expect(transcoded.width == 1024 && transcoded.height == 1024 && fm.fileExists(atPath: outPNG))

        // 2. Magic byte validator covers PNG, JPEG, GIF87a/89a, WebP, TIFF, HEIC/HEIF, BMP & rejects fake bytes.
        #expect(SystemPasteboardAccess.hasValidImageMagicBytes(pngBytes) == true)
        #expect(SystemPasteboardAccess.hasValidImageMagicBytes(jpegBytes) == true)
        #expect(SystemPasteboardAccess.hasValidImageMagicBytes(Data("GIF87a0000".utf8)) == true)
        #expect(SystemPasteboardAccess.hasValidImageMagicBytes(Data("GIF89a0000".utf8)) == true)
        #expect(SystemPasteboardAccess.hasValidImageMagicBytes(fakeWebP) == true)
        #expect(SystemPasteboardAccess.hasValidImageMagicBytes(Data([0x49, 0x49, 0x2A, 0x00, 0x08])) == true)
        #expect(SystemPasteboardAccess.hasValidImageMagicBytes(Data([0x4D, 0x4D, 0x00, 0x2A, 0x08])) == true)
        #expect(SystemPasteboardAccess.hasValidImageMagicBytes(fakeHEIC) == true)
        #expect(SystemPasteboardAccess.hasValidImageMagicBytes(Data([0x42, 0x4D, 0x36, 0x00])) == true)
        #expect(SystemPasteboardAccess.hasValidImageMagicBytes(Data("-----BEGIN RSA PRIVATE KEY-----".utf8)) == false)
        #expect(SystemPasteboardAccess.hasValidImageMagicBytes(Data("plain text disguised".utf8)) == false)

        // 3. Valid local .fileURL + macOS file reference URL (`file:///.file/id=...`) + user Darwin temp dir succeed!
        let fileImgURL = root.appendingPathComponent("local-clip.jpg")
        try jpegBytes.write(to: fileImgURL, options: .atomic)
        #expect(SystemPasteboardAccess.extractImageData(
            readType: { $0 == .fileURL ? fileImgURL.dataRepresentation : nil }) == jpegBytes)

        var st = Darwin.stat()
        #expect(Darwin.lstat(fileImgURL.path, &st) == 0)
        let rawFileRefString = "file:///.file/id=\(st.st_dev).\(st.st_ino)"
        if let refProbe = URL(string: rawFileRefString), (refProbe as NSURL).filePathURL != nil {
            let refData = Data(rawFileRefString.utf8)
            #expect(SystemPasteboardAccess.readSafeLocalImageFileURL(refData) == jpegBytes)
        }

        let userTmpImg = fm.temporaryDirectory.appendingPathComponent("gdd-darwintmp-\(UUID().uuidString).png")
        try pngBytes.write(to: userTmpImg, options: .atomic)
        defer { try? fm.removeItem(at: userTmpImg) }
        #expect(SystemPasteboardAccess.readSafeLocalImageFileURL(userTmpImg.dataRepresentation) == pngBytes)

        // 4. [P0-2] Any rejected .fileURL (symlink file, ancestor dir symlink, bad magic bytes, oversized, sensitive,
        //    or hasFileURL==true) MUST immediately return nil and NEVER call fallbackImageData()!
        let symURL = root.appendingPathComponent("sym-clip.jpg")
        try fm.createSymbolicLink(at: symURL, withDestinationURL: fileImgURL)

        let realSub = root.appendingPathComponent("real-sub", isDirectory: true)
        try fm.createDirectory(at: realSub, withIntermediateDirectories: true)
        let subImg = realSub.appendingPathComponent("inside.png")
        try pngBytes.write(to: subImg, options: .atomic)
        let symParent = root.appendingPathComponent("sym-parent")
        try fm.createSymbolicLink(at: symParent, withDestinationURL: realSub)
        let viaSymParentURL = symParent.appendingPathComponent("inside.png")

        let disguisedPNG = root.appendingPathComponent("disguised-secret.png")
        try Data("NOT_AN_IMAGE_SECRET_PAYLOAD_12345".utf8).write(to: disguisedPNG, options: .atomic)

        let sensitiveNamedPNG = root.appendingPathComponent("api_secret_key.png")
        try pngBytes.write(to: sensitiveNamedPNG, options: .atomic)

        for rejectedData in [
            symURL.dataRepresentation,
            viaSymParentURL.dataRepresentation,
            disguisedPNG.dataRepresentation,
            sensitiveNamedPNG.dataRepresentation,
        ] {
            let fallbackCalled = OSAllocatedUnfairLock<Bool>(initialState: false)
            let out = SystemPasteboardAccess.extractImageData(
                readType: { $0 == .fileURL ? rejectedData : nil },
                fallbackImageData: {
                    fallbackCalled.withLock { $0 = true }
                    return pngBytes
                })
            #expect(out == nil)
            #expect(fallbackCalled.withLock { $0 } == false)
        }

        // Oversized .fileURL ALSO blocks fallbackImageData!
        let oversizedFallbackCalled = OSAllocatedUnfairLock<Bool>(initialState: false)
        let oversizedOut = SystemPasteboardAccess.extractImageData(
            readType: { $0 == .fileURL ? fileImgURL.dataRepresentation : nil },
            maxFileURLBytes: 64,
            fallbackImageData: {
                oversizedFallbackCalled.withLock { $0 = true }
                return pngBytes
            })
        #expect(oversizedOut == nil)
        #expect(oversizedFallbackCalled.withLock { $0 } == false)

        // hasFileURL == true (e.g. legacy NSFilenamesPboardType present) ALSO blocks fallbackImageData!
        let hasFileFallbackCalled = OSAllocatedUnfairLock<Bool>(initialState: false)
        let hasFileOut = SystemPasteboardAccess.extractImageData(
            readType: { _ in nil },
            hasFileURL: { true },
            fallbackImageData: {
                hasFileFallbackCalled.withLock { $0 = true }
                return pngBytes
            })
        #expect(hasFileOut == nil)
        #expect(hasFileFallbackCalled.withLock { $0 } == false)

        // Pure in-memory image (no .fileURL at all) still uses fallbackImageData cleanly.
        #expect(SystemPasteboardAccess.extractImageData(
            readType: { _ in nil }, hasFileURL: { false }, fallbackImageData: { pngBytes }) == pngBytes)

        // 5. restoreAfterFailedCopy NEVER overwrites new text copied by the user during poll timeout
        //    (even when idle >= 0.5s), and DOES restore when changeCount == preCopyCount!
        let mockPB = MockPasteboardAccess()
        let oldSnap = PasteboardSnapshot(
            items: [PasteboardItemSnapshot(typesAndData: [("public.utf8-plain-text", Data("old".utf8))])],
            totalBytes: 3)
        mockPB.lock.withLock { $0.snapshot = oldSnap }
        let guardUserTyped = ClipboardGuard(
            pasteboard: mockPB, harvestBreathingGapSeconds: 0, copyPollTimeoutSeconds: 0.03,
            copyPollIntervalSeconds: 0.005, idleTimeProvider: { 10.0 },
            sleepFn: { _ in try await Task.sleep(nanoseconds: 5_000_000) })
        await #expect(throws: ClipboardGuardError.emptyClipboardAfterCopy) {
            _ = try await guardUserTyped.extractImageToFile(outputPath: outPNG, skipIdleWait: true) {
                // Simulate user copying new text mid-poll (changeCount increments, imageData stays nil)!
                mockPB.lock.withLock { $0.changeCount += 1 }
            }
        }
        #expect(mockPB.lock.withLock { $0.restoreCalls } == 0)

        // When changeCount stayed equal to preCopyCount (copy action completely no-op'd), snapshot IS restored!
        let mockPBUntouched = MockPasteboardAccess()
        mockPBUntouched.lock.withLock { $0.snapshot = oldSnap }
        let guardUntouched = ClipboardGuard(
            pasteboard: mockPBUntouched, harvestBreathingGapSeconds: 0, copyPollTimeoutSeconds: 0.02,
            copyPollIntervalSeconds: 0.005, idleTimeProvider: { 10.0 },
            sleepFn: { _ in try await Task.sleep(nanoseconds: 5_000_000) })
        await #expect(throws: ClipboardGuardError.emptyClipboardAfterCopy) {
            _ = try await guardUntouched.extractImageToFile(outputPath: outPNG, skipIdleWait: true) {}
        }
        #expect(mockPBUntouched.lock.withLock { $0.restoreCalls } == 1)
    }

    @Test("[Carbon P2-1] executeImageExtractionWithRetry caps in-call attempts to 2 and propagates CancellationError")
    func imageExtractionInCallTwoAttemptCapAndCancellation() async throws {
        let expected = ExtractedImageResult(
            savedTo: "/tmp/recovered.png", width: 1408, height: 1024, byteCount: 4096,
            sha256Prefix: "0123456789abcdef")

        // 1. emptyClipboardAfterCopy on attempt 0 refreshes card handle on attempt 1 and succeeds.
        let resolvedCards1 = OSAllocatedUnfairLock<[String]>(initialState: [])
        let res1 = try await GeminiDriver.executeImageExtractionWithRetry(
            retrySleepNanoseconds: 1_000_000,
            resolveCard: { attempt in
                let cardId = "card-gen-\(attempt)"
                resolvedCards1.withLock { $0.append(cardId) }
                return cardId
            },
            extractWithCard: { card, attempt in
                if attempt == 0 {
                    #expect(card == "card-gen-0")
                    throw ClipboardGuardError.emptyClipboardAfterCopy
                }
                #expect(card == "card-gen-1")
                return expected
            })
        #expect(res1 == expected)
        #expect(resolvedCards1.withLock { $0 } == ["card-gen-0", "card-gen-1"])

        // 2. Persistent emptyClipboardAfterCopy, missing Copy menu item, and thumbnailTooSmall ALL cap at 2 attempts!
        for sampleErr: Error in [
            ClipboardGuardError.emptyClipboardAfterCopy,
            DriverError.submissionFailed("Copy image menu item not found in generated image context menu."),
            ClipboardGuardError.thumbnailTooSmall(width: 512, height: 512, minShortEdge: 1024),
        ] {
            let attempts = OSAllocatedUnfairLock<Int>(initialState: 0)
            do {
                _ = try await GeminiDriver.executeImageExtractionWithRetry(
                    retrySleepNanoseconds: 1_000_000,
                    resolveCard: { "card-\($0)" },
                    extractWithCard: { _, _ in
                        attempts.withLock { $0 += 1 }
                        throw sampleErr
                    })
                Issue.record("Expected error after 2 capped attempts")
            } catch {}
            #expect(attempts.withLock { $0 } == 2)
        }

        // 3. CancellationError aborts immediately on attempt 0 without retrying.
        let cancelAttempts = OSAllocatedUnfairLock<Int>(initialState: 0)
        await #expect(throws: CancellationError.self) {
            _ = try await GeminiDriver.executeImageExtractionWithRetry(
                retrySleepNanoseconds: 1_000_000,
                resolveCard: { "cancel-card-\($0)" },
                extractWithCard: { _, _ in
                    cancelAttempts.withLock { $0 += 1 }
                    throw CancellationError()
                })
        }
        #expect(cancelAttempts.withLock { $0 } == 1)
    }

    @Test(
        "executeReferenceImagePasteTransaction enforces 1.5s default poll timeout (6.0s send mount) & restores"
    )
    func referencePasteTransactionDefaultPollTimeoutAndRestoreOnTimeoutOrCancel() async throws {
        #expect(ClipboardGuard.defaultPasteMountPollTimeoutSeconds == 1.5)
        #expect(GeminiDriver.defaultAttachmentMountTimeoutSeconds == 6.0)

        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("gdd-audit-tx-\(UUID().uuidString)")
        let stageDir = root.appendingPathComponent("staging", isDirectory: true)
        try fm.createDirectory(at: stageDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let imgURL = root.appendingPathComponent("ref.png")
        try makeEncodedImageData(width: 128, height: 128, utType: .png).write(to: imgURL)

        let userSnap = PasteboardSnapshot(
            items: [PasteboardItemSnapshot(typesAndData: [("public.utf8-plain-text", Data("keep-note".utf8))])],
            totalBytes: 9)

        // 1. Omitting mountPollTimeoutSeconds exercises the real 1.5s default poll budget and restores inside lock.
        let timeoutPB = MockPasteboardAccess()
        timeoutPB.lock.withLock { $0.snapshot = userSnap }
        let accumulatedPollSeconds = OSAllocatedUnfairLock<TimeInterval>(initialState: 0)
        let timeoutGuard = ClipboardGuard(
            pasteboard: timeoutPB, idleThresholdSeconds: 0, maxIdleBackoffSeconds: 0,
            harvestBreathingGapSeconds: 0, stagingDirectory: stageDir,
            sleepFn: { sec in accumulatedPollSeconds.withLock { $0 += sec } })
        let unmounted = try await timeoutGuard.executeReferenceImagePasteTransaction(
            imagePath: imgURL.path,
            skipIdleWait: true,
            triggerPaste: { _ in true },
            hasMountedOrUploading: { false }
        )
        #expect(unmounted.mountedOrUploading == false)
        #expect(unmounted.clipboardRestored == true)
        let polledBudget = accumulatedPollSeconds.withLock { $0 }
        #expect(polledBudget >= 1.49 && polledBudget <= 1.55)
        #expect(timeoutPB.lock.withLock { $0.restoreCalls } == 1)
        ImageTranscoder.cleanupStagedReferenceFiles([unmounted.stagedFileURL])

        // 2. Throw / Task cancellation mid-poll restores user clipboard and cleans staged file.
        let cancelPB = MockPasteboardAccess()
        cancelPB.lock.withLock { $0.snapshot = userSnap }
        let cancelGuard = ClipboardGuard(
            pasteboard: cancelPB, idleThresholdSeconds: 0, maxIdleBackoffSeconds: 0,
            harvestBreathingGapSeconds: 0, stagingDirectory: stageDir,
            sleepFn: { _ in throw CancellationError() })
        await #expect(throws: CancellationError.self) {
            _ = try await cancelGuard.executeReferenceImagePasteTransaction(
                imagePath: imgURL.path,
                skipIdleWait: true,
                triggerPaste: { _ in true },
                hasMountedOrUploading: { false }
            )
        }
        #expect(cancelPB.lock.withLock { $0.restoreCalls } == 1)
        #expect(((try? fm.contentsOfDirectory(atPath: stageDir.path)) ?? []).isEmpty)
    }

    @Test("[P1-4 + P1-2] resolveEmptyDoneTurnWithBackoff preserves transient error and propagates cancellation")
    func emptyDoneBackoffPreservesTransientErrorAndPropagatesCancel() async throws {
        #expect(GeminiDriver.defaultEmptyTurnRetryBackoffNanoseconds == [400_000_000, 800_000_000])

        let emptyDoneNode = AXNode(
            role: "AXGroup",
            children: [
                AXNode(role: "AXRow", children: [AXNode(role: "AXHeading", description: "Explain Swift 6")]),
                AXNode(
                    role: "AXRow",
                    children: [AXNode(role: "AXButton", identifier: "copy-button", description: "Copy response")]),
            ])
        let hydratedDoneNode = AXNode(
            role: "AXGroup",
            children: [
                AXNode(role: "AXRow", children: [AXNode(role: "AXHeading", description: "Explain Swift 6")]),
                AXNode(
                    role: "AXRow",
                    children: [
                        AXNode(role: "AXStaticText", value: "Swift 6 enforces strict data-race safety."),
                        AXNode(role: "AXButton", identifier: "copy-button", description: "Copy response"),
                    ]),
            ])

        // 1. Pass 1 throws transientWindowLost, Pass 2 recovers hydrated markdown -> returns .done!
        let snapCalls = OSAllocatedUnfairLock<Int>(initialState: 0)
        let recovered = try await GeminiDriver.resolveEmptyDoneTurnWithBackoff(
            conversationId: "c_progressive_1", expectedPromptPrefix: "Explain Swift 6", elapsed: 4.2,
            backoffNanoseconds: [1_000_000, 2_000_000],
            snapshotter: {
                let n = snapCalls.withLock { c -> Int in
                    c += 1
                    return c
                }
                if n == 1 { throw DriverError.transientWindowLost("ScrollArea recreated mid-hydration") }
                return hydratedDoneNode
            })
        #expect(recovered == .done(markdown: "Swift 6 enforces strict data-race safety.", steps: [], imageCardCount: 0))
        #expect(snapCalls.withLock { $0 } == 2)

        // 2. [P1-4] All passes fail with recoverable transient error -> rethrows transientWindowLost!
        do {
            _ = try await GeminiDriver.resolveEmptyDoneTurnWithBackoff(
                conversationId: "c_all_transient", expectedPromptPrefix: "Explain Swift 6", elapsed: 4.2,
                backoffNanoseconds: [1_000_000, 1_000_000],
                snapshotter: {
                    throw DriverError.transientWindowLost("Window temporarily offscreen")
                })
            Issue.record("Expected DriverError.transientWindowLost")
        } catch let err as DriverError {
            #expect(err.isRecoverableTransient == true)
            if case .transientWindowLost = err {} else {
                Issue.record("Expected .transientWindowLost, got \(err)")
            }
        }

        // 3. Both passes genuinely read empty .done -> throws fatal DriverError.emptyResponse.
        do {
            _ = try await GeminiDriver.resolveEmptyDoneTurnWithBackoff(
                conversationId: "c_empty_still", expectedPromptPrefix: "Explain Swift 6", elapsed: 4.2,
                backoffNanoseconds: [1_000_000, 1_000_000],
                snapshotter: { emptyDoneNode })
            Issue.record("Expected DriverError.emptyResponse")
        } catch let err as DriverError {
            if case .emptyResponse = err {} else { Issue.record("Expected .emptyResponse, got \(err)") }
        }

        // 4. CancellationError propagates immediately from backoff retry and resolvePendingConversation!
        await #expect(throws: CancellationError.self) {
            _ = try await GeminiDriver.resolveEmptyDoneTurnWithBackoff(
                conversationId: "c_cancelled_snap", expectedPromptPrefix: nil, elapsed: 1.0,
                backoffNanoseconds: [0, 0], snapshotter: { throw CancellationError() })
        }
        let liveDriver = GeminiDriver(folderProvider: { [] })
        let cancelledResolve = Task { () -> ConversationRef? in
            withUnsafeCurrentTask { $0?.cancel() }
            return try await liveDriver.resolvePendingConversation(
                ConversationRef(id: "pending-cancel-check"), knownExistingConversationIds: [])
        }
        await #expect(throws: CancellationError.self) { _ = try await cancelledResolve.value }
    }

    @Test("Gemini.app 1.159+ combined code-widget AXButton & toolbar buttons extract complete Markdown without leaks")
    func gemini1159CombinedCodeWidgetButtonExtraction() {
        let combinedID =
            "code-widget-download-button-code-widget-download-button-"
            + "code-widget-copy-button-code-widget-copy-button"
        let fullMarkdown = """
            ```text
            建议按需充值，也支持用车结束后按实际订单金额后付费。
            ```
            **去生硬调整说明**
            * 去掉后台术语并保留全部口径。
            """
        let actionBar = AXNode(
            role: "AXGroup",
            children: [
                AXNode(role: "AXButton", identifier: "thumb-up-unselected", description: "答得好", enabled: true),
                AXNode(role: "AXButton", identifier: "thumb-down-unselected", description: "答得不好", enabled: true),
                AXNode(role: "AXButton", description: "重新生成", enabled: true),
                AXNode(role: "AXButton", identifier: "copy-button", description: "复制回答", enabled: true),
                AXNode(role: "AXButton", description: "更多操作", enabled: true),
            ])

        // 1. Code-block-first reply collapsed by SwiftUI into a leaf AXButton with full Markdown in description
        //    and \u{FFFC}-bearing prose in value.
        let combinedBtn = AXNode(
            role: "AXButton",
            identifier: combinedID,
            description: fullMarkdown,
            value: "\u{FFFC}\n去生硬调整说明\n\u{FFFC}去掉后台术语并保留全部口径。",
            enabled: true,
            help: "下载代码、下载代码、复制、复制")
        let combinedTurn = AXNode(
            role: "AXGroup",
            children: [
                AXNode(
                    role: "AXRow",
                    children: [
                        AXNode(
                            role: "AXHeading",
                            identifier: "userMessage.expandButton-userMessage.expandButton",
                            description: "请重新打磨一版更自然的充值说明文案")
                    ]),
                AXNode(
                    role: "AXRow",
                    children: [
                        AXNode(role: "AXGroup", subrole: "AXHostingView", children: [combinedBtn, actionBar])
                    ]),
            ])
        let combinedState = GeminiSelectors.extractTurnState(
            from: combinedTurn, expectedPromptPrefix: "请重新打磨一版更自然的充值说明文案", elapsed: 12.0)
        if case .done(let md, let steps, let imgCount) = combinedState {
            #expect(md == fullMarkdown)
            #expect(steps.isEmpty)
            #expect(imgCount == 0)
        } else {
            Issue.record("Expected .done for combined code-widget AXButton, got \(combinedState)")
        }
        #expect(GeminiSelectors.isModeButton(combinedBtn, mode: .ask) == false)
        #expect(GeminiSelectors.isModeButton(combinedBtn, mode: .task) == false)

        // 2. Expanded AXGroup with code-widget-download-button ("下载代码") & code-widget-copy-button ("复制")
        //    must not leak toolbar labels into Markdown or trigger false approval cards.
        let expandedTurn = AXNode(
            role: "AXGroup",
            children: [
                AXNode(role: "AXRow", children: [AXNode(role: "AXHeading", description: "给我一段确认文案")]),
                AXNode(
                    role: "AXRow",
                    children: [
                        AXNode(
                            role: "AXGroup", subrole: "AXHostingView",
                            children: [
                                AXNode(
                                    role: "AXGroup",
                                    children: [
                                        AXNode(role: "AXTextArea", value: "请确认以下内容：\n\u{FFFC}"),
                                        AXNode(role: "AXStaticText", value: "Plaintext"),
                                        AXNode(
                                            role: "AXButton", identifier: "code-widget-download-button",
                                            description: "下载代码", enabled: true),
                                        AXNode(
                                            role: "AXButton", identifier: "code-widget-copy-button",
                                            description: "复制", enabled: true),
                                        AXNode(
                                            role: "AXScrollArea",
                                            children: [AXNode(role: "AXStaticText", value: "确认后的最终文本")]),
                                    ]),
                                actionBar,
                            ])
                    ]),
            ])
        let expandedState = GeminiSelectors.extractTurnState(
            from: expandedTurn, expectedPromptPrefix: "给我一段确认文案", elapsed: 8.0)
        if case .done(let md, _, _) = expandedState {
            #expect(md.contains("请确认以下内容"))
            #expect(md.contains("确认后的最终文本"))
            #expect(!md.contains("下载代码"))
            #expect(!md.split(separator: "\n").contains("复制"))
        } else {
            Issue.record("Expected .done without toolbar leak or false approval, got \(expandedState)")
        }

        // 3. Combined table-first leaf AXButton inheriting id="copy-button" + \u{FFFC} in value must NOT be
        //    treated as a response copy-button (stays .running without action bar; extracts Markdown with it).
        let tableMarkdown = "| 维度 | 说明 |\n|---|---|\n| 费用 | 单独支付 |"
        let tableCombinedBtn = AXNode(
            role: "AXButton", identifier: "copy-button", description: tableMarkdown,
            value: "\u{FFFC}\n说明", enabled: true)
        #expect(GeminiSelectors.isResponseCopyButton(tableCombinedBtn) == false)
        let tableRunning = AXNode(
            role: "AXGroup",
            children: [
                AXNode(role: "AXRow", children: [AXNode(role: "AXHeading", description: "输出对比表")]),
                AXNode(role: "AXRow", children: [tableCombinedBtn]),
            ])
        #expect(GeminiSelectors.extractTurnState(from: tableRunning, elapsed: 2.0) == .running(elapsed: 2.0))
        let tableDone = AXNode(
            role: "AXGroup",
            children: [
                AXNode(role: "AXRow", children: [AXNode(role: "AXHeading", description: "输出对比表")]),
                AXNode(
                    role: "AXRow",
                    children: [
                        AXNode(role: "AXGroup", subrole: "AXHostingView", children: [tableCombinedBtn, actionBar])
                    ]),
            ])
        if case .done(let md, _, _) = GeminiSelectors.extractTurnState(from: tableDone, elapsed: 5.0) {
            #expect(md == tableMarkdown)
        } else {
            Issue.record("Expected .done with full table Markdown")
        }

        // 4. Code-block-only combined button (value == nil) still extracts fenced code block cleanly.
        let codeOnlyBtn = AXNode(
            role: "AXButton", identifier: combinedID, description: "```text\n纯正文\n```", enabled: true)
        let codeOnlyTurn = AXNode(
            role: "AXGroup",
            children: [
                AXNode(role: "AXRow", children: [AXNode(role: "AXHeading", description: "只给代码块")]),
                AXNode(role: "AXRow", children: [codeOnlyBtn, actionBar]),
            ])
        if case .done(let md, _, _) = GeminiSelectors.extractTurnState(from: codeOnlyTurn, elapsed: 3.0) {
            #expect(md == "```text\n纯正文\n```")
        } else {
            Issue.record("Expected .done for code-block-only combined AXButton")
        }
    }
}
