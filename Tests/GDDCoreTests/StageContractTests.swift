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
}
