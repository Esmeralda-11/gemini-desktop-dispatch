import ApplicationServices
import CoreGraphics
import Foundation
import GDDCore
@testable import GeminiAX
import ImageIO
import os
import Testing
import UniformTypeIdentifiers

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
                    items: kept, totalBytes: total, truncated: truncated, hadSkippedLargeOrPromised: hadSkipped)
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
        func writePNGData(_ data: Data) -> Int {
            state.withLock { s in
                s.count += 1
                s.writeCalls += 1
                s.items = [PasteboardItemSnapshot(typesAndData: [("public.png", data)])]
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

    @Test("ClipboardGuard upload restores untouched clipboard and aborts restore on user changeCount conflict")
    func clipboardUploadRestoreAndConflictGuard() async throws {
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
            sleepFn: { _ in }
        )

        // 1. Mixed clipboard with oversized blob (> maxSnapshotBytes) + plain-text fallback MUST abort without
        //    clearing/overwriting the user's clipboard (P0-1 blind-review protection!).
        do {
            _ = try await guardActor.withUploadPNGData(Data([0x89, 0x50, 0x4E, 0x47])) {}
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
        let restored1 = try await guardActor.withUploadPNGData(Data([0x89, 0x50, 0x4E, 0x47])) {
            #expect(mock.readImageData() == Data([0x89, 0x50, 0x4E, 0x47]))
        }
        #expect(restored1 == true)
        let stateAfter1 = mock.state.withLock { $0 }
        #expect(stateAfter1.restoreCalls == 1)
        #expect(stateAfter1.lastRestored?.truncated == false)
        #expect(stateAfter1.lastRestored?.items.first?.typesAndData.map(\.type) == ["public.utf8-plain-text"])

        // 2. User copies new content while paste runs -> changeCount mismatch MUST abort restore!
        let restored2 = try await guardActor.withUploadPNGData(Data([0x89, 0x50, 0x4E, 0x47])) {
            mock.simulateExternalCopy(text: "fresh-user-clipboard")
        }
        #expect(restored2 == false)
        let stateAfter2 = mock.state.withLock { $0 }
        #expect(stateAfter2.restoreCalls == 1)
        #expect(
            stateAfter2.items.first?.typesAndData.first?.data == Data("fresh-user-clipboard".utf8)
        )
    }

    @Test("ClipboardGuard prepareReferencePNG downscales >1536px and never upscales smaller images")
    func referenceImageDownscaleAndNoUpscale() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("gdd-cg-ref-\(UUID().uuidString)")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let largeURL = root.appendingPathComponent("large.png")
        try makeSolidPNGData(width: 2400, height: 1600).write(to: largeURL)
        let scaledData = try ClipboardGuard.prepareReferencePNG(atPath: largeURL.path, maxLongEdge: 1536)
        let scaledSource = try #require(CGImageSourceCreateWithData(scaledData as CFData, nil))
        let scaledImage = try #require(CGImageSourceCreateImageAtIndex(scaledSource, 0, nil))
        #expect(max(scaledImage.width, scaledImage.height) == 1536)
        #expect(min(scaledImage.width, scaledImage.height) == 1024)

        let smallURL = root.appendingPathComponent("small.png")
        try makeSolidPNGData(width: 800, height: 600).write(to: smallURL)
        let smallData = try ClipboardGuard.prepareReferencePNG(atPath: smallURL.path, maxLongEdge: 1536)
        let smallSource = try #require(CGImageSourceCreateWithData(smallData as CFData, nil))
        let smallImage = try #require(CGImageSourceCreateImageAtIndex(smallSource, 0, nil))
        #expect(smallImage.width == 800)
        #expect(smallImage.height == 600)
    }

    @Test("ClipboardGuard extractImageToFile rejects <1024px thumbnail, saves atomically, and backs off on HID")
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

    @Test("extractTurnState recognizes image-only completion and isolates P4 multi-turn duplicate card IDs")
    func imageOnlyCompletionAndP4MultiTurnIsolation() {
        let imageOnlyTurn = AXNode(
            role: "AXGroup",
            children: [
                AXNode(role: "AXRow", children: [
                    AXNode(role: "AXHeading", description: "Draw a warm watercolor cat")
                ]),
                AXNode(role: "AXRow", children: [
                    AXNode(role: "AXButton", identifier: "tab_stop_rich_image_card_0", description: "Generated image"),
                    AXNode(role: "AXButton", identifier: "copy-button", description: "Copy response", enabled: true),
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
                AXNode(role: "AXRow", children: [
                    AXNode(role: "AXHeading", description: "Turn 1 draw cat")
                ]),
                AXNode(role: "AXRow", children: [
                    AXNode(role: "AXButton", identifier: "tab_stop_rich_image_card_0"),
                    AXNode(role: "AXButton", identifier: "copy-button", description: "Copy response"),
                ]),
                AXNode(role: "AXRow", children: [
                    AXNode(role: "AXHeading", description: "Turn 2 draw blocked subject")
                ]),
                AXNode(role: "AXRow", children: [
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
        #expect(state2 == .done(markdown: "I cannot generate that image.", steps: [], imageCardCount: 0))
        #expect(GeminiSelectors.countAllImageCards(in: turn2TextOnly) == 1)
        #expect(GeminiSelectors.countTrailingTurnImageCards(in: turn2TextOnly) == 0)

        // P4: Turn 2 also generates an image with the same ID tab_stop_rich_image_card_0 -> total=2, trailing=1.
        let turn2NewImage = AXNode(
            role: "AXGroup",
            children: [
                AXNode(role: "AXRow", children: [
                    AXNode(role: "AXHeading", description: "Turn 1 draw cat")
                ]),
                AXNode(role: "AXRow", children: [
                    AXNode(role: "AXButton", identifier: "tab_stop_rich_image_card_0"),
                    AXNode(role: "AXButton", identifier: "copy-button", description: "Copy response"),
                ]),
                AXNode(role: "AXRow", children: [
                    AXNode(role: "AXHeading", description: "Turn 2 make background warmer")
                ]),
                AXNode(role: "AXRow", children: [
                    AXNode(role: "AXButton", identifier: "tab_stop_rich_image_card_0"),
                    AXNode(role: "AXButton", identifier: "copy-button", description: "Copy response"),
                ]),
            ]
        )
        #expect(GeminiSelectors.countAllImageCards(in: turn2NewImage) == 2)
        #expect(GeminiSelectors.countTrailingTurnImageCards(in: turn2NewImage) == 1)
    }

    @Test("Localized EN/ZH image generation controls, aspect ratios, attachment counts, and upload spinner")
    func localizedImageControlsAndAttachments() {
        #expect(GeminiSelectors.isToolsMenuButton(AXNode(role: "AXButton", description: "附加", enabled: true)))
        #expect(GeminiSelectors.isToolsMenuButton(AXNode(role: "AXButton", description: "Tools", enabled: true)))
        #expect(GeminiSelectors.isToolsMenuButton(
            AXNode(role: "AXButton", description: "添加文件和工具，快捷键", enabled: true)))
        #expect(GeminiSelectors.isToolsMenuButton(
            AXNode(role: "AXButton", description: "Add files and tools", enabled: true)))
        #expect(GeminiSelectors.isGenerateImageMenuItem(AXNode(role: "AXMenuItem", title: "生成图片", enabled: true)))
        let createItem = AXNode(role: "AXMenuItem", title: "Create image", enabled: true)
        #expect(GeminiSelectors.isGenerateImageMenuItem(createItem))
        // Welcome-screen recommendation card MUST NOT be mistaken for an active chip.
        #expect(!GeminiSelectors.isGenerateImageActiveChip(AXNode(role: "AXButton", description: "生成图片")))
        #expect(!GeminiSelectors.isGenerateImageActiveChip(AXNode(role: "AXStaticText", value: "生成图片")))
        #expect(!GeminiSelectors.isGenerateImageActiveChip(AXNode(role: "AXGroup", description: "Create image")))
        #expect(GeminiSelectors.isGenerateImageActiveChip(AXNode(role: "AXButton", description: "取消选择生成图片")))
        #expect(GeminiSelectors.isGenerateImageActiveChip(
            AXNode(role: "AXButton", identifier: "image_gen_chip", description: "生成图片")))
        #expect(GeminiSelectors.isGenerateImageActiveChip(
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

        #expect(GeminiSelectors.isCopyImageMenuItem(AXNode(role: "AXMenuItem", title: "复制图片", enabled: true)))
        #expect(GeminiSelectors.isCopyImageMenuItem(AXNode(role: "AXMenuItem", title: "Copy image", enabled: true)))
        #expect(GeminiSelectors.isPasteMenuItem(AXNode(role: "AXMenuItem", title: "粘贴", enabled: true)))
        #expect(GeminiSelectors.isPasteMenuItem(AXNode(role: "AXMenuItem", title: "Paste", enabled: true)))

        // Composer with 1 attached folder chip ("slot-1") + 2 reference image attachments + upload spinner.
        let composerPane = AXNode(
            role: "AXGroup",
            children: [
                AXNode(role: "AXButton", description: "移除", enabled: true),
                AXNode(role: "AXButton", description: "slot-1", enabled: true),
                AXNode(role: "AXButton", identifier: "remove_attachment_1", description: "移除附件", enabled: true),
                AXNode(role: "AXButton", identifier: "remove_attachment_2", description: "Remove", enabled: true),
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

    @Test("ClipboardGuard enforces non-reentrant FIFO mutex, rejects webp/symlink, and restores on poll failure")
    func clipboardGuardRedTeamMutexWebpSymlinkAndRestore() async throws {
        let fm = FileManager.default
        let root = URL(fileURLWithPath: "/tmp", isDirectory: true)
            .appendingPathComponent("gdd-cg-rt-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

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
            idleTimeProvider: { 2.0 },
            sleepFn: { sec in try await Task.sleep(nanoseconds: UInt64(max(0, sec) * 1_000_000_000)) }
        )

        // 1. Concurrent upload calls MUST serialize strictly (no actor reentrancy).
        let concurrencyState = OSAllocatedUnfairLock<(active: Int, maxActive: Int)>(initialState: (0, 0))
        try await withThrowingTaskGroup(of: Bool.self) { group in
            for _ in 0..<4 {
                group.addTask {
                    try await guardActor.withUploadPNGData(Data([0x89, 0x50, 0x4E, 0x47])) {
                        concurrencyState.withLock { s in
                            s.active += 1
                            s.maxActive = max(s.maxActive, s.active)
                        }
                        try await Task.sleep(nanoseconds: 25_000_000)
                        concurrencyState.withLock { $0.active -= 1 }
                    }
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

    @Test("Round-2 Carbon P1-6 & P2-4/P2-5: welcome anti-spoof, send button label, lock waiter cancel")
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
        #expect(GeminiSelectors.isAspectRatioButton(AXNode(role: "AXButton", title: "方形 (1:1)")) == true)
        #expect(GeminiSelectors.isAspectRatioButton(AXNode(role: "AXButton", title: "生成 16:9 电影感壁纸")) == false)

        // 2. Cancelled waiter in ClipboardGuard.acquireLock() throws promptly without leaking lock.
        let mock = MockPasteboardAccess()
        let guardActor = ClipboardGuard(
            pasteboard: mock,
            idleTimeProvider: { 10.0 },
            sleepFn: { sec in try await Task.sleep(nanoseconds: UInt64(sec * 1_000_000_000)) }
        )
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("gdd-r2-cancel-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let samplePNG = try makeSolidPNGData(width: 64, height: 64)
        let imgFile = root.appendingPathComponent("sample.png")
        try samplePNG.write(to: imgFile)

        let holder = Task {
            try await guardActor.withUploadClipboard(imagePath: imgFile.path) {
                try await Task.sleep(nanoseconds: 250_000_000)
            }
        }
        try await Task.sleep(nanoseconds: 40_000_000)
        let waiter = Task {
            try await guardActor.withUploadClipboard(imagePath: imgFile.path) { }
        }
        try await Task.sleep(nanoseconds: 30_000_000)
        waiter.cancel()
        do {
            _ = try await waiter.value
            Issue.record("Expected cancelled waiter to throw CancellationError")
        } catch is CancellationError {
            // Expected prompt cancellation
        }
        _ = try await holder.value
        // Lock must remain usable after cancelled waiter
        _ = try await guardActor.withUploadClipboard(imagePath: imgFile.path) { }
    }

    @Test("Round-3 P1-R3-1: ClipboardGuard encodes true TIFF magic bytes and blocks non-whitelist formats")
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
                expectedConversationId: nil, hasActiveMessageRows: false, selectedConversationId: "c_personal")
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

    @Test("v5.4 Wave C: ClipboardGuard protects oversized/promised items, trailing-8 window mounts cleanly, and TurnObserver reuses 1 resident thread")
    func waveCClipboardProtectionTrailingWindowAndResidentTurnObserver() async throws {
        // 1. Oversized / promised clipboard item aborts before clearContents() or writePNGData().
        let promisedMock = MockPasteboardAccess(initialItems: [])
        promisedMock.state.withLock { $0.forceHadSkippedLargeOrPromised = true }
        let idleWaitCalls = OSAllocatedUnfairLock<Int>(initialState: 0)
        let guardActor = ClipboardGuard(
            pasteboard: promisedMock,
            idleThresholdSeconds: 0.5,
            maxIdleBackoffSeconds: 1.0,
            harvestBreathingGapSeconds: 0,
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
            _ = try await guardActor.withUploadPNGData(Data([0x89, 0x50, 0x4E, 0x47]), skipIdleWait: true) {}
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
                AXNode(role: "AXRow", children: [AXNode(role: "AXHeading", description: "Turn 19 question")]),
                AXNode(role: "AXRow", children: [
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
                AXNode(role: "AXRow", children: [AXNode(role: "AXHeading", description: "Turn 19 question")]),
                AXNode(role: "AXRow", children: [
                    AXNode(role: "AXStaticText", value: "Turn 19 answer"),
                    AXNode(role: "AXButton", identifier: "copy-button", description: "Copy response"),
                ]),
                AXNode(role: "AXRow", children: [AXNode(role: "AXHeading", description: "Turn 20 follow up")]),
                AXNode(role: "AXRow", children: [AXNode(role: "AXStaticText", value: "Turn 20 streaming...")]),
            ]
        )
        #expect(GeminiSelectors.hasFollowupTurnMounted(in: afterWindow, gate: gate) == true)
        let slicedRange = GeminiSelectors.sliceTrailingAssistantRowIndices(
            in: afterWindow.children ?? [], expectedPromptPrefix: "Turn 20")
        #expect(slicedRange == 3..<4)

        // 3. TurnObserver reuses a single resident CFRunLoop thread across multiple sequential waits and handles cancellation.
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

    @Test("v5.4 blind-review R-03 & R-07: repeated heading followup mounts via lastUserRowIndex and any GeminiDriving dispatches withBatchFocusScope dynamically")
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
                AXNode(role: "AXRow", children: [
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
                AXNode(role: "AXRow", children: [AXNode(role: "AXStaticText", value: "Next turn streaming...")]),
            ]
        )
        #expect(GeminiSelectors.hasFollowupTurnMounted(in: afterRepeat, gate: repeatGate) == true)

        // 2. R-03: Protocol requirement `withBatchFocusScope` dispatches dynamically through `any GeminiDriving`.
        actor BatchFocusSpyDriver: GeminiDriving {
            var scopeCount = 0
            func doctor(includeModels: Bool, includeFolders: Bool) async -> DoctorReport {
                DoctorReport(ok: true, appInstalled: true, appRunning: true, axTrusted: true, focusPreserved: true)
            }
            func submit(_ request: SubmitRequest) async throws -> SubmitResult {
                SubmitResult(
                    conversation: ConversationRef(id: "c_spy"),
                    appliedModel: request.model, appliedLevel: request.level, appliedMode: request.mode)
            }
            func read(_ conversation: ConversationRef) async throws -> TurnState {
                .done(markdown: "ok", steps: [])
            }
            func withBatchFocusScope<T: Sendable>(_ body: @Sendable () async throws -> T) async throws -> T {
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
}
