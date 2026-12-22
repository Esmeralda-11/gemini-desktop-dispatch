import Foundation
import Testing

@testable import GDDCore
@testable import GeminiAX

@Suite("v5.9.0 Unified Batch 1 AX Regressions: Ghost AXSystemDialog, Session Freeze & Empty-Retry Modal")
struct V590UnifiedBatch1AXTests {
    @Test("B1.5: isSubstantiveModalContainer filters empty non-modal AXSystemDialog shells across all 5 cases")
    func b15EmptyNonModalGhostDialogFiltered() {
        // 1. AXSheet always true even when empty/hydrating
        let emptySheet = AXNode(role: "AXSheet", children: [AXNode(role: "AXGroup")])
        #expect(AXClient.isSubstantiveModalContainer(node: emptySheet, isAXModal: false) == true)

        // 2. isAXModal == true always true even when empty/hydrating
        let axModalWindow = AXNode(
            role: "AXWindow", subrole: "AXSystemDialog", children: [AXNode(role: "AXGroup")])
        #expect(AXClient.isSubstantiveModalContainer(node: axModalWindow, isAXModal: true) == true)

        // 3. Empty non-modal AXSystemDialog (SwiftUI ghost hosting view) -> false
        let ghostShell = AXNode(
            role: "AXWindow", subrole: "AXSystemDialog", title: "   ",
            children: [
                AXNode(
                    role: "AXGroup",
                    children: [
                        AXNode(role: "AXGroup", identifier: "AXHostingView"),
                        AXNode(role: "AXScrollArea", children: [AXNode(role: "AXLayoutArea")]),
                    ])
            ])
        #expect(AXClient.isSubstantiveModalContainer(node: ghostShell, isAXModal: false) == false)

        // 4. Non-modal AXSystemDialog containing substantive text -> true
        let textDialog = AXNode(
            role: "AXWindow", subrole: "AXSystemDialog",
            children: [AXNode(role: "AXGroup", description: "Allow tool execution?")])
        #expect(AXClient.isSubstantiveModalContainer(node: textDialog, isAXModal: false) == true)

        // 5. Non-modal AXSystemDialog containing interactive control (AXButton) -> true
        let btnDialog = AXNode(
            role: "AXWindow", subrole: "AXSystemDialog",
            children: [AXNode(role: "AXGroup", children: [AXNode(role: "AXButton")])])
        #expect(AXClient.isSubstantiveModalContainer(node: btnDialog, isAXModal: false) == true)
    }

    @Test("B1.1: VirtualStageManager.isFrozenBySystemSleepOrScreenLock freezes on sleep/lock but NOT displaySleep")
    func b11VirtualStageHardFreezeExcludesDisplaySleep() async {
        let manager = VirtualStageManager(
            screenLockReader: { false },
            moveVerifyDelayNanoseconds: 0, topologySettleDelayNanoseconds: 0)
        #expect(manager.isFrozenBySystemSleepOrScreenLock == false)

        // displaySleep alone must NOT freeze (allows parked asleep continuation & gdd gc)
        manager.recordSleepOrLockEvent(reason: "screens_sleep")
        #expect(manager.isFrozenBySystemSleepOrScreenLock == false)

        // screenLocked freezes synchronously
        manager.recordSleepOrLockEvent(reason: "screen_locked")
        #expect(manager.isFrozenBySystemSleepOrScreenLock == true)
        manager.setScreenLockLatched(false)
        #expect(manager.isFrozenBySystemSleepOrScreenLock == false)

        // systemSleep freezes synchronously
        manager.recordSleepOrLockEvent(reason: "system_sleep")
        #expect(manager.isFrozenBySystemSleepOrScreenLock == true)
        manager.setSleepPaused(false)
        #expect(manager.isFrozenBySystemSleepOrScreenLock == false)
    }

    @Test("S1-EmptyRetry: resolveEmptyDoneTurnWithBackoff propagates windowBlockedByModal immediately")
    func s1EmptyRetryPropagatesWindowBlockedByModal() async throws {
        var calls = 0
        await #expect(throws: DriverError.self) {
            _ = try await GeminiDriver.resolveEmptyDoneTurnWithBackoff(
                conversationId: "c_retry_1", expectedPromptPrefix: "hi", elapsed: 1.0,
                backoffNanoseconds: [0, 0, 0],
                snapshotter: {
                    calls += 1
                    throw DriverError.windowBlockedByModal("Blocked by another conversation modal.")
                })
        }
        // Must immediately rethrow on first attempt rather than retrying all 3 backoff slots
        #expect(calls == 1)
    }
}
