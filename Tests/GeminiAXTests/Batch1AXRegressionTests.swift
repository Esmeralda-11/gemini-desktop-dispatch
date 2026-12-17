import ApplicationServices
import Foundation
import GDDCore
import Testing
import os

@testable import GeminiAX

@Suite("v5.7.0 Batch 1 AX Regressions: stopTurn, Pure-Text Send Gate Nudge & Sidebar Delete Modal Exclusion")
struct Batch1AXRegressionTests {
    @Test("GeminiDriver.driveStopTurn handles empty/pending IDs, missing conv, unreachable window, and 2.0s stop poll")
    func driveStopTurnAllOutcomes() async {
        // 1. Empty conversation IDs short-circuit to true; unresolved pending-* returns false to quarantine slot.
        let untouched = OSAllocatedUnfairLock<Int>(initialState: 0)
        for id in ["", "   "] {
            let ok = await GeminiDriver.driveStopTurn(
                conversationId: id,
                selectConversation: { _ in
                    untouched.withLock { $0 += 1 }
                    return .selected
                },
                hasStopButton: { true },
                pressStopButton: { true }
            )
            #expect(ok == true)
        }
        let pendingOk = await GeminiDriver.driveStopTurn(
            conversationId: "pending-12345",
            selectConversation: { _ in
                untouched.withLock { $0 += 1 }
                return .selected
            },
            hasStopButton: { true },
            pressStopButton: { true }
        )
        #expect(pendingOk == false)
        #expect(untouched.withLock { $0 } == 0)

        // 2. Conversation already missing from sidebar -> returns true.
        let missingOk = await GeminiDriver.driveStopTurn(
            conversationId: "c_gone",
            selectConversation: { _ in .conversationNotFound },
            hasStopButton: { true },
            pressStopButton: { false }
        )
        #expect(missingOk == true)

        // 3. Window or sidebar unreachable -> returns false so caller quarantines slot.
        let unreachableOk = await GeminiDriver.driveStopTurn(
            conversationId: "c_live",
            selectConversation: { _ in .unreachable },
            hasStopButton: { false },
            pressStopButton: { true }
        )
        #expect(unreachableOk == false)

        // 4. Conversation selected and no stop_button present -> returns true without pressing.
        let pressesNone = OSAllocatedUnfairLock<Int>(initialState: 0)
        let idleOk = await GeminiDriver.driveStopTurn(
            conversationId: "c_idle",
            selectConversation: { _ in .selected },
            hasStopButton: { false },
            pressStopButton: {
                pressesNone.withLock { $0 += 1 }
                return true
            }
        )
        #expect(idleOk == true)
        #expect(pressesNone.withLock { $0 } == 0)

        // 5. stop_button present, pressed once, disappears at 0.3s (< 2.0s) -> returns true.
        let clockStop = OSAllocatedUnfairLock<TimeInterval>(initialState: 0.0)
        let pressCount = OSAllocatedUnfairLock<Int>(initialState: 0)
        let stoppedOk = await GeminiDriver.driveStopTurn(
            conversationId: "c_generating",
            timeout: 2.0,
            pollNanoseconds: 100_000_000,
            now: { clockStop.withLock { $0 } },
            sleep: { ns in clockStop.withLock { $0 += Double(ns) / 1_000_000_000.0 } },
            selectConversation: { _ in .selected },
            hasStopButton: { clockStop.withLock { $0 < 0.3 } },
            pressStopButton: {
                pressCount.withLock { $0 += 1 }
                return true
            }
        )
        #expect(stoppedOk == true)
        #expect(pressCount.withLock { $0 } == 1)
        #expect(clockStop.withLock { $0 } >= 0.3 && clockStop.withLock { $0 } < 2.0)

        // 6. stop_button remains stuck past 2.0s -> returns false.
        let clockStuck = OSAllocatedUnfairLock<TimeInterval>(initialState: 0.0)
        let stuckOk = await GeminiDriver.driveStopTurn(
            conversationId: "c_stuck",
            timeout: 2.0,
            pollNanoseconds: 100_000_000,
            now: { clockStuck.withLock { $0 } },
            sleep: { ns in clockStuck.withLock { $0 += Double(ns) / 1_000_000_000.0 } },
            selectConversation: { _ in .selected },
            hasStopButton: { true },
            pressStopButton: { true }
        )
        #expect(stuckOk == false)
        #expect(clockStuck.withLock { $0 } >= 2.0)
    }

    @Test("awaitSendButtonReady wakes pure-text disabled send_button at 0.5s within 4.0s timeout")
    func pureTextSendGateNudgeActivationAndTimeout() async throws {
        #expect(GeminiDriver.defaultTextOnlySendTimeoutSeconds == 4.0)
        #expect(GeminiDriver.textOnlySendButtonActivationNudgeDelaySeconds == 0.5)
        #expect(GeminiDriver.sendButtonActivationNudgeDelaySeconds == 1.5)

        // 1. Pure-text submission (expectedAttachmentCount == 0) triggers nudgeComposer after 0.5s and succeeds.
        let clock = OSAllocatedUnfairLock<TimeInterval>(initialState: 0.0)
        let nudges = OSAllocatedUnfairLock<Int>(initialState: 0)
        let nudgeTimes = OSAllocatedUnfairLock<[TimeInterval]>(initialState: [])
        let retried = try await GeminiDriver.awaitSendButtonReady(
            expectedAttachmentCount: 0,
            pollNanoseconds: 100_000_000,
            now: { clock.withLock { $0 } },
            sleep: { ns in clock.withLock { $0 += Double(ns) / 1_000_000_000.0 } },
            probe: {
                let n = nudges.withLock { $0 }
                return (0, false, false, n > 0 ? .found : .disabled)
            },
            nudgeComposer: {
                nudges.withLock { $0 += 1 }
                let t = clock.withLock { $0 }
                nudgeTimes.withLock { $0.append(t) }
            }
        )
        #expect(retried == true)
        #expect(nudges.withLock { $0 } == 1)
        let firstNudgeAt = try #require(nudgeTimes.withLock { $0.first })
        #expect(firstNudgeAt >= 0.5 && firstNudgeAt < 0.7)

        // 2. Pure-text performSendGateComposerNudge focuses composer and fires caret/value wake sequence.
        var focusCalls = 0
        var overwrites: [String] = []
        var inserts: [String] = []
        await GeminiDriver.performSendGateComposerNudge(
            prompt: "auto_resume prompt",
            connectedApp: nil,
            hasUnsentDraft: true,
            focusComposer: { focusCalls += 1 },
            overwriteValue: { overwrites.append($0) },
            insertAtCaret: { inserts.append($0) },
            sleepNanoseconds: { _ in }
        )
        #expect(focusCalls == 1)
        #expect(inserts == [" "])
        #expect(overwrites.last == "auto_resume prompt")

        // 3. Pure-text with missing send_button (mic_button rendered until reactive binding wakes) also nudges at 0.5s.
        let clockMissing = OSAllocatedUnfairLock<TimeInterval>(initialState: 0.0)
        let nudgesMissing = OSAllocatedUnfairLock<Int>(initialState: 0)
        let retriedMissing = try await GeminiDriver.awaitSendButtonReady(
            expectedAttachmentCount: 0,
            pollNanoseconds: 100_000_000,
            now: { clockMissing.withLock { $0 } },
            sleep: { ns in clockMissing.withLock { $0 += Double(ns) / 1_000_000_000.0 } },
            probe: {
                let n = nudgesMissing.withLock { $0 }
                return (0, false, false, n > 0 ? .found : .missing)
            },
            nudgeComposer: { nudgesMissing.withLock { $0 += 1 } }
        )
        #expect(retriedMissing == true)
        #expect(nudgesMissing.withLock { $0 } == 1)

        // 4. Pure-text stuck disabled all the way to 4.0s reports activation_retried=true.
        let clockFail = OSAllocatedUnfairLock<TimeInterval>(initialState: 0.0)
        let nudgesFail = OSAllocatedUnfairLock<Int>(initialState: 0)
        do {
            _ = try await GeminiDriver.awaitSendButtonReady(
                expectedAttachmentCount: 0,
                pollNanoseconds: 250_000_000,
                now: { clockFail.withLock { $0 } },
                sleep: { ns in clockFail.withLock { $0 += Double(ns) / 1_000_000_000.0 } },
                probe: { (0, false, false, .disabled) },
                nudgeComposer: { nudgesFail.withLock { $0 += 1 } }
            )
            Issue.record("Expected submissionFailed after 4.0s text-only timeout")
        } catch let DriverError.submissionFailed(msg) {
            #expect(msg.contains("activation_retried=true"))
            #expect(msg.contains("send_btn=disabled"))
        }
        #expect(nudgesFail.withLock { $0 } == 1)
        #expect(clockFail.withLock { $0 } >= 4.0)
    }

    @Test("Modal extractor filters sidebar chat-delete dialogs while preserving real business delete approvals")
    func approvalLexiconAndModalExtractorExcludeSidebarDeleteDialogs() {
        // 1. Real tool/Connected App confirmation labels (including destructive delete actions) remain recognized.
        for valid in [
            "Allow", "Allow once", "Approve", "Confirm", "Send", "Delete", "Delete event",
            "允许", "批准", "确认", "发送", "关联账号", "删除", "确认删除",
        ] {
            #expect(GeminiSelectors.matchesApprovalLabel(valid) == true)
        }

        // 2. Sidebar conversation delete confirmation modals (EN/ZH chat cues & textless Cancel+Delete) are skipped.
        let zhDeleteChatModal = AXNode(
            role: "AXDialog",
            title: "删除对话？",
            children: [
                AXNode(role: "AXStaticText", value: "删除此对话后将无法恢复。"),
                AXNode(role: "AXButton", title: "取消", enabled: true),
                AXNode(role: "AXButton", title: "删除", enabled: true),
            ]
        )
        let enDeleteChatModal = AXNode(
            role: "AXSheet",
            children: [
                AXNode(role: "AXStaticText", value: "Are you sure you want to delete chat?"),
                AXNode(role: "AXButton", title: "Cancel", enabled: true),
                AXNode(role: "AXButton", title: "Delete", enabled: true),
            ]
        )
        let textlessDeleteModal = AXNode(
            role: "AXDialog",
            children: [
                AXNode(role: "AXButton", title: "取消", enabled: true),
                AXNode(role: "AXButton", title: "确认删除", enabled: true),
            ]
        )
        #expect(GeminiSelectors.extractModalApprovalInfo(from: [zhDeleteChatModal]) == nil)
        #expect(GeminiSelectors.extractModalApprovalInfo(from: [enDeleteChatModal]) == nil)
        #expect(GeminiSelectors.extractModalApprovalInfo(from: [textlessDeleteModal]) == nil)
        #expect(GeminiDriver.modalApprovalTurnState(from: [zhDeleteChatModal, enDeleteChatModal]) == nil)

        // 3. Real business delete confirmation modal (non-chat text) MUST hard-stop as .needsApproval!
        let realBusinessDeleteModal = AXNode(
            role: "AXDialog",
            title: "Delete calendar event",
            children: [
                AXNode(role: "AXStaticText", value: "Delete calendar event 'Q4 Board Review'? This cannot be undone."),
                AXNode(role: "AXButton", title: "Cancel", enabled: true),
                AXNode(role: "AXButton", title: "Delete", enabled: true),
            ]
        )
        let extractedDelete = GeminiSelectors.extractModalApprovalInfo(from: [realBusinessDeleteModal])
        #expect(extractedDelete?.prompt.contains("Q4 Board Review") == true)
        #expect(extractedDelete?.buttons == ["Cancel", "Delete"])

        // 4. Real OAuth / permission modal still hard-stops as .needsApproval even alongside a stray delete modal.
        let realOAuthModal = AXNode(
            role: "AXSheet",
            title: "Authorize Google Workspace",
            children: [
                AXNode(role: "AXStaticText", value: "Allow Gemini to read your calendar events?"),
                AXNode(role: "AXButton", title: "Allow", enabled: true),
                AXNode(role: "AXButton", title: "Cancel", enabled: true),
            ]
        )
        let extracted = GeminiSelectors.extractModalApprovalInfo(from: [zhDeleteChatModal, realOAuthModal])
        #expect(extracted?.prompt.contains("Allow Gemini to read your calendar events?") == true)
        #expect(extracted?.buttons == ["Allow", "Cancel"])
    }
}
