import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import GDDCore
import ImageIO
import Testing
import UniformTypeIdentifiers
import os

@testable import GeminiAX

@Suite("Plan E ClipboardGuard & Image Generation Selectors")
struct PlanEClipboardAndSelectorTests {
    private final class MockPasteboardAccess: PasteboardAccessing, @unchecked Sendable {
        struct State {
            var count: Int = 10
            var items: [PasteboardItemSnapshot] = []
            var imageData: Data?
            var restoreCalls: Int = 0
            var clearCalls: Int = 0
            var writeCalls: Int = 0
            var transientWriteCalls: Int = 0
            var lastTransientTypes: [String] = []
            var writtenFileURLs: [URL] = []
            var lastRestored: PasteboardSnapshot?
            var forceHadSkippedLargeOrPromised: Bool = false
        }

        let state: OSAllocatedUnfairLock<State>

        init(initialItems: [PasteboardItemSnapshot] = [], initialCount: Int = 10) {
            self.state = OSAllocatedUnfairLock(
                initialState: State(count: initialCount, items: initialItems))
        }

        var changeCount: Int {
            state.withLock { $0.count }
        }

        func snapshotItems(maxTotalBytes: Int) -> PasteboardSnapshot {
            state.withLock { s in
                var kept: [PasteboardItemSnapshot] = []
                var total = 0
                var truncated = false
                var hadSkipped = s.forceHadSkippedLargeOrPromised
                for item in s.items {
                    var pairs: [(String, Data)] = []
                    for (rawType, data) in item.typesAndData {
                        if SystemPasteboardAccess.isBenignDynamicType(rawType) {
                            continue
                        }
                        if SystemPasteboardAccess.isPromisedType(rawType) {
                            hadSkipped = true
                            continue
                        }
                        if total + data.count > maxTotalBytes {
                            truncated = true
                            hadSkipped = true
                            continue
                        }
                        total += data.count
                        pairs.append((rawType, data))
                    }
                    if !pairs.isEmpty {
                        kept.append(PasteboardItemSnapshot(typesAndData: pairs))
                    }
                }
                return PasteboardSnapshot(
                    items: kept, totalBytes: total, truncated: truncated,
                    hadSkippedLargeOrPromised: hadSkipped)
            }
        }

        @discardableResult
        func clearContents() -> Int {
            state.withLock { s in
                s.count += 1
                s.clearCalls += 1
                s.items = []
                s.imageData = nil
                return s.count
            }
        }

        @discardableResult
        func writeFileURL(_ url: URL) -> Int {
            state.withLock { s in
                s.count += 1
                s.writeCalls += 1
                s.writtenFileURLs.append(url)
                s.items = [
                    PasteboardItemSnapshot(typesAndData: [("public.file-url", url.dataRepresentation)])
                ]
                s.imageData = nil
                return s.count
            }
        }

        @discardableResult
        func writeTransientReferenceImage(data: Data, imageUTI: String, fileURL: URL) -> Int {
            state.withLock { s in
                s.count += 1
                s.writeCalls += 1
                s.transientWriteCalls += 1
                s.writtenFileURLs.append(fileURL)
                var pairs: [(String, Data)] = SystemPasteboardAccess.transientPasteboardTypes.map {
                    ($0, Data())
                }
                if !data.isEmpty && !imageUTI.isEmpty {
                    pairs.append((imageUTI, data))
                }
                let urlData = fileURL.standardizedFileURL.dataRepresentation
                if !urlData.isEmpty {
                    pairs.append(("public.file-url", urlData))
                }
                s.lastTransientTypes = pairs.map(\.0)
                s.items = [PasteboardItemSnapshot(typesAndData: pairs)]
                s.imageData = data
                return s.count
            }
        }

        func readImageData() -> Data? {
            state.withLock { $0.imageData }
        }

        @discardableResult
        func restore(_ snapshot: PasteboardSnapshot) -> Bool {
            state.withLock { s in
                s.count += 1
                s.restoreCalls += 1
                s.lastRestored = snapshot
                s.items = snapshot.items
                return true
            }
        }

        func simulateExternalCopy(text: String) {
            state.withLock { s in
                s.count += 1
                let data = Data(text.utf8)
                s.items = [PasteboardItemSnapshot(typesAndData: [("public.utf8-plain-text", data)])]
                s.imageData = nil
            }
        }

        func simulateGeminiCopyImage(_ data: Data) {
            state.withLock { s in
                s.count += 1
                s.items = [PasteboardItemSnapshot(typesAndData: [("public.png", data)])]
                s.imageData = data
            }
        }

        func simulateSameOriginEchoStrippingTransientMarkers() {
            state.withLock { s in
                s.count += 1
                let transientSet = Set(SystemPasteboardAccess.transientPasteboardTypes)
                s.items = s.items.compactMap { item in
                    let stripped = item.typesAndData.filter { !transientSet.contains($0.type) }
                    return stripped.isEmpty ? nil : PasteboardItemSnapshot(typesAndData: stripped)
                }
            }
        }
    }

    private func makeSolidPNGData(width: Int, height: Int) throws -> Data {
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
        ctx.setFillColor(red: 0.25, green: 0.55, blue: 0.85, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let cgImage = try #require(ctx.makeImage())
        let buffer = NSMutableData()
        let dest = try #require(
            CGImageDestinationCreateWithData(buffer, UTType.png.identifier as CFString, 1, nil)
        )
        CGImageDestinationAddImage(dest, cgImage, nil)
        #expect(CGImageDestinationFinalize(dest))
        return buffer as Data
    }

    // MARK: - ClipboardGuard Tests

    @Test("SystemPasteboardAccess skips promised and dyn types while keeping standard formats")
    func pasteboardTypeFiltering() {
        #expect(SystemPasteboardAccess.isBenignDynamicType("dyn.ah62d4rv4gu8y") == true)
        #expect(SystemPasteboardAccess.isPromisedType("com.apple.pasteboard.promised-file-url") == true)
        #expect(SystemPasteboardAccess.isPromisedType("NSFilesPromisePboardType") == true)
        #expect(SystemPasteboardAccess.isBenignDynamicType("public.png") == false)
        #expect(SystemPasteboardAccess.isPromisedType("public.tiff") == false)
        #expect(SystemPasteboardAccess.isPromisedType("public.utf8-plain-text") == false)
    }

    @Test(
        "ClipboardGuard upload restores untouched clipboard and aborts restore on user changeCount conflict"
    )
    func clipboardUploadRestoreAndConflictGuard() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("gdd-cg-up-\(UUID().uuidString)")
        let stageDir = root.appendingPathComponent("staging", isDirectory: true)
        try fm.createDirectory(at: stageDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let refURL = root.appendingPathComponent("ref.png")
        try makeSolidPNGData(width: 32, height: 32).write(to: refURL)

        let userText = Data("user-copied-note".utf8)
        let bigBlob = Data(repeating: 0xAA, count: 2048)
        let initialItems = [
            PasteboardItemSnapshot(typesAndData: [
                ("dyn.deferred.item", Data("skip".utf8)),
                ("public.utf8-plain-text", userText),
                ("public.data", bigBlob),
            ])
        ]
        let mock = MockPasteboardAccess(initialItems: initialItems)
        let guardActor = ClipboardGuard(
            pasteboard: mock,
            maxSnapshotBytes: 1024,
            idleThresholdSeconds: 0,
            maxIdleBackoffSeconds: 0,
            harvestBreathingGapSeconds: 0,
            stagingDirectory: stageDir,
            sleepFn: { _ in }
        )

        // 1. Mixed clipboard with oversized blob (> maxSnapshotBytes) + plain-text fallback MUST abort without
        //    clearing/overwriting the user's clipboard (P0-1 blind-review protection!).
        do {
            _ = try await guardActor.executeReferenceImagePasteTransaction(
                imagePath: refURL.path,
                skipIdleWait: true,
                triggerPaste: { _ in true },
                hasMountedOrUploading: { true }
            )
            Issue.record("Expected clipboardProtectedByLargeOrPromisedItem for mixed oversized clipboard")
        } catch let err as ClipboardGuardError {
            #expect(err == .clipboardProtectedByLargeOrPromisedItem)
        }
        #expect(mock.state.withLock { $0.clearCalls } == 0)
        #expect(mock.state.withLock { $0.writeCalls } == 0)
        #expect(mock.state.withLock { $0.items } == initialItems)

        // 1b. Normal clipboard containing benign `dyn.*` + plain text (within cap) uploads cleanly and restores text.
        let normalItems = [
            PasteboardItemSnapshot(typesAndData: [
                ("dyn.deferred.item", Data("skip".utf8)),
                ("public.utf8-plain-text", userText),
            ])
        ]
        mock.state.withLock { $0.items = normalItems }
        let outcome1 = try await guardActor.executeReferenceImagePasteTransaction(
            imagePath: refURL.path,
            skipIdleWait: true,
            triggerPaste: { _ in
                #expect(mock.state.withLock { $0.writtenFileURLs.isEmpty } == false)
                return true
            },
            hasMountedOrUploading: { true }
        )
        #expect(outcome1.clipboardRestored == true)
        #expect(mock.state.withLock { $0.writtenFileURLs.last } == outcome1.stagedFileURL)
        ImageTranscoder.cleanupStagedReferenceFiles([outcome1.stagedFileURL])
        let stateAfter1 = mock.state.withLock { $0 }
        #expect(stateAfter1.restoreCalls == 1)
        #expect(stateAfter1.lastRestored?.truncated == false)
        #expect(
            stateAfter1.lastRestored?.items.first?.typesAndData.map(\.type) == ["public.utf8-plain-text"])

        // 2. User copies new content while paste mounts -> changeCount mismatch MUST abort restore!
        let outcome2 = try await guardActor.executeReferenceImagePasteTransaction(
            imagePath: refURL.path,
            skipIdleWait: true,
            triggerPaste: { _ in
                mock.simulateExternalCopy(text: "fresh-user-clipboard")
                return true
            },
            hasMountedOrUploading: { true }
        )
        #expect(outcome2.clipboardRestored == false)
        ImageTranscoder.cleanupStagedReferenceFiles([outcome2.stagedFileURL])
        let stateAfter2 = mock.state.withLock { $0 }
        #expect(stateAfter2.restoreCalls == 1)
        #expect(
            stateAfter2.items.first?.typesAndData.first?.data == Data("fresh-user-clipboard".utf8)
        )
    }

    private func makePhotographicPNGData(width: Int, height: Int, transparentCenter: Bool = false)
        throws -> Data
    {
        var pixels = [UInt8](repeating: 255, count: width * height * 4)
        var seed: UInt64 = 0x517C_C1B7_2722_0A95
        for y in 0..<height {
            let fy = Double(y) / Double(max(1, height))
            for x in 0..<width {
                let fx = Double(x) / Double(max(1, width))
                seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
                let grain = Int((seed >> 33) & 0x0F) - 7
                let idx = (y * width + x) * 4
                let r = max(0, min(255, Int(fx * 210.0) + grain))
                let g = max(0, min(255, Int(fy * 190.0) + grain))
                let b = max(0, min(255, ((x &+ y) & 0xFF) / 2 + 64 + grain))
                let isTransparentPixel =
                    transparentCenter && x >= width / 3 && x < (width * 2) / 3
                    && y >= height / 3 && y < (height * 2) / 3
                pixels[idx] = isTransparentPixel ? 0 : UInt8(r)
                pixels[idx + 1] = isTransparentPixel ? 0 : UInt8(g)
                pixels[idx + 2] = isTransparentPixel ? 0 : UInt8(b)
                pixels[idx + 3] = isTransparentPixel ? 128 : 255
            }
        }
        let provider = try #require(CGDataProvider(data: Data(pixels) as CFData))
        let cgImage = try #require(
            CGImage(
                width: width,
                height: height,
                bitsPerComponent: 8,
                bitsPerPixel: 32,
                bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                provider: provider,
                decode: nil,
                shouldInterpolate: true,
                intent: .defaultIntent
            )
        )
        let buffer = NSMutableData()
        let dest = try #require(
            CGImageDestinationCreateWithData(buffer, UTType.png.identifier as CFString, 1, nil)
        )
        CGImageDestinationAddImage(dest, cgImage, nil)
        #expect(CGImageDestinationFinalize(dest))
        return buffer as Data
    }

    @Test(
        "ImageTranscoder prepareReferenceImage compacts opaque PNG to JPEG, keeps alpha, and never upscales"
    )
    func referenceImageDownscaleFormatAndSizeAssertions() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("gdd-cg-ref-\(UUID().uuidString)")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        // 1. Large opaque 2048x2048 realistic PNG -> downscales to 1536x1536 compact JPEG (dramatically smaller).
        let rawPhotoPNG = try makePhotographicPNGData(
            width: 2048, height: 2048, transparentCenter: false)
        let largeURL = root.appendingPathComponent("photo_2048.png")
        try rawPhotoPNG.write(to: largeURL)
        let preparedOpaque = try ImageTranscoder.prepareReferenceImage(
            atPath: largeURL.path, maxLongEdge: 1536)
        #expect(preparedOpaque.utType == .jpeg)
        #expect(preparedOpaque.fileExtension == "jpg")
        #expect(preparedOpaque.width == 1536)
        #expect(preparedOpaque.height == 1536)
        #expect(preparedOpaque.data.starts(with: [0xFF, 0xD8, 0xFF]))
        #expect(preparedOpaque.data.count < rawPhotoPNG.count / 3)
        let scaledSource = try #require(CGImageSourceCreateWithData(preparedOpaque.data as CFData, nil))
        let scaledImage = try #require(CGImageSourceCreateImageAtIndex(scaledSource, 0, nil))
        #expect(scaledImage.width == 1536 && scaledImage.height == 1536)

        // 2. Small 800x600 opaque PNG -> never upscales, still emits JPEG.
        let smallURL = root.appendingPathComponent("small.png")
        try makeSolidPNGData(width: 800, height: 600).write(to: smallURL)
        let preparedSmall = try ImageTranscoder.prepareReferenceImage(
            atPath: smallURL.path, maxLongEdge: 1536)
        #expect(preparedSmall.utType == .jpeg)
        #expect(preparedSmall.fileExtension == "jpg")
        #expect(preparedSmall.width == 800 && preparedSmall.height == 600)

        // 3. Truly transparent PNG -> preserves PNG format with alpha channel intact.
        let transURL = root.appendingPathComponent("transparent.png")
        try makePhotographicPNGData(width: 640, height: 480, transparentCenter: true).write(
            to: transURL)
        let preparedTrans = try ImageTranscoder.prepareReferenceImage(
            atPath: transURL.path, maxLongEdge: 1536)
        #expect(preparedTrans.utType == .png)
        #expect(preparedTrans.fileExtension == "png")
        #expect(preparedTrans.data.starts(with: [0x89, 0x50, 0x4E, 0x47]))
        #expect(preparedTrans.width == 640 && preparedTrans.height == 480)
    }

    @Test(
        "ClipboardGuard extractImageToFile rejects <1024px thumbnail, saves atomically, and backs off on HID"
    )
    func extractImageValidationAndIdleBackoff() async throws {
        let fm = FileManager.default
        let root = URL(fileURLWithPath: "/tmp", isDirectory: true)
            .appendingPathComponent("gdd-cg-out-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let smallPNG = try makeSolidPNGData(width: 512, height: 512)
        let fullPNG = try makeSolidPNGData(width: 1408, height: 1024)

        let userItem = PasteboardItemSnapshot(
            typesAndData: [("public.utf8-plain-text", Data("keep-me".utf8))])
        let mock = MockPasteboardAccess(initialItems: [userItem])

        let idleChecks = OSAllocatedUnfairLock<Int>(initialState: 0)
        let sleepCalls = OSAllocatedUnfairLock<Int>(initialState: 0)
        let guardActor = ClipboardGuard(
            pasteboard: mock,
            idleThresholdSeconds: 1.5,
            maxIdleBackoffSeconds: 2.0,
            harvestBreathingGapSeconds: 0,
            copyPollTimeoutSeconds: 0.5,
            copyPollIntervalSeconds: 0.01,
            idleTimeProvider: {
                let n = idleChecks.withLock { c -> Int in
                    c += 1
                    return c
                }
                return n <= 2 ? 0.3 : 2.0
            },
            sleepFn: { _ in
                sleepCalls.withLock { $0 += 1 }
            }
        )

        // 1. Thumbnail < 1024px throws .thumbnailTooSmall (for P3 600ms retry).
        let thumbPath = root.appendingPathComponent("thumb.png").path
        do {
            _ = try await guardActor.extractImageToFile(outputPath: thumbPath, minShortEdge: 1024) {
                mock.simulateGeminiCopyImage(smallPNG)
            }
            Issue.record("Expected ClipboardGuardError.thumbnailTooSmall")
        } catch let err as ClipboardGuardError {
            #expect(err == .thumbnailTooSmall(width: 512, height: 512, minShortEdge: 1024))
        }
        #expect(!fm.fileExists(atPath: thumbPath))
        #expect(sleepCalls.withLock { $0 } >= 2)

        // 2. Full-resolution image saves atomically as JPEG and restores user clipboard.
        let jpgPath = root.appendingPathComponent("nested/result.jpg").path
        let (saved, restored) = try await guardActor.extractImageToFile(
            outputPath: jpgPath,
            minShortEdge: 1024
        ) {
            mock.simulateGeminiCopyImage(fullPNG)
        }
        #expect(restored == true)
        #expect(saved.width == 1408)
        #expect(saved.height == 1024)
        #expect(saved.byteCount > 0)
        #expect(saved.sha256Prefix.count == 16)
        #expect(fm.fileExists(atPath: jpgPath))
        #expect(mock.state.withLock { $0.items } == [userItem])

        // 3. Empty clipboard after copy throws .emptyClipboardAfterCopy.
        do {
            _ = try await guardActor.extractImageToFile(
                outputPath: root.appendingPathComponent("missing.png").path,
                minShortEdge: 1024
            ) {}
            Issue.record("Expected ClipboardGuardError.emptyClipboardAfterCopy")
        } catch let err as ClipboardGuardError {
            #expect(err == .emptyClipboardAfterCopy)
        }
    }

    // MARK: - GeminiSelectors Plan E & P4 Tests

    @Test(
        "extractTurnState recognizes image-only completion and isolates P4 multi-turn duplicate card IDs"
    )
    func imageOnlyCompletionAndP4MultiTurnIsolation() {
        let imageOnlyTurn = AXNode(
            role: "AXGroup",
            children: [
                AXNode(
                    role: "AXRow",
                    children: [
                        AXNode(role: "AXHeading", description: "Draw a warm watercolor cat")
                    ]),
                AXNode(
                    role: "AXRow",
                    children: [
                        AXNode(
                            role: "AXButton", identifier: "tab_stop_rich_image_card_0",
                            description: "Generated image"),
                        AXNode(
                            role: "AXButton", identifier: "copy-button", description: "Copy response",
                            enabled: true),
                    ]),
            ]
        )
        let state1 = GeminiSelectors.extractTurnState(
            from: imageOnlyTurn,
            expectedPromptPrefix: "Draw a warm watercolor cat",
            elapsed: 3.0
        )
        #expect(state1 == .done(markdown: "", steps: [], imageCardCount: 1))
        #expect(GeminiSelectors.countAllImageCards(in: imageOnlyTurn) == 1)
        #expect(GeminiSelectors.countTrailingTurnImageCards(in: imageOnlyTurn) == 1)

        // P4: Turn 1 has tab_stop_rich_image_card_0, Turn 2 is text-only refusal -> trailing count MUST be 0!
        let turn2TextOnly = AXNode(
            role: "AXGroup",
            children: [
                AXNode(
                    role: "AXRow",
                    children: [
                        AXNode(role: "AXHeading", description: "Turn 1 draw cat")
                    ]),
                AXNode(
                    role: "AXRow",
                    children: [
                        AXNode(role: "AXButton", identifier: "tab_stop_rich_image_card_0"),
                        AXNode(role: "AXButton", identifier: "copy-button", description: "Copy response"),
                    ]),
                AXNode(
                    role: "AXRow",
                    children: [
                        AXNode(role: "AXHeading", description: "Turn 2 draw blocked subject")
                    ]),
                AXNode(
                    role: "AXRow",
                    children: [
                        AXNode(role: "AXStaticText", value: "I cannot generate that image."),
                        AXNode(role: "AXButton", identifier: "copy-button", description: "Copy response"),
                    ]),
            ]
        )
        let state2 = GeminiSelectors.extractTurnState(
            from: turn2TextOnly,
            expectedPromptPrefix: "Turn 2 draw blocked subject",
            elapsed: 2.0
        )
        #expect(
            state2 == .done(markdown: "I cannot generate that image.", steps: [], imageCardCount: 0))
        #expect(GeminiSelectors.countAllImageCards(in: turn2TextOnly) == 1)
        #expect(GeminiSelectors.countTrailingTurnImageCards(in: turn2TextOnly) == 0)

        // P4: Turn 2 also generates an image with the same ID tab_stop_rich_image_card_0 -> total=2, trailing=1.
        let turn2NewImage = AXNode(
            role: "AXGroup",
            children: [
                AXNode(
                    role: "AXRow",
                    children: [
                        AXNode(role: "AXHeading", description: "Turn 1 draw cat")
                    ]),
                AXNode(
                    role: "AXRow",
                    children: [
                        AXNode(role: "AXButton", identifier: "tab_stop_rich_image_card_0"),
                        AXNode(role: "AXButton", identifier: "copy-button", description: "Copy response"),
                    ]),
                AXNode(
                    role: "AXRow",
                    children: [
                        AXNode(role: "AXHeading", description: "Turn 2 make background warmer")
                    ]),
                AXNode(
                    role: "AXRow",
                    children: [
                        AXNode(role: "AXButton", identifier: "tab_stop_rich_image_card_0"),
                        AXNode(role: "AXButton", identifier: "copy-button", description: "Copy response"),
                    ]),
            ]
        )
        #expect(GeminiSelectors.countAllImageCards(in: turn2NewImage) == 2)
        #expect(GeminiSelectors.countTrailingTurnImageCards(in: turn2NewImage) == 1)
    }

    @Test(
        "Localized EN/ZH image generation controls, aspect ratios, attachment counts, and upload spinner"
    )
    func localizedImageControlsAndAttachments() {
        #expect(
            GeminiSelectors.isToolsMenuButton(AXNode(role: "AXButton", description: "附加", enabled: true)))
        #expect(
            GeminiSelectors.isToolsMenuButton(
                AXNode(role: "AXButton", description: "Tools", enabled: true)))
        #expect(
            GeminiSelectors.isToolsMenuButton(
                AXNode(role: "AXButton", description: "添加文件和工具，快捷键", enabled: true)))
        #expect(
            GeminiSelectors.isToolsMenuButton(
                AXNode(role: "AXButton", description: "Add files and tools", enabled: true)))
        #expect(
            GeminiSelectors.isGenerateImageMenuItem(
                AXNode(role: "AXMenuItem", title: "生成图片", enabled: true)))
        let createItem = AXNode(role: "AXMenuItem", title: "Create image", enabled: true)
        #expect(GeminiSelectors.isGenerateImageMenuItem(createItem))
        // Welcome-screen recommendation card MUST NOT be mistaken for an active chip.
        #expect(
            !GeminiSelectors.isGenerateImageActiveChip(AXNode(role: "AXButton", description: "生成图片")))
        #expect(!GeminiSelectors.isGenerateImageActiveChip(AXNode(role: "AXStaticText", value: "生成图片")))
        #expect(
            !GeminiSelectors.isGenerateImageActiveChip(
                AXNode(role: "AXGroup", description: "Create image")))
        #expect(
            GeminiSelectors.isGenerateImageActiveChip(AXNode(role: "AXButton", description: "取消选择生成图片")))
        #expect(
            GeminiSelectors.isGenerateImageActiveChip(
                AXNode(role: "AXButton", identifier: "image_gen_chip", description: "生成图片")))
        #expect(
            GeminiSelectors.isGenerateImageActiveChip(
                AXNode(role: "AXCheckBox", title: "生成图片", value: "1")))

        #expect(GeminiSelectors.normalizeAspectRatio("方形 (1:1)") == "1:1")
        #expect(GeminiSelectors.normalizeAspectRatio("16：9") == "16:9")
        #expect(GeminiSelectors.normalizeAspectRatio("Landscape 4:3") == "4:3")
        #expect(GeminiSelectors.normalizeAspectRatio("14:30") == nil)
        #expect(GeminiSelectors.normalizeAspectRatio("21:1") == nil)
        #expect(GeminiSelectors.normalizeAspectRatio("invalid") == nil)

        let ratioBtn = AXNode(role: "AXButton", description: "图片宽高比", enabled: true)
        let ratioItem = AXNode(role: "AXMenuItem", title: "宽屏 (16:9)", enabled: true)
        #expect(GeminiSelectors.isAspectRatioButton(ratioBtn) == true)
        #expect(GeminiSelectors.matchesAspectRatioOption(ratioItem, targetRatio: "16:9") == true)
        #expect(GeminiSelectors.matchesAspectRatioOption(ratioItem, targetRatio: "1:1") == false)

        #expect(
            GeminiSelectors.isCopyImageMenuItem(AXNode(role: "AXMenuItem", title: "复制图片", enabled: true)))
        #expect(
            GeminiSelectors.isCopyImageMenuItem(
                AXNode(role: "AXMenuItem", title: "Copy image", enabled: true)))
        #expect(GeminiSelectors.isPasteMenuItem(AXNode(role: "AXMenuItem", title: "粘贴", enabled: true)))
        #expect(
            GeminiSelectors.isPasteMenuItem(AXNode(role: "AXMenuItem", title: "Paste", enabled: true)))

        // Composer with 1 attached folder chip ("slot-1") + 2 reference image attachments + upload spinner.
        let composerPane = AXNode(
            role: "AXGroup",
            children: [
                AXNode(role: "AXButton", description: "移除", enabled: true),
                AXNode(role: "AXButton", description: "slot-1", enabled: true),
                AXNode(
                    role: "AXButton", identifier: "remove_attachment_1", description: "移除附件", enabled: true),
                AXNode(
                    role: "AXButton", identifier: "remove_attachment_2", description: "Remove", enabled: true),
                AXNode(role: "AXProgressIndicator"),
            ]
        )
        #expect(GeminiSelectors.countComposerImageAttachments(in: composerPane) == 2)
        #expect(GeminiSelectors.hasAttachmentUploadingIndicator(in: composerPane) == true)

        // Spinner inside message row must NOT be mistaken for composer upload spinner.
        let rowOnlySpinner = AXNode(
            role: "AXGroup",
            children: [
                AXNode(role: "AXRow", children: [AXNode(role: "AXProgressIndicator")]),
                AXNode(role: "AXTextArea", description: "Ask Gemini"),
            ]
        )
        #expect(GeminiSelectors.hasAttachmentUploadingIndicator(in: rowOnlySpinner) == false)
    }

    @Test(
        "ClipboardGuard enforces non-reentrant FIFO mutex, rejects webp/symlink, and restores on poll failure"
    )
    func clipboardGuardRedTeamMutexWebpSymlinkAndRestore() async throws {
        let fm = FileManager.default
        let root = URL(fileURLWithPath: "/tmp", isDirectory: true)
            .appendingPathComponent("gdd-cg-rt-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let refFile = root.appendingPathComponent("ref.png")
        try makeSolidPNGData(width: 32, height: 32).write(to: refFile)
        let stageDir = root.appendingPathComponent("staging", isDirectory: true)

        let userItem = PasteboardItemSnapshot(
            typesAndData: [("public.utf8-plain-text", Data("orig-clip".utf8))])
        let mock = MockPasteboardAccess(initialItems: [userItem])
        let guardActor = ClipboardGuard(
            pasteboard: mock,
            idleThresholdSeconds: 0,
            maxIdleBackoffSeconds: 0,
            harvestBreathingGapSeconds: 0,
            copyPollTimeoutSeconds: 0.08,
            copyPollIntervalSeconds: 0.01,
            stagingDirectory: stageDir,
            idleTimeProvider: { 2.0 },
            sleepFn: { sec in try await Task.sleep(nanoseconds: UInt64(max(0, sec) * 1_000_000_000)) }
        )

        // 1. Concurrent upload calls MUST serialize strictly (no actor reentrancy).
        let concurrencyState = OSAllocatedUnfairLock<(active: Int, maxActive: Int)>(
            initialState: (0, 0))
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<4 {
                group.addTask {
                    let out = try await guardActor.executeReferenceImagePasteTransaction(
                        imagePath: refFile.path,
                        skipIdleWait: true,
                        triggerPaste: { _ in
                            concurrencyState.withLock { s in
                                s.active += 1
                                s.maxActive = max(s.maxActive, s.active)
                            }
                            try await Task.sleep(nanoseconds: 25_000_000)
                            concurrencyState.withLock { $0.active -= 1 }
                            return true
                        },
                        hasMountedOrUploading: { true }
                    )
                    ImageTranscoder.cleanupStagedReferenceFiles([out.stagedFileURL])
                }
            }
            for try await _ in group {}
        }
        #expect(concurrencyState.withLock { $0.maxActive } == 1)
        #expect(mock.state.withLock { $0.items } == [userItem])

        // 2. .webp output is explicitly rejected.
        let fullPNG = try makeSolidPNGData(width: 1024, height: 1024)
        let webpPath = root.appendingPathComponent("out.webp").path
        do {
            _ = try await guardActor.extractImageToFile(outputPath: webpPath, minShortEdge: 1024) {
                mock.simulateGeminiCopyImage(fullPNG)
            }
            Issue.record("Expected encodingFailed for .webp")
        } catch let err as ClipboardGuardError {
            if case .encodingFailed(let msg) = err {
                #expect(msg.lowercased().contains("webp"))
            } else {
                Issue.record("Unexpected ClipboardGuardError: \(err)")
            }
        }

        // 3. Symlink output path is rejected (TOCTOU protection).
        let targetFile = root.appendingPathComponent("real.png")
        try Data("untouched".utf8).write(to: targetFile)
        let symPath = root.appendingPathComponent("link.png").path
        try fm.createSymbolicLink(atPath: symPath, withDestinationPath: targetFile.path)
        do {
            _ = try await guardActor.extractImageToFile(outputPath: symPath, minShortEdge: 1024) {
                mock.simulateGeminiCopyImage(fullPNG)
            }
            Issue.record("Expected symlink rejection")
        } catch is SecurityError {
            #expect(try Data(contentsOf: targetFile) == Data("untouched".utf8))
        }

        // 4. Poll failure restores untouched clipboard (changeCount == preCopyCount) and preserves fresh user text.
        let beforeRestores = mock.state.withLock { $0.restoreCalls }
        await #expect(throws: ClipboardGuardError.emptyClipboardAfterCopy) {
            _ = try await guardActor.extractImageToFile(
                outputPath: root.appendingPathComponent("fail-noop.png").path, minShortEdge: 1024
            ) {}
        }
        #expect(mock.state.withLock { $0.restoreCalls } == beforeRestores + 1)
        #expect(mock.state.withLock { $0.items } == [userItem])
        await #expect(throws: ClipboardGuardError.emptyClipboardAfterCopy) {
            _ = try await guardActor.extractImageToFile(
                outputPath: root.appendingPathComponent("fail.png").path, minShortEdge: 1024
            ) { mock.simulateExternalCopy(text: "fresh-user-text") }
        }
        #expect(mock.state.withLock { $0.restoreCalls } == beforeRestores + 1)
    }

    @Test(
        "Round-2 Carbon P1-6 & P2-4/P2-5: welcome anti-spoof, send button label, lock waiter cancel")
    func round2SelectorAntiSpoofAndWaiterCancel() async throws {
        // 1. Welcome prompt cards containing "16:9" or "比例" MUST NOT trigger hasActiveGenerateImageChip or
        //    isAspectRatioButton, while true composer toolbar controls do.
        let welcomeWithRatioCard = AXNode(
            role: "AXGroup",
            children: [
                AXNode(role: "AXButton", title: "生成 16:9 电影感壁纸"),
                AXNode(role: "AXButton", title: "黄金比例构图指南"),
                AXNode(role: "AXButton", title: "Check ratio of 2:1 revenue"),
                AXNode(
                    role: "AXGroup",
                    children: [
                        AXNode(role: "AXTextArea", description: "问问 Gemini"),
                        AXNode(role: "AXButton", description: "附加"),
                        AXNode(role: "AXButton", description: "提交，键盘快捷键为 ⌘↩"),
                    ]
                ),
            ]
        )
        #expect(GeminiSelectors.hasActiveGenerateImageChip(in: welcomeWithRatioCard) == false)
        #expect(welcomeWithRatioCard.firstDescendant(where: GeminiSelectors.isAspectRatioButton) == nil)
        #expect(GeminiSelectors.normalizeControlLabel("提交，键盘快捷键为 ⌘↩") == "提交")

        let activeComposer = AXNode(
            role: "AXGroup",
            children: [
                AXNode(role: "AXButton", title: "生成 16:9 电影感壁纸"),
                AXNode(
                    role: "AXGroup",
                    children: [
                        AXNode(role: "AXTextArea", description: "问问 Gemini"),
                        AXNode(role: "AXButton", description: "图片宽高比"),
                        AXNode(role: "AXButton", description: "移除工具"),
                    ]
                ),
            ]
        )
        #expect(GeminiSelectors.hasActiveGenerateImageChip(in: activeComposer) == true)
        #expect(
            GeminiSelectors.isAspectRatioButton(AXNode(role: "AXButton", title: "方形 (1:1)")) == true)
        #expect(
            GeminiSelectors.isAspectRatioButton(AXNode(role: "AXButton", title: "生成 16:9 电影感壁纸")) == false
        )

        // 2. Cancelled waiter in ClipboardGuard.acquireLock() throws promptly without leaking lock.
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("gdd-r2-cancel-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let mock = MockPasteboardAccess()
        let guardActor = ClipboardGuard(
            pasteboard: mock,
            stagingDirectory: root.appendingPathComponent("staging", isDirectory: true),
            idleTimeProvider: { 10.0 },
            sleepFn: { sec in try await Task.sleep(nanoseconds: UInt64(sec * 1_000_000_000)) }
        )
        let samplePNG = try makeSolidPNGData(width: 64, height: 64)
        let imgFile = root.appendingPathComponent("sample.png")
        try samplePNG.write(to: imgFile)

        let holder = Task {
            try await guardActor.executeReferenceImagePasteTransaction(
                imagePath: imgFile.path,
                skipIdleWait: true,
                triggerPaste: { _ in
                    try await Task.sleep(nanoseconds: 250_000_000)
                    return true
                },
                hasMountedOrUploading: { true }
            )
        }
        try await Task.sleep(nanoseconds: 40_000_000)
        let waiter = Task {
            try await guardActor.executeReferenceImagePasteTransaction(
                imagePath: imgFile.path,
                skipIdleWait: true,
                triggerPaste: { _ in true },
                hasMountedOrUploading: { true }
            )
        }
        try await Task.sleep(nanoseconds: 30_000_000)
        waiter.cancel()
        do {
            _ = try await waiter.value
            Issue.record("Expected cancelled waiter to throw CancellationError")
        } catch is CancellationError {
            // Expected prompt cancellation
        }
        let holderOutcome = try await holder.value
        #expect(FileManager.default.fileExists(atPath: holderOutcome.stagedFileURL.path))
        ImageTranscoder.cleanupStagedReferenceFiles([holderOutcome.stagedFileURL])
        // Lock must remain usable after cancelled waiter
        let afterOutcome = try await guardActor.executeReferenceImagePasteTransaction(
            imagePath: imgFile.path,
            skipIdleWait: true,
            triggerPaste: { _ in true },
            hasMountedOrUploading: { true }
        )
        ImageTranscoder.cleanupStagedReferenceFiles([afterOutcome.stagedFileURL])
    }

    @Test(
        "Round-3 P1-R3-1: ClipboardGuard encodes true TIFF magic bytes and blocks non-whitelist formats"
    )
    func round3TiffEncodingAndWhitelistGuard() async throws {
        let mock = MockPasteboardAccess()
        let guardActor = ClipboardGuard(pasteboard: mock, idleTimeProvider: { 10.0 }, sleepFn: { _ in })
        let root = URL(fileURLWithPath: "/tmp", isDirectory: true)
            .appendingPathComponent("gdd-r3-tiff-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let largePNG = try makeSolidPNGData(width: 1024, height: 1024)
        let tiffOut = root.appendingPathComponent("lossless.tiff")
        let extracted = try await guardActor.extractImageToFile(
            outputPath: tiffOut.path,
            minShortEdge: 1024
        ) {
            mock.simulateGeminiCopyImage(largePNG)
        }
        #expect(extracted.result.width == 1024)
        let tiffBytes = try Data(contentsOf: tiffOut)
        let isLittleEndianTIFF = tiffBytes.starts(with: [0x49, 0x49, 0x2A, 0x00])
        let isBigEndianTIFF = tiffBytes.starts(with: [0x4D, 0x4D, 0x00, 0x2A])
        #expect(isLittleEndianTIFF || isBigEndianTIFF)
        #expect(!tiffBytes.starts(with: [0x89, 0x50, 0x4E, 0x47]))

        for badName in ["bad.gif", "notes.md"] {
            let badOut = root.appendingPathComponent(badName)
            do {
                _ = try await guardActor.extractImageToFile(
                    outputPath: badOut.path,
                    minShortEdge: 1024
                ) {
                    mock.simulateGeminiCopyImage(largePNG)
                }
                Issue.record("Expected encodingFailed for \(badName)")
            } catch let err as ClipboardGuardError {
                if case .encodingFailed = err {
                    #expect(!FileManager.default.fileExists(atPath: badOut.path))
                } else {
                    Issue.record("Unexpected ClipboardGuardError for \(badName): \(err)")
                }
            }
        }
    }

    @Test("Live-smoke: selectBestWindowIndex skips overlays & menu polling waits past 0ms AXPress")
    func liveSmokeWindowSelectionAndNonBlockingMenuPolling() async throws {
        // 1. Search modal (660x481, no main chrome) + empty AXUnknown overlay (1521x802, 0 children)
        //    must be skipped in favor of the real Gemini main window.
        let candidates: [AXClient.WindowCandidate] = [
            .init(
                index: 0, size: CGSize(width: 660, height: 481), isMinimized: false,
                subrole: "AXStandardWindow", childCount: 1, hasMainChrome: false),
            .init(
                index: 1, size: CGSize(width: 1521, height: 802), isMinimized: false,
                subrole: "AXUnknown", childCount: 0, hasMainChrome: false),
            .init(
                index: 2, size: CGSize(width: 1521, height: 802), isMinimized: false,
                subrole: "AXStandardWindow", childCount: 5, hasMainChrome: true),
        ]
        #expect(AXClient.selectBestWindowIndex(from: candidates) == 2)

        // 2. Non-blocking SwiftUI Menu button (like Attach '+' / Aspect Ratio) returns .success in 0ms
        //    before AXMenu mounts on poll #3: driveFolderPopupSelection must NOT break at poll #1.
        let driver = GeminiDriver(folderProvider: { [] })
        let polls = OSAllocatedUnfairLock<Int>(initialState: 0)
        let res = try await driver.driveFolderPopupSelection(
            initialButton: "attach-btn",
            pollIntervalsNanoseconds: [0, 0, 0, 0],
            preOpenSettleNanoseconds: 0,
            retrySettleNanoseconds: 0,
            refreshButton: { "attach-btn" },
            openMenu: { _ in
                let tok = AXAsyncPressToken()
                tok.complete(with: .success)
                return tok
            },
            pollMenu: { _ in
                let n = polls.withLock { c -> Int in
                    c += 1
                    return c
                }
                if n >= 3 { return (menuCount: 1, matchedItem: "生成图片") }
                return (menuCount: 0, matchedItem: nil as String?)
            },
            cleanupFailedAttempt: { _, _ in }
        )
        #expect(res.matchedItem == "生成图片")
        #expect(polls.withLock { $0 } == 3)

        // 3. Genuine AXPress failure (.invalidUIElement) STILL breaks immediately without spinning all polls.
        let failPolls = OSAllocatedUnfairLock<Int>(initialState: 0)
        let failRes = try await driver.driveFolderPopupSelection(
            initialButton: "broken-btn",
            pollIntervalsNanoseconds: [0, 0, 0, 0],
            preOpenSettleNanoseconds: 0,
            retrySettleNanoseconds: 0,
            refreshButton: { "broken-btn" },
            openMenu: { _ in
                let tok = AXAsyncPressToken()
                tok.complete(with: .invalidUIElement)
                return tok
            },
            pollMenu: { _ in
                failPolls.withLock { $0 += 1 }
                return (menuCount: 0, matchedItem: nil as String?)
            },
            cleanupFailedAttempt: { _, _ in }
        )
        #expect(failRes.matchedItem == nil)
        #expect(failPolls.withLock { $0 } == 2)

        // 4. Real Gemini.app blank image-creation gallery composer (before typing text):
        //    AXTextArea("描述要创作的图片") + AXButton("移除工具") + AXStaticText(help="图片")
        //    must be recognized as an active Generate Image chip even before Aspect Ratio appears.
        let realGalleryComposer = AXNode(
            role: "AXGroup",
            children: [
                AXNode(
                    role: "AXScrollArea",
                    children: [
                        AXNode(role: "AXTextArea", description: "描述要创作的图片")
                    ]),
                AXNode(role: "AXButton", description: "附加", enabled: true),
                AXNode(role: "AXButton", description: "移除工具", enabled: true, help: "移除工具"),
                AXNode(role: "AXStaticText", value: "移除工具", help: "图片"),
                AXNode(role: "AXButton", identifier: "send_button", description: "提交", enabled: true),
            ]
        )
        #expect(GeminiSelectors.hasActiveGenerateImageChip(in: realGalleryComposer) == true)

        // 5. R5 P0-1: isSidebarImagesButton accepts native sidebar nav "图片"/"Images"
        //    and strictly rejects personal conversation rows with matching titles or shortcut suffixes.
        let navImagesZh = AXNode(role: "AXButton", description: "图片", enabled: true)
        let navImagesEn = AXNode(role: "AXButton", description: "Images", enabled: true)
        let personalChatTitle = AXNode(
            role: "AXButton", identifier: "sidebar.conversation.c_personal123",
            description: "图片", enabled: true)
        let personalChatShortcut = AXNode(
            role: "AXButton", description: "图片, 键盘快捷键为 ⌘1", enabled: true)
        let personalChatUnread = AXNode(
            role: "AXButton", description: "Images, unread", enabled: true)
        #expect(GeminiSelectors.isSidebarImagesButton(navImagesZh) == true)
        #expect(GeminiSelectors.isSidebarImagesButton(navImagesEn) == true)
        #expect(GeminiSelectors.isSidebarImagesButton(personalChatTitle) == false)
        #expect(GeminiSelectors.isSidebarImagesButton(personalChatShortcut) == false)
        #expect(GeminiSelectors.isSidebarImagesButton(personalChatUnread) == false)

        // 6. R5 P1-3: countComposerImageAttachments ignores "移除工具"/"Remove tool" chip button
        //    so 0 attachments returns 0 and AXImage thumbnail fallback is never short-circuited.
        #expect(GeminiSelectors.countComposerImageAttachments(in: realGalleryComposer) == 0)
        let galleryWithThumb = AXNode(
            role: "AXGroup",
            children: [
                AXNode(role: "AXButton", description: "移除工具", enabled: true, help: "移除工具"),
                AXNode(role: "AXImage", identifier: "attachment_thumb_0", description: "图片附件"),
            ]
        )
        #expect(GeminiSelectors.countComposerImageAttachments(in: galleryWithThumb) == 1)

        // 7. R6 P2-1: Disabled "移除工具" button is STILL ignored by countComposerImageAttachments.
        let galleryDisabledRemove = AXNode(
            role: "AXGroup",
            children: [
                AXNode(role: "AXButton", description: "移除工具", enabled: false, help: "移除工具"),
                AXNode(role: "AXImage", identifier: "attachment_thumb_0", description: "图片附件"),
            ]
        )
        #expect(GeminiSelectors.countComposerImageAttachments(in: galleryDisabledRemove) == 1)

        // 8. R6 P1-1: Post-activation conversation guard distinguishes blank new chats from follow-ups.
        try GeminiDriver.validatePostImageToolActivation(
            expectedConversationId: nil, hasActiveMessageRows: false, selectedConversationId: nil)
        #expect(throws: Error.self) {
            try GeminiDriver.validatePostImageToolActivation(
                expectedConversationId: nil, hasActiveMessageRows: true, selectedConversationId: nil)
        }
        #expect(throws: Error.self) {
            try GeminiDriver.validatePostImageToolActivation(
                expectedConversationId: nil, hasActiveMessageRows: false,
                selectedConversationId: "c_personal")
        }
        try GeminiDriver.validatePostImageToolActivation(
            expectedConversationId: "c_followup_ok", hasActiveMessageRows: true,
            selectedConversationId: "c_followup_ok")
        #expect(throws: Error.self) {
            try GeminiDriver.validatePostImageToolActivation(
                expectedConversationId: "c_followup_ok", hasActiveMessageRows: true,
                selectedConversationId: "c_other_personal")
        }
        // 9. Live-hardware Gemini.app mounted reference image chips:
        //    AXButton(description: "Preview attachment", help: "<UUID>.png").
        let realPastedComposer = AXNode(
            role: "AXGroup",
            children: [
                AXNode(role: "AXButton", description: "Preview attachment", help: "E2F9F1B3.png"),
                AXNode(role: "AXButton", description: "Preview attachment", help: "B33BC8BC.png"),
                AXNode(role: "AXTextArea", description: "问问 Gemini"),
            ]
        )
        #expect(GeminiSelectors.countComposerImageAttachments(in: realPastedComposer) == 2)
    }

    @Test(
        "v5.4 Wave C: ClipboardGuard protects oversized/promised items, trailing-8 window & 1 resident thread"
    )
    func waveCClipboardProtectionTrailingWindowAndResidentTurnObserver() async throws {
        // 1. Oversized / promised clipboard item aborts before clearContents() or writeTransientReferenceImage().
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("gdd-wavec-clip-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let refURL = root.appendingPathComponent("ref.png")
        try makeSolidPNGData(width: 16, height: 16).write(to: refURL)

        let promisedMock = MockPasteboardAccess(initialItems: [])
        promisedMock.state.withLock { $0.forceHadSkippedLargeOrPromised = true }
        let idleWaitCalls = OSAllocatedUnfairLock<Int>(initialState: 0)
        let guardActor = ClipboardGuard(
            pasteboard: promisedMock,
            idleThresholdSeconds: 0.5,
            maxIdleBackoffSeconds: 1.0,
            harvestBreathingGapSeconds: 0,
            stagingDirectory: root.appendingPathComponent("staging", isDirectory: true),
            idleTimeProvider: {
                let n = idleWaitCalls.withLock { v -> Int in
                    v += 1
                    return v
                }
                return n >= 2 ? 1.0 : 0.1
            },
            sleepFn: { _ in }
        )
        try await guardActor.waitForUserIdleBeforeUI()
        #expect(idleWaitCalls.withLock { $0 } >= 2)
        do {
            _ = try await guardActor.executeReferenceImagePasteTransaction(
                imagePath: refURL.path,
                skipIdleWait: true,
                triggerPaste: { _ in true },
                hasMountedOrUploading: { true }
            )
            Issue.record("Expected clipboardProtectedByLargeOrPromisedItem")
        } catch let err as ClipboardGuardError {
            #expect(err == .clipboardProtectedByLargeOrPromisedItem)
        }
        #expect(promisedMock.state.withLock { $0.clearCalls } == 0)
        #expect(promisedMock.state.withLock { $0.writeCalls } == 0)

        // 2. Trailing-8 AX window wrapper carries shallow total row count in `.value` so FollowupMountGate
        //    accurately detects turn growth even on 40-row conversations, and shared trailing slicer aligns indices.
        let beforeWindow = AXNode(
            role: "AXGroup",
            identifier: "gdd.trailingRowsWindow",
            value: "40",
            children: [
                AXNode(
                    role: "AXRow", children: [AXNode(role: "AXHeading", description: "Turn 19 question")]),
                AXNode(
                    role: "AXRow",
                    children: [
                        AXNode(role: "AXStaticText", value: "Turn 19 answer"),
                        AXNode(role: "AXButton", identifier: "copy-button", description: "Copy response"),
                    ]),
            ]
        )
        let gate = try #require(GeminiSelectors.makeFollowupMountGate(from: beforeWindow))
        #expect(gate.minRowCount == 41)
        #expect(GeminiSelectors.hasFollowupTurnMounted(in: beforeWindow, gate: gate) == false)

        let afterWindow = AXNode(
            role: "AXGroup",
            identifier: "gdd.trailingRowsWindow",
            value: "42",
            children: [
                AXNode(
                    role: "AXRow", children: [AXNode(role: "AXHeading", description: "Turn 19 question")]),
                AXNode(
                    role: "AXRow",
                    children: [
                        AXNode(role: "AXStaticText", value: "Turn 19 answer"),
                        AXNode(role: "AXButton", identifier: "copy-button", description: "Copy response"),
                    ]),
                AXNode(
                    role: "AXRow", children: [AXNode(role: "AXHeading", description: "Turn 20 follow up")]),
                AXNode(
                    role: "AXRow", children: [AXNode(role: "AXStaticText", value: "Turn 20 streaming...")]),
            ]
        )
        #expect(GeminiSelectors.hasFollowupTurnMounted(in: afterWindow, gate: gate) == true)
        let slicedRange = GeminiSelectors.sliceTrailingAssistantRowIndices(
            in: afterWindow.children ?? [], expectedPromptPrefix: "Turn 20")
        #expect(slicedRange == 3..<4)

        // 3. TurnObserver reuses a single resident CFRunLoop thread across sequential waits and cancellation.
        let selfPid = Darwin.getpid()
        let appEl = AXUIElementCreateApplication(selfPid)
        _ = await TurnObserver.waitForChange(pid: selfPid, element: appEl, timeout: 0.03)
        _ = await TurnObserver.waitForChange(pid: selfPid, element: appEl, timeout: 0.03)
        let cancellable = Task {
            _ = await TurnObserver.waitForChange(pid: selfPid, element: appEl, timeout: 2.0)
        }
        try await Task.sleep(nanoseconds: 25_000_000)
        cancellable.cancel()
        await cancellable.value
        #expect(TurnObserver.sharedThreadSpawnCountForTesting <= 1)
    }

    @Test(
        "v5.4 blind-review R-03 & R-07: repeated heading mounts via lastUserRowIndex & dynamic withBatchFocusScope"
    )
    func v54BlindReviewLastUserRowIndexAndDynamicBatchFocusScope() async throws {
        // 1. R-07: Repeated identical heading ("continue") with unchanged total row count (e.g. disclaimer collapse)
        //    still mounts promptly because `help: "lastUserRowIndex=N"` advances from 7 -> 8!
        let beforeRepeat = AXNode(
            role: "AXGroup",
            identifier: "gdd.trailingRowsWindow",
            value: "10",
            help: "lastUserRowIndex=7",
            children: [
                AXNode(role: "AXRow", children: [AXNode(role: "AXHeading", description: "continue")]),
                AXNode(
                    role: "AXRow",
                    children: [
                        AXNode(role: "AXStaticText", value: "Previous turn output"),
                        AXNode(role: "AXButton", identifier: "copy-button", description: "Copy response"),
                    ]),
            ]
        )
        let repeatGate = try #require(GeminiSelectors.makeFollowupMountGate(from: beforeRepeat))
        #expect(repeatGate.previousLastUserRowIndex == 7)
        #expect(GeminiSelectors.hasFollowupTurnMounted(in: beforeRepeat, gate: repeatGate) == false)

        let afterRepeat = AXNode(
            role: "AXGroup",
            identifier: "gdd.trailingRowsWindow",
            value: "10",
            help: "lastUserRowIndex=8",
            children: [
                AXNode(role: "AXRow", children: [AXNode(role: "AXHeading", description: "continue")]),
                AXNode(
                    role: "AXRow", children: [AXNode(role: "AXStaticText", value: "Next turn streaming...")]),
            ]
        )
        #expect(GeminiSelectors.hasFollowupTurnMounted(in: afterRepeat, gate: repeatGate) == true)

        // 2. R-03: Protocol requirement `withBatchFocusScope` dispatches dynamically through `any GeminiDriving`.
        actor BatchFocusSpyDriver: GeminiDriving {
            var scopeCount = 0
            func doctor(includeModels: Bool, includeFolders: Bool) async -> DoctorReport {
                DoctorReport(
                    ok: true, appInstalled: true, appRunning: true, axTrusted: true, focusPreserved: true)
            }
            func submit(_ request: SubmitRequest) async throws -> SubmitResult {
                SubmitResult(
                    conversation: ConversationRef(id: "c_spy"),
                    appliedModel: request.model, appliedLevel: request.level, appliedMode: request.mode)
            }
            func read(_ conversation: ConversationRef) async throws -> TurnState {
                .done(markdown: "ok", steps: [])
            }
            func withBatchFocusScope<T: Sendable>(_ body: @Sendable () async throws -> T) async throws
                -> T
            {
                scopeCount += 1
                return try await body()
            }
        }
        let spy = BatchFocusSpyDriver()
        let existential: any GeminiDriving = spy
        let val = try await existential.withBatchFocusScope { 42 }
        #expect(val == 42)
        #expect(await spy.scopeCount == 1)
    }

    // MARK: - Reference Upload Reliability (Spinner Scope, Send Gate Diagnostics & Staging Lifecycle)

    @Test(
        "hasAttachmentUploadingIndicator ignores non-attachment spinners and detects real composer spinners"
    )
    func attachmentUploadingIndicatorScopesStrictlyToComposerAndAttachments() {
        // 1. Live blank-chat layout: update banner has an AXProgressIndicator while attachment strip is settled.
        let blankChatWithUpdateBannerSpinner = AXNode(
            role: "AXGroup",
            subrole: "AXHostingView",
            children: [
                AXNode(
                    role: "AXScrollArea",
                    children: [
                        AXNode(role: "AXStaticText", value: "想聊点什么？"),
                        AXNode(
                            role: "AXGroup",
                            description: "有可用更新",
                            children: [
                                AXNode(role: "AXButton", description: "有可用更新", enabled: true),
                                AXNode(role: "AXProgressIndicator"),
                            ]
                        ),
                        AXNode(
                            role: "AXScrollArea",
                            children: [
                                AXNode(
                                    role: "AXButton", description: "Preview attachment",
                                    enabled: true, help: "gdd-ref-abc.jpg")
                            ]
                        ),
                        AXNode(
                            role: "AXScrollArea",
                            children: [AXNode(role: "AXTextArea", description: "问问 Gemini")]
                        ),
                        AXNode(role: "AXButton", description: "附加", enabled: true),
                        AXNode(role: "AXButton", identifier: "send_button", description: "提交", enabled: true),
                    ]
                )
            ]
        )
        #expect(
            GeminiSelectors.hasAttachmentUploadingIndicator(in: blankChatWithUpdateBannerSpinner) == false
        )

        // 2. Existing conversation layout: message-list AXScrollArea has a loading AXProgressIndicator
        //    outside AXRow (both empty loading feed and populated feed) -> false!
        let followUpWithMessageListSpinner = AXNode(
            role: "AXGroup",
            subrole: "AXHostingView",
            children: [
                AXNode(role: "AXButton", identifier: "chat.scrollToBottomButton", description: "滚动至底部"),
                AXNode(
                    role: "AXScrollArea",
                    children: [
                        AXNode(
                            role: "AXButton", description: "Preview attachment",
                            enabled: true, help: "gdd-ref-xyz.jpg")
                    ]
                ),
                AXNode(
                    role: "AXScrollArea",
                    children: [AXNode(role: "AXTextArea", description: "接下来做什么？")]
                ),
                AXNode(role: "AXButton", description: "附加", enabled: true),
                AXNode(role: "AXButton", identifier: "send_button", description: "提交", enabled: true),
                AXNode(
                    role: "AXScrollArea",
                    children: [
                        AXNode(
                            role: "AXGroup",
                            children: [
                                AXNode(role: "AXProgressIndicator"),
                                AXNode(
                                    role: "AXRow", children: [AXNode(role: "AXStaticText", value: "Prior reply")]),
                            ]
                        )
                    ]
                ),
            ]
        )
        #expect(
            GeminiSelectors.hasAttachmentUploadingIndicator(in: followUpWithMessageListSpinner) == false)

        let emptyLoadingFeedSpinner = AXNode(
            role: "AXGroup",
            children: [
                AXNode(role: "AXScrollArea", children: [AXNode(role: "AXBusyIndicator")]),
                AXNode(
                    role: "AXScrollArea", children: [AXNode(role: "AXTextArea", description: "Ask Gemini")]),
                AXNode(role: "AXButton", identifier: "send_button", description: "Submit", enabled: true),
            ]
        )
        #expect(GeminiSelectors.hasAttachmentUploadingIndicator(in: emptyLoadingFeedSpinner) == false)

        // 3. Nested composer container with stray header/top-level/toolbar/popover spinners -> false!
        let nestedComposerWithStraySpinners = AXNode(
            role: "AXGroup",
            children: [
                AXNode(role: "AXProgressIndicator"),
                AXNode(role: "AXToolbar", children: [AXNode(role: "AXBusyIndicator")]),
                AXNode(
                    role: "AXGroup", description: "Header", children: [AXNode(role: "AXProgressIndicator")]),
                AXNode(
                    role: "AXGroup",
                    children: [
                        AXNode(
                            role: "AXButton", description: "Preview attachment",
                            enabled: true, help: "gdd-ref-ok.jpg"),
                        AXNode(role: "AXTextArea", description: "Ask Gemini"),
                        AXNode(
                            role: "AXButton", identifier: "send_button", description: "Submit", enabled: true),
                    ]
                ),
            ]
        )
        #expect(
            GeminiSelectors.hasAttachmentUploadingIndicator(in: nestedComposerWithStraySpinners) == false)

        // 4. True positive: real live attachment strip AXScrollArea with AXBusyIndicator -> true!
        let liveUploadingAttachmentStrip = AXNode(
            role: "AXGroup",
            subrole: "AXHostingView",
            children: [
                AXNode(
                    role: "AXScrollArea",
                    children: [
                        AXNode(
                            role: "AXScrollArea",
                            children: [
                                AXNode(role: "AXBusyIndicator", enabled: true, help: "gdd-ref-abc.jpg"),
                                AXNode(
                                    role: "AXButton", description: "Preview attachment",
                                    enabled: true, help: "gdd-ref-abc.jpg"),
                            ]
                        ),
                        AXNode(
                            role: "AXScrollArea",
                            children: [AXNode(role: "AXTextArea", description: "问问 Gemini")]
                        ),
                        AXNode(role: "AXButton", identifier: "send_button", description: "提交", enabled: false),
                    ]
                )
            ]
        )
        #expect(
            GeminiSelectors.hasAttachmentUploadingIndicator(in: liveUploadingAttachmentStrip) == true)

        // 5. True positive: explicitly image-labeled AXBusyIndicator before chip mounts -> true!
        let preChipImageSpinner = AXNode(
            role: "AXGroup",
            children: [
                AXNode(
                    role: "AXScrollArea",
                    children: [AXNode(role: "AXBusyIndicator", help: "gdd-ref-pending.jpg")]
                ),
                AXNode(
                    role: "AXScrollArea", children: [AXNode(role: "AXTextArea", description: "Ask Gemini")]),
                AXNode(role: "AXButton", identifier: "send_button", description: "Submit", enabled: false),
            ]
        )
        #expect(GeminiSelectors.hasAttachmentUploadingIndicator(in: preChipImageSpinner) == true)

        // 6. [Blind-Review P1-A1 Carbon] Nested composer subgroup + sibling pre-chip attachment strip -> true!
        let nestedComposerWithSiblingPreChipStrip = AXNode(
            role: "AXGroup",
            children: [
                AXNode(
                    role: "AXScrollArea",
                    children: [AXNode(role: "AXBusyIndicator", help: "gdd-ref-nested.jpg")]
                ),
                AXNode(
                    role: "AXGroup",
                    children: [
                        AXNode(
                            role: "AXScrollArea",
                            children: [AXNode(role: "AXTextArea", description: "Ask Gemini")]),
                        AXNode(
                            role: "AXButton", identifier: "send_button", description: "Submit", enabled: false),
                    ]
                ),
            ]
        )
        #expect(
            GeminiSelectors.hasAttachmentUploadingIndicator(in: nestedComposerWithSiblingPreChipStrip)
                == true)

        // 7. [Blind-Review P1-A1 Neon] Direct unlabeled sibling spinner at scope root (no attachment chip) -> false!
        let directSiblingPageSpinnerAtScopeRoot = AXNode(
            role: "AXGroup",
            children: [
                AXNode(role: "AXProgressIndicator"),
                AXNode(
                    role: "AXScrollArea", children: [AXNode(role: "AXTextArea", description: "Ask Gemini")]),
                AXNode(role: "AXButton", identifier: "send_button", description: "Submit", enabled: true),
            ]
        )
        #expect(
            GeminiSelectors.hasAttachmentUploadingIndicator(in: directSiblingPageSpinnerAtScopeRoot)
                == false)

        // 8. [Blind-Review P1-A2 Carbon] Plain 'Remove'/'移除' image attachment next to '提交'/'Submit'
        //    must NOT hallucinate a Task folder chip or misclassify Ask mode as Task!
        let plainRemoveBeforeSendButton = AXNode(
            role: "AXGroup",
            children: [
                AXNode(role: "AXButton", description: "移除", enabled: true),
                AXNode(
                    role: "AXButton", identifier: "send_button", description: "提交，键盘快捷键为 ⌘↩",
                    enabled: true),
                AXNode(role: "AXTextArea", description: "问问 Gemini"),
            ]
        )
        #expect(GeminiSelectors.detectAttachedFolderName(in: plainRemoveBeforeSendButton) == nil)
        #expect(GeminiSelectors.countComposerImageAttachments(in: plainRemoveBeforeSendButton) == 1)
        #expect(GeminiSelectors.detectMode(in: plainRemoveBeforeSendButton) != .task)
    }

    @Test(
        "awaitSendButtonReady enforces 28s base timeout, uploading grace, 1x activation nudge, and rich diagnostics"
    )
    func sendGateTimeoutDiagnosticsUploadingGraceAndSingleNudge() async throws {
        #expect(GeminiDriver.defaultAttachmentSendTimeoutSeconds >= 25.0)
        #expect(GeminiDriver.defaultAttachmentSendTimeoutSeconds <= 30.0)
        #expect(GeminiDriver.defaultTextOnlySendTimeoutSeconds == 4.0)
        #expect(GeminiDriver.textOnlySendButtonActivationNudgeDelaySeconds == 0.5)
        #expect(GeminiDriver.sendButtonActivationNudgeDelaySeconds == 1.5)

        // 1. Stuck disabled after attachment mounts -> fires exactly 1x nudge after delay and recovers cleanly!
        let clock1 = OSAllocatedUnfairLock<TimeInterval>(initialState: 0.0)
        let nudges1 = OSAllocatedUnfairLock<Int>(initialState: 0)
        let retried1 = try await GeminiDriver.awaitSendButtonReady(
            expectedAttachmentCount: 1,
            timeout: 10.0,
            activationNudgeDelay: 2.5,
            pollNanoseconds: 500_000_000,
            now: { clock1.withLock { $0 } },
            sleep: { ns in clock1.withLock { $0 += Double(ns) / 1_000_000_000.0 } },
            probe: {
                let isNudged = nudges1.withLock { $0 > 0 }
                return (1, false, false, isNudged ? .found : .disabled)
            },
            nudgeComposer: { nudges1.withLock { $0 += 1 } }
        )
        #expect(retried1 == true)
        #expect(nudges1.withLock { $0 } == 1)

        // 2. Uploading persists past base timeout (28s) -> grace extension prevents premature failure at 28s.
        let clock2 = OSAllocatedUnfairLock<TimeInterval>(initialState: 0.0)
        let nudges2 = OSAllocatedUnfairLock<Int>(initialState: 0)
        let retried2 = try await GeminiDriver.awaitSendButtonReady(
            expectedAttachmentCount: 1,
            timeout: 28.0,
            maxUploadingExtension: 12.0,
            postUploadSettle: 4.0,
            activationNudgeDelay: 2.5,
            pollNanoseconds: 1_000_000_000,
            now: { clock2.withLock { $0 } },
            sleep: { ns in clock2.withLock { $0 += Double(ns) / 1_000_000_000.0 } },
            probe: {
                let stillUp = clock2.withLock { $0 } < 31.0
                return (1, stillUp, false, stillUp ? .disabled : .found)
            },
            nudgeComposer: { nudges2.withLock { $0 += 1 } }
        )
        #expect(retried2 == false)
        #expect(nudges2.withLock { $0 } == 0)

        // 3. Diagnostic breakdown distinguishes incomplete attachments, uploading timeout, and stuck disabled/missing.
        struct FailureCase {
            let attachmentCount: Int
            let expectedCount: Int
            let uploading: Bool
            let state: GeminiDriver.SendButtonProbeState
            let expectedSubstrings: [String]
            let expectedNudges: Int
        }
        let cases: [FailureCase] = [
            .init(
                attachmentCount: 0, expectedCount: 2, uploading: false, state: .disabled,
                expectedSubstrings: ["attachments=0/2", "uploading=false", "send_btn=disabled"],
                expectedNudges: 0),
            .init(
                attachmentCount: 1, expectedCount: 1, uploading: true, state: .disabled,
                expectedSubstrings: ["attachments=1/1", "uploading=true", "send_btn=disabled"],
                expectedNudges: 0),
            .init(
                attachmentCount: 1, expectedCount: 1, uploading: false, state: .disabled,
                expectedSubstrings: [
                    "attachments=1/1", "uploading=false", "send_btn=disabled", "activation_retried=true",
                ],
                expectedNudges: 1),
            .init(
                attachmentCount: 1, expectedCount: 1, uploading: false, state: .missing,
                expectedSubstrings: ["attachments=1/1", "uploading=false", "send_btn=missing"],
                expectedNudges: 0),
        ]
        for tc in cases {
            let clk = OSAllocatedUnfairLock<TimeInterval>(initialState: 0.0)
            let nudges = OSAllocatedUnfairLock<Int>(initialState: 0)
            do {
                _ = try await GeminiDriver.awaitSendButtonReady(
                    expectedAttachmentCount: tc.expectedCount,
                    timeout: 4.0,
                    maxUploadingExtension: 2.0,
                    postUploadSettle: 1.0,
                    activationNudgeDelay: 1.0,
                    pollNanoseconds: 500_000_000,
                    now: { clk.withLock { $0 } },
                    sleep: { ns in clk.withLock { $0 += Double(ns) / 1_000_000_000.0 } },
                    probe: { (tc.attachmentCount, tc.uploading, false, tc.state) },
                    nudgeComposer: { nudges.withLock { $0 += 1 } }
                )
                Issue.record("Expected submissionFailed for \(tc.expectedSubstrings)")
            } catch let DriverError.submissionFailed(msg) {
                for needle in tc.expectedSubstrings {
                    #expect(msg.contains(needle), "Missing '\(needle)' in '\(msg)'")
                }
            }
            #expect(nudges.withLock { $0 } == tc.expectedNudges)
        }

        // 4. Task cancellation aborts immediately without spinning.
        let cancelledTask = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await GeminiDriver.awaitSendButtonReady(
                expectedAttachmentCount: 1,
                timeout: 10.0,
                pollNanoseconds: 100_000_000,
                probe: { (0, true, false, .disabled) }
            )
        }
        await #expect(throws: CancellationError.self) { _ = try await cancelledTask.value }
    }

    @Test(
        "ClipboardGuard paste transaction stages compact JPEG fileURL, cleans up on error, and prunes stale files"
    )
    func uploadClipboardStagesFileURLAndCleansUpProperly() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("gdd-cg-stage-\(UUID().uuidString)")
        let stageDir = root.appendingPathComponent("staging", isDirectory: true)
        try fm.createDirectory(at: stageDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        // Plant a stale staged file (>10m old) that should be automatically pruned on next upload.
        let staleURL = stageDir.appendingPathComponent("gdd-ref-stale.jpg")
        try Data("stale".utf8).write(to: staleURL)
        try fm.setAttributes(
            [.modificationDate: Date().addingTimeInterval(-1200)], ofItemAtPath: staleURL.path)

        let srcURL = root.appendingPathComponent("input_2048.png")
        try makePhotographicPNGData(width: 2048, height: 2048, transparentCenter: false).write(
            to: srcURL)

        let userItem = PasteboardItemSnapshot(typesAndData: [
            ("public.utf8-plain-text", Data("keep-user".utf8))
        ])
        let mock = MockPasteboardAccess(initialItems: [userItem])
        let guardActor = ClipboardGuard(
            pasteboard: mock,
            idleThresholdSeconds: 0,
            maxIdleBackoffSeconds: 0,
            harvestBreathingGapSeconds: 0,
            stagingDirectory: stageDir,
            stagedReferenceTTLSeconds: 600,
            sleepFn: { _ in }
        )

        // 1. Successful paste writes fileURL (.jpg), restores clipboard, prunes stale file,
        //    and keeps staged file alive until the caller cleans it up after send.
        let outcome = try await guardActor.executeReferenceImagePasteTransaction(
            imagePath: srcURL.path,
            skipIdleWait: true,
            triggerPaste: { _ in
                let urls = mock.state.withLock { $0.writtenFileURLs }
                #expect(urls.count == 1)
                #expect(urls[0].pathExtension == "jpg")
                #expect(FileManager.default.fileExists(atPath: urls[0].path))
                return true
            },
            hasMountedOrUploading: { true }
        )
        #expect(outcome.clipboardRestored == true)
        #expect(!fm.fileExists(atPath: staleURL.path))
        #expect(fm.fileExists(atPath: outcome.stagedFileURL.path))
        #expect(mock.state.withLock { $0.items } == [userItem])
        ImageTranscoder.cleanupStagedReferenceFiles([outcome.stagedFileURL])
        #expect(!fm.fileExists(atPath: outcome.stagedFileURL.path))

        // 2. Throwing during paste immediately cleans up staged file and restores user clipboard.
        struct PasteBoom: Error {}
        await #expect(throws: PasteBoom.self) {
            _ = try await guardActor.executeReferenceImagePasteTransaction(
                imagePath: srcURL.path,
                skipIdleWait: true,
                triggerPaste: { _ in throw PasteBoom() },
                hasMountedOrUploading: { true }
            )
        }
        let leftover = (try? fm.contentsOfDirectory(atPath: stageDir.path)) ?? []
        #expect(leftover.isEmpty)
        #expect(mock.state.withLock { $0.items } == [userItem])
    }

    @Test(
        "ImageTranscoder composites transparent PNG to pure white RGB(255,255,255) JPEG and scans 1px alphaOnly"
    )
    func transparentPNGToJPEGWhiteBackgroundAndAlphaOnlyPrecision() async throws {
        let fm = FileManager.default
        let root = URL(fileURLWithPath: "/tmp", isDirectory: true)
            .appendingPathComponent("gdd-transcoder-white-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        // 1. Build a 64x64 RGBA PNG with transparent background (R=0,G=0,B=0,A=0) and
        //    a central 16x16 50%-alpha blue square (premultiplied R=0,G=0,B=128,A=128).
        let width = 64
        let height = 64
        var rgba = [UInt8](repeating: 0, count: width * height * 4)
        for y in 24..<40 {
            for x in 24..<40 {
                let idx = (y * width + x) * 4
                rgba[idx + 2] = 128
                rgba[idx + 3] = 128
            }
        }
        let provider = try #require(CGDataProvider(data: Data(rgba) as CFData))
        let srcImage = try #require(
            CGImage(
                width: width,
                height: height,
                bitsPerComponent: 8,
                bitsPerPixel: 32,
                bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                provider: provider,
                decode: nil,
                shouldInterpolate: false,
                intent: .defaultIntent
            )
        )
        #expect(ImageTranscoder.hasNonOpaqueAlpha(srcImage) == true)

        let pngBuffer = NSMutableData()
        let pngDest = try #require(
            CGImageDestinationCreateWithData(pngBuffer, UTType.png.identifier as CFString, 1, nil)
        )
        CGImageDestinationAddImage(pngDest, srcImage, nil)
        #expect(CGImageDestinationFinalize(pngDest))

        // Transcode transparent PNG -> JPEG via transcodeAndSaveImage (native kCGImageDestinationBackgroundColor).
        let jpgURL = root.appendingPathComponent("composited_white.jpg")
        let saved = try ImageTranscoder.transcodeAndSaveImage(
            rawData: pngBuffer as Data,
            outputPath: jpgURL.path,
            minShortEdge: 32
        )
        #expect(saved.width == width && saved.height == height)

        // Decode JPEG pixels back and assert background is pure white RGB(255, 255, 255)
        // and semi-transparent blue center blended against white (not black!).
        let jpgData = try Data(contentsOf: jpgURL)
        let jpgSrc = try #require(CGImageSourceCreateWithData(jpgData as CFData, nil))
        let decoded = try #require(CGImageSourceCreateImageAtIndex(jpgSrc, 0, nil))
        #expect(ImageTranscoder.hasNonOpaqueAlpha(decoded) == false)

        var decodedPixels = [UInt8](repeating: 0, count: width * height * 4)
        decodedPixels.withUnsafeMutableBytes { buf in
            let ctx = CGContext(
                data: buf.baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
            )!
            ctx.draw(decoded, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        // Sample four transparent background corners away from center DCT blocks -> exact pure white 255,255,255!
        for (sx, sy) in [(0, 0), (63, 0), (0, 63), (63, 63), (4, 4)] {
            let p = (sy * width + sx) * 4
            #expect(decodedPixels[p] == 255)
            #expect(decodedPixels[p + 1] == 255)
            #expect(decodedPixels[p + 2] == 255)
        }
        let centerIdx = (32 * width + 32) * 4
        #expect(decodedPixels[centerIdx] >= 120 && decodedPixels[centerIdx] <= 136)
        #expect(decodedPixels[centerIdx + 1] >= 120 && decodedPixels[centerIdx + 1] <= 136)
        #expect(decodedPixels[centerIdx + 2] >= 248)

        // 2. Verify 1-byte/pixel .alphaOnly never misses a single 1px transparent corner pixel.
        var onePxAlpha = [UInt8](repeating: 255, count: 32 * 32 * 4)
        onePxAlpha[(31 * 32 + 31) * 4 + 3] = 254
        let onePxProvider = try #require(CGDataProvider(data: Data(onePxAlpha) as CFData))
        let onePxImage = try #require(
            CGImage(
                width: 32, height: 32, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: 32 * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                provider: onePxProvider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
            )
        )
        #expect(ImageTranscoder.hasNonOpaqueAlpha(onePxImage) == true)

        // 3. Verify ImagePool shared trailing search-root selector & dynamic (>25MB) limit alignment.
        #expect(ClipboardGuard.formatSnapshotLimitLabel() == "25MB")
        let rowSnaps: [AXNode] = [
            AXNode(role: "AXRow", children: [AXNode(role: "AXHeading", description: "Turn 1")]),
            AXNode(
                role: "AXRow",
                children: [AXNode(role: "AXButton", identifier: "tab_stop_rich_image_card_0")]),
            AXNode(role: "AXRow", children: [AXNode(role: "AXHeading", description: "Turn 2")]),
            AXNode(role: "AXRow", children: [AXNode(role: "AXStaticText", value: "Turn 2 reply")]),
        ]
        #expect(
            GeminiDriver.selectTrailingImageCardSearchRoots(
                messageRoot: "root",
                trailingRows: ["r0", "r1", "r2", "r3"],
                rowSnapshots: rowSnaps
            ) == ["r3"]
        )
        #expect(
            GeminiDriver.selectTrailingImageCardSearchRoots(
                messageRoot: "root",
                trailingRows: [],
                rowSnapshots: []
            ) == ["root"]
        )
    }

    @Test(
        "v5.6 Fix Slot B: float extendedSRGB transparent image composites to pure white RGB(255,255,255) JPEG"
    )
    func floatExtendedSRGBTransparentImageCompositesToPureWhiteJPEG() throws {
        let fm = FileManager.default
        let root = URL(fileURLWithPath: "/tmp", isDirectory: true)
            .appendingPathComponent("gdd-float-white-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let width = 64
        let height = 64
        let extSRGB = try #require(CGColorSpace(name: CGColorSpace.extendedSRGB))

        // 1. 32-bit float extendedSRGB transparent canvas + central 50%-alpha blue square.
        let float32BitmapInfo =
            CGBitmapInfo.floatComponents.rawValue
            | CGBitmapInfo.byteOrder32Little.rawValue
            | CGImageAlphaInfo.premultipliedLast.rawValue
        let float32Ctx = try #require(
            CGContext(
                data: nil,
                width: width,
                height: height,
                bitsPerComponent: 32,
                bytesPerRow: width * 16,
                space: extSRGB,
                bitmapInfo: float32BitmapInfo
            )
        )
        float32Ctx.clear(CGRect(x: 0, y: 0, width: width, height: height))
        let blueComponents: [CGFloat] = [0.0, 0.0, 1.0, 0.5]
        let semiBlue = try #require(CGColor(colorSpace: extSRGB, components: blueComponents))
        float32Ctx.setFillColor(semiBlue)
        float32Ctx.fill(CGRect(x: 24, y: 24, width: 16, height: 16))
        let float32Image = try #require(float32Ctx.makeImage())
        #expect(float32Image.bitmapInfo.contains(.floatComponents))
        #expect(ImageTranscoder.carriesAlphaChannel(float32Image))

        // Encode float TIFF bytes so transcodeAndSaveImage exercises full decode -> JPEG encode pipeline.
        let tiffBuf = NSMutableData()
        let tiffDest = try #require(
            CGImageDestinationCreateWithData(tiffBuf, UTType.tiff.identifier as CFString, 1, nil)
        )
        CGImageDestinationAddImage(tiffDest, float32Image, nil)
        #expect(CGImageDestinationFinalize(tiffDest))

        let outJPG = root.appendingPathComponent("float32_extended_srgb.jpg")
        let saved = try ImageTranscoder.transcodeAndSaveImage(
            rawData: tiffBuf as Data,
            outputPath: outJPG.path,
            minShortEdge: 32
        )
        #expect(saved.width == width && saved.height == height)

        // Also test 16-bit half-float extendedSRGB (macOS XDR / WebKit HDR backing store format) directly.
        let float16BitmapInfo =
            CGBitmapInfo.floatComponents.rawValue
            | CGBitmapInfo.byteOrder16Little.rawValue
            | CGImageAlphaInfo.premultipliedLast.rawValue
        let float16Ctx = try #require(
            CGContext(
                data: nil,
                width: width,
                height: height,
                bitsPerComponent: 16,
                bytesPerRow: 0,
                space: extSRGB,
                bitmapInfo: float16BitmapInfo
            )
        )
        float16Ctx.clear(CGRect(x: 0, y: 0, width: width, height: height))
        float16Ctx.setFillColor(semiBlue)
        float16Ctx.fill(CGRect(x: 24, y: 24, width: 16, height: 16))
        let float16Image = try #require(float16Ctx.makeImage())
        #expect(float16Image.bitmapInfo.contains(.floatComponents))
        let halfFloatJPEG = try ImageTranscoder.encodeImage(float16Image, utType: .jpeg, quality: 0.95)

        let srgbSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        for jpegData in [try Data(contentsOf: outJPG), halfFloatJPEG] {
            let src = try #require(CGImageSourceCreateWithData(jpegData as CFData, nil))
            let decoded = try #require(CGImageSourceCreateImageAtIndex(src, 0, nil))
            var pixels = [UInt8](repeating: 0, count: width * height * 4)
            let rendered = pixels.withUnsafeMutableBytes { buf -> Bool in
                guard
                    let ctx = CGContext(
                        data: buf.baseAddress,
                        width: width,
                        height: height,
                        bitsPerComponent: 8,
                        bytesPerRow: width * 4,
                        space: srgbSpace,
                        bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
                    )
                else { return false }
                ctx.draw(decoded, in: CGRect(x: 0, y: 0, width: width, height: height))
                return true
            }
            #expect(rendered)
            for (cx, cy) in [(0, 0), (width - 1, 0), (0, height - 1), (width - 1, height - 1)] {
                let idx = (cy * width + cx) * 4
                #expect(pixels[idx] == 255)
                #expect(pixels[idx + 1] == 255)
                #expect(pixels[idx + 2] == 255)
            }
            let center = (32 * width + 32) * 4
            #expect(pixels[center] > 100)
            #expect(pixels[center + 1] > 100)
            #expect(pixels[center + 2] >= 245)
        }
    }

    @Test(
        "v5.6 Fix Slot B: transcodeAndSaveImage bakes EXIF orientation=6 into 1024x1400 portrait pixels"
    )
    func exifOrientation6RotatesToVisualPortraitAndStripsTagOnSave() throws {
        let fm = FileManager.default
        let root = URL(fileURLWithPath: "/tmp", isDirectory: true)
            .appendingPathComponent("gdd-exif-orient-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        // Build a raw 1400x1024 landscape raster with 4 distinct 128x128 corner color markers.
        // Under EXIF Orientation = 6 (rotate 90° clockwise -> visual 1024x1400 portrait):
        //   raw bottom-left (Red)    -> visual top-left
        //   raw top-left (Green)     -> visual top-right
        //   raw top-right (Blue)     -> visual bottom-right
        //   raw bottom-right (Yellow)-> visual bottom-left
        let rawW = 1400
        let rawH = 1024
        let patch = 128
        var rawRGBA = [UInt8](repeating: 128, count: rawW * rawH * 4)
        for y in 0..<rawH {
            for x in 0..<rawW {
                let idx = (y * rawW + x) * 4
                rawRGBA[idx + 3] = 255
                if x < patch && y >= (rawH - patch) {
                    rawRGBA[idx] = 230
                    rawRGBA[idx + 1] = 25
                    rawRGBA[idx + 2] = 25
                } else if x < patch && y < patch {
                    rawRGBA[idx] = 25
                    rawRGBA[idx + 1] = 210
                    rawRGBA[idx + 2] = 45
                } else if x >= (rawW - patch) && y < patch {
                    rawRGBA[idx] = 30
                    rawRGBA[idx + 1] = 70
                    rawRGBA[idx + 2] = 235
                } else if x >= (rawW - patch) && y >= (rawH - patch) {
                    rawRGBA[idx] = 240
                    rawRGBA[idx + 1] = 220
                    rawRGBA[idx + 2] = 20
                }
            }
        }
        let srgb = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let provider = try #require(CGDataProvider(data: Data(rawRGBA) as CFData))
        let rawImage = try #require(
            CGImage(
                width: rawW,
                height: rawH,
                bitsPerComponent: 8,
                bitsPerPixel: 32,
                bytesPerRow: rawW * 4,
                space: srgb,
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                provider: provider,
                decode: nil,
                shouldInterpolate: false,
                intent: .defaultIntent
            )
        )

        let orientedSourceData = NSMutableData()
        let srcDest = try #require(
            CGImageDestinationCreateWithData(
                orientedSourceData, UTType.jpeg.identifier as CFString, 1, nil)
        )
        let srcProps: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: 0.98,
            kCGImagePropertyOrientation: 6,
        ]
        CGImageDestinationAddImage(srcDest, rawImage, srcProps as CFDictionary)
        #expect(CGImageDestinationFinalize(srcDest))

        let checkSrc = try #require(CGImageSourceCreateWithData(orientedSourceData, nil))
        let checkProps = try #require(
            CGImageSourceCopyPropertiesAtIndex(checkSrc, 0, nil) as? [CFString: Any])
        #expect((checkProps[kCGImagePropertyOrientation] as? Int) == 6)

        for fileName in ["oriented_portrait.jpg", "oriented_portrait.png"] {
            let outURL = root.appendingPathComponent(fileName)
            let result = try ImageTranscoder.transcodeAndSaveImage(
                rawData: orientedSourceData as Data,
                outputPath: outURL.path,
                minShortEdge: 1024
            )
            #expect(result.width == 1024)
            #expect(result.height == 1400)

            let savedSrc = try #require(CGImageSourceCreateWithURL(outURL as CFURL, nil))
            let savedProps = CGImageSourceCopyPropertiesAtIndex(savedSrc, 0, nil) as? [CFString: Any]
            let savedOrient = (savedProps?[kCGImagePropertyOrientation] as? Int) ?? 1
            let savedTiffOrient =
                ((savedProps?[kCGImagePropertyTIFFDictionary] as? [CFString: Any])?[
                    kCGImagePropertyTIFFOrientation]
                    as? Int) ?? 1
            #expect(savedOrient == 1)
            #expect(savedTiffOrient == 1)

            let decoded = try #require(CGImageSourceCreateImageAtIndex(savedSrc, 0, nil))
            #expect(decoded.width == 1024)
            #expect(decoded.height == 1400)

            var outPixels = [UInt8](repeating: 0, count: 1024 * 1400 * 4)
            let rendered = outPixels.withUnsafeMutableBytes { buf -> Bool in
                guard
                    let ctx = CGContext(
                        data: buf.baseAddress,
                        width: 1024,
                        height: 1400,
                        bitsPerComponent: 8,
                        bytesPerRow: 1024 * 4,
                        space: srgb,
                        bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
                    )
                else { return false }
                ctx.draw(decoded, in: CGRect(x: 0, y: 0, width: 1024, height: 1400))
                return true
            }
            #expect(rendered)

            // Visual top-left (32, 32) -> Red
            let tl = (32 * 1024 + 32) * 4
            #expect(outPixels[tl] > 200 && outPixels[tl + 1] < 60 && outPixels[tl + 2] < 60)

            // Visual top-right (1024 - 32, 32) -> Green
            let tr = (32 * 1024 + (1024 - 32)) * 4
            #expect(outPixels[tr] < 60 && outPixels[tr + 1] > 180 && outPixels[tr + 2] < 80)

            // Visual bottom-right (1024 - 32, 1400 - 32) -> Blue
            let br = ((1400 - 32) * 1024 + (1024 - 32)) * 4
            #expect(outPixels[br] < 70 && outPixels[br + 1] < 100 && outPixels[br + 2] > 200)

            // Visual bottom-left (32, 1400 - 32) -> Yellow
            let bl = ((1400 - 32) * 1024 + 32) * 4
            #expect(outPixels[bl] > 200 && outPixels[bl + 1] > 190 && outPixels[bl + 2] < 60)
        }
    }

    @Test(
        "v5.6 Fix Slot B: submitFollowUp and submitNewChat share RouteCompiler connectedApp compatibility"
    )
    func unifiedSubmissionConnectedAppCompatibilityValidation() throws {
        let conflictImageReq = SubmitRequest(
            prompt: "Summarize inbox and draw cover",
            mode: .ask,
            model: "carbon",
            conversation: ConversationRef(id: "c_existing"),
            imageGen: ImageGenerationOptions(aspectRatio: "16:9"),
            connectedApp: "Gmail"
        )
        do {
            try GeminiDriver.validateSubmissionConnectedAppCompatibility(req: conflictImageReq, mode: nil)
            Issue.record("Expected submissionFailed for connectedApp + imageGen pre-check")
        } catch let DriverError.submissionFailed(msg) {
            #expect(msg.contains("cannot be combined with command='image'"))
        }

        let conflictTaskReq = SubmitRequest(
            prompt: "Check Drive files",
            mode: .ask,
            model: "carbon",
            conversation: ConversationRef(id: "c_task_conv"),
            connectedApp: "Google Drive"
        )
        try GeminiDriver.validateSubmissionConnectedAppCompatibility(req: conflictTaskReq, mode: nil)
        try GeminiDriver.validateSubmissionConnectedAppCompatibility(req: conflictTaskReq, mode: .ask)
        do {
            try GeminiDriver.validateSubmissionConnectedAppCompatibility(
                req: conflictTaskReq, mode: .task)
            Issue.record("Expected submissionFailed for connectedApp on detected Task mode")
        } catch let DriverError.submissionFailed(msg) {
            #expect(msg.contains("only supported in desktop Ask mode"))
        }
    }

    @Test(
        "Carbon P2-2: hasAttachmentUploadingIndicator detects unlabeled remove chip spinner without folder FP"
    )
    func unlabeledRemoveButtonUploadingChipAndTaskFolderAntiFalsePositive() {
        // 1. Freshly pasted attachment before 'Preview attachment' mounts: only spinner + localized '移除' button
        //    (no identifier) inside the attachment strip -> must return true!
        let freshPasteLocalizedRemoveStrip = AXNode(
            role: "AXGroup",
            subrole: "AXHostingView",
            children: [
                AXNode(
                    role: "AXScrollArea",
                    children: [
                        AXNode(role: "AXProgressIndicator"),
                        AXNode(role: "AXButton", description: "移除", enabled: true),
                    ]
                ),
                AXNode(
                    role: "AXScrollArea",
                    children: [AXNode(role: "AXTextArea", description: "问问 Gemini")]
                ),
                AXNode(role: "AXButton", identifier: "send_button", description: "提交", enabled: false),
            ]
        )
        #expect(
            GeminiSelectors.hasAttachmentUploadingIndicator(in: freshPasteLocalizedRemoveStrip) == true)

        // 2. Task-mode composer WITH directory chip ['移除', 'slot-1'] AND a freshly pasted uploading attachment strip
        //    exposing only spinner + localized '移除' -> still detects uploading attachment!
        let taskModeWithFreshUploadingStrip = AXNode(
            role: "AXGroup",
            children: [
                AXNode(
                    role: "AXGroup",
                    children: [
                        AXNode(role: "AXButton", description: "移除", enabled: true),
                        AXNode(role: "AXButton", description: "slot-1", enabled: true),
                    ]
                ),
                AXNode(
                    role: "AXScrollArea",
                    children: [
                        AXNode(role: "AXBusyIndicator"),
                        AXNode(role: "AXButton", description: "移除", enabled: true),
                    ]
                ),
                AXNode(role: "AXTextArea", description: "分配任务"),
                AXNode(role: "AXButton", identifier: "send_button", description: "提交", enabled: false),
            ]
        )
        #expect(
            GeminiSelectors.hasAttachmentUploadingIndicator(in: taskModeWithFreshUploadingStrip) == true)

        // 3. Task-mode directory chip ['移除', 'slot-1'] without any attachment (both flat and nested alongside
        //    an unrelated page/banner spinner) MUST NOT false-positive because 'slot-1' sets hasOtherControl!
        let taskFolderFlatWithUnrelatedSpinner = AXNode(
            role: "AXGroup",
            children: [
                AXNode(role: "AXButton", description: "移除", enabled: true),
                AXNode(role: "AXButton", description: "slot-1", enabled: true),
                AXNode(role: "AXProgressIndicator"),
                AXNode(role: "AXTextArea", description: "分配任务"),
                AXNode(role: "AXButton", identifier: "send_button", description: "提交", enabled: true),
            ]
        )
        #expect(
            GeminiSelectors.hasAttachmentUploadingIndicator(in: taskFolderFlatWithUnrelatedSpinner)
                == false)

        let taskFolderNestedWithSiblingBannerSpinner = AXNode(
            role: "AXGroup",
            children: [
                AXNode(
                    role: "AXGroup",
                    children: [
                        AXNode(role: "AXButton", description: "移除", enabled: true),
                        AXNode(role: "AXButton", description: "slot-1", enabled: true),
                    ]
                ),
                AXNode(
                    role: "AXGroup",
                    description: "有可用更新",
                    children: [AXNode(role: "AXProgressIndicator")]
                ),
                AXNode(role: "AXTextArea", description: "分配任务"),
                AXNode(role: "AXButton", identifier: "send_button", description: "提交", enabled: true),
            ]
        )
        #expect(
            GeminiSelectors.hasAttachmentUploadingIndicator(in: taskFolderNestedWithSiblingBannerSpinner)
                == false)
    }

    // MARK: - v5.7.0 Subsystem B Regressions

    @Test(
        "v5.7.0 B1: dual-payload transient paste, lock-internal post-mount restore, and UU preemption self-heal"
    )
    func v570DualPayloadTransientPastePreemptionSelfHealAndPostMountRestore() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("gdd-v57-paste-\(UUID().uuidString)")
        let stageDir = root.appendingPathComponent("staging", isDirectory: true)
        try fm.createDirectory(at: stageDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let opaqueURL = root.appendingPathComponent("opaque_ref.png")
        let transURL = root.appendingPathComponent("alpha_ref.png")
        try makePhotographicPNGData(width: 640, height: 480, transparentCenter: false).write(
            to: opaqueURL)
        try makePhotographicPNGData(width: 320, height: 240, transparentCenter: true).write(
            to: transURL)

        let origUserClip = PasteboardItemSnapshot(
            typesAndData: [("public.utf8-plain-text", Data("user-secret-note".utf8))])
        let mock = MockPasteboardAccess(initialItems: [origUserClip])
        let recordedSleeps = OSAllocatedUnfairLock<[TimeInterval]>(initialState: [])
        let guardActor = ClipboardGuard(
            pasteboard: mock,
            idleThresholdSeconds: 0,
            maxIdleBackoffSeconds: 0,
            harvestBreathingGapSeconds: 0,
            stagingDirectory: stageDir,
            sleepFn: { sec in
                recordedSleeps.withLock { $0.append(sec) }
            }
        )

        // 1. Opaque PNG writes 3 org.nspasteboard.* transient markers + public.jpeg + public.file-url in 1 item,
        //    and NEVER restores user clipboard before hasMountedOrUploading returns true!
        let mountPolls = OSAllocatedUnfairLock<Int>(initialState: 0)
        let outcome1 = try await guardActor.executeReferenceImagePasteTransaction(
            imagePath: opaqueURL.path,
            skipIdleWait: true,
            mountPollTimeoutSeconds: 0.3,
            mountPollIntervalSeconds: 0.02,
            triggerPaste: { attempt in
                #expect(attempt == 0)
                let snapDuringPaste = mock.state.withLock { $0 }
                #expect(snapDuringPaste.items.count == 1)
                #expect(snapDuringPaste.restoreCalls == 0)
                let expectedTypes = [
                    "org.nspasteboard.TransientType",
                    "org.nspasteboard.AutoGeneratedType",
                    "org.nspasteboard.ConcealedType",
                    "public.jpeg",
                    "public.file-url",
                ]
                #expect(snapDuringPaste.lastTransientTypes == expectedTypes)
                for marker in SystemPasteboardAccess.transientPasteboardTypes {
                    let entry = snapDuringPaste.items[0].typesAndData.first { $0.type == marker }
                    #expect(entry?.data == Data())
                }
                return true
            },
            hasMountedOrUploading: {
                let n = mountPolls.withLock { c -> Int in
                    c += 1
                    return c
                }
                if n < 3 {
                    // Before mount confirms, prior user clipboard MUST NOT have been restored yet!
                    #expect(mock.state.withLock { $0.restoreCalls } == 0)
                    let liveTypes = mock.state.withLock { $0.items.first?.typesAndData.map(\.type) ?? [] }
                    #expect(liveTypes.contains("public.jpeg"))
                    return false
                }
                return true
            }
        )
        #expect(outcome1.mountedOrUploading == true)
        #expect(outcome1.clipboardRestored == true)
        #expect(outcome1.preemptionRetries == 0)
        #expect(outcome1.attemptsExecuted == 1)
        #expect(mock.state.withLock { $0.restoreCalls } == 1)
        #expect(mock.state.withLock { $0.items } == [origUserClip])
        ImageTranscoder.cleanupStagedReferenceFiles([outcome1.stagedFileURL])

        // 2. Transparent PNG preserves public.png alongside transient markers + public.file-url,
        //    and UU Remote same-origin echo triggers 180ms backoff & restores origUserClip!
        recordedSleeps.withLock { $0.removeAll() }
        let attemptPolls = OSAllocatedUnfairLock<Int>(initialState: 0)
        let outcome2 = try await guardActor.executeReferenceImagePasteTransaction(
            imagePath: transURL.path,
            skipIdleWait: true,
            maxPreemptionRetries: 2,
            preemptionBackoffSeconds: 0.18,
            mountPollTimeoutSeconds: 0.2,
            mountPollIntervalSeconds: 0.02,
            triggerPaste: { attempt in
                let types = mock.state.withLock { $0.lastTransientTypes }
                #expect(types.contains("public.png"))
                #expect(types.contains("public.file-url"))
                if attempt == 0 {
                    // Simulate UU Remote `checkForChangesInPasteboard` echoing image without markers!
                    mock.simulateSameOriginEchoStrippingTransientMarkers()
                }
                return true
            },
            hasMountedOrUploading: {
                let callNum = attemptPolls.withLock { c -> Int in
                    c += 1
                    return c
                }
                // Attempt 0 fails to mount during UU Remote echo, attempt 1 mounts on second check.
                return callNum >= 2
            }
        )
        #expect(outcome2.mountedOrUploading == true)
        #expect(outcome2.preemptionRetries == 1)
        #expect(outcome2.attemptsExecuted == 2)
        #expect(outcome2.clipboardRestored == true)
        let sleeps = recordedSleeps.withLock { $0 }
        #expect(sleeps.contains { abs($0 - 0.18) < 0.001 })
        #expect(mock.state.withLock { $0.items } == [origUserClip])
        ImageTranscoder.cleanupStagedReferenceFiles([outcome2.stagedFileURL])

        // 3. Menu-bar direct Paste matcher & isolated `.privateState` Cmd+V event pair verification.
        let pasteNode = AXNode(role: "AXMenuItem", title: "粘贴", enabled: true)
        let disabledPaste = AXNode(role: "AXMenuItem", title: "粘贴", enabled: false)
        let pasteMatchStyle = AXNode(role: "AXMenuItem", title: "粘贴并匹配样式", enabled: true)
        #expect(AXClient.matchesMenuBarPasteItem(pasteNode, cmdChar: "V", cmdModifiers: 0) == true)
        #expect(AXClient.matchesMenuBarPasteItem(disabledPaste, cmdChar: "V", cmdModifiers: 0) == false)
        #expect(
            AXClient.matchesMenuBarPasteItem(pasteMatchStyle, cmdChar: "V", cmdModifiers: 1) == false)

        let keyPair = try #require(
            AXClient.makeIsolatedKeyEventPair(9, flags: [.maskCommand], pid: Darwin.getpid()))
        #expect(keyPair.down.flags.contains(.maskCommand))
        #expect(!keyPair.down.flags.contains(.maskShift))
        #expect(!keyPair.down.flags.contains(.maskAlternate))
        #expect(!keyPair.down.flags.contains(.maskControl))
        #expect(
            keyPair.down.getIntegerValueField(.eventSourceUserData)
                == StageDisplayConstants.gddAutomationEventMagic
        )
    }

    @Test(
        "v5.7.0 B1c: continuous remote mouseMoved micro-jitter causes 0ms wait while changeCount waits <=2.0s"
    )
    func v570KeyboardOnlyIdleIgnoresMouseMovedJitterAndBoundsClipboardBackoff() async throws {
        #expect(GeminiDriver.clipboardConflictHIDEventTypes == [.keyDown, .keyUp, .flagsChanged])
        #expect(!GeminiDriver.clipboardConflictHIDEventTypes.contains(.mouseMoved))

        let sampledKeyboardIdle = GeminiDriver.minimumIdleAgeSeconds(
            for: GeminiDriver.clipboardConflictHIDEventTypes
        ) { ev in
            ev == .mouseMoved ? 0.016 : 15.0
        }
        #expect(sampledKeyboardIdle == 15.0)

        // 1. Remote mouse moving every 16ms while keyboard & clipboard are quiet -> 0 sleep calls!
        let mock = MockPasteboardAccess()
        let sleepCount = OSAllocatedUnfairLock<Int>(initialState: 0)
        let simulatedSleeps = OSAllocatedUnfairLock<TimeInterval>(initialState: 0.0)
        let guardActor = ClipboardGuard(
            pasteboard: mock,
            idleThresholdSeconds: 0.6,
            maxIdleBackoffSeconds: 2.0,
            harvestBreathingGapSeconds: 0,
            idleTimeProvider: { sampledKeyboardIdle },
            sleepFn: { step in
                sleepCount.withLock { $0 += 1 }
                simulatedSleeps.withLock { $0 += step }
            }
        )
        try await guardActor.waitForUserIdleBeforeUI()
        #expect(sleepCount.withLock { $0 } == 0)

        // 2. External clipboard mutation resets pasteboard quietness -> waits ~0.6s (never 6.0s!).
        mock.simulateExternalCopy(text: "remote-clipboard-pulse")
        try await guardActor.waitForUserIdleBeforeUI()
        let waitedForPulse = simulatedSleeps.withLock { $0 }
        #expect(waitedForPulse >= 0.59 && waitedForPulse <= 0.80)

        // 3. Active keyboard typing caps total wait strictly at maxIdleBackoffSeconds (2.0s).
        let busyTotal = OSAllocatedUnfairLock<TimeInterval>(initialState: 0.0)
        let busyGuard = ClipboardGuard(
            pasteboard: mock,
            idleThresholdSeconds: 0.6,
            maxIdleBackoffSeconds: 2.0,
            harvestBreathingGapSeconds: 0,
            idleTimeProvider: { 0.05 },
            sleepFn: { step in busyTotal.withLock { $0 += step } }
        )
        try await busyGuard.waitForUserIdleBeforeUI()
        let cappedWait = busyTotal.withLock { $0 }
        #expect(cappedWait >= 1.99 && cappedWait <= 2.05)
    }

    @Test(
        "v5.7.0 B2a: blank new chat clicks static sidebar Images button with 0 popups & polls aspect-ratio wakeup"
    )
    func v570BlankNewChatDirectSidebarImagesZeroPopupAndAspectRatioWakeup() async throws {
        // 1. Blank new chat (`expectedConversationId == nil`, `!hasActiveMessageRows`) activates via static sidebar
        //    Images button directly and opens ZERO popup menus!
        let sidebarClicks = OSAllocatedUnfairLock<Int>(initialState: 0)
        let toolsPopupOpens = OSAllocatedUnfairLock<Int>(initialState: 0)
        let chipMounted = OSAllocatedUnfairLock<Bool>(initialState: false)

        try await GeminiDriver.driveEnsureGenerateImageToolEnabled(
            expectedConversationId: nil,
            isChipAlreadyActive: { chipMounted.withLock { $0 } },
            hasActiveMessageRows: { false },
            tryActivateViaSidebarNav: {
                sidebarClicks.withLock { $0 += 1 }
                chipMounted.withLock { $0 = true }
                return true
            },
            activateViaToolsPopupMenu: {
                toolsPopupOpens.withLock { $0 += 1 }
            },
            awaitChipActive: { chipMounted.withLock { $0 } }
        )
        #expect(sidebarClicks.withLock { $0 } == 1)
        #expect(toolsPopupOpens.withLock { $0 } == 0)

        // 2. Follow-up conversation (`expectedConversationId != nil`) skips sidebar nav and uses Tools popup menu.
        let followSidebarClicks = OSAllocatedUnfairLock<Int>(initialState: 0)
        let followPopupOpens = OSAllocatedUnfairLock<Int>(initialState: 0)
        let followChipMounted = OSAllocatedUnfairLock<Bool>(initialState: false)
        try await GeminiDriver.driveEnsureGenerateImageToolEnabled(
            expectedConversationId: "c_existing_chat",
            isChipAlreadyActive: { followChipMounted.withLock { $0 } },
            hasActiveMessageRows: { true },
            tryActivateViaSidebarNav: {
                followSidebarClicks.withLock { $0 += 1 }
                return true
            },
            activateViaToolsPopupMenu: {
                followPopupOpens.withLock { $0 += 1 }
                followChipMounted.withLock { $0 = true }
            },
            awaitChipActive: { followChipMounted.withLock { $0 } }
        )
        #expect(followSidebarClicks.withLock { $0 } == 0)
        #expect(followPopupOpens.withLock { $0 } == 1)

        // 3. Aspect-ratio wakeup polls dynamically after writing prompt text until toolbar button mounts.
        let wakeupWrites = OSAllocatedUnfairLock<Int>(initialState: 0)
        let ratioPolls = OSAllocatedUnfairLock<Int>(initialState: 0)
        let mountedBtn = try await GeminiDriver.awaitAspectRatioButtonAfterWakeup(
            timeout: 1.5,
            pollNanoseconds: 5_000_000,
            findButton: { () -> String? in
                let p = ratioPolls.withLock { c -> Int in
                    c += 1
                    return c
                }
                return p >= 4 ? "aspect-ratio-btn" : nil
            },
            writeWakeupPrompt: {
                wakeupWrites.withLock { $0 += 1 }
            }
        )
        #expect(mountedBtn == "aspect-ratio-btn")
        #expect(wakeupWrites.withLock { $0 } == 1)
        #expect(ratioPolls.withLock { $0 } >= 4)
    }

    @Test(
        "v5.7.0 B2b: flash-killed popup menu and AXError.cannotComplete verify post-condition and retry up to 3x"
    )
    func v570PopupMenuFlashDismissalAndCannotCompletePostConditionRetry() async throws {
        // 1. `driveFolderPopupSelection`: attempt 0 sees `menuCount == 1` then `menuCount == 0` (flash-killed by
        //    main-screen mouse click); must NOT give up due to `sawAnyPopupMenu == true`, must clean up & retry!
        let driver = GeminiDriver(folderProvider: { [] })
        let openAttempts = OSAllocatedUnfairLock<Int>(initialState: 0)
        let pollStep = OSAllocatedUnfairLock<Int>(initialState: 0)
        let cleanups = OSAllocatedUnfairLock<Int>(initialState: 0)

        let folderSel = try await driver.driveFolderPopupSelection(
            initialButton: "folder-btn",
            pollIntervalsNanoseconds: [0, 0, 0],
            preOpenSettleNanoseconds: 0,
            retrySettleNanoseconds: 0,
            mouseClickBackoffNanoseconds: 1_000_000,
            recentMouseClickAgeSeconds: { 0.05 },
            refreshButton: { "folder-btn" },
            openMenu: { _ in
                openAttempts.withLock { $0 += 1 }
                let tok = AXAsyncPressToken()
                tok.complete(with: .success)
                return tok
            },
            pollMenu: { _ in
                let attemptNow = openAttempts.withLock { $0 }
                let step = pollStep.withLock { s -> Int in
                    s += 1
                    return s
                }
                if attemptNow == 1 {
                    return step == 1 ? (1, nil as String?) : (0, nil as String?)
                }
                return (1, "/Users/tester/gemini-slots/slot-4")
            },
            cleanupFailedAttempt: { _, _ in
                cleanups.withLock { $0 += 1 }
            }
        )
        #expect(folderSel.matchedItem == "/Users/tester/gemini-slots/slot-4")
        #expect(openAttempts.withLock { $0 } == 2)
        #expect(cleanups.withLock { $0 } == 1)

        // 2. `driveVerifiedPopupMenuSelection`: attempt 0 returns `.cannotComplete` with `verifyEffect == false`
        //    (pseudo-success!), attempt 1 flash-closes, attempt 2 succeeds and `verifyEffect` confirms `true`!
        let verifiedAttempts = OSAllocatedUnfairLock<Int>(initialState: 0)
        let effectActive = OSAllocatedUnfairLock<Bool>(initialState: false)
        let verifiedCleanups = OSAllocatedUnfairLock<Int>(initialState: 0)

        let outcome = try await GeminiDriver.driveVerifiedPopupMenuSelection(
            initialButton: "ratio-btn",
            maxAttempts: 3,
            pollIntervalsNanoseconds: [0, 0],
            settleNanoseconds: 0,
            verifyTimeoutSeconds: 0.02,
            finalVerifyTimeoutSeconds: 0.05,
            verifyPollNanoseconds: 5_000_000,
            mouseClickBackoffNanoseconds: 1_000_000,
            recentMouseClickAgeSeconds: { 0.04 },
            refreshButton: { "ratio-btn" },
            openMenu: { _ in
                verifiedAttempts.withLock { $0 += 1 }
                let tok = AXAsyncPressToken()
                tok.complete(with: .success)
                return tok
            },
            pollMenu: { _ in
                let a = verifiedAttempts.withLock { $0 }
                if a == 2 { return (0, nil as String?) }
                return (1, "16:9")
            },
            pressItem: { _ in
                let a = verifiedAttempts.withLock { $0 }
                if a == 1 {
                    return .cannotComplete
                }
                effectActive.withLock { $0 = true }
                return .cannotComplete
            },
            verifyEffect: { effectActive.withLock { $0 } },
            cleanupAttempt: { _, _ in verifiedCleanups.withLock { $0 += 1 } },
            notFoundError: { DriverError.unavailable("missing") },
            pressFailedMessage: { "failed \($0.rawValue)" }
        )
        #expect(outcome.finalButton == "ratio-btn")
        #expect(verifiedAttempts.withLock { $0 } == 3)
        #expect(verifiedCleanups.withLock { $0 } == 2)
        #expect(effectActive.withLock { $0 } == true)
    }

    @Test(
        "v5.7.0 B3: late orphan delete modal auto-cancels under Task cancel, tri-state probe, and table prune"
    )
    func v570LateOrphanDeleteConfirmationModalAutoCancelsAndInlineApprovalBoundary() async throws {
        // 1. Interrupted sidebar delete whose confirmation sheet slides in 100ms late MUST still auto-click Cancel
        //    even when the parent Swift Task is already cancelled!
        let elapsedNs = OSAllocatedUnfairLock<UInt64>(initialState: 0)
        let modalMounted = OSAllocatedUnfairLock<Bool>(initialState: false)
        let modalCancelled = OSAllocatedUnfairLock<Int>(initialState: 0)

        let cancelledSweepTask = Task { () -> Int in
            withUnsafeCurrentTask { $0?.cancel() }
            return await GeminiDriver.sweepLateOrphanDeleteConfirmationModals(
                captureWindowNanoseconds: 250_000_000,
                pollStepNanoseconds: 50_000_000,
                sleepFn: { stepNs in
                    let total = elapsedNs.withLock { cur -> UInt64 in
                        cur += stepNs
                        return cur
                    }
                    if total == 100_000_000 {
                        modalMounted.withLock { $0 = true }
                    }
                },
                dismissOpenDeleteModals: {
                    let wasOpen = modalMounted.withLock { open -> Bool in
                        guard open else { return false }
                        open = false
                        return true
                    }
                    if wasOpen {
                        modalCancelled.withLock { $0 += 1 }
                        return 1
                    }
                    return 0
                },
                hasAnyOpenDeleteModal: { modalMounted.withLock { $0 } }
            )
        }
        let dismissedTotal = await cancelledSweepTask.value
        #expect(dismissedTotal == 1)
        #expect(modalCancelled.withLock { $0 } == 1)
        #expect(modalMounted.withLock { $0 } == false)

        // 2. Sidebar delete confirmation modal vs real Connected App business delete confirmation modal.
        let orphanDeleteSheet = AXNode(
            role: "AXSheet",
            children: [
                AXNode(role: "AXStaticText", value: "删除此对话？"),
                AXNode(role: "AXButton", title: "取消", enabled: true),
                AXNode(role: "AXButton", title: "删除", enabled: true),
            ]
        )
        let businessDriveModal = AXNode(
            role: "AXSheet",
            children: [
                AXNode(role: "AXStaticText", value: "确认删除 Google Drive 中的草稿归档文件？"),
                AXNode(role: "AXButton", title: "取消", enabled: true),
                AXNode(role: "AXButton", title: "确认删除", enabled: true),
            ]
        )
        #expect(GeminiSelectors.isSidebarDeleteConfirmationModal(orphanDeleteSheet) == true)
        #expect(GeminiSelectors.extractModalApprovalInfo(from: [orphanDeleteSheet]) == nil)
        #expect(GeminiSelectors.isSidebarDeleteConfirmationModal(businessDriveModal) == false)
        let businessApproval = try #require(
            GeminiSelectors.extractModalApprovalInfo(from: [businessDriveModal]))
        #expect(businessApproval.buttons.contains("确认删除"))

        // 3. Inline approval container boundary prunes AXTable & thinking-step controls containing "Run"/"Delete".
        let rowWithTableButtonsOnly = AXNode(
            role: "AXRow",
            children: [
                AXNode(role: "AXStaticText", value: "Command reference table:"),
                AXNode(
                    role: "AXTable",
                    children: [
                        AXNode(role: "AXButton", title: "Run", enabled: true),
                        AXNode(role: "AXButton", title: "Delete", enabled: true),
                    ]
                ),
            ]
        )
        #expect(GeminiSelectors.findApprovalInfo(in: [rowWithTableButtonsOnly]) == nil)

        // 4. Tri-state `evaluatePreSelectionGenerationProbe` returns `.indeterminate` on AX/modal/unhydrated faults.
        let baseCtx = GeminiDriver.GenerationProbeContext(
            conversationId: "c_live",
            axTrusted: true,
            appRunning: true,
            windowAccessible: true,
            hasBlockingModal: false,
            windowHydrated: true,
            alreadySelectedInMainPane: true,
            deferredForegroundOrDraft: false
        )
        var pendingCtx = baseCtx
        pendingCtx.conversationId = "pending-abc"
        #expect(
            GeminiDriver.evaluatePreSelectionGenerationProbe(
                pendingCtx, paneHydrated: { true }, hasStopButton: { false }
            ) == .indeterminate(reason: "pending_conversation_id")
        )
        var modalCtx = baseCtx
        modalCtx.hasBlockingModal = true
        #expect(
            GeminiDriver.evaluatePreSelectionGenerationProbe(
                modalCtx, paneHydrated: { true }, hasStopButton: { false }
            ) == .indeterminate(reason: "modal_blocking_window")
        )
        var unhydratedWinCtx = baseCtx
        unhydratedWinCtx.windowHydrated = false
        #expect(
            GeminiDriver.evaluatePreSelectionGenerationProbe(
                unhydratedWinCtx, paneHydrated: { true }, hasStopButton: { false }
            ) == .indeterminate(reason: "window_unhydrated")
        )
        #expect(
            GeminiDriver.evaluatePreSelectionGenerationProbe(
                baseCtx, paneHydrated: { false }, hasStopButton: { false }
            ) == .indeterminate(reason: "pane_unhydrated")
        )
        #expect(
            GeminiDriver.evaluatePreSelectionGenerationProbe(
                baseCtx, paneHydrated: { true }, hasStopButton: { true }
            ) == .generating
        )
        #expect(
            GeminiDriver.evaluatePreSelectionGenerationProbe(
                baseCtx, paneHydrated: { true }, hasStopButton: { false }
            ) == .notGenerating
        )
    }

    @Test(
        "v5.8 Slot B: P0-1 single initialSnapshot vs user copy, P1-6 currentHostOnly, P2-2 modal & AXSheet"
    )
    func v58SlotBClipboardAntiOverwriteCurrentHostOnlyTypedModalAndAXSheetDelete() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("gdd-v58-ax-\(UUID().uuidString)")
        let stageDir = root.appendingPathComponent("staging", isDirectory: true)
        try fm.createDirectory(at: stageDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let refURL = root.appendingPathComponent("staged_ref.png")
        try makePhotographicPNGData(width: 240, height: 180, transparentCenter: true).write(
            to: refURL
        )
        let otherUserPNG = try makeSolidPNGData(width: 48, height: 48)

        // 1. P0-1a: Repeated UU Remote same-origin echoes NEVER overwrite initialSnapshot!
        let initialUserItem = PasteboardItemSnapshot(
            typesAndData: [("public.utf8-plain-text", Data("original-user-clipboard".utf8))]
        )
        let echoMock = MockPasteboardAccess(initialItems: [initialUserItem])
        let echoGuard = ClipboardGuard(
            pasteboard: echoMock,
            idleThresholdSeconds: 0,
            maxIdleBackoffSeconds: 0,
            harvestBreathingGapSeconds: 0,
            stagingDirectory: stageDir,
            sleepFn: { _ in }
        )
        let exhaustedEcho = try await echoGuard.executeReferenceImagePasteTransaction(
            imagePath: refURL.path,
            skipIdleWait: true,
            maxPreemptionRetries: 1,
            preemptionBackoffSeconds: 0.18,
            mountPollTimeoutSeconds: 0.06,
            mountPollIntervalSeconds: 0.02,
            triggerPaste: { _ in
                echoMock.simulateSameOriginEchoStrippingTransientMarkers()
                return true
            },
            hasMountedOrUploading: { false }
        )
        #expect(exhaustedEcho.mountedOrUploading == false)
        #expect(exhaustedEcho.preemptionRetries == 1)
        #expect(exhaustedEcho.attemptsExecuted == 2)
        #expect(exhaustedEcho.clipboardRestored == true)
        #expect(echoMock.state.withLock { $0.items } == [initialUserItem])
        ImageTranscoder.cleanupStagedReferenceFiles([exhaustedEcho.stagedFileURL])

        // 2. P0-1b: Genuine user copy (new text, different PNG, or during backoff) is NEVER overwritten!
        let userCopyMock = MockPasteboardAccess(initialItems: [initialUserItem])
        let userCopyGuard = ClipboardGuard(
            pasteboard: userCopyMock,
            idleThresholdSeconds: 0,
            maxIdleBackoffSeconds: 0,
            harvestBreathingGapSeconds: 0,
            stagingDirectory: stageDir,
            sleepFn: { _ in }
        )
        let fallbackInvoked = OSAllocatedUnfairLock<Int>(initialState: 0)
        let userTextOutcome = try await userCopyGuard.executeReferenceImagePasteTransaction(
            imagePath: refURL.path,
            skipIdleWait: true,
            maxPreemptionRetries: 2,
            mountPollTimeoutSeconds: 0.09,
            mountPollIntervalSeconds: 0.03,
            fallbackTriggerDelaySeconds: 0.03,
            triggerPaste: { _ in
                userCopyMock.simulateExternalCopy(text: "user-copied-fresh-secret")
                return true
            },
            fallbackPaste: { _ in fallbackInvoked.withLock { $0 += 1 } },
            hasMountedOrUploading: { false }
        )
        #expect(userTextOutcome.clipboardRestored == false)
        #expect(userTextOutcome.preemptionRetries == 0)
        #expect(userTextOutcome.attemptsExecuted == 1)
        #expect(fallbackInvoked.withLock { $0 } == 0)
        #expect(userCopyMock.state.withLock { $0.restoreCalls } == 0)
        #expect(
            userCopyMock.state.withLock { $0.items.first?.typesAndData.first?.data }
                == Data("user-copied-fresh-secret".utf8)
        )
        ImageTranscoder.cleanupStagedReferenceFiles([userTextOutcome.stagedFileURL])

        let userImageOutcome = try await userCopyGuard.executeReferenceImagePasteTransaction(
            imagePath: refURL.path,
            skipIdleWait: true,
            maxPreemptionRetries: 2,
            mountPollTimeoutSeconds: 0.06,
            mountPollIntervalSeconds: 0.02,
            triggerPaste: { _ in
                userCopyMock.simulateGeminiCopyImage(otherUserPNG)
                return true
            },
            hasMountedOrUploading: { false }
        )
        #expect(userImageOutcome.clipboardRestored == false)
        #expect(userImageOutcome.preemptionRetries == 0)
        #expect(userCopyMock.state.withLock { $0.restoreCalls } == 0)
        #expect(
            userCopyMock.state.withLock { $0.items.first?.typesAndData.first?.data } == otherUserPNG
        )
        ImageTranscoder.cleanupStagedReferenceFiles([userImageOutcome.stagedFileURL])

        let backoffMock = MockPasteboardAccess(initialItems: [initialUserItem])
        let backoffGuard = ClipboardGuard(
            pasteboard: backoffMock,
            idleThresholdSeconds: 0,
            maxIdleBackoffSeconds: 0,
            harvestBreathingGapSeconds: 0,
            stagingDirectory: stageDir,
            sleepFn: { sec in
                if abs(sec - 0.18) < 0.001 {
                    backoffMock.simulateExternalCopy(text: "copied-during-backoff")
                }
            }
        )
        let backoffOutcome = try await backoffGuard.executeReferenceImagePasteTransaction(
            imagePath: refURL.path,
            skipIdleWait: true,
            maxPreemptionRetries: 2,
            preemptionBackoffSeconds: 0.18,
            mountPollTimeoutSeconds: 0.05,
            mountPollIntervalSeconds: 0.02,
            triggerPaste: { attempt in
                #expect(attempt == 0)
                backoffMock.simulateSameOriginEchoStrippingTransientMarkers()
                return true
            },
            hasMountedOrUploading: { false }
        )
        #expect(backoffOutcome.clipboardRestored == false)
        #expect(backoffOutcome.attemptsExecuted == 1)
        #expect(backoffMock.state.withLock { $0.restoreCalls } == 0)
        #expect(
            backoffMock.state.withLock { $0.items.first?.typesAndData.first?.data }
                == Data("copied-during-backoff".utf8)
        )
        ImageTranscoder.cleanupStagedReferenceFiles([backoffOutcome.stagedFileURL])

        // 3. P1-6: SystemPasteboardAccess invokes prepareForNewContents(with: [.currentHostOnly]).
        #expect(SystemPasteboardAccess.stagedContentsOptions == [.currentHostOnly])
        let isolatedPB = NSPasteboard.withUniqueName()
        defer { isolatedPB.releaseGlobally() }
        let recordedOptions = OSAllocatedUnfairLock<[NSPasteboard.ContentsOptions]>(
            initialState: []
        )
        let syntheticCount = OSAllocatedUnfairLock<Int>(initialState: 100)
        var capturedTransientItem: NSPasteboardItem?
        var capturedURLObject: NSURL?
        let sysAccess = SystemPasteboardAccess(
            pasteboard: isolatedPB,
            prepareContentsFn: { pb, opts in
                recordedOptions.withLock { $0.append(opts) }
                let live = pb.prepareForNewContents(with: opts)
                if live != 0 { return live }
                return syntheticCount.withLock { c -> Int in
                    c += 1
                    return c
                }
            },
            writeObjectsFn: { pb, objs in
                if let item = objs.first as? NSPasteboardItem {
                    capturedTransientItem = item
                } else if let nsURL = objs.first as? NSURL {
                    capturedURLObject = nsURL
                }
                return pb.writeObjects(objs)
            }
        )
        let countBefore = sysAccess.changeCount
        let countAfterImg = sysAccess.writeTransientReferenceImage(
            data: otherUserPNG,
            imageUTI: UTType.png.identifier,
            fileURL: refURL
        )
        #expect(countAfterImg > countBefore)
        let liveItem = try #require(capturedTransientItem)
        for marker in SystemPasteboardAccess.transientPasteboardTypes {
            #expect(liveItem.types.contains(NSPasteboard.PasteboardType(marker)))
        }
        #expect(liveItem.data(forType: .png) == otherUserPNG)
        #expect(liveItem.data(forType: .fileURL) == refURL.standardizedFileURL.dataRepresentation)
        let countAfterURL = sysAccess.writeFileURL(refURL)
        #expect(countAfterURL > countAfterImg)
        #expect((capturedURLObject as URL?) == refURL)
        #expect(recordedOptions.withLock { $0 } == [[.currentHostOnly], [.currentHostOnly]])

        // 4. P2-2: resolveWindowModalAttribution throws DriverError.windowBlockedByModal
        //    and executeReadWithTransientReconnect fast-fails without 3x reconnect retries.
        let foreignApprovalSheet = AXNode(
            role: "AXSheet",
            children: [
                AXNode(role: "AXStaticText", value: "Allow command execution?"),
                AXNode(role: "AXButton", title: "Allow", enabled: true),
                AXNode(role: "AXButton", title: "Deny", enabled: true),
            ]
        )
        do {
            _ = try GeminiDriver.resolveWindowModalAttribution(
                modalSnapshots: [foreignApprovalSheet],
                targetConversationId: "c_target",
                selectedSidebarConversationId: "c_other"
            )
            Issue.record("Expected DriverError.windowBlockedByModal")
        } catch DriverError.windowBlockedByModal(let msg) {
            #expect(msg.contains("blocked by an open modal dialog for another conversation"))
        }

        let readAttempts = OSAllocatedUnfairLock<Int>(initialState: 0)
        do {
            _ = try await GeminiDriver.executeReadWithTransientReconnect(
                backoffNanoseconds: [0, 0, 0],
                operation: {
                    readAttempts.withLock { $0 += 1 }
                    throw DriverError.windowBlockedByModal(
                        "Gemini.app window is blocked by an open modal dialog."
                    )
                }
            )
            Issue.record("Expected windowBlockedByModal fast rethrow")
        } catch DriverError.windowBlockedByModal {
            #expect(readAttempts.withLock { $0 } == 1)
        }

        // 5. Item 5: dismissUnexpectedModals inspects full AXSheet tree so delete confirmation sheets
        //    (whose shallow node lacks children) are NEVER blindly cancelled, while OAuth sheets are.
        let shallowSheetOnly = AXNode(role: "AXSheet")
        let fullDeleteSheet = AXNode(
            role: "AXSheet",
            children: [
                AXNode(role: "AXStaticText", value: "删除此对话？"),
                AXNode(role: "AXButton", title: "取消", enabled: true),
                AXNode(role: "AXButton", title: "删除", enabled: true),
            ]
        )
        let unexpectedOAuthSheet = AXNode(
            role: "AXSheet",
            children: [
                AXNode(role: "AXStaticText", value: "Connect Google Workspace to continue"),
                AXNode(role: "AXButton", title: "Cancel", enabled: true),
            ]
        )
        #expect(GeminiSelectors.isSidebarDeleteConfirmationModal(shallowSheetOnly) == false)
        #expect(GeminiSelectors.isSidebarDeleteConfirmationModal(fullDeleteSheet) == true)

        let dismissedModals = OSAllocatedUnfairLock<[Int]>(initialState: [])
        let onlyDeleteResult = await GeminiDriver.dismissUnexpectedModals(
            candidates: [(id: 1, tree: fullDeleteSheet)],
            isDeleteConfirmationModal: {
                GeminiSelectors.isSidebarDeleteConfirmationModal($0.tree)
            },
            dismissModal: { pair in dismissedModals.withLock { $0.append(pair.id) } }
        )
        #expect(onlyDeleteResult == false)
        #expect(dismissedModals.withLock { $0 }.isEmpty)

        let mixedResult = await GeminiDriver.dismissUnexpectedModals(
            candidates: [(id: 1, tree: fullDeleteSheet), (id: 2, tree: unexpectedOAuthSheet)],
            isDeleteConfirmationModal: {
                GeminiSelectors.isSidebarDeleteConfirmationModal($0.tree)
            },
            dismissModal: { pair in dismissedModals.withLock { $0.append(pair.id) } }
        )
        #expect(mixedResult == true)
        #expect(dismissedModals.withLock { $0 } == [2])
    }
}
