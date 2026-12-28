import Foundation
@testable import GeminiAX
import os
import Testing

@Suite("AXFrontmost Stuck-State Guard & Sidebar GC Ghost-Delete Prevention")
struct FrontmostAndGhostDeleteFixTests {
    @Test("resolveGeminiFrontmost overrides stuck AXFrontmost without trusting stale isActive over live false")
    func resolveGeminiFrontmostOverridesStuckAXFrontmost() {
        let otherConfirmedFront = LiveGeminiWindowPositioner.FocusedAppSnapshot(
            pid: 63436,
            bundleIdentifier: "com.google.antigravity",
            isRegularApp: true,
            fromSystemFocusedAX: true,
            axFrontmost: true)

        // Core live bug: Gemini's per-app AXFrontmost stuck true while Antigravity holds live focus.
        #expect(
            LiveGeminiWindowPositioner.resolveGeminiFrontmost(
                geminiPID: 3518,
                geminiIsActive: false,
                geminiAXFrontmost: true,
                focusedApp: otherConfirmedFront) == false)

        // Even if NSRunningApplication.isActive is stale in a background daemon, live AXFrontmost
        // on the other regular app still breaks the contradiction cleanly.
        #expect(
            LiveGeminiWindowPositioner.resolveGeminiFrontmost(
                geminiPID: 3518,
                geminiIsActive: true,
                geminiAXFrontmost: true,
                focusedApp: otherConfirmedFront) == false)

        // Carbon P0-1: When live AX explicitly says the other regular app is NOT frontmost
        // (e.g. nonactivating floating panel), stale geminiIsActive == false MUST NOT override.
        let otherNotFront = LiveGeminiWindowPositioner.FocusedAppSnapshot(
            pid: 70001,
            bundleIdentifier: "com.googlecode.iterm2",
            isRegularApp: true,
            fromSystemFocusedAX: true,
            axFrontmost: false)
        #expect(
            LiveGeminiWindowPositioner.resolveGeminiFrontmost(
                geminiPID: 3518,
                geminiIsActive: false,
                geminiAXFrontmost: true,
                focusedApp: otherNotFront) == true)

        // When other regular app's AXFrontmost is unreadable (nil), fall back to !geminiIsActive.
        let otherAXNil = LiveGeminiWindowPositioner.FocusedAppSnapshot(
            pid: 70002,
            bundleIdentifier: "com.apple.Safari",
            isRegularApp: true,
            fromSystemFocusedAX: true,
            axFrontmost: nil)
        #expect(
            LiveGeminiWindowPositioner.resolveGeminiFrontmost(
                geminiPID: 3518,
                geminiIsActive: false,
                geminiAXFrontmost: true,
                focusedApp: otherAXNil) == false)
        #expect(
            LiveGeminiWindowPositioner.resolveGeminiFrontmost(
                geminiPID: 3518,
                geminiIsActive: true,
                geminiAXFrontmost: true,
                focusedApp: otherAXNil) == true)

        // Neon P1-2: Non-system AX fallback (NSWorkspace) must NOT override geminiAXFrontmost == true.
        let workspaceFallback = LiveGeminiWindowPositioner.FocusedAppSnapshot(
            pid: 63436,
            bundleIdentifier: "com.google.antigravity",
            isRegularApp: true,
            fromSystemFocusedAX: false,
            axFrontmost: true)
        #expect(
            LiveGeminiWindowPositioner.resolveGeminiFrontmost(
                geminiPID: 3518,
                geminiIsActive: false,
                geminiAXFrontmost: true,
                focusedApp: workspaceFallback) == true)
    }

    @Test("resolveGeminiFrontmost preserves true for real focus/overlays and false for background AXShowMenu")
    func resolveGeminiFrontmostPreservesTrueForRealFocusAndOverlays() {
        let geminiFocused = LiveGeminiWindowPositioner.FocusedAppSnapshot(
            pid: 3518,
            bundleIdentifier: AXClient.geminiBundleIdentifier,
            isRegularApp: true,
            fromSystemFocusedAX: true,
            axFrontmost: true)
        #expect(
            LiveGeminiWindowPositioner.resolveGeminiFrontmost(
                geminiPID: 3518,
                geminiIsActive: true,
                geminiAXFrontmost: true,
                focusedApp: geminiFocused) == true)

        // Different PID but matching Gemini bundle identifier must still count as Gemini.
        let geminiHelperBundle = LiveGeminiWindowPositioner.FocusedAppSnapshot(
            pid: 9998,
            bundleIdentifier: AXClient.geminiBundleIdentifier,
            isRegularApp: true,
            fromSystemFocusedAX: true,
            axFrontmost: true)
        #expect(
            LiveGeminiWindowPositioner.resolveGeminiFrontmost(
                geminiPID: 3518,
                geminiIsActive: false,
                geminiAXFrontmost: true,
                focusedApp: geminiHelperBundle) == true)

        // Background AXShowMenu can briefly move kAXFocusedApplicationAttribute to Gemini while
        // Gemini's own kAXFrontmostAttribute remains false; must NOT falsely abort sidebar GC.
        #expect(
            LiveGeminiWindowPositioner.resolveGeminiFrontmost(
                geminiPID: 3518,
                geminiIsActive: false,
                geminiAXFrontmost: false,
                focusedApp: geminiFocused) == false)

        // IME / Spotlight / menu bar overlay (non-regular policy) while Gemini reports AXFrontmost
        // OR while Gemini AXFrontmost timed out (nil) with Gemini still active (Carbon P1-1).
        let imeOverlay = LiveGeminiWindowPositioner.FocusedAppSnapshot(
            pid: 9999,
            bundleIdentifier: "com.apple.inputmethod.SCIM",
            isRegularApp: false,
            fromSystemFocusedAX: true,
            axFrontmost: false)
        #expect(
            LiveGeminiWindowPositioner.resolveGeminiFrontmost(
                geminiPID: 3518,
                geminiIsActive: true,
                geminiAXFrontmost: true,
                focusedApp: imeOverlay) == true)
        #expect(
            LiveGeminiWindowPositioner.resolveGeminiFrontmost(
                geminiPID: 3518,
                geminiIsActive: true,
                geminiAXFrontmost: nil,
                focusedApp: imeOverlay) == true)

        // When Gemini AXFrontmost is nil and another regular app is focused -> false.
        let otherRegular = LiveGeminiWindowPositioner.FocusedAppSnapshot(
            pid: 63436,
            bundleIdentifier: "com.google.antigravity",
            isRegularApp: true,
            fromSystemFocusedAX: true,
            axFrontmost: nil)
        #expect(
            LiveGeminiWindowPositioner.resolveGeminiFrontmost(
                geminiPID: 3518,
                geminiIsActive: true,
                geminiAXFrontmost: nil,
                focusedApp: otherRegular) == false)

        // Fallback when live system focus is unavailable or AXFrontmost is nil.
        #expect(
            LiveGeminiWindowPositioner.resolveGeminiFrontmost(
                geminiPID: 3518,
                geminiIsActive: false,
                geminiAXFrontmost: true,
                focusedApp: nil) == true)
        #expect(
            LiveGeminiWindowPositioner.resolveGeminiFrontmost(
                geminiPID: 3518,
                geminiIsActive: false,
                geminiAXFrontmost: nil,
                focusedApp: geminiFocused) == true)
        #expect(
            LiveGeminiWindowPositioner.resolveGeminiFrontmost(
                geminiPID: 3518,
                geminiIsActive: true,
                geminiAXFrontmost: nil,
                focusedApp: nil) == true)
    }

    @Test("SidebarDeleteProbe blocks blank reloads/unreadable outline while allowing last-chat deletion")
    func sidebarDeleteProbeHandlesBlankReloadAndLastChat() {
        let blankReload = GeminiDriver.SidebarDeleteProbe(
            outlineFound: true, hasOpenModals: false,
            rowVisible: false, visibleRowCount: 0, totalRowCount: 42)
        #expect(blankReload.appearsGone == false)

        let unreadableOutline = GeminiDriver.SidebarDeleteProbe(
            outlineFound: false, hasOpenModals: false,
            rowVisible: false, visibleRowCount: 0, totalRowCount: 0)
        #expect(unreadableOutline.appearsGone == false)

        let stillVisible = GeminiDriver.SidebarDeleteProbe(
            outlineFound: true, hasOpenModals: false,
            rowVisible: true, visibleRowCount: 14, totalRowCount: 42)
        #expect(stillVisible.appearsGone == false)

        let genuinelyEmptySidebar = GeminiDriver.SidebarDeleteProbe(
            outlineFound: true, hasOpenModals: false,
            rowVisible: false, visibleRowCount: 0, totalRowCount: 0)
        #expect(genuinelyEmptySidebar.appearsGone == true)

        // Carbon P1-2: Last conversation deleted while section header row remains hydrated.
        let headerOnlyRemaining = GeminiDriver.SidebarDeleteProbe(
            outlineFound: true, hasOpenModals: false,
            rowVisible: false, visibleRowCount: 1, totalRowCount: 1)
        #expect(headerOnlyRemaining.appearsGone == true)

        let modalStillOpen = GeminiDriver.SidebarDeleteProbe(
            outlineFound: true, hasOpenModals: true,
            rowVisible: false, visibleRowCount: 14, totalRowCount: 42)
        #expect(modalStillOpen.appearsGone == false)
    }

    @Test("confirmSidebarRowDeletionSettled blocks offscreen shift, rollback, abort, and unconfirmed non-shrink")
    func confirmSidebarRowDeletionSettledBlocksGhostDeletes() async {
        let goneProbe = GeminiDriver.SidebarDeleteProbe(
            outlineFound: true, hasOpenModals: false,
            rowVisible: false, visibleRowCount: 14, totalRowCount: 41)
        let modalProbe = GeminiDriver.SidebarDeleteProbe(
            outlineFound: true, hasOpenModals: true,
            rowVisible: false, visibleRowCount: 14, totalRowCount: 42)
        let visibleAgainProbe = GeminiDriver.SidebarDeleteProbe(
            outlineFound: true, hasOpenModals: false,
            rowVisible: true, visibleRowCount: 14, totalRowCount: 42)

        // 1. Row shifted offscreen (not in visibleRows, still present in full outline) -> rejected.
        let offscreen = await GeminiDriver.confirmSidebarRowDeletionSettled(
            afterConfirmPress: true,
            settleNanoseconds: 0,
            inspectProbe: { goneProbe },
            existsAnywhereInOutline: { true })
        #expect(offscreen == false)

        // 2. Optimistic UI rollback to offscreen row after settle -> rejected.
        let offscreenRollbackStep = OSAllocatedUnfairLock(initialState: 0)
        let offscreenRollback = await GeminiDriver.confirmSidebarRowDeletionSettled(
            afterConfirmPress: true,
            settleNanoseconds: 1,
            sleepFn: { _ in },
            inspectProbe: { goneProbe },
            existsAnywhereInOutline: {
                let n = offscreenRollbackStep.withLock { s -> Int in
                    s += 1
                    return s
                }
                return n > 1
            })
        #expect(offscreenRollback == false)

        // 3. Optimistic UI rollback back into visible rows -> rejected.
        let rollbackStep = OSAllocatedUnfairLock(initialState: 0)
        let rollback = await GeminiDriver.confirmSidebarRowDeletionSettled(
            afterConfirmPress: true,
            settleNanoseconds: 1,
            sleepFn: { _ in },
            inspectProbe: {
                let n = rollbackStep.withLock { s -> Int in
                    s += 1
                    return s
                }
                return n == 1 ? goneProbe : visibleAgainProbe
            },
            existsAnywhereInOutline: { rollbackStep.withLock { $0 > 1 } })
        #expect(rollback == false)

        // 4. Pre-confirm late confirmation sheet appears during 220ms settle -> rejected.
        let sheetStep = OSAllocatedUnfairLock(initialState: 0)
        let preConfirmSlept = OSAllocatedUnfairLock<UInt64>(initialState: 0)
        let lateSheet = await GeminiDriver.confirmSidebarRowDeletionSettled(
            afterConfirmPress: false,
            beforeTotalRowCount: 42,
            sleepFn: { ns in preConfirmSlept.withLock { $0 = ns } },
            inspectProbe: {
                let n = sheetStep.withLock { s -> Int in
                    s += 1
                    return s
                }
                return n == 1 ? goneProbe : modalProbe
            },
            existsAnywhereInOutline: { false })
        #expect(lateSheet == false)
        #expect(preConfirmSlept.withLock { $0 } == 220_000_000)

        // 5. Pre-confirm branch rejects if totalRowCount did not shrink (Neon P1-1).
        let unshrunkPreConfirm = await GeminiDriver.confirmSidebarRowDeletionSettled(
            afterConfirmPress: false,
            beforeTotalRowCount: 41,
            settleNanoseconds: 0,
            preConfirmSettleNanoseconds: 0,
            inspectProbe: { goneProbe },
            existsAnywhereInOutline: { false })
        #expect(unshrunkPreConfirm == false)

        // 6. Mid-settle abort flips true -> rejected.
        let abortedMidSettle = OSAllocatedUnfairLock(initialState: false)
        let abortedOut = await GeminiDriver.confirmSidebarRowDeletionSettled(
            afterConfirmPress: true,
            settleNanoseconds: 1,
            sleepFn: { _ in abortedMidSettle.withLock { $0 = true } },
            isAborted: { abortedMidSettle.withLock { $0 } },
            inspectProbe: { goneProbe },
            existsAnywhereInOutline: { false })
        #expect(abortedOut == false)

        // 7. Genuine deletion: absent before & after settle across both visible rows and outline.
        let sleptNs = OSAllocatedUnfairLock<UInt64>(initialState: 0)
        let confirmed = await GeminiDriver.confirmSidebarRowDeletionSettled(
            afterConfirmPress: true,
            settleNanoseconds: 160_000_000,
            sleepFn: { ns in sleptNs.withLock { $0 = ns } },
            inspectProbe: { goneProbe },
            existsAnywhereInOutline: { false })
        #expect(confirmed == true)
        #expect(sleptNs.withLock { $0 } == 160_000_000)
    }

    @Test("executeSidebarSweep guards outline loss, hidden scrollbar, blank bottom, and full-page delete jumps")
    func executeSidebarSweepPreventsFalseMissingAcrossAllBypasses() async {
        // 1. Disjoint post-delete viewport jump -> notVisible (never alreadyMissing).
        let step1 = OSAllocatedUnfairLock(initialState: 0)
        let disjointJump = await GeminiDriver.executeSidebarSweep(
            targetIds: ["c_del_1", "c_skipped_2"], allowScroll: true, maxDeletes: nil,
            scrollSettleNanoseconds: 0, bottomConfirmDelayNanoseconds: 0,
            inspectPage: {
                let n = step1.withLock { s -> Int in
                    s += 1
                    return s
                }
                return n == 1
                    ? GeminiDriver.SidebarPageSnapshot(
                        visibleIds: ["c_del_1", "c_keep_a"], totalRowCount: 40, scrollValue: 0.0,
                        hasVerticalScrollBar: true, draftDisposition: .clear)
                    : GeminiDriver.SidebarPageSnapshot(
                        visibleIds: ["c_keep_z"], totalRowCount: 39, scrollValue: 1.0,
                        hasVerticalScrollBar: true, draftDisposition: .clear)
            },
            scrollTo: { _ in true }, resetScrollToTop: {}, canDelete: nil, shouldAbort: nil,
            deleteVisibleRow: { cid, _ in cid == "c_del_1" })
        #expect(disjointJump.deletedIds == ["c_del_1"])
        #expect(disjointJump.alreadyMissingIds.isEmpty)
        #expect(disjointJump.notVisibleInSidebarIds == ["c_skipped_2"])

        // 2. Full-page deletion (surviving.isEmpty) -> sets sawPageJumpGap -> notVisible (Carbon P1-5 / Neon P0-2).
        let step2 = OSAllocatedUnfairLock(initialState: 0)
        let fullPageDel = await GeminiDriver.executeSidebarSweep(
            targetIds: ["c_del_a", "c_del_b", "c_skipped_c"], allowScroll: true, maxDeletes: nil,
            scrollSettleNanoseconds: 0, bottomConfirmDelayNanoseconds: 0,
            inspectPage: {
                let n = step2.withLock { s -> Int in
                    s += 1
                    return s
                }
                return n == 1
                    ? GeminiDriver.SidebarPageSnapshot(
                        visibleIds: ["c_del_a", "c_del_b"], totalRowCount: 30, scrollValue: 0.0,
                        hasVerticalScrollBar: true, draftDisposition: .clear)
                    : GeminiDriver.SidebarPageSnapshot(
                        visibleIds: ["c_tail_1"], totalRowCount: 28, scrollValue: 1.0,
                        hasVerticalScrollBar: true, draftDisposition: .clear)
            },
            scrollTo: { _ in true }, resetScrollToTop: {}, canDelete: nil, shouldAbort: nil,
            deleteVisibleRow: { cid, _ in cid == "c_del_a" || cid == "c_del_b" })
        #expect(fullPageDel.deletedIds == ["c_del_a", "c_del_b"])
        #expect(fullPageDel.alreadyMissingIds.isEmpty)
        #expect(fullPageDel.notVisibleInSidebarIds == ["c_skipped_c"])

        // 3. Blank frame immediately after delete -> sets sawPageJumpGap -> notVisible (Neon P0-2).
        let step3 = OSAllocatedUnfairLock(initialState: 0)
        let blankAfterDel = await GeminiDriver.executeSidebarSweep(
            targetIds: ["c_del_1", "c_skipped_2"], allowScroll: true, maxDeletes: nil,
            scrollSettleNanoseconds: 0, bottomConfirmDelayNanoseconds: 0,
            inspectPage: {
                let n = step3.withLock { s -> Int in
                    s += 1
                    return s
                }
                if n == 1 {
                    return GeminiDriver.SidebarPageSnapshot(
                        visibleIds: ["c_del_1", "c_keep_a"], totalRowCount: 30, scrollValue: 0.0,
                        hasVerticalScrollBar: true, draftDisposition: .clear)
                }
                if n == 2 {
                    return GeminiDriver.SidebarPageSnapshot(
                        visibleIds: [], totalRowCount: 29, scrollValue: 0.5,
                        hasVerticalScrollBar: true, draftDisposition: .clear)
                }
                return GeminiDriver.SidebarPageSnapshot(
                    visibleIds: ["c_keep_z"], totalRowCount: 29, scrollValue: 1.0,
                    hasVerticalScrollBar: true, draftDisposition: .clear)
            },
            scrollTo: { _ in true }, resetScrollToTop: {}, canDelete: nil, shouldAbort: nil,
            deleteVisibleRow: { cid, _ in cid == "c_del_1" })
        #expect(blankAfterDel.alreadyMissingIds.isEmpty)
        #expect(blankAfterDel.notVisibleInSidebarIds == ["c_skipped_2"])

        // 4. Outline unreadable (outlineFound == false) -> notVisible, NEVER alreadyMissing (Neon P0-1).
        let unreadable = await GeminiDriver.executeSidebarSweep(
            targetIds: ["c_alive_1"], allowScroll: true, maxDeletes: nil,
            scrollSettleNanoseconds: 0, bottomConfirmDelayNanoseconds: 0,
            inspectPage: {
                GeminiDriver.SidebarPageSnapshot(
                    visibleIds: [], totalRowCount: 0, scrollValue: nil,
                    hasVerticalScrollBar: false, draftDisposition: .clear,
                    usedNativeVisibleRows: false, visibleRowCount: 0, outlineFound: false)
            },
            scrollTo: { _ in false }, resetScrollToTop: {}, canDelete: nil, shouldAbort: nil,
            deleteVisibleRow: { _, _ in false })
        #expect(unreadable.alreadyMissingIds.isEmpty)
        #expect(unreadable.notVisibleInSidebarIds == ["c_alive_1"])

        // 5. Hidden macOS scrollbar with offscreen rows (totalRowCount > visRows) -> notVisible (Neon P0-1).
        let hiddenBar = await GeminiDriver.executeSidebarSweep(
            targetIds: ["c_offscreen_1"], allowScroll: true, maxDeletes: nil,
            scrollSettleNanoseconds: 0, bottomConfirmDelayNanoseconds: 0,
            inspectPage: {
                GeminiDriver.SidebarPageSnapshot(
                    visibleIds: ["c_p1", "c_p2"], totalRowCount: 50, scrollValue: nil,
                    hasVerticalScrollBar: false, draftDisposition: .clear)
            },
            scrollTo: { _ in false }, resetScrollToTop: {}, canDelete: nil, shouldAbort: nil,
            deleteVisibleRow: { _, _ in false })
        #expect(hiddenBar.alreadyMissingIds.isEmpty)
        #expect(hiddenBar.notVisibleInSidebarIds == ["c_offscreen_1"])

        // 6. Blank bottom redraw (visibleIds == [], totalRowCount > 0) -> notVisible (Neon P0-1).
        let blankBottom = await GeminiDriver.executeSidebarSweep(
            targetIds: ["c_alive_2"], allowScroll: true, maxDeletes: nil,
            scrollSettleNanoseconds: 0, bottomConfirmDelayNanoseconds: 0,
            inspectPage: {
                GeminiDriver.SidebarPageSnapshot(
                    visibleIds: [], totalRowCount: 40, scrollValue: 1.0,
                    hasVerticalScrollBar: true, draftDisposition: .clear)
            },
            scrollTo: { _ in true }, resetScrollToTop: {}, canDelete: nil, shouldAbort: nil,
            deleteVisibleRow: { _, _ in false })
        #expect(blankBottom.alreadyMissingIds.isEmpty)
        #expect(blankBottom.notVisibleInSidebarIds == ["c_alive_2"])

        // 7. Positive regression: clean overlapping post-delete scan to bottom still marks absent as alreadyMissing.
        let step7 = OSAllocatedUnfairLock(initialState: 0)
        let cleanAbsent = await GeminiDriver.executeSidebarSweep(
            targetIds: ["c_del_1", "c_truly_absent"], allowScroll: true, maxDeletes: nil,
            scrollSettleNanoseconds: 0, bottomConfirmDelayNanoseconds: 0,
            inspectPage: {
                let n = step7.withLock { s -> Int in
                    s += 1
                    return s
                }
                return n == 1
                    ? GeminiDriver.SidebarPageSnapshot(
                        visibleIds: ["c_del_1", "c_keep_a"], totalRowCount: 2, scrollValue: 0.0,
                        hasVerticalScrollBar: false, draftDisposition: .clear)
                    : GeminiDriver.SidebarPageSnapshot(
                        visibleIds: ["c_keep_a"], totalRowCount: 1, scrollValue: 0.0,
                        hasVerticalScrollBar: false, draftDisposition: .clear)
            },
            scrollTo: { _ in false }, resetScrollToTop: {}, canDelete: nil, shouldAbort: nil,
            deleteVisibleRow: { cid, _ in cid == "c_del_1" })
        #expect(cleanAbsent.deletedIds == ["c_del_1"])
        #expect(cleanAbsent.alreadyMissingIds == ["c_truly_absent"])
        #expect(cleanAbsent.notVisibleInSidebarIds.isEmpty)
    }
}
