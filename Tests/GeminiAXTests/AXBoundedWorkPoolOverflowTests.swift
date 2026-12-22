@preconcurrency import ApplicationServices
import Dispatch
import Foundation
import Testing

@testable import GeminiAX

@Suite("AXBoundedWorkPool Overflow & Strict Whitelist")
struct AXBoundedWorkPoolOverflowTests {
    @Test("AXClient.isActionPotentiallyDelivered enforces strict 4-code whitelist")
    func strictFourCodeWhitelist() {
        let potentiallyDeliveredCodes: [AXError] = [
            .success,
            .cannotComplete,
            .failure,
            .attributeUnsupported,
        ]
        for code in potentiallyDeliveredCodes {
            #expect(AXClient.isActionPotentiallyDelivered(code) == true)
        }

        let hardErrorCodes: [AXError] = [
            .invalidUIElement,
            .apiDisabled,
            .actionUnsupported,
            .illegalArgument,
            .notImplemented,
            .noValue,
        ]
        for code in hardErrorCodes {
            #expect(AXClient.isActionPotentiallyDelivered(code) == false)
        }
    }

    @Test("AXAsyncPressToken initial and normal completion states")
    func tokenNormalCompletionStates() {
        let initial = AXAsyncPressToken()
        #expect(initial.isFinished == false)
        #expect(initial.resultError == nil)
        #expect(initial.didOverflow == false)
        #expect(initial.isPotentiallyDelivered == false)
        #expect(initial.snapshot == AXAsyncPressToken.State())

        let delivered = AXAsyncPressToken()
        delivered.complete(with: .cannotComplete)
        #expect(delivered.isFinished == true)
        #expect(delivered.resultError == .cannotComplete)
        #expect(delivered.didOverflow == false)
        #expect(delivered.isPotentiallyDelivered == true)
        #expect(
            delivered.snapshot
                == AXAsyncPressToken.State(
                    finished: true, error: .cannotComplete, didOverflow: false))

        let hardError = AXAsyncPressToken()
        hardError.complete(with: .invalidUIElement)
        #expect(hardError.isFinished == true)
        #expect(hardError.resultError == .invalidUIElement)
        #expect(hardError.didOverflow == false)
        #expect(hardError.isPotentiallyDelivered == false)
    }

    @Test("AXAsyncPressToken overflow never masquerades as potentially delivered")
    func tokenOverflowSentinelBlocksPotentiallyDelivered() {
        let token = AXAsyncPressToken()
        token.complete(with: .cannotComplete, didOverflow: true)

        let snap = token.snapshot
        #expect(snap.finished == true)
        #expect(snap.error == .cannotComplete)
        #expect(snap.didOverflow == true)
        #expect(token.isFinished == true)
        #expect(token.resultError == .cannotComplete)
        #expect(token.didOverflow == true)
        #expect(token.isPotentiallyDelivered == false)
    }

    @Test("AXBoundedWorkPool full-load overflow sets token didOverflow atomically")
    func boundedWorkPoolOverflowMarksTokenAtomically() {
        let pool = AXBoundedWorkPool(
            label: "com.gdd.test.overflow-sentinel",
            maxConcurrency: 1,
            maxPending: 1
        )
        let started = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let pendingDone = DispatchSemaphore(value: 0)

        let acceptedActive = pool.enqueue {
            started.signal()
            _ = release.wait(timeout: .now() + 5)
        }
        #expect(acceptedActive == true)
        #expect(started.wait(timeout: .now() + 2) == .success)

        let acceptedPending = pool.enqueue {
            pendingDone.signal()
        }
        #expect(acceptedPending == true)

        let overflowToken = AXAsyncPressToken()
        let acceptedOverflow = pool.enqueue(
            {
                overflowToken.complete(with: .success)
            },
            onOverflow: {
                overflowToken.complete(with: .cannotComplete, didOverflow: true)
            }
        )
        #expect(acceptedOverflow == false)
        #expect(overflowToken.isFinished == true)
        #expect(overflowToken.resultError == .cannotComplete)
        #expect(overflowToken.didOverflow == true)
        #expect(overflowToken.isPotentiallyDelivered == false)
        #expect(
            overflowToken.snapshot
                == AXAsyncPressToken.State(
                    finished: true, error: .cannotComplete, didOverflow: true))

        release.signal()
        #expect(pendingDone.wait(timeout: .now() + 2) == .success)
    }
}
