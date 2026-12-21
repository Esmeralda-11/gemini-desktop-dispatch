import Foundation
import Testing

@testable import GDDCore

@Suite("v5.8.2 Batch 1 Core Safety: UTF-8 Boundary Patch Truncation & Sidebar GC 7-Day Saved File Guard")
struct V582Batch1CoreSafetyTests {
    @Test("formatUTF8SafeReviewPatch preserves multibyte CJK/Emoji boundaries at 40KB and prepends changedFiles")
    func utf8BoundarySafeTruncationAt40KBWithChangedFilesBanner() {
        let changedFiles = [
            "Sources/GDDCore/SlotRunCoordinator.swift",
            "Sources/GeminiAX/ClipboardGuard.swift",
        ]

        // 1. Patches <= 40,000 bytes pass through untouched without a truncation banner.
        let smallPatch = Data("diff --git a/Foo.swift b/Foo.swift\n+let ok = 1\n".utf8)
        let smallOut = ExecutionPipeline.formatUTF8SafeReviewPatch(
            smallPatch, changedFiles: changedFiles, maxBytes: 40_000
        )
        #expect(!smallOut.contains("[TRUNCATED:"))
        #expect(smallOut.contains("+let ok = 1"))

        // 2. 3-byte CJK character ('中' = E4 B8 AD) straddling byte 40,000 (starts at offset 39,998 or 39,999).
        for prefixASCIIBytes in [39_998, 39_999] {
            var cjkPatch = Data(repeating: UInt8(ascii: "a"), count: prefixASCIIBytes)
            cjkPatch.append(Data("中文补丁尾部内容超过四万字节".utf8))
            #expect(cjkPatch.count > 40_000)

            let slice = ExecutionPipeline.utf8BoundarySafePrefix(of: cjkPatch, maxBytes: 40_000)
            #expect(slice.count == prefixASCIIBytes)
            #expect(String(data: slice, encoding: .utf8) != nil)

            let formatted = ExecutionPipeline.formatUTF8SafeReviewPatch(
                cjkPatch, changedFiles: changedFiles, maxBytes: 40_000
            )
            #expect(!formatted.contains("\u{FFFD}"))
            #expect(
                formatted.contains(
                    "[TRUNCATED: original \(cjkPatch.count) bytes, showing first \(prefixASCIIBytes) UTF-8-safe bytes]"
                )
            )
            #expect(
                formatted.contains(
                    "Changed files (2): Sources/GDDCore/SlotRunCoordinator.swift, "
                        + "Sources/GeminiAX/ClipboardGuard.swift"
                )
            )
        }

        // 3. 4-byte Emoji ('🚀' = F0 9F 9A 80) straddling byte 40,000 across all 3 mid-character cut offsets.
        for prefixASCIIBytes in [39_997, 39_998, 39_999] {
            var emojiPatch = Data(repeating: UInt8(ascii: "x"), count: prefixASCIIBytes)
            emojiPatch.append(Data("🚀🔥🧩trailing-diff-lines".utf8))
            #expect(emojiPatch.count > 40_000)

            let slice = ExecutionPipeline.utf8BoundarySafePrefix(of: emojiPatch, maxBytes: 40_000)
            #expect(slice.count == prefixASCIIBytes)
            #expect(String(data: slice, encoding: .utf8) != nil)

            let formatted = ExecutionPipeline.formatUTF8SafeReviewPatch(
                emojiPatch, changedFiles: changedFiles, maxBytes: 40_000
            )
            #expect(!formatted.contains("\u{FFFD}"))
            let expectedBanner =
                "[TRUNCATED: original \(emojiPatch.count) bytes, showing first \(prefixASCIIBytes) UTF-8-safe bytes]"
            #expect(formatted.contains(expectedBanner))
        }
    }

    @Test(
        "SidebarGCPlanner protects missing or empty savedTo within 7d grace and releases past 7d or includeImages"
    )
    func sidebarGCSavedImageSevenDayFilePresenceGuard() throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent(
            "gdd-gc-img-guard-\(UUID().uuidString)", isDirectory: true
        )
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let missingPath = tmpDir.appendingPathComponent("missing.png").path
        let emptyFileURL = tmpDir.appendingPathComponent("empty.png")
        try Data().write(to: emptyFileURL)
        let validFileURL = tmpDir.appendingPathComponent("valid.png")
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: validFileURL)

        #expect(SidebarGCPlanner.defaultIsSavedImageFilePresentAndNonEmpty(missingPath) == false)
        #expect(SidebarGCPlanner.defaultIsSavedImageFilePresentAndNonEmpty(emptyFileURL.path) == false)
        #expect(SidebarGCPlanner.defaultIsSavedImageFilePresentAndNonEmpty(validFileURL.path) == true)

        let now: Double = 2_000_000_000
        let zeroKeepConfig = SidebarGCConfig(
            enabled: true,
            askKeepCount: 0,
            askGraceSeconds: 60,
            imageMinKeepCount: 0,
            imageGraceSeconds: 600,
            failedSlotGraceSeconds: 1800
        )

        func makeImageRun(id: String, convId: String, ageSeconds: Double, savedTo: String?) -> RunRecord {
            let ts = now - ageSeconds
            return RunRecord(
                runId: id,
                conversationId: convId,
                mode: .ask,
                strategy: .askImage,
                model: "hydrogen",
                status: .done,
                deliveryState: .delivered,
                savedTo: savedTo,
                createdAt: ts,
                updatedAt: ts,
                imageGenerated: true
            )
        }

        // 1. Within 7-day grace (e.g. 2 hours old), default GC protects missing and 0-byte savedTo files,
        //    while allowing cleanup of verified non-empty savedTo files (when past imageGraceSeconds & keepCount).
        let withinGraceRuns = [
            makeImageRun(id: "r_missing", convId: "c_img_missing", ageSeconds: 7_200, savedTo: missingPath),
            makeImageRun(id: "r_empty", convId: "c_img_empty", ageSeconds: 7_200, savedTo: emptyFileURL.path),
            makeImageRun(id: "r_valid", convId: "c_img_valid", ageSeconds: 7_200, savedTo: validFileURL.path),
        ]
        let defaultPlan = SidebarGCPlanner.selectCandidates(
            runs: withinGraceRuns,
            now: now,
            config: zeroKeepConfig,
            request: SidebarGCRequest()
        )
        #expect(defaultPlan.candidates.map(\.conversationId) == ["c_img_valid"])
        #expect(defaultPlan.protectedCounts.protectedImages == 2)

        // 2. Past 7-day grace (>= 7 * 86_400s), moved/deleted `savedTo` files are released so temporary paths
        //    never become permanent zombie conversations, while `savedTo == nil` remains protected.
        let eightDays: Double = 8 * 86_400
        let expiredGraceRuns = [
            makeImageRun(id: "r_old_moved", convId: "c_old_moved", ageSeconds: eightDays, savedTo: missingPath),
            makeImageRun(id: "r_old_empty", convId: "c_old_empty", ageSeconds: eightDays, savedTo: emptyFileURL.path),
            makeImageRun(id: "r_old_unsaved", convId: "c_old_unsaved", ageSeconds: eightDays, savedTo: nil),
        ]
        let expiredPlan = SidebarGCPlanner.selectCandidates(
            runs: expiredGraceRuns,
            now: now,
            config: zeroKeepConfig,
            request: SidebarGCRequest()
        )
        #expect(Set(expiredPlan.candidates.map(\.conversationId)) == ["c_old_moved", "c_old_empty"])
        #expect(expiredPlan.protectedCounts.protectedImages == 1)

        // 3. Explicit `--include-images` within 7 days releases non-empty `savedTo` paths even if moved on disk,
        //    while still protecting genuinely unsaved (`savedTo == nil`) generated images.
        let includeImagesRuns = [
            makeImageRun(id: "r_inc_moved", convId: "c_inc_moved", ageSeconds: 3_600, savedTo: missingPath),
            makeImageRun(id: "r_inc_unsaved", convId: "c_inc_unsaved", ageSeconds: 3_600, savedTo: nil),
        ]
        let includePlan = SidebarGCPlanner.selectCandidates(
            runs: includeImagesRuns,
            now: now,
            config: zeroKeepConfig,
            request: SidebarGCRequest(includeImages: true)
        )
        #expect(includePlan.candidates.map(\.conversationId) == ["c_inc_moved"])
        #expect(includePlan.protectedCounts.protectedImages == 1)
    }
}
