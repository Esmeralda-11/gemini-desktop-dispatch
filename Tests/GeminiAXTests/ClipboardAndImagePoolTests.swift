@preconcurrency import AppKit
@preconcurrency import ApplicationServices
import CoreGraphics
import Foundation
import GDDCore
import ImageIO
import Testing
import UniformTypeIdentifiers
import os

@testable import GeminiAX


private final class Batch2MockPasteboard: PasteboardAccessing, @unchecked Sendable {
    struct State {
        var count: Int = 50
        var items: [PasteboardItemSnapshot]
        var lastNonce: String?
        var restoreCalls: Int = 0
        var transientWrites: Int = 0
    }

    let state: OSAllocatedUnfairLock<State>

    init(initialItems: [PasteboardItemSnapshot]) {
        self.state = OSAllocatedUnfairLock(initialState: State(items: initialItems))
    }

    var changeCount: Int { state.withLock { $0.count } }

    func snapshotItems(maxTotalBytes: Int) -> PasteboardSnapshot {
        _ = maxTotalBytes
        return state.withLock { s in
            let bytes = s.items.reduce(0) { acc, item in
                acc + item.typesAndData.reduce(0) { $0 + $1.data.count }
            }
            return PasteboardSnapshot(items: s.items, totalBytes: bytes)
        }
    }

    @discardableResult
    func clearContents() -> Int {
        state.withLock { s in
            s.count += 1
            s.items = []
            return s.count
        }
    }

    @discardableResult
    func writeFileURL(_ url: URL) -> Int {
        state.withLock { s in
            s.count += 1
            s.items = [PasteboardItemSnapshot(typesAndData: [("public.file-url", url.dataRepresentation)])]
            return s.count
        }
    }

    @discardableResult
    func writeTransientReferenceImage(data: Data, imageUTI: String, fileURL: URL, nonce: String) -> Int {
        state.withLock { s in
            s.count += 1
            s.transientWrites += 1
            s.lastNonce = nonce
            var pairs: [(type: String, data: Data)] = []
            for marker in SystemPasteboardAccess.transientPasteboardTypes {
                pairs.append((marker, Data()))
            }
            pairs.append((SystemPasteboardAccess.stagedPasteNonceType, Data(nonce.utf8)))
            pairs.append((imageUTI, data))
            pairs.append(("public.file-url", fileURL.standardizedFileURL.dataRepresentation))
            s.items = [PasteboardItemSnapshot(typesAndData: pairs)]
            return s.count
        }
    }

    func readImageData() -> Data? { nil }

    @discardableResult
    func restore(_ snapshot: PasteboardSnapshot) -> Bool {
        state.withLock { s in
            s.count += 1
            s.restoreCalls += 1
            s.items = snapshot.items
            return true
        }
    }

    func simulateRemoteEcho(keepNonce: Bool) {
        state.withLock { s in
            guard let cur = s.items.first else { return }
            s.count += 1
            let filtered = cur.typesAndData.filter { pair in
                if SystemPasteboardAccess.transientPasteboardTypes.contains(pair.type) {
                    return false
                }
                if !keepNonce && pair.type == SystemPasteboardAccess.stagedPasteNonceType {
                    return false
                }
                return true
            }
            s.items = [PasteboardItemSnapshot(typesAndData: filtered)]
        }
    }

    func simulateHumanCopy(_ text: String) {
        state.withLock { s in
            s.count += 1
            s.items = [PasteboardItemSnapshot(typesAndData: [("public.utf8-plain-text", Data(text.utf8))])]
        }
    }
}

@Suite("v5.8.2 Batch 2 AX Regressions: Sidebar 250-Row & 2FA, Image/Ratio/Escape/Approval & Stage-Gated Paste")
struct V582Batch2AXTests {
    private func writeTinyPNG(at url: URL) throws {
        let cs = CGColorSpaceCreateDeviceRGB()
        let ctx = try #require(
            CGContext(
                data: nil, width: 24, height: 24, bitsPerComponent: 8, bytesPerRow: 96,
                space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )
        )
        ctx.setFillColor(red: 0.2, green: 0.5, blue: 0.8, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: 24, height: 24))
        let img = try #require(ctx.makeImage())
        let buf = NSMutableData()
        let dest = try #require(CGImageDestinationCreateWithData(buf, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, img, nil)
        #expect(CGImageDestinationFinalize(dest))
        try (buf as Data).write(to: url, options: .atomic)
    }

    @Test("Sidebar >50 rows extraction, zero-selection 2FA fingerprint confirmation, and persistent temp-chat immunity")
    func sidebarOverFiftyRowsZeroSelectionTwoFactorAndTempChatTightening() async throws {
        // 1. >50 rows (106 & 240 rows) extraction without truncation.
        #expect(GeminiDriver.sidebarOutlineRowLimit == 250)
        let rows106 = (1...106).map { idx in
            AXNode(
                role: "AXRow",
                selected: idx == 92,
                children: [
                    AXNode(
                        role: "AXCell",
                        children: [
                            AXNode(
                                role: "AXButton",
                                identifier: "sidebar.conversation.c_conv_\(idx)",
                                description: "Session \(idx)"
                            )
                        ]
                    )
                ]
            )
        }
        let extracted106 = GeminiSelectors.extractSidebarConversations(
            from: AXNode(role: kAXOutlineRole, children: rows106)
        )
        #expect(extracted106.count == 106)
        #expect(extracted106.first(where: { $0.id == "c_conv_92" })?.selected == true)
        #expect(extracted106.last?.id == "c_conv_106")

        // 2. Persistent conversation with "临时对话" in title or message prose is NEVER misclassified as Temporary Chat.
        let persistentWithTempProse = AXNode(
            role: "AXGroup",
            children: [
                AXNode(
                    role: "AXRow",
                    children: [
                        AXNode(role: "AXHeading", title: "修复临时对话误判与侧边栏死循环"),
                        AXNode(
                            role: "AXStaticText",
                            value: "绝不能因持久会话标题或消息正文出现“临时对话”或 Temporary Chat 而误判。"
                        ),
                    ]
                ),
                AXNode(role: "AXTextArea", description: "向 Gemini 输入提示"),
            ]
        )
        #expect(GeminiSelectors.isUserOpenedTemporaryChatView(in: persistentWithTempProse) == false)
        #expect(
            GeminiSelectors.isUserOpenedTemporaryChatView(
                in: persistentWithTempProse,
                selectedSidebarConversationId: "c_conv_92"
            ) == false
        )

        // Genuine temporary chat views (active exit button or empty-state banner without selected c_*) ARE detected.
        let activeExitTempChat = AXNode(
            role: "AXGroup",
            children: [AXNode(role: "AXButton", identifier: "tempChat_button", title: "临时对话", selected: true)]
        )
        #expect(
            GeminiSelectors.isUserOpenedTemporaryChatView(
                in: activeExitTempChat,
                selectedSidebarConversationId: "c_conv_92"
            ) == true
        )
        let emptyTempBanner = AXNode(
            role: "AXGroup",
            children: [AXNode(role: "AXStaticText", value: "临时对话不会出现在近期对话中")]
        )
        #expect(GeminiSelectors.isUserOpenedTemporaryChatView(in: emptyTempBanner) == true)
        #expect(
            GeminiSelectors.isUserOpenedTemporaryChatView(
                in: emptyTempBanner,
                selectedSidebarConversationId: "c_conv_92"
            ) == false
        )

        // 3. Two-factor right-pane fingerprint confirmation when `selectedRows == []` (`allSatisfy { !$0.selected }`).
        let zeroSelectedConvs = (1...60).map { idx in
            SidebarConversation(
                id: "c_bg_\(idx)", title: "Task \(idx)", selected: false, ready: false, needsAttention: false
            )
        }
        let targetNonce = "b0804ce5-f00b-4cb0-82aa-ed3f63d97954"
        let rightPaneWithNonce = AXNode(
            role: "AXGroup",
            children: [
                AXNode(
                    role: "AXRow",
                    children: [
                        AXNode(
                            role: "AXHeading",
                            value: "运行校验令牌 `run_nonce`: `B0804CE5-F00B-4CB0-82AA-ED3F63D97954`"
                        )
                    ]
                )
            ]
        )
        #expect(
            GeminiSelectors.matchesRightPaneConversationFingerprint(
                in: rightPaneWithNonce,
                runNonce: targetNonce,
                promptPrefix: nil
            ) == true
        )
        #expect(
            GeminiSelectors.matchesRightPaneConversationFingerprint(
                in: rightPaneWithNonce,
                runNonce: "e6edaa9c-e63b-4561-af40-af898b181b72",
                promptPrefix: nil
            ) == false
        )
        // Too-short promptPrefix (<24 chars) without runNonce must reject.
        #expect(
            GeminiSelectors.matchesRightPaneConversationFingerprint(
                in: AXNode(role: "AXGroup", children: [AXNode(role: "AXHeading", value: "short prompt")]),
                runNonce: nil,
                promptPrefix: "short prompt"
            ) == false
        )

        // 3a. Accepted press + 0 selected rows + persistent right pane + matching 2FA fingerprint -> PASSES!
        try await GeminiDriver.verifyAndSelectSidebarConversation(
            convID: "c_bg_58",
            maxVerifyPolls: 2,
            pollIntervalNanoseconds: 0,
            readConversations: { zeroSelectedConvs },
            isRightPanePersistent: { true },
            verifyZeroSelectionRightPaneFingerprint: { true },
            expandSidebar: {},
            pressTargetButton: { true }
        )

        // 3b. If ANY OTHER conversation is selected (`c_bg_12.selected == true`), 2FA fallback MUST NOT fire!
        let otherSelectedConvs: [SidebarConversation] = {
            var copy = zeroSelectedConvs
            copy[11] = SidebarConversation(
                id: "c_bg_12", title: "Other Active", selected: true, ready: false, needsAttention: false
            )
            return copy
        }()
        await #expect(throws: DriverError.self) {
            try await GeminiDriver.verifyAndSelectSidebarConversation(
                convID: "c_bg_58",
                maxVerifyPolls: 2,
                pollIntervalNanoseconds: 0,
                readConversations: { otherSelectedConvs },
                isRightPanePersistent: { true },
                verifyZeroSelectionRightPaneFingerprint: { true },
                expandSidebar: {},
                pressTargetButton: { true }
            )
        }

        // 3c. Missing/mismatched fingerprint or temporary-chat right pane with 0 selected rows -> REJECTS!
        await #expect(throws: DriverError.self) {
            try await GeminiDriver.verifyAndSelectSidebarConversation(
                convID: "c_bg_58",
                maxVerifyPolls: 2,
                pollIntervalNanoseconds: 0,
                readConversations: { zeroSelectedConvs },
                isRightPanePersistent: { true },
                verifyZeroSelectionRightPaneFingerprint: { false },
                expandSidebar: {},
                pressTargetButton: { true }
            )
        }
        await #expect(throws: DriverError.self) {
            try await GeminiDriver.verifyAndSelectSidebarConversation(
                convID: "c_bg_58",
                maxVerifyPolls: 2,
                pollIntervalNanoseconds: 0,
                readConversations: { zeroSelectedConvs },
                isRightPanePersistent: { false },
                verifyZeroSelectionRightPaneFingerprint: { true },
                expandSidebar: {},
                pressTargetButton: { true }
            )
        }

        // 3d. Unaccepted press (`pressTargetButton` returns false) -> throws `conversationNotFound`.
        do {
            try await GeminiDriver.verifyAndSelectSidebarConversation(
                convID: "c_bg_58",
                maxVerifyPolls: 1,
                pollIntervalNanoseconds: 0,
                readConversations: { zeroSelectedConvs },
                expandSidebar: {},
                pressTargetButton: { false }
            )
            Issue.record("Expected conversationNotFound when pressTargetButton is not accepted")
        } catch let err as DriverError {
            #expect(err.errorCode == "CONVERSATION_NOT_FOUND")
        }
    }

    @Test("Tools priority, active image-gen protection, aspect-ratio MarkChar, zero-menu no-Escape & compact approval")
    func imageToolsAspectRatioMarkCharZeroMenuEscapeAndStreamingApprovalTightening() async throws {
        // 1. Tier-1 explicit Tools button takes priority over Tier-2 Attach/Add button in composer toolbar.
        let attachFallback = AXNode(role: "AXButton", identifier: "attach_btn", title: "添加")
        let explicitTools = AXNode(role: "AXButton", identifier: "composer_action", title: "添加文件和工具")
        let composerArea = AXNode(
            role: "AXGroup",
            children: [
                AXNode(role: "AXTextArea", description: "问问 Gemini"),
                attachFallback,
                explicitTools,
            ]
        )
        #expect(GeminiSelectors.isExplicitToolsMenuButton(explicitTools) == true)
        #expect(GeminiSelectors.isExplicitToolsMenuButton(attachFallback) == false)
        #expect(GeminiSelectors.isFallbackAttachToolsMenuButton(attachFallback) == true)
        #expect(GeminiSelectors.findPreferredToolsMenuButton(in: composerArea) == explicitTools)

        // Active image-gen conversation signals (selected chip, aspect-ratio button, or image-gen placeholder)
        // cause `driveEnsureGenerateImageToolEnabled` to skip menu activation so it never toggles image mode off.
        let placeholderActivePane = AXNode(
            role: "AXGroup",
            children: [AXNode(role: "AXTextArea", description: "描述你想要生成的图片")]
        )
        #expect(GeminiSelectors.hasActiveGenerateImageChip(in: placeholderActivePane) == true)
        let menuCalls = OSAllocatedUnfairLock<Int>(initialState: 0)
        try await GeminiDriver.driveEnsureGenerateImageToolEnabled(
            isChipAlreadyActive: { GeminiSelectors.hasActiveGenerateImageChip(in: placeholderActivePane) },
            activateViaToolsPopupMenu: { menuCalls.withLock { $0 += 1 } },
            awaitChipActive: { true }
        )
        #expect(menuCalls.withLock { $0 } == 0)

        // 2. `extractAppliedAspectRatio` precedence + `verifyAppliedAspectRatioOrMenuMark` MarkChar check.
        let ratioInChildText = AXNode(
            role: "AXButton",
            title: "宽高比",
            help: "选择画面比例 (默认 1:1)",
            children: [
                AXNode(role: "AXGroup", children: [AXNode(role: "AXStaticText", value: "16:9")])
            ]
        )
        #expect(GeminiSelectors.extractAppliedAspectRatio(from: ratioInChildText) == "16:9")

        let iconOnlyRatioBtn = AXNode(role: "AXButton", title: "宽高比")
        #expect(GeminiSelectors.extractAppliedAspectRatio(from: iconOnlyRatioBtn) == nil)
        #expect(
            await GeminiDriver.verifyAppliedAspectRatioOrMenuMark(
                targetRatio: "16:9",
                readButtonRatio: { GeminiSelectors.extractAppliedAspectRatio(from: iconOnlyRatioBtn) },
                probeMenuItemMarkChar: { "✓" }
            ) == true
        )
        #expect(
            await GeminiDriver.verifyAppliedAspectRatioOrMenuMark(
                targetRatio: "16:9",
                readButtonRatio: { GeminiSelectors.extractAppliedAspectRatio(from: iconOnlyRatioBtn) },
                probeMenuItemMarkChar: { nil }
            ) == false
        )
        #expect(
            await GeminiDriver.verifyAppliedAspectRatioOrMenuMark(
                targetRatio: "16:9",
                readButtonRatio: { GeminiSelectors.extractAppliedAspectRatio(from: iconOnlyRatioBtn) },
                probeMenuItemMarkChar: { "   " }
            ) == false
        )

        // 3. `AXClient.evaluateShouldSendEscapeAfterCancel`: 0 open menus MUST return `false` immediately!
        var cancelInvokedOnZero = false
        #expect(
            AXClient.evaluateShouldSendEscapeAfterCancel(
                initialOpenMenuCount: 0,
                cancelOpenMenus: {
                    cancelInvokedOnZero = true
                    return false
                },
                remainingOpenMenuCount: { 0 },
                allowEscapeFallback: true
            ) == false
        )
        #expect(cancelInvokedOnZero == false)
        #expect(
            AXClient.evaluateShouldSendEscapeAfterCancel(
                initialOpenMenuCount: 1,
                cancelOpenMenus: { true },
                remainingOpenMenuCount: { 0 },
                allowEscapeFallback: true
            ) == false
        )
        #expect(
            AXClient.evaluateShouldSendEscapeAfterCancel(
                initialOpenMenuCount: 1,
                cancelOpenMenus: { false },
                remainingOpenMenuCount: { 1 },
                allowEscapeFallback: true
            ) == true
        )

        // 4. Streaming approval tightening: >600-char Markdown reply with keywords & inline link/button
        //    never false-triggers `.needsApproval`, while compact (`<= 600` chars) card still triggers.
        let longMarkdownBody =
            String(repeating: "代码评审说明：请确认参数边界、继续执行测试、允许本地沙盒命令、上传产物并在浏览器中打开报告。", count: 16)
        #expect(longMarkdownBody.count > 650)
        let streamingLongReplyRow = AXNode(
            role: "AXRow",
            children: [
                AXNode(
                    role: "AXGroup",
                    children: [
                        AXNode(role: "AXStaticText", value: longMarkdownBody),
                        AXNode(role: "AXLink", title: "在浏览器中打开"),
                        AXNode(role: "AXButton", title: "继续", enabled: true),
                    ]
                )
            ]
        )
        #expect(GeminiSelectors.findApprovalInfo(in: [streamingLongReplyRow]) == nil)
        let streamingWindow = AXNode(
            role: "AXGroup",
            children: [
                AXNode(role: "AXButton", identifier: "stop_button", title: "停止回答", enabled: true),
                AXNode(role: "AXRow", children: [AXNode(role: "AXHeading", title: "请审查第二批次代码")]),
                streamingLongReplyRow,
            ]
        )
        #expect(GeminiSelectors.quickTurnProbe(in: streamingWindow) == .generating)

        let compactApprovalRow = AXNode(
            role: "AXRow",
            children: [
                AXNode(
                    role: "AXGroup",
                    children: [
                        AXNode(role: "AXStaticText", value: "Allow Gemini to run this local command?"),
                        AXNode(role: "AXButton", title: "Allow", enabled: true),
                        AXNode(role: "AXButton", title: "Cancel", enabled: true),
                    ]
                )
            ]
        )
        let detectedCard = GeminiSelectors.findApprovalInfo(in: [compactApprovalRow])
        #expect(detectedCard?.buttons == ["Allow"])
    }

    @Test("Clipboard O(1) echo vs human Cmd+C fallback fuse, 1.5s/3.5s mount wait, and stage-gated paste")
    func clipboardO1EchoHumanCopyFuseTwoStageWaitAndStageGatedPaste() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("gdd-v582-b2-clip-\(UUID().uuidString)")
        let stageDir = root.appendingPathComponent("stage", isDirectory: true)
        try fm.createDirectory(at: stageDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let imgURL = root.appendingPathComponent("ref.png")
        try writeTinyPNG(at: imgURL)
        let origItem = PasteboardItemSnapshot(
            typesAndData: [("public.utf8-plain-text", Data("original-user-note".utf8))]
        )

        // 1. O(1) same-origin echo (`keyboardIdleSeconds >= 0.6`): retries at most 1x (even if caller asks 3)
        //    and restores user's original clipboard!
        #expect(SystemPasteboardAccess.stagedPasteNonceType == "com.gdd.staged-paste-nonce")
        let echoPB = Batch2MockPasteboard(initialItems: [origItem])
        let echoGuard = ClipboardGuard(
            pasteboard: echoPB,
            idleThresholdSeconds: 0.6,
            maxIdleBackoffSeconds: 0.01,
            harvestBreathingGapSeconds: 0,
            stagingDirectory: stageDir,
            idleTimeProvider: { 2.5 },
            sleepFn: { _ in }
        )
        let echoMountPolls = OSAllocatedUnfairLock<Int>(initialState: 0)
        let echoRecovered = try await echoGuard.executeReferenceImagePasteTransaction(
            imagePath: imgURL.path,
            skipIdleWait: true,
            maxPreemptionRetries: 3,
            mountPollTimeoutSeconds: 0.06,
            postMountSettleSeconds: 0.12,
            mountPollIntervalSeconds: 0.02,
            triggerPaste: { attempt in
                if attempt == 0 {
                    // Strip both transient markers and private nonce to verify O(1) path + 64B head/tail match!
                    echoPB.simulateRemoteEcho(keepNonce: false)
                }
                return true
            },
            hasMountedOrUploading: {
                echoMountPolls.withLock { count -> Bool in
                    count += 1
                    return count >= 5
                }
            }
        )
        #expect(echoRecovered.mountedOrUploading == true)
        #expect(echoRecovered.preemptionRetries == 1)
        #expect(echoRecovered.attemptsExecuted == 2)
        #expect(echoRecovered.clipboardRestored == true)
        #expect(echoPB.state.withLock { $0.items } == [origItem])
        ImageTranscoder.cleanupStagedReferenceFiles([echoRecovered.stagedFileURL])

        // 2. Same payload when `keyboardIdleSeconds < 0.6` OR foreign user text is treated as real human `⌘C`:
        //    immediately fuses `fallbackPaste` (0 calls even when `triggerPaste` returns false!), 0 retries,
        //    and NEVER overwrites user's clipboard!
        let humanPB = Batch2MockPasteboard(initialItems: [origItem])
        let humanGuard = ClipboardGuard(
            pasteboard: humanPB,
            idleThresholdSeconds: 0.6,
            maxIdleBackoffSeconds: 0.01,
            harvestBreathingGapSeconds: 0,
            stagingDirectory: stageDir,
            idleTimeProvider: { 0.15 },
            sleepFn: { _ in }
        )
        let fusedFallbackCalls = OSAllocatedUnfairLock<Int>(initialState: 0)
        let humanOutcome = try await humanGuard.executeReferenceImagePasteTransaction(
            imagePath: imgURL.path,
            skipIdleWait: true,
            maxPreemptionRetries: 1,
            mountPollTimeoutSeconds: 0.09,
            mountPollIntervalSeconds: 0.03,
            fallbackTriggerDelaySeconds: 0.03,
            triggerPaste: { _ in
                humanPB.simulateHumanCopy("human-cmd-c-secret")
                return false
            },
            fallbackPaste: { _ in
                fusedFallbackCalls.withLock { $0 += 1 }
            },
            hasMountedOrUploading: { false }
        )
        #expect(fusedFallbackCalls.withLock { $0 } == 0)
        #expect(humanOutcome.preemptionRetries == 0)
        #expect(humanOutcome.attemptsExecuted == 1)
        #expect(humanOutcome.clipboardRestored == false)
        #expect(humanPB.state.withLock { $0.restoreCalls } == 0)
        #expect(
            humanPB.state.withLock { $0.items.first?.typesAndData.first?.data }
                == Data("human-cmd-c-secret".utf8)
        )
        ImageTranscoder.cleanupStagedReferenceFiles([humanOutcome.stagedFileURL])

        // 3. Two-stage mount wait: 1.5s fast exit when idle vs 3.5s extension when uploading + 120ms settle.
        let fastSleepTotal = OSAllocatedUnfairLock<TimeInterval>(initialState: 0)
        let fastPB = Batch2MockPasteboard(initialItems: [origItem])
        let fastGuard = ClipboardGuard(
            pasteboard: fastPB,
            idleThresholdSeconds: 0,
            maxIdleBackoffSeconds: 0,
            harvestBreathingGapSeconds: 0,
            stagingDirectory: stageDir,
            sleepFn: { sec in fastSleepTotal.withLock { $0 += sec } }
        )
        let fastExit = try await fastGuard.executeReferenceImagePasteTransaction(
            imagePath: imgURL.path,
            skipIdleWait: true,
            triggerPaste: { _ in true },
            hasMountedOrUploading: { false },
            isUploading: { false }
        )
        #expect(fastExit.mountedOrUploading == false)
        let recordedFastWait = fastSleepTotal.withLock { $0 }
        #expect(abs(recordedFastWait - 1.5) < 0.05)
        ImageTranscoder.cleanupStagedReferenceFiles([fastExit.stagedFileURL])

        let extSleepSteps = OSAllocatedUnfairLock<[TimeInterval]>(initialState: [])
        let extPB = Batch2MockPasteboard(initialItems: [origItem])
        let extGuard = ClipboardGuard(
            pasteboard: extPB,
            idleThresholdSeconds: 0,
            maxIdleBackoffSeconds: 0,
            harvestBreathingGapSeconds: 0,
            stagingDirectory: stageDir,
            sleepFn: { sec in extSleepSteps.withLock { $0.append(sec) } }
        )
        let extMounted = try await extGuard.executeReferenceImagePasteTransaction(
            imagePath: imgURL.path,
            skipIdleWait: true,
            triggerPaste: { _ in true },
            hasMountedOrUploading: {
                let waited = extSleepSteps.withLock { $0.reduce(0, +) }
                return waited >= 2.4
            },
            isUploading: { true }
        )
        #expect(extMounted.mountedOrUploading == true)
        #expect(extMounted.clipboardRestored == true)
        let steps = extSleepSteps.withLock { $0 }
        #expect(steps.reduce(0, +) >= 2.5)
        #expect(abs((steps.last ?? 0) - 0.12) < 0.001)
        ImageTranscoder.cleanupStagedReferenceFiles([extMounted.stagedFileURL])

        // 4. Stage-gated primary paste: `keep_behind` invokes `AXShowMenu` 0 times; virtual stage tries 350ms
        //    context-menu paste and runs `AXCancel` cleanly on timeout before handing off to `fallbackPaste`.
        var keepBehindShowMenuCalls = 0
        var keepBehindShortcutCalls = 0
        let keepBehindTriggered = await GeminiDriver.executeStageGatedPrimaryPaste(
            isParkedOnVirtualStage: false,
            focusAndCollapse: {},
            tryContextMenuPasteWithin350ms: {
                keepBehindShowMenuCalls += 1
                return true
            },
            cancelOpenContextMenu: {},
            postPasteShortcut: { keepBehindShortcutCalls += 1 }
        )
        #expect(keepBehindTriggered == true)
        #expect(keepBehindShowMenuCalls == 0)
        #expect(keepBehindShortcutCalls == 1)

        var stageShowMenuCalls = 0
        var stageCancelCalls = 0
        var stageShortcutInsidePrimary = 0
        let stageTimedOut = await GeminiDriver.executeStageGatedPrimaryPaste(
            isParkedOnVirtualStage: true,
            focusAndCollapse: {},
            tryContextMenuPasteWithin350ms: {
                stageShowMenuCalls += 1
                return false
            },
            cancelOpenContextMenu: { stageCancelCalls += 1 },
            postPasteShortcut: { stageShortcutInsidePrimary += 1 }
        )
        #expect(stageTimedOut == false)
        #expect(stageShowMenuCalls == 1)
        #expect(stageCancelCalls == 1)
        #expect(stageShortcutInsidePrimary == 0)
    }
}
