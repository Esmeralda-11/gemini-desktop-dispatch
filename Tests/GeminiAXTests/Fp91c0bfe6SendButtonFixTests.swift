import ApplicationServices
import Foundation
import GDDCore
import Testing
import os

@testable import GeminiAX

@Suite("fp_91c0bfe6 Send Button & Composer Entry Regressions")
struct Fp91c0bfe6SendButtonFixTests {
    // MARK: - 1. Pure Toolbar Matchers, Deep Composer-Anchored Lookup & Composer Selection

    @Test("isSendButtonNode, isMicButtonNode, and isStopButtonNode match localized controls and reject spoof IDs")
    func toolbarButtonPureMatchersPrecision() {
        // Send button positive matches (exact id, prefixed id, EN/ZH labels, shortcut suffixes, help attribute).
        let positiveSendNodes: [AXNode] = [
            AXNode(role: "AXButton", identifier: "send_button", enabled: true),
            AXNode(role: "AXButton", identifier: "send_button", enabled: false),
            AXNode(role: "AXButton", identifier: "send_button-send_button", description: "提交", enabled: true),
            AXNode(role: "AXButton", description: "提交，键盘快捷键为 ⌘↩", enabled: true),
            AXNode(role: "AXButton", title: "Send message (⌘↩)", enabled: true),
            AXNode(role: "AXButton", enabled: true, help: "Send prompt"),
            AXNode(role: "AXButton", description: "发送消息", enabled: true),
            AXNode(role: "AXButton", title: "Submit", enabled: true),
        ]
        for node in positiveSendNodes {
            #expect(GeminiDriver.isSendButtonNode(node) == true, "Expected send match for \(node)")
            #expect(GeminiDriver.isMicButtonNode(node) == false)
            #expect(GeminiDriver.isStopButtonNode(node) == false)
        }

        // Send button rejections (sidebar, copy-button, code-widget, stop, mic, model selector, mode, \u{FFFC}).
        let rejectedSendNodes: [AXNode] = [
            AXNode(role: "AXButton", identifier: "sidebar.conversation.c_send", description: "发送", enabled: true),
            AXNode(role: "AXButton", identifier: "copy-button", description: "提交", enabled: true),
            AXNode(role: "AXButton", identifier: "copy-button-1", description: "Send", enabled: true),
            AXNode(role: "AXButton", identifier: "code-widget", description: "Submit", enabled: true),
            AXNode(role: "AXButton", identifier: "code-widget-copy-button", description: "发送", enabled: true),
            AXNode(role: "AXButton", identifier: "stop_button", description: "发送", enabled: true),
            AXNode(role: "AXButton", identifier: "mic_button", description: "发送", enabled: true),
            AXNode(role: "AXButton", identifier: "tab_stop_model_selector", description: "Submit", enabled: true),
            AXNode(role: "AXButton", identifier: "chat-input-mode-assign", description: "提交", enabled: true),
            AXNode(role: "AXButton", description: "提交", value: "\u{FFFC}\n正文", enabled: true),
            AXNode(role: "AXStaticText", value: "发送", enabled: true),
        ]
        for node in rejectedSendNodes {
            #expect(GeminiDriver.isSendButtonNode(node) == false, "Expected send rejection for \(node)")
        }

        // Mic button positive matches and rejections.
        let positiveMicNodes: [AXNode] = [
            AXNode(role: "AXButton", identifier: "mic_button", enabled: true),
            AXNode(role: "AXButton", identifier: "mic_button-primary", enabled: true),
            AXNode(role: "AXButton", description: "使用麦克风", enabled: true),
            AXNode(role: "AXButton", title: "Use microphone", enabled: true),
            AXNode(role: "AXButton", enabled: true, help: "Voice input"),
            AXNode(role: "AXButton", description: "语音输入", enabled: true),
            AXNode(role: "AXButton", title: "Dictate", enabled: true),
        ]
        for node in positiveMicNodes {
            #expect(GeminiDriver.isMicButtonNode(node) == true, "Expected mic match for \(node)")
            #expect(GeminiDriver.isSendButtonNode(node) == false)
        }
        #expect(
            GeminiDriver.isMicButtonNode(
                AXNode(role: "AXButton", identifier: "sidebar.conversation.c_mic", description: "麦克风")
            ) == false
        )
        #expect(
            GeminiDriver.isMicButtonNode(
                AXNode(role: "AXButton", identifier: "send_button", description: "麦克风")
            ) == false
        )

        // Stop button positive matches and rejections (disabled stop_button and sidebar row titled "停止" rejected).
        #expect(
            GeminiDriver.isStopButtonNode(
                AXNode(role: "AXButton", identifier: "stop_button", enabled: true)
            ) == true
        )
        #expect(
            GeminiDriver.isStopButtonNode(
                AXNode(role: "AXButton", identifier: "stop_button-1", enabled: true)
            ) == true
        )
        #expect(
            GeminiDriver.isStopButtonNode(
                AXNode(role: "AXButton", description: "停止生成", enabled: true)
            ) == true
        )
        #expect(
            GeminiDriver.isStopButtonNode(
                AXNode(role: "AXButton", identifier: "stop_button", enabled: false)
            ) == false
        )
        #expect(
            GeminiDriver.isStopButtonNode(
                AXNode(
                    role: "AXButton", identifier: "sidebar.conversation.c_stop",
                    description: "停止生成", enabled: true
                )
            ) == false
        )
    }

    @Test("findSendButtonNode resolves deeply nested (> depth 6) composer toolbar and skips AXRow/AXTable decoys")
    func deepComposerAnchoredSendButtonAndCandidateFiltering() {
        // 1. selectPreferredComposerCandidate rejects trailing code-widget AXTextArea even in an unfiltered array.
        let unlabeledComposer = AXNode(role: "AXTextArea", value: "draft text")
        let trailingCodeWidget = AXNode(
            role: "AXTextArea", identifier: "code-widget-editor", description: "Ask Gemini", value: "let x = 1"
        )
        let selectedFromUnfiltered = GeminiDriver.selectPreferredComposerCandidate([
            (element: "real-composer", node: unlabeledComposer),
            (element: "code-widget-trap", node: trailingCodeWidget),
        ])
        #expect(selectedFromUnfiltered == "real-composer")

        let onlyCodeWidget = GeminiDriver.selectPreferredComposerCandidate([
            (element: "code-widget-only", node: trailingCodeWidget)
        ])
        #expect(onlyCodeWidget == nil)

        let preferredVsHeaderField = GeminiDriver.selectPreferredComposerCandidate([
            (element: "search-field", node: AXNode(role: "AXTextField", description: "Search")),
            (element: "composer-input", node: AXNode(role: "AXTextArea", description: "接下来做什么？")),
            (element: "trailing-code", node: AXNode(role: "AXTextArea", identifier: "code-widget")),
        ])
        #expect(preferredVsHeaderField == "composer-input")

        // 2. Deeply nested (> depth 6, here depth 9 from rightPane) send_button found via composer parent walk,
        //    while shallow decoy "Send" buttons inside AXRow and AXTable at depth 2-3 are skipped!
        let deepSendBtn = AXNode(
            role: "AXButton", identifier: "send_button-live", description: "提交，键盘快捷键为 ⌘↩", enabled: false
        )
        let deepComposerCard = AXNode(
            role: "AXGroup",
            children: [
                AXNode(
                    role: "AXGroup",
                    children: [
                        AXNode(
                            role: "AXScrollArea",
                            children: [
                                AXNode(role: "AXTextArea", description: "接下来做什么？", value: "请修复验证失败")
                            ]
                        )
                    ]
                ),
                AXNode(
                    role: "AXGroup",
                    children: [
                        AXNode(role: "AXGroup", children: [deepSendBtn])
                    ]
                ),
            ]
        )
        // Nest deepComposerCard 6 levels below rightPane -> send_button sits at depth 9 (> 6 AND > 8 fallback!).
        let deeplyNestedComposerTree =
            AXNode(
                role: "AXGroup",
                children: [
                    AXNode(
                        role: "AXGroup",
                        children: [
                            AXNode(
                                role: "AXGroup",
                                children: [
                                    AXNode(
                                        role: "AXGroup",
                                        children: [
                                            AXNode(role: "AXGroup", children: [deepComposerCard])
                                        ]
                                    )
                                ]
                            )
                        ]
                    )
                ]
            )

        let rightPane = AXNode(
            role: "AXGroup",
            children: [
                // Shallow decoy buttons inside AXRow and AXTable that would trap a naive breadth/depth<=6 scan:
                AXNode(
                    role: "AXRow",
                    children: [
                        AXNode(role: "AXButton", identifier: "send_button", description: "Row Decoy", enabled: true)
                    ]
                ),
                AXNode(
                    role: "AXTable",
                    children: [
                        AXNode(role: "AXButton", title: "Send", description: "Table Decoy", enabled: true)
                    ]
                ),
                deeplyNestedComposerTree,
            ]
        )

        let resolvedSend = GeminiDriver.findSendButtonNode(in: rightPane)
        #expect(resolvedSend?.identifier == "send_button-live")
        #expect(resolvedSend?.enabled == false)
    }

    // MARK: - 2. performSendGateComposerNudge Regressions

    @Test("performSendGateComposerNudge handles empty fallback without clobbering, no dupes, and clear recovery")
    func sendGateComposerNudgeEmptyFallbackAndRecovery() async {
        // 1. Empty composer + broken overwriteValue (no-op) -> falls back to insertAtCaret(prompt) ONCE and returns
        //    immediately without clobbering via trailing overwriteValue!
        var buffer1 = ""
        var focus1 = 0
        var overwrites1: [String] = []
        var inserts1: [String] = []
        await GeminiDriver.performSendGateComposerNudge(
            prompt: "verify_rework payload",
            connectedApp: nil,
            hasUnsentDraft: false,
            readHasUnsentDraft: { !buffer1.isEmpty },
            focusComposer: { focus1 += 1 },
            overwriteValue: { val in
                overwrites1.append(val)
                // Simulate broken AXValue setter that clears or no-ops
                buffer1 = ""
            },
            insertAtCaret: { val in
                inserts1.append(val)
                buffer1 += val
            },
            sleepNanoseconds: { _ in }
        )
        #expect(buffer1 == "verify_rework payload")
        #expect(overwrites1 == ["verify_rework payload"])
        #expect(inserts1 == ["verify_rework payload"])
        #expect(focus1 == 2)

        // 2. Draft already exists and overwriteValue works -> wakes binding and ends with exact prompt (zero dupes).
        var buffer2 = "verify_rework payload"
        var inserts2: [String] = []
        await GeminiDriver.performSendGateComposerNudge(
            prompt: "verify_rework payload",
            connectedApp: nil,
            hasUnsentDraft: true,
            readHasUnsentDraft: { !buffer2.isEmpty },
            focusComposer: {},
            overwriteValue: { val in buffer2 = val },
            insertAtCaret: { val in
                inserts2.append(val)
                buffer2 += val
            },
            sleepNanoseconds: { _ in }
        )
        #expect(buffer2 == "verify_rework payload")
        #expect(inserts2 == [" "])

        // 3. Draft exists initially, but trailing overwriteValue(prompt) unexpectedly clears composer ->
        //    re-checks after 40ms and recovers exact prompt via single insertAtCaret(prompt).
        var buffer3 = "verify_rework payload"
        var overwriteCount3 = 0
        var inserts3: [String] = []
        await GeminiDriver.performSendGateComposerNudge(
            prompt: "verify_rework payload",
            connectedApp: nil,
            hasUnsentDraft: true,
            readHasUnsentDraft: { !buffer3.isEmpty },
            focusComposer: {},
            overwriteValue: { val in
                overwriteCount3 += 1
                buffer3 = (overwriteCount3 == 1) ? val : ""
            },
            insertAtCaret: { val in
                inserts3.append(val)
                buffer3 += val
            },
            sleepNanoseconds: { _ in }
        )
        #expect(buffer3 == "verify_rework payload")
        #expect(inserts3 == [" ", "verify_rework payload"])
    }

    // MARK: - 3. formatSendGateTimeoutMessage & awaitSendButtonReadyWithDiagnostics

    @Test("formatSendGateTimeoutMessage preserves legacy format and awaitSendButtonReadyWithDiagnostics handles stop_button grace")
    func sendGateDiagnosticsAndTransientStopButtonGrace() async throws {
        // 1. Legacy format (nil optional diagnostics) stays 100% unchanged.
        let legacyMsg = GeminiDriver.formatSendGateTimeoutMessage(
            attachmentCount: 0,
            expectedAttachmentCount: 0,
            uploading: false,
            sendButtonState: .missing,
            snapshotFailed: false,
            activationRetried: true
        )
        #expect(
            legacyMsg
                == "Gemini send button ('send_button') not found or disabled "
                + "(attachments=0/0, uploading=false, send_btn=missing, activation_retried=true)."
        )

        // 2. Enriched format appends composer_draft, mic_btn, stop_btn cleanly.
        let enrichedMsg = GeminiDriver.formatSendGateTimeoutMessage(
            attachmentCount: 0,
            expectedAttachmentCount: 0,
            uploading: false,
            sendButtonState: .missing,
            snapshotFailed: false,
            activationRetried: false,
            composerHasDraft: true,
            micButtonVisible: false,
            stopButtonVisible: true
        )
        #expect(
            enrichedMsg
                == "Gemini send button ('send_button') not found or disabled "
                + "(attachments=0/0, uploading=false, send_btn=missing, "
                + "composer_draft=true, mic_btn=false, stop_btn=true)."
        )

        // 3. Transient stop_button visible past 4.0s base timeout (clears at 6.2s, then needs nudge at 6.7s):
        //    holds nudge while stop_button is visible, extends grace window, nudges once after clear, and succeeds!
        let clockGrace = OSAllocatedUnfairLock<TimeInterval>(initialState: 0.0)
        let nudgeTimes = OSAllocatedUnfairLock<[TimeInterval]>(initialState: [])
        let didNudge = try await GeminiDriver.awaitSendButtonReadyWithDiagnostics(
            expectedAttachmentCount: 0,
            timeout: 4.0,
            maxTransientStopExtension: 12.0,
            postStopSettle: 2.0,
            activationNudgeDelay: 0.5,
            pollNanoseconds: 200_000_000,
            now: { clockGrace.withLock { $0 } },
            sleep: { ns in clockGrace.withLock { $0 += Double(ns) / 1_000_000_000.0 } },
            probe: {
                let t = clockGrace.withLock { $0 }
                let nudged = nudgeTimes.withLock { !$0.isEmpty }
                if t < 6.2 {
                    return GeminiDriver.SendGateProbeObservation(
                        attachmentCount: 0, uploading: false, snapshotFailed: false,
                        sendButtonState: .missing, composerHasDraft: true,
                        micButtonVisible: false, stopButtonVisible: true
                    )
                }
                return GeminiDriver.SendGateProbeObservation(
                    attachmentCount: 0, uploading: false, snapshotFailed: false,
                    sendButtonState: nudged ? .found : .missing, composerHasDraft: true,
                    micButtonVisible: !nudged, stopButtonVisible: false
                )
            },
            nudgeComposer: {
                let t = clockGrace.withLock { $0 }
                nudgeTimes.withLock { $0.append(t) }
            }
        )
        #expect(didNudge == true)
        let recordedNudges = nudgeTimes.withLock { $0 }
        #expect(recordedNudges.count == 1)
        #expect(recordedNudges[0] >= 6.7)

        // 4. Permanently hung stop_button times out strictly at base (4.0s) + maxTransientStopExtension (12.0s) = 16.0s
        //    without firing nudgeComposer and reports stop_btn=true.
        let clockHung = OSAllocatedUnfairLock<TimeInterval>(initialState: 0.0)
        let hungNudges = OSAllocatedUnfairLock<Int>(initialState: 0)
        do {
            _ = try await GeminiDriver.awaitSendButtonReadyWithDiagnostics(
                expectedAttachmentCount: 0,
                timeout: 4.0,
                maxTransientStopExtension: 12.0,
                postStopSettle: 2.0,
                activationNudgeDelay: 0.5,
                pollNanoseconds: 500_000_000,
                now: { clockHung.withLock { $0 } },
                sleep: { ns in clockHung.withLock { $0 += Double(ns) / 1_000_000_000.0 } },
                probe: {
                    GeminiDriver.SendGateProbeObservation(
                        attachmentCount: 0, uploading: false, snapshotFailed: false,
                        sendButtonState: .missing, composerHasDraft: true,
                        micButtonVisible: false, stopButtonVisible: true
                    )
                },
                nudgeComposer: { hungNudges.withLock { $0 += 1 } }
            )
            Issue.record("Expected submissionFailed when stop_button stays hung past grace cap")
        } catch let DriverError.submissionFailed(msg) {
            #expect(msg.contains("send_btn=missing"))
            #expect(msg.contains("composer_draft=true"))
            #expect(msg.contains("mic_btn=false"))
            #expect(msg.contains("stop_btn=true"))
            #expect(!msg.contains("activation_retried=true"))
        }
        #expect(hungNudges.withLock { $0 } == 0)
        let finalHungClock = clockHung.withLock { $0 }
        #expect(finalHungClock >= 16.0 && finalHungClock <= 16.5)
    }

    // MARK: - 4. writeTextOnlyPromptToComposer Strict Safety Invariants

    @Test("writeTextOnlyPromptToComposer enforces stale-draft protection and eliminates async duplicate insertion")
    func writeTextOnlyPromptToComposerStrictSafetyInvariants() async throws {
        // Case 1: Stale draft + initial setValue throws + retry setValue throws ->
        // MUST throw, NEVER call insertAtCaret, NEVER send stale draft!
        do {
            var composerText = "pre-existing stale draft"
            var setCalls = 0
            var insertCalls = 0
            do {
                try await GeminiDriver.writeTextOnlyPromptToComposer(
                    prompt: "new verify prompt",
                    focusComposer: {},
                    setValue: { _ in
                        setCalls += 1
                        throw DriverError.submissionFailed("Failed to set AXValue (AXError -25204)")
                    },
                    insertAtCaret: { text in
                        insertCalls += 1
                        composerText += text
                        return .ok
                    },
                    readComposerNode: { AXNode(role: "AXTextArea", value: composerText) },
                    sleepNanoseconds: { _ in }
                )
                Issue.record("Expected throw when both setValue calls throw on stale draft")
            } catch let DriverError.submissionFailed(msg) {
                #expect(msg.contains("Failed to set AXValue"))
            }
            #expect(setCalls == 2)
            #expect(insertCalls == 0)
            #expect(composerText == "pre-existing stale draft")
        }

        // Case 2: Stale draft + initial setValue throws + retry setValue succeeds overwriting with prompt ->
        // succeeds with exact prompt and insertAtCaret NOT called.
        do {
            var composerText = "pre-existing stale draft"
            var setCalls = 0
            var insertCalls = 0
            try await GeminiDriver.writeTextOnlyPromptToComposer(
                prompt: "clean replacement prompt",
                focusComposer: {},
                setValue: { text in
                    setCalls += 1
                    if setCalls == 1 {
                        throw DriverError.submissionFailed("Transient AXError -25204")
                    }
                    composerText = text
                    return .ok
                },
                insertAtCaret: { text in
                    insertCalls += 1
                    composerText += text
                    return .ok
                },
                readComposerNode: { AXNode(role: "AXTextArea", value: composerText) },
                sleepNanoseconds: { _ in }
            )
            #expect(setCalls == 2)
            #expect(insertCalls == 0)
            #expect(composerText == "clean replacement prompt")
        }

        // Case 3: Stale draft + both setValue return .deliveredUnverified without changing stale text ->
        // MUST throw stale-draft error, NEVER call insertAtCaret, NEVER send stale draft!
        do {
            var composerText = "untouched stale draft"
            var setCalls = 0
            var insertCalls = 0
            do {
                try await GeminiDriver.writeTextOnlyPromptToComposer(
                    prompt: "target prompt",
                    focusComposer: {},
                    setValue: { _ in
                        setCalls += 1
                        return .deliveredUnverified(.cannotComplete)
                    },
                    insertAtCaret: { text in
                        insertCalls += 1
                        composerText += text
                        return .ok
                    },
                    readComposerNode: { AXNode(role: "AXTextArea", value: composerText) },
                    sleepNanoseconds: { _ in }
                )
                Issue.record("Expected stale-draft submissionFailed when AXValue fails to overwrite stale draft")
            } catch let DriverError.submissionFailed(msg) {
                #expect(msg.contains("retained stale draft"))
            }
            #expect(setCalls == 2)
            #expect(insertCalls == 0)
            #expect(composerText == "untouched stale draft")
        }

        // Case 4: Empty composer + initial setValue fails/unverified + retry setValue returns .deliveredUnverified
        // and lands asynchronously during the 80ms settle sleep ->
        // MUST wait settle sleep, verify landed prompt, and NEVER call insertAtCaret (zero duplication!).
        do {
            var composerText = ""
            var setCalls = 0
            var insertCalls = 0
            var pendingAsyncLanding: String?
            var recordedSleeps: [UInt64] = []
            try await GeminiDriver.writeTextOnlyPromptToComposer(
                prompt: "async swiftui prompt",
                initialSettleNanoseconds: 100_000_000,
                retrySettleNanoseconds: 80_000_000,
                focusComposer: {},
                setValue: { text in
                    setCalls += 1
                    if setCalls == 2 {
                        // Lands only DURING the 80ms retry settle sleep (not synchronously at 0ms!)
                        pendingAsyncLanding = text
                    }
                    return .deliveredUnverified(.cannotComplete)
                },
                insertAtCaret: { text in
                    insertCalls += 1
                    composerText += text
                    return .ok
                },
                readComposerNode: {
                    AXNode(role: "AXTextArea", description: "接下来做什么？", value: composerText)
                },
                sleepNanoseconds: { ns in
                    recordedSleeps.append(ns)
                    if ns == 80_000_000, let landed = pendingAsyncLanding {
                        composerText = landed
                        pendingAsyncLanding = nil
                    }
                }
            )
            #expect(setCalls == 2)
            #expect(insertCalls == 0)
            #expect(recordedSleeps == [100_000_000, 80_000_000])
            #expect(composerText == "async swiftui prompt")
        }

        // Case 5: Empty composer + both setValue leave composer empty ->
        // waits settle sleeps, confirms empty, calls insertAtCaret(prompt) ONCE and succeeds.
        do {
            var composerText = ""
            var setCalls = 0
            var insertCalls = 0
            var recordedSleeps: [UInt64] = []
            try await GeminiDriver.writeTextOnlyPromptToComposer(
                prompt: "caret fallback prompt",
                initialSettleNanoseconds: 100_000_000,
                retrySettleNanoseconds: 80_000_000,
                focusComposer: {},
                setValue: { _ in
                    setCalls += 1
                    return .deliveredUnverified(.cannotComplete)
                },
                insertAtCaret: { text in
                    insertCalls += 1
                    composerText += text
                    return .ok
                },
                readComposerNode: {
                    AXNode(role: "AXTextArea", description: "问问 Gemini", value: composerText)
                },
                sleepNanoseconds: { ns in
                    recordedSleeps.append(ns)
                }
            )
            #expect(setCalls == 2)
            #expect(insertCalls == 1)
            #expect(recordedSleeps == [100_000_000, 80_000_000])
            #expect(composerText == "caret fallback prompt")
        }

        // Case 6: Stale draft + initial setValue throws after partially mutating draft + retry returns
        // .deliveredUnverified without updating -> MUST throw initial error and NEVER accept mutated stale draft!
        do {
            var composerText = "stale draft A"
            var setCalls = 0
            var insertCalls = 0
            do {
                try await GeminiDriver.writeTextOnlyPromptToComposer(
                    prompt: "target prompt",
                    focusComposer: {},
                    setValue: { _ in
                        setCalls += 1
                        if setCalls == 1 {
                            composerText = "corrupted draft B"
                            throw DriverError.submissionFailed("AXError -25204 after partial mutation")
                        }
                        return .deliveredUnverified(.cannotComplete)
                    },
                    insertAtCaret: { text in
                        insertCalls += 1
                        composerText += text
                        return .ok
                    },
                    readComposerNode: { AXNode(role: "AXTextArea", value: composerText) },
                    sleepNanoseconds: { _ in }
                )
                Issue.record("Expected throw when initial setValue threw after mutating stale draft")
            } catch let DriverError.submissionFailed(msg) {
                #expect(msg.contains("AXError -25204"))
            }
            #expect(setCalls == 2)
            #expect(insertCalls == 0)
            #expect(composerText == "corrupted draft B")
        }
    }
}
