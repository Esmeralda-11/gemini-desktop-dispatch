import Darwin
import Foundation
@testable import GDDCore
import Testing

@Suite("Virtual Stage Contract, Pure Topology Planner & Unix Socket Client")
struct StageContractTests {
    @Test("Headless vs physical display recognition distinguishes 0-screen, OS dummy placeholders, MacBook builtin, and real external monitors")
    func headlessEnvironmentDetection() {
        // 1. Zero online displays -> headless.
        #expect(StageTopologyPlanner.isHeadlessEnvironment(displays: []) == true)

        // 2. Single non-builtin display with unknown EDID vendor ('unkn' / 0) or placeholder name -> headless.
        let unknPlaceholder = DisplayInfo(
            id: 10,
            frame: StageRect(x: 0, y: 0, width: 1024, height: 768),
            isMain: true,
            isBuiltin: false,
            vendorNumber: StageDisplayConstants.unknownEDIDVendorID,
            name: "Display"
        )
        #expect(StageTopologyPlanner.isHeadlessEnvironment(displays: [unknPlaceholder]) == true)

        let zeroVendorPlaceholder = DisplayInfo(
            id: 11,
            frame: StageRect(x: 0, y: 0, width: 1280, height: 720),
            isMain: true,
            isBuiltin: false,
            vendorNumber: 0,
            name: nil
        )
        #expect(StageTopologyPlanner.isHeadlessEnvironment(displays: [zeroVendorPlaceholder]) == true)

        let namedHeadlessDummy = DisplayInfo(
            id: 12,
            frame: StageRect(x: 0, y: 0, width: 1920, height: 1080),
            isMain: true,
            isBuiltin: false,
            vendorNumber: 0x1234,
            name: "Headless Dummy Framebuffer"
        )
        #expect(StageTopologyPlanner.isHeadlessEnvironment(displays: [namedHeadlessDummy]) == true)

        // 3. MacBook built-in Retina screen -> NOT headless.
        let macbookBuiltin = DisplayInfo(
            id: 1,
            frame: StageRect(x: 0, y: 0, width: 1512, height: 982),
            isMain: true,
            isBuiltin: true,
            vendorNumber: 0x0610,
            modelNumber: 0xA050,
            name: "Built-in Liquid Retina XDR Display"
        )
        #expect(StageTopologyPlanner.isHeadlessEnvironment(displays: [macbookBuiltin]) == false)

        // 4. Mac mini / Mac Studio with 1 real physical external monitor -> NOT headless.
        let realExternalDell = DisplayInfo(
            id: 2,
            frame: StageRect(x: 0, y: 0, width: 2560, height: 1440),
            isMain: true,
            isBuiltin: false,
            vendorNumber: 0x10AC,
            modelNumber: 0xD0B3,
            serialNumber: 889900,
            name: "DELL U2723QE"
        )
        #expect(StageTopologyPlanner.isHeadlessEnvironment(displays: [realExternalDell]) == false)
    }

    @Test("Dynamic 16px-aligned stage resolution adapts to 1286px+ window widths and enforces 1440x900 minimum")
    func stageSizeAlignmentAnd1286pxWindow() {
        // Minimum clamp for compact windows.
        let compact = StageTopologyPlanner.computeStageSize(windowSize: StageSize(width: 960, height: 640))
        #expect(compact == StageSize(width: 1440, height: 900))

        // Real-machine regression: 1286px wide Gemini.app window previously exceeded 1280px stage and silently failed to move.
        // ceil((1286 + 160) / 16) * 16 = ceil(1446 / 16) * 16 = 91 * 16 = 1456 (> 1286 + 160 = 1446!).
        // ceil((820 + 120) / 16) * 16  = ceil(940 / 16) * 16  = 59 * 16 = 944.
        let wide1286 = StageTopologyPlanner.computeStageSize(windowSize: StageSize(width: 1286, height: 820))
        #expect(wide1286 == StageSize(width: 1456, height: 944))
        #expect(Int(wide1286.width) % 16 == 0)
        #expect(Int(wide1286.height) % 16 == 0)
        #expect(wide1286.width >= 1286 + 160)

        // Large desktop window scales smoothly with 16px alignment.
        let large = StageTopologyPlanner.computeStageSize(windowSize: StageSize(width: 1750, height: 1080))
        #expect(large == StageSize(width: 1920, height: 1200))
        #expect(Int(large.width) % 16 == 0)
        #expect(Int(large.height) % 16 == 0)
    }

    @Test("Diagonal stage origin (mainW, mainH) has zero shared edge length, and park/recall origins stay centered inside target screens")
    func diagonalZeroSharedEdgeAndWindowOrigins() {
        let mainFrame = StageRect(x: 0, y: 0, width: 1920, height: 1080)
        let stageOrigin = StageTopologyPlanner.computeDiagonalStageOrigin(mainFrame: mainFrame)
        #expect(stageOrigin == StagePoint(x: 1920, y: 1080))

        let winSize = StageSize(width: 1286, height: 820)
        let stageSize = StageTopologyPlanner.computeStageSize(windowSize: winSize)
        let stageFrame = StageRect(origin: stageOrigin, size: stageSize)

        // Touching strictly at vertex (1920, 1080) shares zero edge length and zero area overlap.
        #expect(mainFrame.intersects(stageFrame) == false)

        let parkOrigin = StageTopologyPlanner.computeParkWindowOrigin(stageFrame: stageFrame, windowSize: winSize)
        let parkedWindow = StageRect(origin: parkOrigin, size: winSize)
        #expect(stageFrame.contains(parkedWindow.center) == true)
        #expect(parkedWindow.minX >= stageFrame.minX)
        #expect(parkedWindow.maxX <= stageFrame.maxX)

        let recallOrigin = StageTopologyPlanner.computeRecallWindowOrigin(mainFrame: mainFrame, windowSize: winSize)
        let recalledWindow = StageRect(origin: recallOrigin, size: winSize)
        #expect(mainFrame.contains(recalledWindow.center) == true)
        #expect(recalledWindow.minY >= 38.0) // Respects macOS menu bar inset
    }

    @Test("Topology planner reuses sufficiently large Crisp external virtual display, ignores real physical monitors, and degrades cleanly when private API is absent")
    func externalCrispReuseAndGracefulFallback() {
        let mainScreen = DisplayInfo(
            id: 1,
            frame: StageRect(x: 0, y: 0, width: 1728, height: 1117),
            isMain: true,
            isBuiltin: true,
            vendorNumber: 0x0610,
            name: "Built-in Retina Display"
        )
        let crispVirtual = DisplayInfo(
            id: 55,
            frame: StageRect(x: 1728, y: 1117, width: 1920, height: 1080),
            isMain: false,
            isBuiltin: false,
            vendorNumber: 0xC215,
            name: "Crisp Virtual Display"
        )
        let physicalDell = DisplayInfo(
            id: 66,
            frame: StageRect(x: -2560, y: 0, width: 2560, height: 1440),
            isMain: false,
            isBuiltin: false,
            vendorNumber: 0x10AC,
            name: "DELL U2723QE"
        )

        let winSize = StageSize(width: 1286, height: 820)

        // 1. Crisp virtual display >= 1456x944 is reused automatically (even if CGVirtualDisplay API were unavailable!).
        let reusePlan = StageTopologyPlanner.planTopology(
            displays: [mainScreen, physicalDell, crispVirtual],
            windowSize: winSize,
            preferReuseExternal: true,
            virtualDisplayAvailable: false
        )
        let expectedOrigin = StageTopologyPlanner.computeParkWindowOrigin(stageFrame: crispVirtual.frame, windowSize: winSize)
        #expect(reusePlan == .reuseExistingStage(display: crispVirtual, parkOrigin: expectedOrigin))

        // 2. Physical second monitor alone (without Crisp) is NEVER hijacked as a hidden stage;
        // creates a new virtual stage beyond the union bottom-right corner `(max(maxX), max(maxY))` so no screen overlaps.
        let dualPhysicalPlan = StageTopologyPlanner.planTopology(
            displays: [mainScreen, physicalDell],
            windowSize: winSize,
            preferReuseExternal: true,
            virtualDisplayAvailable: true
        )
        #expect(
            dualPhysicalPlan == .createSingleStage(
                mainDisplay: mainScreen,
                stageSize: StageSize(width: 1456, height: 944),
                stageOrigin: StagePoint(x: 1728, y: 1440)
            )
        )

        // 2b. Left main + right physical monitor standard layout: stage must NOT overlap the right physical monitor!
        let rightPhysicalDell = DisplayInfo(
            id: 67,
            frame: StageRect(x: 1728, y: 0, width: 2560, height: 1440),
            isMain: false,
            isBuiltin: false,
            vendorNumber: 0x10AC,
            name: "DELL U2723QE"
        )
        let rightDualPlan = StageTopologyPlanner.planTopology(
            displays: [mainScreen, rightPhysicalDell],
            windowSize: winSize,
            preferReuseExternal: true,
            virtualDisplayAvailable: true
        )
        #expect(
            rightDualPlan == .createSingleStage(
                mainDisplay: mainScreen,
                stageSize: StageSize(width: 1456, height: 944),
                stageOrigin: StagePoint(x: 4288, y: 1440)
            )
        )
        if case .createSingleStage(_, let size, let origin) = rightDualPlan {
            let newStageRect = StageRect(origin: origin, size: size)
            #expect(!newStageRect.intersects(mainScreen.frame))
            #expect(!newStageRect.intersects(rightPhysicalDell.frame))
        }

        // 3. Undersized Crisp display (e.g. 1280x800 < 1440x900) is NOT reused for a 1286px window; creates properly sized stage beyond union corner.
        let tinyCrisp = DisplayInfo(
            id: 56,
            frame: StageRect(x: 1728, y: 0, width: 1280, height: 800),
            isMain: false,
            isBuiltin: false,
            vendorNumber: 0xC215,
            name: "Crisp"
        )
        let resizePlan = StageTopologyPlanner.planTopology(
            displays: [mainScreen, tinyCrisp],
            windowSize: winSize,
            preferReuseExternal: true,
            virtualDisplayAvailable: true
        )
        #expect(
            resizePlan == .createSingleStage(
                mainDisplay: mainScreen,
                stageSize: StageSize(width: 1456, height: 944),
                stageOrigin: StagePoint(x: 3008, y: 1117)
            )
        )

        // 3b. Live Crisp virtual display (vendor 0xEEEE, 1440x900) is reused even when display name is nil off-main-thread.
        let liveCrispMain = DisplayInfo(
            id: 20,
            frame: StageRect(x: 0, y: 0, width: 1920, height: 1080),
            isMain: true,
            isBuiltin: false,
            vendorNumber: StageDisplayConstants.crispVendorID,
            name: nil
        )
        let liveCrispStage = DisplayInfo(
            id: 22,
            frame: StageRect(x: 1920, y: 1080, width: 1440, height: 900),
            isMain: false,
            isBuiltin: false,
            vendorNumber: StageDisplayConstants.crispVendorID,
            name: nil
        )
        let crispReusePlan = StageTopologyPlanner.planTopology(
            displays: [liveCrispMain, liveCrispStage],
            windowSize: StageSize(width: 1286, height: 752),
            preferReuseExternal: true,
            virtualDisplayAvailable: true
        )
        #expect(
            crispReusePlan == .reuseExistingStage(
                display: liveCrispStage,
                parkOrigin: StagePoint(x: 1997, y: 1154)
            )
        )

        // 4. Headless Mac builds primary (1920x1080 @ 0,0) + diagonal stage pair when CGVirtualDisplay is available.
        let headlessPlan = StageTopologyPlanner.planTopology(
            displays: [],
            windowSize: winSize,
            preferReuseExternal: true,
            virtualDisplayAvailable: true
        )
        #expect(
            headlessPlan == .createHeadlessPair(
                primarySize: StageSize(width: 1920, height: 1080),
                stageSize: StageSize(width: 1456, height: 944),
                stageOrigin: StagePoint(x: 1920, y: 1080)
            )
        )

        // 5. Private API removed by future macOS -> clean fallback to keepBehind.
        let degradedSingle = StageTopologyPlanner.planTopology(
            displays: [mainScreen],
            windowSize: winSize,
            preferReuseExternal: true,
            virtualDisplayAvailable: false
        )
        #expect(degradedSingle == .fallbackKeepBehind(reason: .virtualDisplayAPIUnavailable))

        let degradedHeadless = StageTopologyPlanner.planTopology(
            displays: [],
            windowSize: winSize,
            preferReuseExternal: true,
            virtualDisplayAvailable: false
        )
        #expect(degradedHeadless == .fallbackKeepBehind(reason: .virtualDisplayAPIUnavailable))
    }

    @Test("Offscreen window detection flags windows stranded after display disconnect and StageClient fast-returns .unavailable when offline")
    func offscreenDetectionAndOfflineClientFastReturn() throws {
        let mainRect = StageRect(x: 0, y: 0, width: 1920, height: 1080)
        let stageRect = StageRect(x: 1920, y: 1080, width: 1600, height: 1000)

        let onStageWindow = StageRect(x: 2050, y: 1150, width: 1280, height: 800)
        #expect(StageTopologyPlanner.isWindowOffscreen(windowFrame: onStageWindow, onlineDisplayFrames: [mainRect, stageRect]) == false)
        // Once stageRect disconnects, onStageWindow's center (2690, 1550) is outside mainRect -> detected offscreen!
        #expect(StageTopologyPlanner.isWindowOffscreen(windowFrame: onStageWindow, onlineDisplayFrames: [mainRect]) == true)
        #expect(StageTopologyPlanner.isWindowOffscreen(windowFrame: onStageWindow, onlineDisplayFrames: []) == true)

        // StageMode flexible parser & IPC Codable round-trip
        #expect(StageMode.parse("virtual_stage") == .virtualStage)
        #expect(StageMode.parse("virtualStage") == .virtualStage)
        #expect(StageMode.parse("KEEP_BEHIND") == .keepBehind)
        #expect(StageMode.parse("auto_hide") == .autoHide)
        #expect(StageMode.parse("auto") == .auto)
        #expect(StageMode.parse("unknown") == nil)

        let req = StageIPCRequest.ensure(windowSize: StageSize(width: 1286, height: 820))
        let data = try JSONEncoder().encode(req)
        let decoded = try JSONDecoder().decode(StageIPCRequest.self, from: data)
        #expect(decoded == req)

        // StageClient returns .unavailable immediately (<50ms) when daemon is not running.
        let missingDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("gdd-offline-\(UUID().uuidString.prefix(8))", isDirectory: true)
        let client = StageClient(stateDir: missingDir, timeoutMilliseconds: 100)
        let t0 = Date()
        let res = client.status()
        #expect(res.isUnavailable == true)
        #expect(Date().timeIntervalSince(t0) < 0.1)

        // Overlong stateDir path (>104 bytes) deterministically maps to a <104-byte Unix socket path.
        let deepDir = URL(
            fileURLWithPath: "/tmp/" + String(repeating: "very-long-segment-", count: 8),
            isDirectory: true
        )
        let safeSockPath = GDDPaths.stageSocketPath(stateDir: deepDir)
        #expect(safeSockPath.utf8.count < 104)
        #expect(StageClient.makeUnixSockAddr(path: safeSockPath) != nil)
    }

    @Test("StageTopologyPlanner.clampFrame clamps oversized cross-resolution windows and respects menu bar and Dock bounds")
    func clampFrameCrossResolutionMenuBarAndDockBounds() {
        // 1. Oversized 1800x1100 window from 4K external monitor restored onto 1440x900 MacBook (visibleMain 1440x800).
        let macbookVisible = StageRect(x: 0, y: 38, width: 1440, height: 800)
        let oversized4K = StageRect(x: 260, y: 140, width: 1800, height: 1100)
        let clampedOversized = StageTopologyPlanner.clampFrame(oversized4K, toVisibleMain: macbookVisible)
        #expect(clampedOversized == StageRect(x: 0, y: 38, width: 1440, height: 800))

        // 2. Top-left offscreen / intruding into 38pt menu bar is pushed down and right into visibleMain.
        let desktopVisible = StageRect(x: 0, y: 38, width: 1920, height: 972) // maxY = 1010 (70pt Dock)
        let intrudingTopLeft = StageRect(x: -120, y: 8, width: 1100, height: 720)
        let clampedTopLeft = StageTopologyPlanner.clampFrame(intrudingTopLeft, toVisibleMain: desktopVisible)
        #expect(clampedTopLeft == StageRect(x: 0, y: 38, width: 1100, height: 720))

        // 3. Bottom-right overflow intruding into Dock is pulled up and left so maxX <= 1920 and maxY <= 1010.
        let intrudingDock = StageRect(x: 1200, y: 480, width: 1000, height: 700)
        let clampedDock = StageTopologyPlanner.clampFrame(intrudingDock, toVisibleMain: desktopVisible)
        #expect(clampedDock == StageRect(x: 920, y: 310, width: 1000, height: 700))
        #expect(clampedDock.maxX == desktopVisible.maxX)
        #expect(clampedDock.maxY == desktopVisible.maxY)

        // 4. Valid interior window remains completely untouched.
        let validInterior = StageRect(x: 180, y: 92, width: 1280, height: 800)
        #expect(StageTopologyPlanner.clampFrame(validInterior, toVisibleMain: desktopVisible) == validInterior)
    }

    @Test("StageTopologyPlanner.computeVisibleAreaRatio computes exact 2D grid exposure for 70% side-by-side, 15% covered, and multi-overlapping windows")
    func visibleAreaRatioCoordinateCompressionAndMultiOverlap() {
        let screenBounds = StageRect(x: 0, y: 0, width: 1920, height: 1080)
        let target = StageRect(x: 100, y: 100, width: 1000, height: 800) // area = 800,000

        // 1. Unoccluded inside bounds -> 1.0 (100%).
        #expect(abs(StageTopologyPlanner.computeVisibleAreaRatio(target: target, occludersAbove: [], within: screenBounds) - 1.0) < 1e-9)

        // 2. Side-by-side 70% exposed (30% covered on left: 300x800 occluded) -> 0.70 (>= 0.40 skip park!).
        let thirtyPercentCover = StageRect(x: 0, y: 80, width: 400, height: 900)
        let ratio70 = StageTopologyPlanner.computeVisibleAreaRatio(
            target: target,
            occludersAbove: [thirtyPercentCover],
            within: screenBounds
        )
        #expect(abs(ratio70 - 0.70) < 1e-9)

        // 3. Heavily covered 15% exposed (85% covered: 850x800 occluded) -> 0.15 (< 0.40 allow park!).
        let eightyFivePercentCover = StageRect(x: 100, y: 100, width: 850, height: 800)
        let ratio15 = StageTopologyPlanner.computeVisibleAreaRatio(
            target: target,
            occludersAbove: [eightyFivePercentCover],
            within: screenBounds
        )
        #expect(abs(ratio15 - 0.15) < 1e-9)

        // 4. Multiple overlapping occluders MUST NOT double-count their overlapping region!
        let square = StageRect(x: 0, y: 0, width: 1000, height: 1000)
        let occA = StageRect(x: 0, y: 0, width: 600, height: 600)
        let occB = StageRect(x: 300, y: 300, width: 600, height: 600)
        let occDuplicate = StageRect(x: 100, y: 100, width: 400, height: 400)
        let multiRatio = StageTopologyPlanner.computeVisibleAreaRatio(
            target: square,
            occludersAbove: [occA, occB, occDuplicate],
            within: screenBounds
        )
        #expect(abs(multiRatio - 0.37) < 1e-9)

        // 5. Target completely outside bounds (e.g. parked on secondary screen) -> 0.0.
        let parkedTarget = StageRect(x: 2050, y: 1150, width: 1280, height: 800)
        #expect(StageTopologyPlanner.computeVisibleAreaRatio(target: parkedTarget, occludersAbove: [], within: screenBounds) == 0.0)
    }

    @Test("StageTopologyPlanner.isPointInSummonHotzone recognizes bottom/left/right visible Docks, auto-hidden Dock 64pt bands, and top-right 360x140 banner")
    func summonHotzoneDockOrientationsAutoHideAndNotificationBanner() {
        let mainFrame = StageRect(x: 0, y: 0, width: 1920, height: 1080)

        // 1. Visible Bottom Dock (38pt menu bar, 70pt bottom Dock -> visible y: 38..<1010).
        let bottomDockVisible = StageRect(x: 0, y: 38, width: 1920, height: 972)
        #expect(StageTopologyPlanner.isPointInSummonHotzone(StagePoint(x: 960, y: 1045), mainFrame: mainFrame, mainVisibleFrame: bottomDockVisible) == true)
        #expect(StageTopologyPlanner.isPointInSummonHotzone(StagePoint(x: 1750, y: 65), mainFrame: mainFrame, mainVisibleFrame: bottomDockVisible) == true)
        #expect(StageTopologyPlanner.isPointInSummonHotzone(StagePoint(x: 24, y: 500), mainFrame: mainFrame, mainVisibleFrame: bottomDockVisible) == false)
        #expect(StageTopologyPlanner.isPointInSummonHotzone(StagePoint(x: 960, y: 540), mainFrame: mainFrame, mainVisibleFrame: bottomDockVisible) == false)
        #expect(StageTopologyPlanner.isPointInSummonHotzone(StagePoint(x: 30, y: 12), mainFrame: mainFrame, mainVisibleFrame: bottomDockVisible) == false)

        // 2. Visible Left Dock (76pt left Dock, 38pt menu bar).
        let leftDockVisible = StageRect(x: 76, y: 38, width: 1844, height: 1042)
        #expect(StageTopologyPlanner.isPointInSummonHotzone(StagePoint(x: 36, y: 520), mainFrame: mainFrame, mainVisibleFrame: leftDockVisible) == true)
        #expect(StageTopologyPlanner.isPointInSummonHotzone(StagePoint(x: 960, y: 1060), mainFrame: mainFrame, mainVisibleFrame: leftDockVisible) == false)

        // 3. Visible Right Dock (76pt right Dock, 38pt menu bar).
        let rightDockVisible = StageRect(x: 0, y: 38, width: 1844, height: 1042)
        #expect(StageTopologyPlanner.isPointInSummonHotzone(StagePoint(x: 1880, y: 520), mainFrame: mainFrame, mainVisibleFrame: rightDockVisible) == true)
        #expect(StageTopologyPlanner.isPointInSummonHotzone(StagePoint(x: 960, y: 1060), mainFrame: mainFrame, mainVisibleFrame: rightDockVisible) == false)

        // 4. Auto-hidden Dock (0pt Dock delta -> bottom/left/right 64pt bands + top-right 360x140 notification).
        let autoHiddenVisible = StageRect(x: 0, y: 38, width: 1920, height: 1042)
        #expect(StageTopologyPlanner.isPointInSummonHotzone(StagePoint(x: 960, y: 1040), mainFrame: mainFrame, mainVisibleFrame: autoHiddenVisible) == true)
        #expect(StageTopologyPlanner.isPointInSummonHotzone(StagePoint(x: 32, y: 600), mainFrame: mainFrame, mainVisibleFrame: autoHiddenVisible) == true)
        #expect(StageTopologyPlanner.isPointInSummonHotzone(StagePoint(x: 1888, y: 600), mainFrame: mainFrame, mainVisibleFrame: autoHiddenVisible) == true)
        #expect(StageTopologyPlanner.isPointInSummonHotzone(StagePoint(x: 1600, y: 110), mainFrame: mainFrame, mainVisibleFrame: autoHiddenVisible) == true)
        #expect(StageTopologyPlanner.isPointInSummonHotzone(StagePoint(x: 24, y: 14), mainFrame: mainFrame, mainVisibleFrame: autoHiddenVisible) == false)
        #expect(StageTopologyPlanner.isPointInSummonHotzone(StagePoint(x: 960, y: 540), mainFrame: mainFrame, mainVisibleFrame: autoHiddenVisible) == false)
    }

    @Test("StageAutomationGate enforces 0600 flock mutual exclusion, 350ms tail debounce window, and 0600 human summon beacon")
    func stageAutomationGateLockTailWindowAndHumanSummonPermissions() throws {
        let tempDir = URL(fileURLWithPath: "/tmp/gdd-gate-\(UUID().uuidString.prefix(8))", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let gate = StageAutomationGate(stateDir: tempDir)
        #expect(gate.probeState(nowMs: 1_000) == .idle)
        #expect(gate.latestHumanSummonMs() == nil)

        // Acquire exclusive automation lock -> active, 0600 permissions, blocks overlapping non-blocking acquisition.
        let lease = try #require(gate.beginAutomation(op: "submit_turn", nowMs: 10_000))
        #expect(lease.op == "submit_turn")
        #expect(lease.acquiredMs == 10_000)
        #expect(gate.probeState(nowMs: 10_050) == .active)
        #expect(gate.beginAutomation(op: "contended_turn", nowMs: 10_060) == nil)

        var lockStat = Darwin.stat()
        #expect(Darwin.lstat(gate.lockPath, &lockStat) == 0)
        #expect((lockStat.st_mode & 0o777) == 0o600)

        // Release lock at 10_200ms -> 350ms tail debounce holds through 10_550ms and clears at 10_551ms.
        gate.endAutomation(lease, nowMs: 10_200)
        #expect(gate.probeState(nowMs: 10_200, tailDebounceMs: 350) == .tailDebounce)
        #expect(gate.probeState(nowMs: 10_549, tailDebounceMs: 350) == .tailDebounce) // +349ms
        #expect(gate.probeState(nowMs: 10_550, tailDebounceMs: 350) == .tailDebounce) // +350ms
        #expect(gate.probeState(nowMs: 10_551, tailDebounceMs: 350) == .idle)         // +351ms

        // Human summon timestamp atomic 0600 persistence.
        gate.recordHumanSummon(atMs: 55_667)
        #expect(gate.latestHumanSummonMs() == 55_667)

        var summonStat = Darwin.stat()
        #expect(Darwin.lstat(gate.humanSummonPath, &summonStat) == 0)
        #expect((summonStat.st_mode & 0o777) == 0o600)
    }

    @Test("StageWindowPrefsStore enforces 0600 atomic IO, >= 480x360 dimension bounds, and Stage 2.0 IPC Codable compatibility")
    func stageWindowPrefsStorePermissionsValidationAndIPCCompatibility() throws {
        let tempDir = URL(fileURLWithPath: "/tmp/gdd-prefs-\(UUID().uuidString.prefix(8))", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = StageWindowPrefsStore(stateDir: tempDir)
        #expect(store.loadLastMainScreenFrame() == nil)

        // Rejects undersized or non-finite frames before touching disk.
        #expect(store.saveLastMainScreenFrame(StageRect(x: 10, y: 40, width: 479, height: 400)) == false)
        #expect(store.saveLastMainScreenFrame(StageRect(x: 10, y: 40, width: 640, height: 359)) == false)
        #expect(store.saveLastMainScreenFrame(StageRect(x: .nan, y: 40, width: 800, height: 600)) == false)
        #expect(store.loadLastMainScreenFrame() == nil)

        // Boundary 480x360 and realistic 1286x820 frames succeed with 0600 permissions.
        let minValid = StageRect(x: 20, y: 40, width: 480, height: 360)
        #expect(store.saveLastMainScreenFrame(minValid, updatedAtMs: 1_000) == true)
        #expect(store.loadLastMainScreenFrame() == minValid)

        let preferred = StageRect(x: 164, y: 88, width: 1286, height: 820)
        #expect(store.saveLastMainScreenFrame(preferred, updatedAtMs: 2_000) == true)
        #expect(store.loadLastMainScreenFrame() == preferred)
        #expect(store.loadPrefs()?.updatedAtMs == 2_000)

        var prefsStat = Darwin.stat()
        #expect(Darwin.lstat(store.fileURL.path, &prefsStat) == 0)
        #expect((prefsStat.st_mode & 0o777) == 0o600)

        // Invalid save attempt does NOT overwrite existing valid preference.
        #expect(store.saveLastMainScreenFrame(StageRect(x: 0, y: 0, width: 320, height: 200)) == false)
        #expect(store.loadLastMainScreenFrame() == preferred)

        // Corrupt / tampered undersized frame on disk is rejected on read.
        let tamperedJSON = Data(#"{"lastMainScreenFrame":{"x":0,"y":0,"width":240,"height":180},"updatedAtMs":3000}"#.utf8)
        try GDDPaths.atomicWritePrivate(tamperedJSON, to: store.fileURL)
        #expect(store.loadLastMainScreenFrame() == nil)

        // Stage 2.0 IPC requests & snapshot round-trip cleanly.
        for ipcReq in [
            StageIPCRequest.park(respectRecallHold: true, visibleAreaRatio: 0.72),
            StageIPCRequest.releaseHold(reason: "needs_approval"),
            StageIPCRequest.summon(source: "human_passthrough_dock"),
        ] {
            let encoded = try JSONEncoder().encode(ipcReq)
            let decoded = try JSONDecoder().decode(StageIPCRequest.self, from: encoded)
            #expect(decoded == ipcReq)
        }
    }

    @Test("Whole-window containment, 24px safeWindowInset clamping, and x=1498 half-hanging offscreen detection")
    func wholeWindowContainmentSafeInsetAnd1498HalfHangingOffscreenRegression() {
        #expect(StageTopologyPlanner.safeWindowInset == 24.0)

        let mainRect = StageRect(x: 0, y: 0, width: 1920, height: 1080)
        let stageRect = StageRect(x: 1920, y: 1080, width: 1440, height: 900)

        // 1. Live x=1498 regression: center (2141, 1530) sits inside stageRect, while left 422px hangs offscreen!
        let halfHanging1498 = StageRect(x: 1498, y: 1154, width: 1286, height: 752)
        #expect(stageRect.contains(halfHanging1498.center) == true)
        #expect(StageTopologyPlanner.isWindowFullyContained(halfHanging1498, within: stageRect, inset: 0.0) == false)
        #expect(StageTopologyPlanner.isWindowFullyContained(halfHanging1498, within: stageRect, inset: 24.0) == false)
        #expect(
            StageTopologyPlanner.isWindowOffscreen(
                windowFrame: halfHanging1498,
                onlineDisplayFrames: [mainRect, stageRect]
            ) == true
        )

        // 2. Border-hugging secondary-display window (4px left margin < 24px safeWindowInset):
        //    on-screen with inset=0, rejected by 24px safeWindowInset!
        let borderHugging = StageRect(x: 1924, y: 1086, width: 1286, height: 752)
        #expect(StageTopologyPlanner.isWindowFullyContained(borderHugging, within: stageRect, inset: 0.0) == true)
        #expect(StageTopologyPlanner.isWindowFullyContained(borderHugging, within: stageRect, inset: 24.0) == false)
        #expect(
            StageTopologyPlanner.isWindowOffscreen(
                windowFrame: borderHugging,
                onlineDisplayFrames: [mainRect, stageRect]
            ) == false
        )

        // 3. Nearest clamp (`preferredOrigin: (1498, 1154)`) pulls window cleanly to x=1944 (>= 24px margin on all 4 sides).
        let nearestClamped = StageTopologyPlanner.clampWindowOrigin(
            halfHanging1498.size,
            within: stageRect,
            preferredOrigin: halfHanging1498.origin,
            inset: StageTopologyPlanner.safeWindowInset
        )
        #expect(nearestClamped == StagePoint(x: 1944, y: 1154))
        let clampedRect = StageRect(origin: nearestClamped, size: halfHanging1498.size)
        #expect(StageTopologyPlanner.isWindowFullyContained(clampedRect, within: stageRect, inset: 24.0) == true)
        #expect(clampedRect.minX - stageRect.minX >= 24.0)
        #expect(stageRect.maxX - clampedRect.maxX >= 24.0)
        #expect(clampedRect.minY - stageRect.minY >= 24.0)
        #expect(stageRect.maxY - clampedRect.maxY >= 24.0)

        // 4. Centered park origin (`computeParkWindowOrigin`) satisfies 24px safeWindowInset.
        let centeredPark = StageTopologyPlanner.computeParkWindowOrigin(
            stageFrame: stageRect,
            windowSize: halfHanging1498.size
        )
        #expect(centeredPark == StagePoint(x: 1997, y: 1154))
        #expect(
            StageTopologyPlanner.isWindowFullyContained(
                StageRect(origin: centeredPark, size: halfHanging1498.size),
                within: stageRect,
                inset: 24.0
            ) == true
        )

        // 5. Adaptive inset for tight windows (1410x870 inside 1440x900 -> 15px margin) & oversized windows (1600x960 -> anchored at origin).
        let tightSize = StageSize(width: 1410, height: 870)
        let tightOrigin = StageTopologyPlanner.clampWindowOrigin(tightSize, within: stageRect, inset: 24.0)
        #expect(tightOrigin == StagePoint(x: 1935, y: 1095))
        #expect(
            StageTopologyPlanner.isWindowFullyContained(
                StageRect(origin: tightOrigin, size: tightSize),
                within: stageRect,
                inset: 24.0
            ) == true
        )

        let oversizedSize = StageSize(width: 1600, height: 960)
        let oversizedOrigin = StageTopologyPlanner.clampWindowOrigin(
            oversizedSize,
            within: stageRect,
            preferredOrigin: StagePoint(x: 1500, y: 900),
            inset: 24.0
        )
        #expect(oversizedOrigin == StagePoint(x: 1920, y: 1080))
        #expect(
            StageTopologyPlanner.isWindowFullyContained(
                StageRect(origin: oversizedOrigin, size: oversizedSize),
                within: stageRect,
                inset: 24.0
            ) == true
        )
        #expect(
            StageTopologyPlanner.isWindowFullyContained(
                StageRect(x: 1850, y: 1080, width: 1600, height: 960),
                within: stageRect,
                inset: 0.0
            ) == false
        )

        // 6. Non-finite / zero-size safety guards.
        #expect(
            StageTopologyPlanner.isWindowFullyContained(
                StageRect(x: .nan, y: 0, width: 800, height: 600),
                within: mainRect
            ) == false
        )
        #expect(
            StageTopologyPlanner.isWindowOffscreen(
                windowFrame: StageRect(x: .infinity, y: 0, width: 800, height: 600),
                onlineDisplayFrames: [mainRect]
            ) == true
        )
    }

    @Test("Cursor Electronic Fence clamps diagonal corner crossings back to (1919, 1079) while preserving all 4 macOS hot corners and real external displays")
    func clampCursorOutOfVirtualStageHotCornersDualDisplaysAndNaNGuards() {
        let mainFrame = StageRect(x: 0, y: 0, width: 1920, height: 1080)
        let stageFrame = StageRect(x: 1920, y: 1080, width: 1440, height: 900)

        // 1. Diagonal corner crossing into virtual stage (1920, 1080) / (1925, 1085) / (1955, 1120) -> bounces to (1919, 1079)!
        #expect(
            StageTopologyPlanner.clampCursorOutOfVirtualStage(
                cursor: StagePoint(x: 1920, y: 1080),
                stageFrame: stageFrame,
                mainFrame: mainFrame
            ) == StagePoint(x: 1919, y: 1079)
        )
        #expect(
            StageTopologyPlanner.clampCursorOutOfVirtualStage(
                cursor: StagePoint(x: 1955, y: 1120),
                stageFrame: stageFrame,
                mainFrame: mainFrame
            ) == StagePoint(x: 1919, y: 1079)
        )

        // 2. All 4 macOS hot corners (including bottom-right Mission Control (1919, 1079)), edges, and main interior -> nil!
        for safePoint in [
            StagePoint(x: 0, y: 0),             // Top-left hot corner
            StagePoint(x: 1919, y: 0),          // Top-right hot corner
            StagePoint(x: 0, y: 1079),          // Bottom-left hot corner
            StagePoint(x: 1919, y: 1079),       // Bottom-right Mission Control hot corner
            StagePoint(x: 1919.75, y: 1079.75), // Sub-pixel Retina corner still inside mainFrame
            StagePoint(x: 1919, y: 500),        // Right edge
            StagePoint(x: 960, y: 1079),        // Bottom edge
            StagePoint(x: 960, y: 540),         // Center
        ] {
            #expect(
                StageTopologyPlanner.clampCursorOutOfVirtualStage(
                    cursor: safePoint,
                    stageFrame: stageFrame,
                    mainFrame: mainFrame
                ) == nil
            )
        }

        // 3. Real external dual-monitor layouts (right monitor & transient hotplug overlap) NEVER intercept user's second screen!
        let rightPhysicalDell = StageRect(x: 1920, y: 0, width: 2560, height: 1440)
        let dualStageFrame = StageRect(x: 4480, y: 1440, width: 1440, height: 900)
        #expect(
            StageTopologyPlanner.clampCursorOutOfVirtualStage(
                cursor: StagePoint(x: 2600, y: 720),
                stageFrame: dualStageFrame,
                mainFrame: mainFrame,
                otherPhysicalFrames: [rightPhysicalDell]
            ) == nil
        )
        // Even if a newly hotplugged physical monitor transiently overlaps stageFrame before reconcile relocates stage:
        #expect(
            StageTopologyPlanner.clampCursorOutOfVirtualStage(
                cursor: StagePoint(x: 2000, y: 1150),
                stageFrame: stageFrame,
                mainFrame: mainFrame,
                otherPhysicalFrames: [rightPhysicalDell]
            ) == nil
        )
        // Crossing into the relocated virtual stage beyond both physical displays still clamps cleanly:
        #expect(
            StageTopologyPlanner.clampCursorOutOfVirtualStage(
                cursor: StagePoint(x: 4500, y: 1460),
                stageFrame: dualStageFrame,
                mainFrame: mainFrame,
                otherPhysicalFrames: [rightPhysicalDell]
            ) == StagePoint(x: 1919, y: 1079)
        )

        // 4. Multi-direction corner stage placements (top-left, top-right, bottom-left) clamp to nearest mainFrame pixel.
        let topLeftStage = StageRect(x: -1440, y: -900, width: 1440, height: 900)
        #expect(
            StageTopologyPlanner.clampCursorOutOfVirtualStage(
                cursor: StagePoint(x: -12, y: -8),
                stageFrame: topLeftStage,
                mainFrame: mainFrame
            ) == StagePoint(x: 0, y: 0)
        )
        let topRightStage = StageRect(x: 1920, y: -900, width: 1440, height: 900)
        #expect(
            StageTopologyPlanner.clampCursorOutOfVirtualStage(
                cursor: StagePoint(x: 1930, y: -15),
                stageFrame: topRightStage,
                mainFrame: mainFrame
            ) == StagePoint(x: 1919, y: 0)
        )
        let bottomLeftStage = StageRect(x: -1440, y: 1080, width: 1440, height: 900)
        #expect(
            StageTopologyPlanner.clampCursorOutOfVirtualStage(
                cursor: StagePoint(x: -20, y: 1095),
                stageFrame: bottomLeftStage,
                mainFrame: mainFrame
            ) == StagePoint(x: 0, y: 1079)
        )

        // 5. Invalid NaN / Infinity / zero-dimension safety guards return nil.
        #expect(StageTopologyPlanner.clampCursorOutOfVirtualStage(cursor: StagePoint(x: .nan, y: 1085), stageFrame: stageFrame, mainFrame: mainFrame) == nil)
        #expect(StageTopologyPlanner.clampCursorOutOfVirtualStage(cursor: StagePoint(x: 1925, y: .infinity), stageFrame: stageFrame, mainFrame: mainFrame) == nil)
        #expect(StageTopologyPlanner.clampCursorOutOfVirtualStage(cursor: StagePoint(x: 1925, y: 1085), stageFrame: StageRect(x: 1920, y: 1080, width: 0, height: 900), mainFrame: mainFrame) == nil)
        #expect(StageTopologyPlanner.clampCursorOutOfVirtualStage(cursor: StagePoint(x: 1925, y: 1085), stageFrame: stageFrame, mainFrame: StageRect(x: 0, y: 0, width: -1920, height: 1080)) == nil)
        #expect(StageTopologyPlanner.clampCursorOutOfVirtualStage(cursor: StagePoint(x: 1925, y: 1085), stageFrame: StageRect(x: .nan, y: 1080, width: 1440, height: 900), mainFrame: mainFrame) == nil)
    }
}
