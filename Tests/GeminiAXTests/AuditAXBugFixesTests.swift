import AppKit
import CoreGraphics
import Foundation
import GDDCore
@testable import GeminiAX
import ImageIO
import os
import Testing
import UniformTypeIdentifiers

@Suite("v5.4.0 Daily Audit AX Bug Fixes: Clipboard Formats, Image Extract/Paste Retry & Empty-Turn Backoff")
struct AuditAXBugFixesTests {
    private func makeEncodedImageData(width: Int, height: Int, utType: UTType) throws -> Data {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue
        let ctx = try #require(
            CGContext(
                data: nil,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: colorSpace,
                bitmapInfo: bitmapInfo
            )
        )
        ctx.setFillColor(red: 0.22, green: 0.52, blue: 0.34, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let cgImage = try #require(ctx.makeImage())
        let buffer = NSMutableData()
        let dest = try #require(
            CGImageDestinationCreateWithData(buffer, utType.identifier as CFString, 1, nil)
        )
        CGImageDestinationAddImage(dest, cgImage, nil)
        #expect(CGImageDestinationFinalize(dest))
        return buffer as Data
    }

    @Test("Defect 2.1: ClipboardGuard default timeout is 4.5s and SystemPasteboardAccess reads JPEG, WebP, HEIC, safe FileURL, and NSImage fallback")
    func clipboardFormatsFileURLAndDefaultTimeout() async throws {
        #expect(ClipboardGuard.defaultCopyPollTimeoutSeconds == 4.5)
        #expect(SystemPasteboardAccess.maxClipboardFileURLBytes == 50 * 1024 * 1024)

        let fm = FileManager.default
        let root = URL(fileURLWithPath: "/tmp", isDirectory: true)
            .appendingPathComponent("gdd-ax-audit-clip-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let jpegBytes = try makeEncodedImageData(width: 1024, height: 1024, utType: .jpeg)
        let pngBytes = try makeEncodedImageData(width: 1024, height: 1024, utType: .png)

        // 1. Direct JPEG, WebP, and HEIC pasteboard types resolve cleanly when PNG/TIFF are absent.
        let fromJPEG = SystemPasteboardAccess.extractImageData(
            readType: { $0.rawValue == "public.jpeg" ? jpegBytes : nil }
        )
        #expect(fromJPEG == jpegBytes)

        let fakeWebP = Data("RIFFxxxxWEBPVP8 ".utf8)
        let fromWebP = SystemPasteboardAccess.extractImageData(
            readType: { $0.rawValue == "org.webmproject.webp" ? fakeWebP : nil }
        )
        #expect(fromWebP == fakeWebP)

        let fakeHEIC = Data("ftypheic-sample".utf8)
        let fromHEIC = SystemPasteboardAccess.extractImageData(
            readType: { $0.rawValue == "public.heic" ? fakeHEIC : nil }
        )
        #expect(fromHEIC == fakeHEIC)

        // 2. End-to-end transcodeAndSaveImage decodes raw JPEG clipboard bytes into valid PNG output.
        let outPNG = root.appendingPathComponent("from-jpeg.png").path
        let transcoded = try ClipboardGuard.transcodeAndSaveImage(
            rawData: try #require(fromJPEG),
            outputPath: outPNG,
            minShortEdge: 1024
        )
        #expect(transcoded.width == 1024)
        #expect(transcoded.height == 1024)
        #expect(fm.fileExists(atPath: outPNG))

        // 3. Valid local .fileURL image reads bytes into memory; symlink, non-image, and >maxBytes are rejected.
        let fileImgURL = root.appendingPathComponent("local-clip.jpg")
        try jpegBytes.write(to: fileImgURL, options: .atomic)
        let urlRep = fileImgURL.dataRepresentation
        let fromFileURL = SystemPasteboardAccess.extractImageData(
            readType: { $0 == .fileURL ? urlRep : nil }
        )
        #expect(fromFileURL == jpegBytes)

        // Oversized file URL (> custom maxFileURLBytes) rejected.
        let oversizedRejected = SystemPasteboardAccess.extractImageData(
            readType: { $0 == .fileURL ? urlRep : nil },
            maxFileURLBytes: 128
        )
        #expect(oversizedRejected == nil)

        // Symlink file URL rejected.
        let symURL = root.appendingPathComponent("sym-clip.jpg")
        try fm.createSymbolicLink(at: symURL, withDestinationURL: fileImgURL)
        let symRejected = SystemPasteboardAccess.extractImageData(
            readType: { $0 == .fileURL ? symURL.dataRepresentation : nil }
        )
        #expect(symRejected == nil)

        // Non-image extension file URL rejected.
        let txtURL = root.appendingPathComponent("note.txt")
        try Data("secret".utf8).write(to: txtURL)
        let txtRejected = SystemPasteboardAccess.extractImageData(
            readType: { $0 == .fileURL ? txtURL.dataRepresentation : nil }
        )
        #expect(txtRejected == nil)

        // 4. NSImage in-memory fallback used when direct types and fileURL are absent.
        let fromFallback = SystemPasteboardAccess.extractImageData(
            readType: { _ in nil },
            fallbackImageData: { pngBytes }
        )
        #expect(fromFallback == pngBytes)
    }

    @Test("Defect 2.2: executeImageExtractionWithRetry retries emptyClipboardAfterCopy & missing Copy menu with refreshed card handle and propagates CancellationError")
    func imageExtractionInCallRetryAndCancellation() async throws {
        let expected = ExtractedImageResult(
            savedTo: "/tmp/recovered.png",
            width: 1408,
            height: 1024,
            byteCount: 4096,
            sha256Prefix: "0123456789abcdef"
        )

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
            }
        )
        #expect(res1 == expected)
        #expect(resolvedCards1.withLock { $0 } == ["card-gen-0", "card-gen-1"])

        // 2. Persistent emptyClipboardAfterCopy stops after 2 in-call attempts and rethrows emptyClipboardAfterCopy.
        let emptyAttempts = OSAllocatedUnfairLock<Int>(initialState: 0)
        do {
            _ = try await GeminiDriver.executeImageExtractionWithRetry(
                retrySleepNanoseconds: 1_000_000,
                resolveCard: { "card-\($0)" },
                extractWithCard: { _, _ in
                    emptyAttempts.withLock { $0 += 1 }
                    throw ClipboardGuardError.emptyClipboardAfterCopy
                }
            )
            Issue.record("Expected emptyClipboardAfterCopy after 2 attempts")
        } catch let err as ClipboardGuardError {
            #expect(err == .emptyClipboardAfterCopy)
        }
        #expect(emptyAttempts.withLock { $0 } == 2)

        // 3. Missing Copy image menu item retries up to 3 attempts with fresh card handle and succeeds on attempt 2.
        let menuAttempts = OSAllocatedUnfairLock<Int>(initialState: 0)
        let res2 = try await GeminiDriver.executeImageExtractionWithRetry(
            retrySleepNanoseconds: 1_000_000,
            resolveCard: { "menu-card-\($0)" },
            extractWithCard: { card, attempt in
                menuAttempts.withLock { $0 += 1 }
                if attempt < 2 {
                    throw DriverError.submissionFailed(
                        "Copy image menu item not found in generated image context menu.")
                }
                #expect(card == "menu-card-2")
                return expected
            }
        )
        #expect(res2 == expected)
        #expect(menuAttempts.withLock { $0 } == 3)

        // 4. CancellationError aborts immediately on attempt 0 without retrying.
        let cancelAttempts = OSAllocatedUnfairLock<Int>(initialState: 0)
        do {
            _ = try await GeminiDriver.executeImageExtractionWithRetry(
                retrySleepNanoseconds: 1_000_000,
                resolveCard: { "cancel-card-\($0)" },
                extractWithCard: { _, _ in
                    cancelAttempts.withLock { $0 += 1 }
                    throw CancellationError()
                }
            )
            Issue.record("Expected CancellationError")
        } catch is CancellationError {
            // Expected
        }
        #expect(cancelAttempts.withLock { $0 } == 1)
    }

    @Test("Defect 2.2b: performReferencePasteWithSingleRetry uses 6.0s mount timeout, retries once on missed paste, and avoids double-paste when uploading")
    func referencePasteSingleRetryAndNoDoublePasteOnSpinner() async throws {
        #expect(GeminiDriver.defaultAttachmentMountTimeoutSeconds == 6.0)

        // 1. First paste missed (no chip, no spinner) -> performs 1 lightweight retry and mounts chip.
        let pasteCalls1 = OSAllocatedUnfairLock<Int>(initialState: 0)
        let mountedCount1 = OSAllocatedUnfairLock<Int>(initialState: 0)
        let ok1 = try await GeminiDriver.performReferencePasteWithSingleRetry(
            beforeCount: 0,
            initialProbeTimeoutSeconds: 0.03,
            finalMountTimeoutSeconds: 0.2,
            pollNanoseconds: 10_000_000,
            executePasteAttempt: { attempt in
                pasteCalls1.withLock { $0 += 1 }
                if attempt == 1 {
                    mountedCount1.withLock { $0 = 1 }
                }
            },
            countAttachments: { mountedCount1.withLock { $0 } },
            hasUploadingOrNewAttachment: { mountedCount1.withLock { $0 } >= 1 }
        )
        #expect(ok1 == true)
        #expect(pasteCalls1.withLock { $0 } == 2)

        // 2. First paste shows upload spinner before chip finishes -> skips second paste and waits for mount!
        let pasteCalls2 = OSAllocatedUnfairLock<Int>(initialState: 0)
        let mountedCount2 = OSAllocatedUnfairLock<Int>(initialState: 0)
        let ok2 = try await GeminiDriver.performReferencePasteWithSingleRetry(
            beforeCount: 0,
            initialProbeTimeoutSeconds: 0.02,
            finalMountTimeoutSeconds: 0.25,
            pollNanoseconds: 10_000_000,
            executePasteAttempt: { _ in
                pasteCalls2.withLock { $0 += 1 }
                Task {
                    try? await Task.sleep(nanoseconds: 60_000_000)
                    mountedCount2.withLock { $0 = 1 }
                }
            },
            countAttachments: { mountedCount2.withLock { $0 } },
            hasUploadingOrNewAttachment: { true }
        )
        #expect(ok2 == true)
        #expect(pasteCalls2.withLock { $0 } == 1)
    }

    @Test("Defect 3.1: resolveEmptyDoneTurnWithBackoff performs 400ms/800ms progressive re-reads and recovers delayed markdown or image cards")
    func emptyDoneProgressiveBackoffAndCancellation() async throws {
        #expect(GeminiDriver.defaultEmptyTurnRetryBackoffNanoseconds == [400_000_000, 800_000_000])

        let emptyDoneNode = AXNode(
            role: "AXGroup",
            children: [
                AXNode(role: "AXRow", children: [AXNode(role: "AXHeading", description: "Explain Swift 6")]),
                AXNode(
                    role: "AXRow",
                    children: [
                        AXNode(role: "AXButton", identifier: "copy-button", description: "Copy response")
                    ]),
            ]
        )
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
            ]
        )

        // 1. Pass 1 still empty (thinking -> body transition), Pass 2 hydrates markdown -> returns .done!
        let snapCalls = OSAllocatedUnfairLock<Int>(initialState: 0)
        let recovered = try await GeminiDriver.resolveEmptyDoneTurnWithBackoff(
            conversationId: "c_progressive_1",
            expectedPromptPrefix: "Explain Swift 6",
            elapsed: 4.2,
            backoffNanoseconds: [1_000_000, 2_000_000],
            snapshotter: {
                let n = snapCalls.withLock { c -> Int in
                    c += 1
                    return c
                }
                return n == 1 ? emptyDoneNode : hydratedDoneNode
            }
        )
        #expect(recovered == .done(markdown: "Swift 6 enforces strict data-race safety.", steps: [], imageCardCount: 0))
        #expect(snapCalls.withLock { $0 } == 2)

        // 2. Both passes empty -> throws DriverError.emptyResponse after exactly 2 re-reads.
        let failCalls = OSAllocatedUnfairLock<Int>(initialState: 0)
        do {
            _ = try await GeminiDriver.resolveEmptyDoneTurnWithBackoff(
                conversationId: "c_empty_still",
                expectedPromptPrefix: "Explain Swift 6",
                elapsed: 4.2,
                backoffNanoseconds: [1_000_000, 1_000_000],
                snapshotter: {
                    failCalls.withLock { $0 += 1 }
                    return emptyDoneNode
                }
            )
            Issue.record("Expected DriverError.emptyResponse")
        } catch let err as DriverError {
            if case .emptyResponse = err {} else {
                Issue.record("Expected .emptyResponse, got \(err)")
            }
        }
        #expect(failCalls.withLock { $0 } == 2)

        // 3. CancellationError inside snapshotter propagates immediately instead of fabricating emptyResponse!
        do {
            _ = try await GeminiDriver.resolveEmptyDoneTurnWithBackoff(
                conversationId: "c_cancelled_snap",
                expectedPromptPrefix: "Explain Swift 6",
                elapsed: 1.0,
                backoffNanoseconds: [0, 0],
                snapshotter: { throw CancellationError() }
            )
            Issue.record("Expected CancellationError")
        } catch is CancellationError {
            // Expected
        }
    }
}
