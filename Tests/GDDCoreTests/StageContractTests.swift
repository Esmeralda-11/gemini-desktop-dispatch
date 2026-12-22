import Darwin
import Foundation
import Testing

@testable import GDDCore

@Suite("Virtual Stage Contract, Pure Topology Planner & Unix Socket Client")
struct StageContractTests {
    @Test(
        "4-way DisplayRole & headless detection distinguish 0-screen, dummy/clamshell, UU Remote, and physical monitors"
    )
    func headlessEnvironmentDetection() {
        // 1. Zero online displays -> headless.
        #expect(StageTopologyPlanner.isHeadlessEnvironment(displays: []) == true)

        // 2. Inactive, sleeping, < 640x480 OS dummy, or closed-clamshell builtin -> .inactiveOrDummy (headless).
        let unknUndersizedDummy = DisplayInfo(
            id: 10,
            frame: StageRect(x: 0, y: 0, width: 600, height: 400),
            isMain: true,
            isBuiltin: false,
            vendorNumber: StageDisplayConstants.unknownEDIDVendorID,
            name: "Display"
        )
        #expect(unknUndersizedDummy.role == .inactiveOrDummy)
        #expect(StageTopologyPlanner.isHeadlessEnvironment(displays: [unknUndersizedDummy]) == true)

        let asleepPhysicalExternal = DisplayInfo(
            id: 11,
            frame: StageRect(x: 0, y: 0, width: 1920, height: 1080),
            isMain: true,
            isBuiltin: false,
            vendorNumber: 0x10AC,
            isActive: false,
            isAsleep: true
        )
        #expect(asleepPhysicalExternal.role == .physicalViewer)
        #expect(StageTopologyPlanner.isHeadlessEnvironment(displays: [asleepPhysicalExternal]) == false)

        let asleepRemoteVirtualViewer = DisplayInfo(
            id: 13,
            frame: StageRect(x: 0, y: 0, width: 1280, height: 720),
            isMain: true,
            isBuiltin: false,
            vendorNumber: 0,
            isActive: false,
            isAsleep: true,
            hasPhysicalFramebuffer: false
        )
        #expect(asleepRemoteVirtualViewer.role == .externalVirtualViewer)
        #expect(
            StageTopologyPlanner.isHeadlessEnvironment(displays: [asleepRemoteVirtualViewer]) == false)

        let offlineDummyNotAsleep = DisplayInfo(
            id: 14,
            frame: StageRect(x: 0, y: 0, width: 1920, height: 1080),
            isMain: true,
            isBuiltin: false,
            vendorNumber: 0x10AC,
            isActive: false,
            isAsleep: false
        )
        #expect(offlineDummyNotAsleep.role == .inactiveOrDummy)
        #expect(StageTopologyPlanner.isHeadlessEnvironment(displays: [offlineDummyNotAsleep]) == true)

        let closedClamshellBuiltin = DisplayInfo(
            id: 12,
            frame: StageRect(x: 0, y: 0, width: 1512, height: 982),
            isMain: true,
            isBuiltin: true,
            vendorNumber: 0x0610,
            isActive: false,
            isAsleep: true,
            isClamshellClosed: true
        )
        #expect(closedClamshellBuiltin.role == .inactiveOrDummy)
        #expect(StageTopologyPlanner.isHeadlessEnvironment(displays: [closedClamshellBuiltin]) == true)

        // 3. GDD-owned single virtual stage (0x4744:0x4402) -> .gddOwnedStage (still headless without human viewer).
        let gddCanvas = DisplayInfo(
            id: 500,
            frame: StageRect(x: 0, y: 0, width: 1920, height: 1080),
            isMain: true,
            isBuiltin: false,
            vendorNumber: StageDisplayConstants.gddVendorID,
            modelNumber: StageDisplayConstants.gddStageProductID,
            serialNumber: StageDisplayConstants.gddStageSerialNumber,
            name: StageDisplayConstants.stageDisplayName
        )
        #expect(gddCanvas.role == .gddOwnedStage)
        #expect(StageTopologyPlanner.isHeadlessEnvironment(displays: [gddCanvas]) == true)

        // 4. NetEase UU Remote / 3rd-party CGVirtualDisplay (vendor==0, name==nil, >=640x480, no physical FB)
        //    -> .externalVirtualViewer (human viewer, NOT headless, never banished as dummy!).
        let uuRemoteVirtualViewer = DisplayInfo(
            id: 15,
            frame: StageRect(x: 0, y: 0, width: 1280, height: 720),
            isMain: true,
            isBuiltin: false,
            vendorNumber: 0,
            name: nil,
            hasPhysicalFramebuffer: false
        )
        #expect(uuRemoteVirtualViewer.role == .externalVirtualViewer)
        #expect(uuRemoteVirtualViewer.role.isHumanViewer == true)
        #expect(uuRemoteVirtualViewer.role != .inactiveOrDummy)
        #expect(StageTopologyPlanner.isHeadlessEnvironment(displays: [uuRemoteVirtualViewer]) == false)

        // 5. MacBook open-lid built-in Retina screen -> .physicalViewer (NOT headless).
        let macbookBuiltin = DisplayInfo(
            id: 1,
            frame: StageRect(x: 0, y: 0, width: 1512, height: 982),
            isMain: true,
            isBuiltin: true,
            vendorNumber: 0x0610,
            modelNumber: 0xA050,
            name: "Built-in Liquid Retina XDR Display"
        )
        #expect(macbookBuiltin.role == .physicalViewer)
        #expect(StageTopologyPlanner.isHeadlessEnvironment(displays: [macbookBuiltin]) == false)

        // 6. Mac mini / Mac Studio with 1 real physical external monitor -> .physicalViewer (NOT headless).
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
        #expect(realExternalDell.role == .physicalViewer)
        #expect(StageTopologyPlanner.isHeadlessEnvironment(displays: [realExternalDell]) == false)
    }

    @Test(
        "Dynamic 16px-aligned stage resolution adapts to 1286px+ window widths and enforces 1440x900 minimum"
    )
    func stageSizeAlignmentAnd1286pxWindow() {
        // Minimum clamp for compact windows.
        let compact = StageTopologyPlanner.computeStageSize(
            windowSize: StageSize(width: 960, height: 640))
        #expect(compact == StageSize(width: 1440, height: 900))

        // Real-machine regression: 1286px wide Gemini.app window previously exceeded 1280px stage and silently failed to move.
        // ceil((1286 + 160) / 16) * 16 = ceil(1446 / 16) * 16 = 91 * 16 = 1456 (> 1286 + 160 = 1446!).
        // ceil((820 + 120) / 16) * 16  = ceil(940 / 16) * 16  = 59 * 16 = 944.
        let wide1286 = StageTopologyPlanner.computeStageSize(
            windowSize: StageSize(width: 1286, height: 820))
        #expect(wide1286 == StageSize(width: 1456, height: 944))
        #expect(Int(wide1286.width) % 16 == 0)
        #expect(Int(wide1286.height) % 16 == 0)
        #expect(wide1286.width >= 1286 + 160)

        // Large desktop window scales smoothly with 16px alignment.
        let large = StageTopologyPlanner.computeStageSize(
            windowSize: StageSize(width: 1750, height: 1080))
        #expect(large == StageSize(width: 1920, height: 1200))
        #expect(Int(large.width) % 16 == 0)
        #expect(Int(large.height) % 16 == 0)
    }

    @Test(
        "Diagonal stage origin (mainW, mainH) has zero shared edge length, and park/recall origins stay centered inside target screens"
    )
    func diagonalZeroSharedEdgeAndWindowOrigins() {
        let mainFrame = StageRect(x: 0, y: 0, width: 1920, height: 1080)
        let stageOrigin = StageTopologyPlanner.computeDiagonalStageOrigin(mainFrame: mainFrame)
        #expect(stageOrigin == StagePoint(x: 1920, y: 1080))

        let winSize = StageSize(width: 1286, height: 820)
        let stageSize = StageTopologyPlanner.computeStageSize(windowSize: winSize)
        let stageFrame = StageRect(origin: stageOrigin, size: stageSize)

        // Touching strictly at vertex (1920, 1080) shares zero edge length and zero area overlap.
        #expect(mainFrame.intersects(stageFrame) == false)

        let parkOrigin = StageTopologyPlanner.clampWindowOrigin(
            winSize, within: stageFrame, preferredOrigin: nil, inset: StageTopologyPlanner.safeWindowInset)
        let parkedWindow = StageRect(origin: parkOrigin, size: winSize)
        #expect(stageFrame.contains(parkedWindow.center) == true)
        #expect(parkedWindow.minX >= stageFrame.minX)
        #expect(parkedWindow.maxX <= stageFrame.maxX)

        let recallOrigin = StageTopologyPlanner.computeRecallWindowOrigin(
            mainFrame: mainFrame, windowSize: winSize)
        let recalledWindow = StageRect(origin: recallOrigin, size: winSize)
        #expect(mainFrame.contains(recalledWindow.center) == true)
        #expect(recalledWindow.minY >= 38.0)  // Respects macOS menu bar inset
    }

    @Test(
        "Topology planner never hijacks external displays, places virtual stage on outer free edges, and degrades cleanly when private API is absent"
    )
    func physicalMonitorOuterPlacementHeadlessPairAndGracefulFallback() throws {
        let mainScreen = DisplayInfo(
            id: 1,
            frame: StageRect(x: 0, y: 0, width: 1728, height: 1117),
            isMain: true,
            isBuiltin: true,
            vendorNumber: 0x0610,
            name: "Built-in Retina Display"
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

        // 1. StageStatusSnapshot preserves `reusedExternalDisplay == false` in JSON for external audit compatibility.
        let snap = StageStatusSnapshot(
            daemonRunning: true,
            daemonPID: 99,
            virtualDisplayAvailable: true,
            activeMode: .virtualStage,
            isHeadless: false,
            isGeminiParked: true,
            onlineDisplayCount: 2
        )
        #expect(snap.reusedExternalDisplay == false)
        let snapJSON = String(decoding: try JSONEncoder().encode(snap), as: UTF8.self)
        #expect(snapJSON.contains("\"reusedExternalDisplay\":false"))

        // 2. Physical second monitor is NEVER hijacked as a hidden stage;
        // in v5.2.0 adaptive `.auto` mode, attaches to exposed right free edge of `mainScreen` leaving 118pt/119pt hard corners,
        // while explicit `.corner` preference preserves union diagonal vertex `(1728, 1440)`.
        let dualPhysicalPlan = StageTopologyPlanner.resolvePlacement(
            displays: [mainScreen, physicalDell],
            windowSize: winSize,
            virtualDisplayAvailable: true
        ).action
        #expect(
            dualPhysicalPlan
                == .createSingleStage(
                    mainDisplay: mainScreen,
                    stageSize: StageSize(width: 1376, height: 880),
                    stageOrigin: StagePoint(x: 1728, y: 118)
                )
        )
        let explicitCornerDualPlan = StageTopologyPlanner.resolvePlacement(
            displays: [mainScreen, physicalDell],
            windowSize: winSize,
            virtualDisplayAvailable: true,
            context: StagePlacementContext(edgePreference: .corner)
        ).action
        #expect(
            explicitCornerDualPlan
                == .createSingleStage(
                    mainDisplay: mainScreen,
                    stageSize: StageSize(width: 1456, height: 944),
                    stageOrigin: StagePoint(x: 1728, y: 1440)
                )
        )

        // 2b. Left main + right physical monitor standard layout: stage NEVER inserts between physical displays and attaches to outer right free edge of `rightPhysicalDell`!
        let rightPhysicalDell = DisplayInfo(
            id: 67,
            frame: StageRect(x: 1728, y: 0, width: 2560, height: 1440),
            isMain: false,
            isBuiltin: false,
            vendorNumber: 0x10AC,
            name: "DELL U2723QE"
        )
        let rightDualPlan = StageTopologyPlanner.resolvePlacement(
            displays: [mainScreen, rightPhysicalDell],
            windowSize: winSize,
            virtualDisplayAvailable: true
        ).action
        #expect(
            rightDualPlan
                == .createSingleStage(
                    mainDisplay: mainScreen,
                    stageSize: StageSize(width: 1376, height: 896),
                    stageOrigin: StagePoint(x: 4288, y: 272)
                )
        )
        if case .createSingleStage(_, let size, let origin) = rightDualPlan {
            let newStageRect = StageRect(origin: origin, size: size)
            #expect(!newStageRect.intersects(mainScreen.frame))
            #expect(!newStageRect.intersects(rightPhysicalDell.frame))
        }

        // 3. Pure headless Mac: 0 displays when idle (!hasActiveRenderDemand -> .teardownStage),
        //    and a single 1920x1080 HeadlessCanvas at (0, 0) when active render demand exists.
        let headlessIdle = StageTopologyPlanner.resolvePlacement(
            displays: [],
            windowSize: winSize,
            virtualDisplayAvailable: true,
            hasActiveRenderDemand: false
        )
        #expect(headlessIdle.action == .teardownStage)
        #expect(headlessIdle.stageFrame == nil)
        #expect(headlessIdle.attachedEdge == nil)

        let headlessResolved = StageTopologyPlanner.resolvePlacement(
            displays: [],
            windowSize: winSize,
            virtualDisplayAvailable: true,
            hasActiveRenderDemand: true
        )
        #expect(headlessResolved.attachedEdge == nil)
        #expect(headlessResolved.cornerMargins == nil)
        #expect(
            headlessResolved.action
                == .leaseHeadlessCanvas(
                    canvasSize: StageSize(width: 1920, height: 1080)
                )
        )
        #expect(headlessResolved.stageFrame == StageRect(x: 0, y: 0, width: 1920, height: 1080))

        // External virtual viewer (such as NetEase UU Remote) defaults to .diagonalCorner in .auto mode.
        let uuViewer = DisplayInfo(
            id: 21,
            frame: StageRect(x: 0, y: 0, width: 1920, height: 1080),
            isMain: true,
            isBuiltin: false,
            vendorNumber: 0,
            name: nil,
            hasPhysicalFramebuffer: false
        )
        let uuResolved = StageTopologyPlanner.resolvePlacement(
            displays: [uuViewer],
            windowSize: winSize,
            virtualDisplayAvailable: true
        )
        #expect(uuResolved.attachedEdge == .diagonalCorner)
        #expect(
            uuResolved.action
                == .createSingleStage(
                    mainDisplay: uuViewer,
                    stageSize: StageSize(width: 1456, height: 944),
                    stageOrigin: StagePoint(x: 1920, y: 1080)
                )
        )

        // 4. Private API removed by future macOS -> clean fallback to keepBehind.
        let degradedSingle = StageTopologyPlanner.resolvePlacement(
            displays: [mainScreen],
            windowSize: winSize,
            virtualDisplayAvailable: false
        ).action
        #expect(degradedSingle == .fallbackKeepBehind(reason: .virtualDisplayAPIUnavailable))

        let degradedHeadless = StageTopologyPlanner.resolvePlacement(
            displays: [],
            windowSize: winSize,
            virtualDisplayAvailable: false
        ).action
        #expect(degradedHeadless == .fallbackKeepBehind(reason: .virtualDisplayAPIUnavailable))
    }

    @Test(
        "Offscreen window detection flags windows stranded after display disconnect and DaemonClient fast-returns socketAbsent when offline without bootstrap"
    )
    func offscreenDetectionAndOfflineClientFastReturn() async throws {
        let mainRect = StageRect(x: 0, y: 0, width: 1920, height: 1080)
        let stageRect = StageRect(x: 1920, y: 1080, width: 1600, height: 1000)

        let onStageWindow = StageRect(x: 2050, y: 1150, width: 1280, height: 800)
        #expect(
            StageTopologyPlanner.isWindowOffscreen(
                windowFrame: onStageWindow, onlineDisplayFrames: [mainRect, stageRect]) == false)
        // Once stageRect disconnects, onStageWindow's center (2690, 1550) is outside mainRect -> detected offscreen!
        #expect(
            StageTopologyPlanner.isWindowOffscreen(
                windowFrame: onStageWindow, onlineDisplayFrames: [mainRect]) == true)
        #expect(
            StageTopologyPlanner.isWindowOffscreen(windowFrame: onStageWindow, onlineDisplayFrames: [])
                == true)

        // StageMode flexible parser & StageDirective Codable round-trip
        #expect(StageMode.parse("virtual_stage") == .virtualStage)
        #expect(StageMode.parse("virtualStage") == .virtualStage)
        #expect(StageMode.parse("KEEP_BEHIND") == .keepBehind)
        #expect(StageMode.parse("auto_hide") == .autoHide)
        #expect(StageMode.parse("auto") == .auto)
        #expect(StageMode.parse("unknown") == nil)

        let req = StageDirective.ensure(windowSize: StageSize(width: 1286, height: 820))
        let data = try JSONEncoder().encode(req)
        let decoded = try JSONDecoder().decode(StageDirective.self, from: data)
        #expect(decoded == req)

        // DaemonClient with auto-bootstrap disabled returns .socketAbsent immediately (<50ms) when daemon is offline.
        let missingDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("gdd-offline-\(UUID().uuidString.prefix(8))", isDirectory: true)
        let client = DaemonClient(
            stateDir: missingDir, timeoutMilliseconds: 100, enableAutoBootstrap: false)
        let t0 = Date()
        await #expect(throws: DaemonTransportError.self) {
            _ = try await client.stage(.status)
        }
        #expect(Date().timeIntervalSince(t0) < 0.1)

        // Overlong stateDir path (>104 bytes) deterministically maps to a <104-byte Unix socket path.
        let deepDir = URL(
            fileURLWithPath: "/tmp/" + String(repeating: "very-long-segment-", count: 8),
            isDirectory: true
        )
        let safeSockPath = GDDPaths.daemonSocketPath(stateDir: deepDir)
        #expect(safeSockPath.utf8.count < 104)
        #expect(UnixSocketIO.makeSockAddr(path: safeSockPath) != nil)
    }

    @Test(
        "StageTopologyPlanner.clampFrame clamps oversized cross-resolution windows and respects menu bar and Dock bounds"
    )
    func clampFrameCrossResolutionMenuBarAndDockBounds() {
        // 1. Oversized 1800x1100 window from 4K external monitor restored onto 1440x900 MacBook (visibleMain 1440x800).
        let macbookVisible = StageRect(x: 0, y: 38, width: 1440, height: 800)
        let oversized4K = StageRect(x: 260, y: 140, width: 1800, height: 1100)
        let clampedOversized = StageTopologyPlanner.clampFrame(
            oversized4K, toVisibleMain: macbookVisible)
        #expect(clampedOversized == StageRect(x: 0, y: 38, width: 1440, height: 800))

        // 2. Top-left offscreen / intruding into 38pt menu bar is pushed down and right into visibleMain.
        let desktopVisible = StageRect(x: 0, y: 38, width: 1920, height: 972)  // maxY = 1010 (70pt Dock)
        let intrudingTopLeft = StageRect(x: -120, y: 8, width: 1100, height: 720)
        let clampedTopLeft = StageTopologyPlanner.clampFrame(
            intrudingTopLeft, toVisibleMain: desktopVisible)
        #expect(clampedTopLeft == StageRect(x: 0, y: 38, width: 1100, height: 720))

        // 3. Bottom-right overflow intruding into Dock is pulled up and left so maxX <= 1920 and maxY <= 1010.
        let intrudingDock = StageRect(x: 1200, y: 480, width: 1000, height: 700)
        let clampedDock = StageTopologyPlanner.clampFrame(intrudingDock, toVisibleMain: desktopVisible)
        #expect(clampedDock == StageRect(x: 920, y: 310, width: 1000, height: 700))
        #expect(clampedDock.maxX == desktopVisible.maxX)
        #expect(clampedDock.maxY == desktopVisible.maxY)

        // 4. Valid interior window remains completely untouched.
        let validInterior = StageRect(x: 180, y: 92, width: 1280, height: 800)
        #expect(
            StageTopologyPlanner.clampFrame(validInterior, toVisibleMain: desktopVisible) == validInterior
        )
    }

    @Test(
        "StageTopologyPlanner.isPointInSummonHotzone recognizes bottom/left/right visible Docks, auto-hidden Dock 64pt bands, and top-right 360x140 banner"
    )
    func summonHotzoneDockOrientationsAutoHideAndNotificationBanner() {
        let mainFrame = StageRect(x: 0, y: 0, width: 1920, height: 1080)

        // 1. Visible Bottom Dock (38pt menu bar, 70pt bottom Dock -> visible y: 38..<1010).
        let bottomDockVisible = StageRect(x: 0, y: 38, width: 1920, height: 972)
        #expect(
            StageTopologyPlanner.isPointInSummonHotzone(
                StagePoint(x: 960, y: 1045), mainFrame: mainFrame, mainVisibleFrame: bottomDockVisible)
                == true)
        #expect(
            StageTopologyPlanner.isPointInSummonHotzone(
                StagePoint(x: 1750, y: 65), mainFrame: mainFrame, mainVisibleFrame: bottomDockVisible)
                == true)
        #expect(
            StageTopologyPlanner.isPointInSummonHotzone(
                StagePoint(x: 24, y: 500), mainFrame: mainFrame, mainVisibleFrame: bottomDockVisible)
                == false)
        #expect(
            StageTopologyPlanner.isPointInSummonHotzone(
                StagePoint(x: 960, y: 540), mainFrame: mainFrame, mainVisibleFrame: bottomDockVisible)
                == false)
        #expect(
            StageTopologyPlanner.isPointInSummonHotzone(
                StagePoint(x: 30, y: 12), mainFrame: mainFrame, mainVisibleFrame: bottomDockVisible)
                == false)

        // 2. Visible Left Dock (76pt left Dock, 38pt menu bar).
        let leftDockVisible = StageRect(x: 76, y: 38, width: 1844, height: 1042)
        #expect(
            StageTopologyPlanner.isPointInSummonHotzone(
                StagePoint(x: 36, y: 520), mainFrame: mainFrame, mainVisibleFrame: leftDockVisible) == true)
        #expect(
            StageTopologyPlanner.isPointInSummonHotzone(
                StagePoint(x: 960, y: 1060), mainFrame: mainFrame, mainVisibleFrame: leftDockVisible)
                == false)

        // 3. Visible Right Dock (76pt right Dock, 38pt menu bar).
        let rightDockVisible = StageRect(x: 0, y: 38, width: 1844, height: 1042)
        #expect(
            StageTopologyPlanner.isPointInSummonHotzone(
                StagePoint(x: 1880, y: 520), mainFrame: mainFrame, mainVisibleFrame: rightDockVisible)
                == true)
        #expect(
            StageTopologyPlanner.isPointInSummonHotzone(
                StagePoint(x: 960, y: 1060), mainFrame: mainFrame, mainVisibleFrame: rightDockVisible)
                == false)

        // 4. Auto-hidden Dock (0pt Dock delta -> bottom/left/right 64pt bands + top-right 360x140 notification).
        let autoHiddenVisible = StageRect(x: 0, y: 38, width: 1920, height: 1042)
        #expect(
            StageTopologyPlanner.isPointInSummonHotzone(
                StagePoint(x: 960, y: 1040), mainFrame: mainFrame, mainVisibleFrame: autoHiddenVisible)
                == true)
        #expect(
            StageTopologyPlanner.isPointInSummonHotzone(
                StagePoint(x: 32, y: 600), mainFrame: mainFrame, mainVisibleFrame: autoHiddenVisible)
                == true)
        #expect(
            StageTopologyPlanner.isPointInSummonHotzone(
                StagePoint(x: 1888, y: 600), mainFrame: mainFrame, mainVisibleFrame: autoHiddenVisible)
                == true)
        #expect(
            StageTopologyPlanner.isPointInSummonHotzone(
                StagePoint(x: 1600, y: 110), mainFrame: mainFrame, mainVisibleFrame: autoHiddenVisible)
                == true)
        #expect(
            StageTopologyPlanner.isPointInSummonHotzone(
                StagePoint(x: 24, y: 14), mainFrame: mainFrame, mainVisibleFrame: autoHiddenVisible)
                == false)
        #expect(
            StageTopologyPlanner.isPointInSummonHotzone(
                StagePoint(x: 960, y: 540), mainFrame: mainFrame, mainVisibleFrame: autoHiddenVisible)
                == false)
    }

    @Test(
        "StageAutomationState tracks in-process active depth, 350ms tail debounce window, and human summon timestamp"
    )
    func stageAutomationStateDepthTailWindowAndHumanSummon() async {
        let gate = StageAutomationState()
        #expect(gate.probeState(nowMs: 1_000) == .idle)
        #expect(gate.latestHumanSummonMs() == nil)

        // Nested begin/end holds .active until depth returns to 0.
        gate.begin(nowMs: 10_000)
        #expect(gate.probeState(nowMs: 10_050) == .active)
        gate.begin(nowMs: 10_060)
        gate.end(nowMs: 10_100)
        #expect(gate.probeState(nowMs: 10_150) == .active)

        // Final end at 10_200ms -> 350ms tail debounce holds through 10_550ms and clears at 10_551ms.
        gate.end(nowMs: 10_200)
        #expect(gate.probeState(nowMs: 10_200, tailDebounceMs: 350) == .tailDebounce)
        #expect(gate.probeState(nowMs: 10_549, tailDebounceMs: 350) == .tailDebounce)  // +349ms
        #expect(gate.probeState(nowMs: 10_550, tailDebounceMs: 350) == .tailDebounce)  // +350ms
        #expect(gate.probeState(nowMs: 10_551, tailDebounceMs: 350) == .idle)  // +351ms

        let scopedActive = await gate.withAutomation { gate.probeState() }
        #expect(scopedActive == .active)

        gate.recordHumanSummon(atMs: 55_667)
        #expect(gate.latestHumanSummonMs() == 55_667)
    }

    @Test(
        "StageWindowPrefsStore enforces 0600 atomic IO, >= 480x360 dimension bounds, and Stage 2.0 IPC Codable compatibility"
    )
    func stageWindowPrefsStorePermissionsValidationAndIPCCompatibility() throws {
        let tempDir = URL(
            fileURLWithPath: "/tmp/gdd-prefs-\(UUID().uuidString.prefix(8))", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = StageWindowPrefsStore(stateDir: tempDir)
        #expect(store.loadLastMainScreenFrame() == nil)

        // Rejects undersized or non-finite frames before touching disk.
        #expect(
            store.saveLastMainScreenFrame(StageRect(x: 10, y: 40, width: 479, height: 400)) == false)
        #expect(
            store.saveLastMainScreenFrame(StageRect(x: 10, y: 40, width: 640, height: 359)) == false)
        #expect(
            store.saveLastMainScreenFrame(StageRect(x: .nan, y: 40, width: 800, height: 600)) == false)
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
        let tamperedJSON = Data(
            #"{"lastMainScreenFrame":{"x":0,"y":0,"width":240,"height":180},"updatedAtMs":3000}"#.utf8)
        try GDDPaths.atomicWritePrivate(tamperedJSON, to: store.fileURL)
        #expect(store.loadLastMainScreenFrame() == nil)

        // StageDirective payloads & snapshot round-trip cleanly.
        for directive in [
            StageDirective.park(respectRecallHold: true),
            StageDirective.releaseHold(reason: "needs_approval"),
            StageDirective.summon(source: "human_passthrough_dock"),
        ] {
            let encoded = try JSONEncoder().encode(directive)
            let decoded = try JSONDecoder().decode(StageDirective.self, from: encoded)
            #expect(decoded == directive)
        }
    }

    @Test(
        "Whole-window containment, 24px safeWindowInset clamping, and x=1498 half-hanging offscreen detection"
    )
    func wholeWindowContainmentSafeInsetAnd1498HalfHangingOffscreenRegression() {
        #expect(StageTopologyPlanner.safeWindowInset == 24.0)

        let mainRect = StageRect(x: 0, y: 0, width: 1920, height: 1080)
        let stageRect = StageRect(x: 1920, y: 1080, width: 1440, height: 900)

        // 1. Live x=1498 regression: center (2141, 1530) sits inside stageRect, while left 422px hangs offscreen!
        let halfHanging1498 = StageRect(x: 1498, y: 1154, width: 1286, height: 752)
        #expect(stageRect.contains(halfHanging1498.center) == true)
        #expect(
            StageTopologyPlanner.isWindowFullyContained(halfHanging1498, within: stageRect, inset: 0.0)
                == false)
        #expect(
            StageTopologyPlanner.isWindowFullyContained(halfHanging1498, within: stageRect, inset: 24.0)
                == false)
        #expect(
            StageTopologyPlanner.isWindowOffscreen(
                windowFrame: halfHanging1498,
                onlineDisplayFrames: [mainRect, stageRect]
            ) == true
        )

        // 2. Border-hugging secondary-display window (4px left margin < 24px safeWindowInset):
        //    on-screen with inset=0, rejected by 24px safeWindowInset!
        let borderHugging = StageRect(x: 1924, y: 1086, width: 1286, height: 752)
        #expect(
            StageTopologyPlanner.isWindowFullyContained(borderHugging, within: stageRect, inset: 0.0)
                == true)
        #expect(
            StageTopologyPlanner.isWindowFullyContained(borderHugging, within: stageRect, inset: 24.0)
                == false)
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
        #expect(
            StageTopologyPlanner.isWindowFullyContained(clampedRect, within: stageRect, inset: 24.0)
                == true)
        #expect(clampedRect.minX - stageRect.minX >= 24.0)
        #expect(stageRect.maxX - clampedRect.maxX >= 24.0)
        #expect(clampedRect.minY - stageRect.minY >= 24.0)
        #expect(stageRect.maxY - clampedRect.maxY >= 24.0)

        // 4. Centered park origin (`clampWindowOrigin`) satisfies 24px safeWindowInset.
        let centeredPark = StageTopologyPlanner.clampWindowOrigin(
            halfHanging1498.size,
            within: stageRect,
            preferredOrigin: nil,
            inset: StageTopologyPlanner.safeWindowInset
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
        let tightOrigin = StageTopologyPlanner.clampWindowOrigin(
            tightSize, within: stageRect, inset: 24.0)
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

    // MARK: - v5.2.0 Adaptive Edge Topology, Dock/HotCorner Matrix, Multi-Display Solver, Single-Axis Clamping & CLI Tests

    @Test(
        "v5.2.0 adaptive resolution ladder (1280x800 to 2560x1440), 16px alignment, and 1024x640 three-tier smooth degradation"
    )
    func v520AdaptiveResolutionLadderAnd1024x640ThreeTierDegradation() {
        // 1. Adaptive side width: min(1600, max(1120, ceil((windowW + 80)/16)*16))
        #expect(StageTopologyPlanner.computeAdaptiveSideStageWidth(windowWidth: 900) == 1120)
        #expect(StageTopologyPlanner.computeAdaptiveSideStageWidth(windowWidth: 1120) == 1200)
        #expect(StageTopologyPlanner.computeAdaptiveSideStageWidth(windowWidth: 1280) == 1360)
        #expect(StageTopologyPlanner.computeAdaptiveSideStageWidth(windowWidth: 1286) == 1376)
        #expect(StageTopologyPlanner.computeAdaptiveSideStageWidth(windowWidth: 1800) == 1600)

        let winSize = StageSize(width: 1280, height: 800)  // sideWidth = 1360
        let ladderCases:
            [(
                w: Double, h: Double, expectedStageH: Double, expectedY: Double, expectedTopMargin: Double,
                expectedBottomMargin: Double
            )] = [
                (1280, 800, 720, 40, 40, 40),
                (1440, 900, 768, 66, 66, 66),
                (1512, 982, 816, 83, 83, 83),
                (1920, 1080, 864, 108, 108, 108),
                (2560, 1440, 896, 272, 272, 272),
            ]

        for item in ladderCases {
            let host = DisplayInfo(
                id: 1,
                frame: StageRect(x: 0, y: 0, width: item.w, height: item.h),
                isMain: true,
                isBuiltin: true,
                vendorNumber: 0x0610,
                name: "Mac Display \(Int(item.w))x\(Int(item.h))"
            )
            let resolved = StageTopologyPlanner.resolvePlacement(
                displays: [host],
                windowSize: winSize,
                virtualDisplayAvailable: true,
                context: StagePlacementContext(
                    dockOrientation: .bottom, hotCorners: .allEnabled, edgePreference: .auto)
            )
            #expect(resolved.attachedEdge == .right)
            #expect(
                resolved.stageFrame
                    == StageRect(x: item.w, y: item.expectedY, width: 1360, height: item.expectedStageH))
            #expect(Int(item.expectedStageH) % 16 == 0)
            #expect(resolved.cornerMargins?.top == item.expectedTopMargin)
            #expect(resolved.cornerMargins?.bottom == item.expectedBottomMargin)
        }

        // 2. Low-resolution / scaled `1024x640` (< 760pt) three-tier smooth degradation:
        let scaled1024 = DisplayInfo(
            id: 1,
            frame: StageRect(x: 0, y: 0, width: 1024, height: 640),
            isMain: true,
            isBuiltin: true,
            vendorNumber: 0x0610,
            name: "Scaled 1024x640"
        )

        // Tier 1a: Bottom-right hot corner disabled -> keeps top-right >=40pt hard corner (`y=40`) and extends down to 720pt!
        let tier1BottomDisabled = StageTopologyPlanner.resolvePlacement(
            displays: [scaled1024],
            windowSize: StageSize(width: 1120, height: 680),
            virtualDisplayAvailable: true,
            context: StagePlacementContext(
                dockOrientation: .bottom,
                hotCorners: HotCornerConfig(
                    topLeft: true, topRight: true, bottomLeft: true, bottomRight: false),
                edgePreference: .auto
            )
        )
        #expect(tier1BottomDisabled.attachedEdge == .right)
        #expect(tier1BottomDisabled.stageFrame == StageRect(x: 1024, y: 40, width: 1200, height: 720))
        #expect((tier1BottomDisabled.cornerMargins?.top ?? 0) >= 40)

        // Tier 1b: Top-right hot corner disabled -> keeps bottom-right >=40pt hard corner (`y = 640 - 40 - 720 = -120`) and extends up to 720pt!
        let tier1TopDisabled = StageTopologyPlanner.resolvePlacement(
            displays: [scaled1024],
            windowSize: StageSize(width: 1120, height: 680),
            virtualDisplayAvailable: true,
            context: StagePlacementContext(
                dockOrientation: .bottom,
                hotCorners: HotCornerConfig(
                    topLeft: true, topRight: false, bottomLeft: true, bottomRight: true),
                edgePreference: .auto
            )
        )
        #expect(tier1TopDisabled.attachedEdge == .right)
        #expect(tier1TopDisabled.stageFrame == StageRect(x: 1024, y: -120, width: 1200, height: 720))
        #expect((tier1TopDisabled.cornerMargins?.bottom ?? 0) >= 40)

        // Tier 2: All 4 hot corners enabled on `1024x640` -> centered on `.top` (`margin = 61`, `availW = 902 -> 896`, `896x720 @ (64, -720)`)!
        let tier2TopCentered = StageTopologyPlanner.resolvePlacement(
            displays: [scaled1024],
            windowSize: StageSize(width: 1120, height: 680),
            virtualDisplayAvailable: true,
            context: StagePlacementContext(
                dockOrientation: .bottom, hotCorners: .allEnabled, edgePreference: .auto)
        )
        #expect(tier2TopCentered.attachedEdge == .top)
        #expect(tier2TopCentered.stageFrame == StageRect(x: 64, y: -720, width: 896, height: 720))
        #expect((tier2TopCentered.cornerMargins?.left ?? 0) >= 40)
        #expect((tier2TopCentered.cornerMargins?.right ?? 0) >= 40)

        // Tier 3: Ultra-narrow `800x600` with all 4 hot corners enabled (`availW = 800 - 80 = 720 < 800`) -> diagonal corner fallback `(800, 600)`!
        let narrow800 = DisplayInfo(
            id: 1,
            frame: StageRect(x: 0, y: 0, width: 800, height: 600),
            isMain: true,
            isBuiltin: true,
            vendorNumber: 0x0610,
            name: "Narrow 800x600"
        )
        let tier3Diagonal = StageTopologyPlanner.resolvePlacement(
            displays: [narrow800],
            windowSize: StageSize(width: 960, height: 640),
            virtualDisplayAvailable: true,
            context: StagePlacementContext(
                dockOrientation: .bottom, hotCorners: .allEnabled, edgePreference: .auto)
        )
        #expect(tier3Diagonal.attachedEdge == .diagonalCorner)
        #expect(tier3Diagonal.stageFrame == StageRect(x: 800, y: 600, width: 1440, height: 900))
    }

    @Test(
        "v5.2.0 Dock orientation matrix hard-avoids bottom/left/right Dock in auto mode and honors explicit user edgePreference"
    )
    func v520DockOrientationMatrixAutoAvoidanceAndExplicitUserEdgeOverride() {
        let host = DisplayInfo(
            id: 1,
            frame: StageRect(x: 0, y: 0, width: 1920, height: 1080),
            isMain: true,
            isBuiltin: true,
            vendorNumber: 0x0610,
            name: "Main 1080p"
        )
        let winSize = StageSize(width: 1280, height: 800)  // sideWidth = 1360

        // 1. Dock bottom -> picks `.right`.
        let bottomDock = StageTopologyPlanner.resolvePlacement(
            displays: [host], windowSize: winSize, virtualDisplayAvailable: true,
            context: StagePlacementContext(dockOrientation: .bottom, edgePreference: .auto)
        )
        #expect(bottomDock.attachedEdge == .right)
        #expect(bottomDock.stageFrame == StageRect(x: 1920, y: 108, width: 1360, height: 864))

        // 2. Dock right -> hard-avoids `.right`, picks `.left` (`x = -1360`).
        let rightDock = StageTopologyPlanner.resolvePlacement(
            displays: [host], windowSize: winSize, virtualDisplayAvailable: true,
            context: StagePlacementContext(dockOrientation: .right, edgePreference: .auto)
        )
        #expect(rightDock.attachedEdge == .left)
        #expect(rightDock.stageFrame == StageRect(x: -1360, y: 108, width: 1360, height: 864))

        // 3. Dock left + right edge blocked by compact adjacent display -> avoids `.left` Dock and picks `.top`!
        let rightObstacle = DisplayInfo(
            id: 55,
            frame: StageRect(x: 1920, y: 0, width: 760, height: 760),
            isMain: false,
            isBuiltin: false,
            vendorNumber: 0x10AC,
            name: "Compact Right"
        )
        let leftDockRightBlocked = StageTopologyPlanner.resolvePlacement(
            displays: [host, rightObstacle], windowSize: winSize, virtualDisplayAvailable: true,
            context: StagePlacementContext(dockOrientation: .left, edgePreference: .auto)
        )
        #expect(leftDockRightBlocked.attachedEdge == .top)
        #expect(leftDockRightBlocked.stageFrame == StageRect(x: 280, y: -720, width: 1360, height: 720))

        // 4. Explicit user `edgePreference` overrides Dock orientation when geometrically valid.
        let forcedRightOverDock = StageTopologyPlanner.resolvePlacement(
            displays: [host], windowSize: winSize, virtualDisplayAvailable: true,
            context: StagePlacementContext(dockOrientation: .right, edgePreference: .right)
        )
        #expect(forcedRightOverDock.attachedEdge == .right)
        #expect(forcedRightOverDock.stageFrame?.origin == StagePoint(x: 1920, y: 108))

        let forcedTop = StageTopologyPlanner.resolvePlacement(
            displays: [host], windowSize: winSize, virtualDisplayAvailable: true,
            context: StagePlacementContext(dockOrientation: .bottom, edgePreference: .top)
        )
        #expect(forcedTop.attachedEdge == .top)
        #expect(forcedTop.stageFrame == StageRect(x: 280, y: -720, width: 1360, height: 720))

        let forcedCorner = StageTopologyPlanner.resolvePlacement(
            displays: [host], windowSize: winSize, virtualDisplayAvailable: true,
            context: StagePlacementContext(dockOrientation: .bottom, edgePreference: .corner)
        )
        #expect(forcedCorner.attachedEdge == .diagonalCorner)
        #expect(forcedCorner.stageFrame == StageRect(x: 1920, y: 1080, width: 1440, height: 928))
    }

    @Test(
        "v5.2.0 multi-physical-display exposed free-edge solver: dual-screen outer edge, vertical stack, MacBook+4K height ranking, 16pt anti-bridge gap, and mirror dedup"
    )
    func v520MultiPhysicalDisplayFreeEdgeSolverGapGuardAndCrossScreenZeroBlock() {
        let winSize = StageSize(width: 1280, height: 800)  // sideWidth = 1360

        // 1. MacBook (1512x982) on left + 4K external (3840x2160) on right: internal seam at x=1512 is excluded;
        //    auto solver selects 4K monitor's outer `.right` edge (`x = 5352`, `height = 896`).
        let macbook = DisplayInfo(
            id: 1, frame: StageRect(x: 0, y: 0, width: 1512, height: 982),
            isMain: true, isBuiltin: true, vendorNumber: 0x0610, name: "MacBook Pro"
        )
        let external4KRight = DisplayInfo(
            id: 2, frame: StageRect(x: 1512, y: -400, width: 3840, height: 2160),
            isMain: false, isBuiltin: false, vendorNumber: 0x10AC, name: "DELL 4K"
        )
        let horizResolved = StageTopologyPlanner.resolvePlacement(
            displays: [macbook, external4KRight], windowSize: winSize, virtualDisplayAvailable: true
        )
        #expect(horizResolved.attachedEdge == .right)
        #expect(horizResolved.hostDisplay?.id == 2)
        #expect(horizResolved.stageFrame == StageRect(x: 5352, y: 232, width: 1360, height: 896))

        // 2. Vertical dual-screen stack: MacBook `(0,0,1512,982)` below 4K `(0,-2160,3840,2160)`:
        //    `macbook.top` is internally shared; both expose `.right`, and solver prefers taller 4K `.right` (`2160pt > 982pt`)!
        let external4KAbove = DisplayInfo(
            id: 3, frame: StageRect(x: 0, y: -2160, width: 3840, height: 2160),
            isMain: false, isBuiltin: false, vendorNumber: 0x10AC, name: "DELL 4K Top"
        )
        let vertResolved = StageTopologyPlanner.resolvePlacement(
            displays: [macbook, external4KAbove], windowSize: winSize, virtualDisplayAvailable: true
        )
        #expect(vertResolved.attachedEdge == .right)
        #expect(vertResolved.hostDisplay?.id == 3)
        #expect(vertResolved.stageFrame == StageRect(x: 3840, y: -1528, width: 1360, height: 896))

        // 3. Staggered non-host display `< 16pt` vs `>= 16pt` secondary anti-bridge gap guard:
        //    Scaled `1024x640` host with top corners disabled places right-edge candidate at `x: 1024..<2384, y: -120..<600`.
        //    An upper-right obstacle at `y: -930..<-130` leaves only a `10pt` vertical gap (`< 16pt`) -> right candidate rejected, picks `.left`!
        let scaledHost = DisplayInfo(
            id: 1, frame: StageRect(x: 0, y: 0, width: 1024, height: 640),
            isMain: true, isBuiltin: true, vendorNumber: 0x0610, name: "Scaled 1024x640"
        )
        let topCornersDisabled = StagePlacementContext(
            dockOrientation: .bottom,
            hotCorners: HotCornerConfig(
                topLeft: false, topRight: false, bottomLeft: true, bottomRight: true),
            edgePreference: .auto
        )
        let staggered10ptGap = DisplayInfo(
            id: 56, frame: StageRect(x: 1200, y: -240, width: 700, height: 110),
            isMain: false, isBuiltin: false, vendorNumber: 0x10AC, name: "Compact 10pt Gap"
        )
        let avoidedBridge = StageTopologyPlanner.resolvePlacement(
            displays: [scaledHost, staggered10ptGap], windowSize: winSize,
            virtualDisplayAvailable: true, context: topCornersDisabled
        )
        #expect(avoidedBridge.attachedEdge == .left)
        #expect(avoidedBridge.stageFrame == StageRect(x: -1360, y: -120, width: 1360, height: 720))

        //    Shift obstacle up to `y: -250..<-140` (`20pt` vertical gap >= `16pt`) -> right candidate safely accepted!
        let staggered20ptGap = DisplayInfo(
            id: 57, frame: StageRect(x: 1200, y: -250, width: 700, height: 110),
            isMain: false, isBuiltin: false, vendorNumber: 0x10AC, name: "Compact 20pt Gap"
        )
        let acceptedGap = StageTopologyPlanner.resolvePlacement(
            displays: [scaledHost, staggered20ptGap], windowSize: winSize,
            virtualDisplayAvailable: true, context: topCornersDisabled
        )
        #expect(acceptedGap.attachedEdge == .right)
        #expect(acceptedGap.hostDisplay?.id == 1)
        #expect(acceptedGap.stageFrame == StageRect(x: 1024, y: -120, width: 1360, height: 720))

        // 4. Mirrored physical display sharing `(0,0,1920,1080)` with `host1080` is deduplicated and does not block `.right`.
        let host1080 = DisplayInfo(
            id: 1, frame: StageRect(x: 0, y: 0, width: 1920, height: 1080),
            isMain: true, isBuiltin: true, vendorNumber: 0x0610, name: "Main 1080p"
        )
        let mirroredProjector = DisplayInfo(
            id: 9, frame: StageRect(x: 0, y: 0, width: 1920, height: 1080),
            isMain: false, isBuiltin: false, vendorNumber: 0x10AC, name: "Projector Mirror"
        )
        let mirrorResolved = StageTopologyPlanner.resolvePlacement(
            displays: [host1080, mirroredProjector], windowSize: winSize, virtualDisplayAvailable: true
        )
        #expect(
            StageTopologyPlanner.extractViewerDisplays(from: [host1080, mirroredProjector])
                .filter { $0.role == .physicalViewer }.count == 1)
        #expect(mirrorResolved.attachedEdge == .right)
        #expect(mirrorResolved.stageFrame == StageRect(x: 1920, y: 108, width: 1360, height: 864))
    }

    @Test(
        "v5.4 Wave B: Unified config.json (0600, mtime hot-reload, symlink rejection), CLIParser, and StageStatusSnapshot backward compatibility"
    )
    func v520StageUserPrefsStoreAtomicPermissionsCoexistenceAndSnapshotCompat() throws {
        let tempDir = URL(
            fileURLWithPath: "/tmp/gdd-stage-prefs-\(UUID().uuidString.prefix(8))", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        #expect(GDDPaths.configFileURL(stateDir: tempDir).path.hasSuffix("/config.json"))

        let userStore = StageUserPrefsStore(stateDir: tempDir)
        let winStore = StageWindowPrefsStore(stateDir: tempDir)

        // 1. Missing file returns nil from loadSavedPrefs() and default .auto/.ctrlOpt from loadPrefs().
        #expect(userStore.loadSavedPrefs() == nil)
        let defaults = userStore.loadPrefs()
        #expect(defaults.backend == .auto)
        #expect(defaults.edge == .auto)
        #expect(defaults.cursorWall == true)
        #expect(defaults.passthroughHotkey == .ctrlOpt)
        #expect(GDDConfigStore.loadSnapshot(stateDir: tempDir).source == .defaults)

        // 2. Coexists cleanly with `stage_window_prefs.json` and enforces `0600` POSIX permissions on `config.json`.
        #expect(
            winStore.saveLastMainScreenFrame(
                StageRect(x: 120, y: 80, width: 1280, height: 800), updatedAtMs: 1_111) == true)
        let updated = userStore.update(nowMs: 2_222) { prefs in
            prefs.backend = StageBackendPreference.none
            prefs.edge = .left
            prefs.cursorWall = false
            prefs.passthroughHotkey = .opt
        }
        #expect(
            updated
                == StageUserPrefs(
                    backend: StageBackendPreference.none, edge: .left, cursorWall: false,
                    passthroughHotkey: .opt, updatedAtMs: 2_222))
        #expect(userStore.loadSavedPrefs() == updated)
        #expect(
            winStore.loadLastMainScreenFrame() == StageRect(x: 120, y: 80, width: 1280, height: 800))
        #expect(GDDConfigStore.loadSnapshot(stateDir: tempDir).source == .configFile)

        var st = Darwin.stat()
        #expect(Darwin.lstat(userStore.fileURL.path, &st) == 0)
        #expect((st.st_mode & 0o777) == 0o600)

        // 3. Partial JSON on disk hot-reloads immediately and fills omitted keys with safe defaults.
        try GDDPaths.atomicWritePrivate(
            Data(#"{"profile":"power","stage":{"backend":"none"},"keep_unread_dot":true}"#.utf8),
            to: userStore.fileURL)
        let hotCfg = GDDConfigStore.load(stateDir: tempDir)
        #expect(hotCfg.profile == .power)
        #expect(hotCfg.stage.backend == StageBackendPreference.none)
        #expect(hotCfg.stage.edge == .auto)
        #expect(hotCfg.stage.cursorWall == true)
        #expect(hotCfg.stage.passthroughHotkey == .ctrlOpt)

        // 4. Symlinked `config.json` is rejected on read.
        try FileManager.default.removeItem(at: userStore.fileURL)
        let targetFile = tempDir.appendingPathComponent("other.json")
        try Data(#"{"stage":{"backend":"none"}}"#.utf8).write(to: targetFile)
        try FileManager.default.createSymbolicLink(
            at: userStore.fileURL, withDestinationURL: targetFile)
        #expect(userStore.loadSavedPrefs() == nil)
        try FileManager.default.removeItem(at: userStore.fileURL)

        let migDir = URL(
            fileURLWithPath: "/tmp/gdd-cfg-mig-\(UUID().uuidString.prefix(8))", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: migDir) }

        // 4B. Unified CLIParser & DaemonClient LaunchServices app-bundle bootstrap:
        let cliParsed = try CLIParser.parse(
            ["--json", "--state-dir=/tmp/demo", "--limit", "5", "status"],
            valued: ["--state-dir", "--limit"],
            allowedFlags: ["--json"],
            helpTokens: ["--help"]
        )
        #expect(cliParsed.has("--json"))
        #expect(cliParsed.last("--state-dir") == "/tmp/demo")
        #expect(cliParsed.last("--limit") == "5")
        #expect(cliParsed.positional == ["status"])

        let bootEnv = DaemonClient.bootstrapLaunchEnvironment(from: [
            "PATH": "/usr/bin",
            "GDD_STATE_DIR": "/tmp/custom-state",
            "GDD_SLOTS_ROOT": "/tmp/custom-slots",
            "GDD_CLIENT_KIND": "codex",
            "GDD_SESSION_ID": "sess-99",
            "AWS_SECRET_ACCESS_KEY": "should-strip",
            "GDD_AUTO_GC": "0",
        ])
        #expect(bootEnv["GDD_STATE_DIR"] == "/tmp/custom-state")
        #expect(bootEnv["GDD_SLOTS_ROOT"] == "/tmp/custom-slots")
        #expect(bootEnv["GDD_CLIENT_KIND"] == "codex")
        #expect(bootEnv["GDD_SESSION_ID"] == "sess-99")
        #expect(bootEnv["AWS_SECRET_ACCESS_KEY"] == nil)
        #expect(bootEnv["GDD_AUTO_GC"] == nil)

        let fakeBundle = migDir.appendingPathComponent("gdd.app", isDirectory: true)
        let fakeExec = fakeBundle.appendingPathComponent("Contents/MacOS/gdd")
        try FileManager.default.createDirectory(
            at: fakeExec.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: fakeExec)
        _ = Darwin.chmod(fakeExec.path, 0o755)
        // Canonical app bundle MUST launch via LaunchServices (`/usr/bin/open -n -g -j`) so macOS TCC
        // binds Accessibility trust to `com.gdd.cli` rather than an unprivileged caller like Terminal.app,
        // while forwarding GDD locator env vars via macOS 14+ `--env`.
        let bootSpec = try DaemonClient.resolveBootstrapLaunchSpec(
            appBundleURL: fakeBundle,
            currentExecutablePath: nil,
            environment: [
                "PATH": "/usr/bin:/opt/homebrew/bin",
                "GDD_SLOTS_ROOT": "/tmp/custom-slots",
                "GDD_SESSION_ID": "sess-99",
                "AWS_SECRET_ACCESS_KEY": "must-strip",
            ]
        )
        #expect(bootSpec.executablePath == "/usr/bin/open")
        #expect(bootSpec.arguments.prefix(3) == ["-n", "-g", "-j"])
        #expect(bootSpec.arguments.contains("GDD_SLOTS_ROOT=/tmp/custom-slots"))
        #expect(bootSpec.arguments.contains("GDD_SESSION_ID=sess-99"))
        #expect(bootSpec.arguments.contains("PATH=/usr/bin:/opt/homebrew/bin"))
        #expect(!bootSpec.arguments.contains { $0.contains("AWS_SECRET_ACCESS_KEY") })
        #expect(bootSpec.arguments.suffix(3) == [fakeBundle.path, "--args", "daemon"])

        // Bare non-bundle fallback (e.g. isolated test stateDir with local binary) spawns directly via posix_spawn.
        let bareBin = migDir.appendingPathComponent("gdd")
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: bareBin)
        _ = Darwin.chmod(bareBin.path, 0o755)
        let bareSpec = try DaemonClient.resolveBootstrapLaunchSpec(
            stateDir: migDir,
            appBundleURL: fakeBundle,
            currentExecutablePath: bareBin.path,
            environment: ["PATH": "/usr/bin"]
        )
        #expect(bareSpec.executablePath == bareBin.path)
        #expect(bareSpec.arguments.first == "daemon")
        #expect(bareSpec.arguments.contains("--state-dir"))

        // 5. Legacy v5.1 `StageStatusSnapshot` payload without v5.2 optional keys decodes cleanly.
        let legacySnapshotJSON = Data(
            #"""
            {
              "daemonRunning": true,
              "daemonPID": 1234,
              "virtualDisplayAvailable": true,
              "activeMode": "virtual_stage",
              "isHeadless": false,
              "reusedExternalDisplay": false,
              "isGeminiParked": true,
              "onlineDisplayCount": 2
            }
            """#.utf8)
        let decodedLegacy = try JSONDecoder().decode(StageStatusSnapshot.self, from: legacySnapshotJSON)
        #expect(decodedLegacy.daemonRunning == true)
        #expect(decodedLegacy.activeMode == .virtualStage)
        #expect(decodedLegacy.attachedEdge == nil)
        #expect(decodedLegacy.cursorWallBackend == nil)
        #expect(decodedLegacy.stagePrefs == nil)
    }

    @Test(
        "v5.2.0 StageCLIParser parses all gdd stage subcommands and preserves legacy gdd daemon stage-* compatibility"
    )
    func v520StageCLIParserAndLegacyDaemonStageBackwardCompatibility() {
        #expect(StageCLIParser.parse(args: []) == .options(StageCLIOptions(subcommand: .status)))
        #expect(
            StageCLIParser.parse(args: ["status", "--json"])
                == .options(StageCLIOptions(subcommand: .status, outputJSON: true)))
        #expect(
            StageCLIParser.parse(args: ["doctor", "--json"])
                == .options(StageCLIOptions(subcommand: .doctor, outputJSON: true)))
        #expect(StageCLIParser.parse(args: ["on"]) == .options(StageCLIOptions(subcommand: .on)))
        #expect(
            StageCLIParser.parse(args: ["off", "--json"])
                == .options(StageCLIOptions(subcommand: .off, outputJSON: true)))
        #expect(
            StageCLIParser.parse(args: ["edge", "auto"])
                == .options(StageCLIOptions(subcommand: .edge(.auto))))
        #expect(
            StageCLIParser.parse(args: ["edge", "right"])
                == .options(StageCLIOptions(subcommand: .edge(.right))))
        #expect(
            StageCLIParser.parse(args: ["edge", "left"])
                == .options(StageCLIOptions(subcommand: .edge(.left))))
        #expect(
            StageCLIParser.parse(args: ["edge", "top"])
                == .options(StageCLIOptions(subcommand: .edge(.top))))
        #expect(
            StageCLIParser.parse(args: ["edge", "corner"])
                == .options(StageCLIOptions(subcommand: .edge(.corner))))
        #expect(
            StageCLIParser.parse(args: ["wall", "on"])
                == .options(StageCLIOptions(subcommand: .wall(true))))
        #expect(
            StageCLIParser.parse(args: ["wall", "off", "--json"])
                == .options(StageCLIOptions(subcommand: .wall(false), outputJSON: true)))
        #expect(
            StageCLIParser.parse(args: ["hotkey", "ctrl+opt"])
                == .options(StageCLIOptions(subcommand: .hotkey(.ctrlOpt))))
        #expect(
            StageCLIParser.parse(args: ["hotkey", "opt"])
                == .options(StageCLIOptions(subcommand: .hotkey(.opt))))
        #expect(
            StageCLIParser.parse(args: ["hotkey", "none"])
                == .options(StageCLIOptions(subcommand: .hotkey(StagePassthroughHotkey.none))))
        #expect(StageCLIParser.parse(args: ["park"]) == .options(StageCLIOptions(subcommand: .park)))
        #expect(
            StageCLIParser.parse(args: ["recall"]) == .options(StageCLIOptions(subcommand: .recall)))
        #expect(StageCLIParser.parse(args: ["--help"]) == .helpRequested)

        // Directives & auto-bootstrap flags:
        #expect(StageCLISubcommand.status.shouldAutoBootstrapDaemon == false)
        #expect(StageCLISubcommand.doctor.shouldAutoBootstrapDaemon == false)
        #expect(StageCLISubcommand.off.shouldAutoBootstrapDaemon == false)
        #expect(StageCLISubcommand.on.shouldAutoBootstrapDaemon == true)
        #expect(StageCLISubcommand.on.directive.action == .configure)
        #expect(StageCLISubcommand.on.directive.backendPreference == .auto)
        #expect(StageCLISubcommand.off.directive.backendPreference == StageBackendPreference.none)
        #expect(StageCLISubcommand.edge(.left).directive.edgePreference == .left)
        #expect(StageCLISubcommand.wall(false).directive.cursorWallEnabled == false)
        #expect(StageCLISubcommand.hotkey(.opt).directive.passthroughHotkey == .opt)

        // Invalid args produce clean errors:
        for badArgs in [
            ["edge", "bottom"], ["wall", "maybe"], ["hotkey", "cmd"], ["unknown"], ["--bad-flag"],
        ] {
            if case .error = StageCLIParser.parse(args: badArgs) {
            } else {
                Issue.record("Expected .error for args \(badArgs)")
            }
        }

        // Unknown `gdd daemon` subcommands are rejected cleanly:
        for legacy in ["stage-status", "stage-on", "stage-off", "park", "recall"] {
            if case .error = DaemonCLIParser.parse(args: [legacy, "--json"]) {
            } else {
                Issue.record("Expected unknown daemon subcommand '\(legacy)' to fail parsing")
            }
        }
    }

    @Test(
        "v5.2.0 blind-review F3 regression: 1366x768 ([760, 800)) screen uses Tier 1 single-corner extension instead of nil gap"
    )
    func v520Height768Tier1SingleCornerExtensionRegression() {
        let host768 = DisplayInfo(
            id: 1, frame: StageRect(x: 0, y: 0, width: 1366, height: 768),
            isMain: true, isBuiltin: true, vendorNumber: 0x0610, name: "Compact 1366x768"
        )
        let winSize = StageSize(width: 1120, height: 660)

        // When top-right hot corner is disabled on 1366x768, Tier 1 extends past top-right while preserving bottom-right >= 40pt:
        let brOnly = StagePlacementContext(
            dockOrientation: .bottom,
            hotCorners: HotCornerConfig(
                topLeft: true, topRight: false, bottomLeft: true, bottomRight: true),
            edgePreference: .auto
        )
        let resolvedTier1 = StageTopologyPlanner.resolvePlacement(
            displays: [host768], windowSize: winSize, virtualDisplayAvailable: true, context: brOnly
        )
        #expect(resolvedTier1.attachedEdge == .right)
        #expect(resolvedTier1.stageFrame?.height == 720)
        #expect((resolvedTier1.cornerMargins?.bottom ?? 0) >= 40)

        // When all 4 corners are enabled on 1366x768, cleanly falls through to Tier 2 top-centered attachment:
        let allOn = StagePlacementContext(
            dockOrientation: .bottom, hotCorners: .allEnabled, edgePreference: .auto)
        let resolvedTier2 = StageTopologyPlanner.resolvePlacement(
            displays: [host768], windowSize: winSize, virtualDisplayAvailable: true, context: allOn
        )
        #expect(resolvedTier2.attachedEdge == .top)
        #expect(resolvedTier2.stageFrame?.height == 720)
    }

    @Test(
        "v5.4 blind-review regressions: StageUserPrefs snake_case, malformed config.json refusal, CLIParser --, RouteCompiler git review fan-out, and DaemonClient lstat/stateDir"
    )
    func v54BlindReviewConfigCLIParserRouteCompilerAndDaemonClient() throws {
        let dir = URL(
            fileURLWithPath: "/tmp/gdd-v54-br-stage-\(UUID().uuidString.prefix(8))", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        // 1. R-06: StageUserPrefs decodes & encodes canonical snake_case cleanly.
        let snakeJSON = Data(
            #"{"backend":"none","edge":"left","cursor_wall":false,"passthrough_hotkey":"opt","updated_at_ms":42}"#
                .utf8)
        let decodedSnake = try JSONDecoder().decode(StageUserPrefs.self, from: snakeJSON)
        #expect(
            decodedSnake
                == StageUserPrefs(
                    backend: StageBackendPreference.none, edge: .left, cursorWall: false,
                    passthroughHotkey: .opt, updatedAtMs: 42))
        let encodedSnake = String(decoding: try JSONEncoder().encode(decodedSnake), as: UTF8.self)
        #expect(encodedSnake.contains("\"cursor_wall\":false"))
        #expect(encodedSnake.contains("\"passthrough_hotkey\":\"opt\""))

        // 2. R-06: Malformed non-empty config.json returns .parseErrorFallback and refuses destructive update overwrite.
        let cfgURL = GDDPaths.configFileURL(stateDir: dir)
        let badRaw = "{ invalid json !!"
        try GDDPaths.atomicWritePrivate(Data(badRaw.utf8), to: cfgURL)
        let badSnap = GDDConfigStore.loadSnapshot(stateDir: dir)
        #expect(badSnap.source == .parseErrorFallback)
        #expect(throws: CommandParseError.self) {
            _ = try GDDConfigStore.update(stateDir: dir) { $0.profile = .fast }
        }
        #expect(try String(contentsOf: cfgURL, encoding: .utf8) == badRaw)

        // 3. R-06: toJSON() echoes preview_url and sidebar_gc.ask_keep_count.
        var fullCfg = GDDConfig()
        fullCfg.previewURL = "http://127.0.0.1:18890"
        fullCfg.sidebarGC.askKeepCount = 7
        let jsonObj = GDDConfigSnapshot(config: fullCfg, fileURL: cfgURL, source: .configFile).toJSON()
        #expect(jsonObj["preview_url"]?.stringValue == "http://127.0.0.1:18890")
        #expect(jsonObj["sidebar_gc"]?["ask_keep_count"]?.intValue == 7)

        // 4. R-12: CLIParser enforces `--` terminator and refuses swallowing known flags as option values.
        #expect(throws: CommandParseError.self) {
            _ = try CLIParser.parse(
                ["--state-dir", "--json"],
                valued: ["--state-dir"],
                allowedFlags: ["--json"]
            )
        }
        let afterTerm = try CLIParser.parse(
            ["--json", "--", "--not-a-flag"],
            valued: ["--state-dir"],
            allowedFlags: ["--json"]
        )
        #expect(afterTerm.has("--json"))
        #expect(afterTerm.positional == ["--not-a-flag"])

        // 5. R-08: RouteCompiler keeps single-track default without parallel, and review fan-out on parallel == true.
        let revSingle = try RouteCompiler.compile(RouteCompileRequest(
            prompt: "请对本次改动做全面代码审查并找出潜在 bug",
            requestedIntent: .auto,
            profile: .power,
            explicitMode: .task,
            repoDir: dir.path,
            slotMode: "git",
            isGitRepoDir: true
        ))
        #expect(revSingle.resolvedIntent == .review)
        #expect(revSingle.tracks.count == 1)
        #expect(revSingle.tracks[0].attachDiff == true)

        let revPlan = try RouteCompiler.compile(RouteCompileRequest(
            prompt: "请对本次改动做全面代码审查并找出潜在 bug",
            requestedIntent: .auto,
            profile: .power,
            explicitMode: .task,
            parallel: true,
            repoDir: dir.path,
            slotMode: "git",
            isGitRepoDir: true
        ))
        #expect(revPlan.resolvedIntent == .review)
        #expect(revPlan.tracks.count >= 2)
        #expect(revPlan.tracks.allSatisfy { $0.attachDiff })

        // 6. R-04: DaemonClient.isRegularNonSymlinkExecutable rejects dirs & symlinks, and bootstrap env carries stateDir.
        let subDir = dir.appendingPathComponent("dir-not-exec", isDirectory: true)
        try FileManager.default.createDirectory(at: subDir, withIntermediateDirectories: true)
        let realExec = dir.appendingPathComponent("real-gdd")
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: realExec)
        _ = Darwin.chmod(realExec.path, 0o755)
        let symExec = dir.appendingPathComponent("sym-gdd")
        try FileManager.default.createSymbolicLink(at: symExec, withDestinationURL: realExec)
        #expect(DaemonClient.isRegularNonSymlinkExecutable(realExec.path) == true)
        #expect(DaemonClient.isRegularNonSymlinkExecutable(subDir.path) == false)
        #expect(DaemonClient.isRegularNonSymlinkExecutable(symExec.path) == false)

        let explicitEnv = DaemonClient.bootstrapLaunchEnvironment(
            from: ["PATH": "/usr/bin"],
            stateDir: dir
        )
        #expect(explicitEnv["GDD_STATE_DIR"] == dir.path)
    }

    @Test(
        "v5.8 multi-viewer exit from HeadlessCanvas returns all shifted viewer origins in StageResolvedPlacement"
    )
    func v58MultiViewerExitFromHeadlessPopulatesAllShiftedViewerDisplays() {
        let headlessCanvas = DisplayInfo(
            id: 900,
            frame: StageRect(x: 0, y: 0, width: 1920, height: 1080),
            isMain: true,
            isBuiltin: false,
            vendorNumber: StageDisplayConstants.gddVendorID,
            modelNumber: StageDisplayConstants.gddStageProductID,
            serialNumber: StageDisplayConstants.gddStageSerialNumber,
            name: StageDisplayConstants.stageDisplayName,
            hasPhysicalFramebuffer: false,
            ownedStageIDs: [900]
        )
        let extPrimary = DisplayInfo(
            id: 101,
            frame: StageRect(x: 1920, y: 0, width: 2560, height: 1440),
            isMain: false,
            isBuiltin: false,
            vendorNumber: 0x10AC,
            modelNumber: 0xD0B3,
            name: "DELL Primary"
        )
        let extSecondary = DisplayInfo(
            id: 102,
            frame: StageRect(x: 4480, y: 120, width: 1920, height: 1080),
            isMain: false,
            isBuiltin: false,
            vendorNumber: 0x10AC,
            modelNumber: 0xD0B4,
            name: "DELL Secondary"
        )

        let placement = StageTopologyPlanner.resolvePlacement(
            displays: [headlessCanvas, extPrimary, extSecondary],
            windowSize: StageSize(width: 1280, height: 800),
            virtualDisplayAvailable: true,
            ownedStageIDs: [900],
            hasActiveRenderDemand: true
        )
        #expect(placement.viewerDisplays.map(\.id) == [101, 102])
        #expect(placement.viewerDisplays[0].isMain == true)
        #expect(placement.viewerDisplays[0].frame.origin == StagePoint(x: 0, y: 0))
        #expect(placement.viewerDisplays[1].isMain == false)
        #expect(placement.viewerDisplays[1].frame.origin == StagePoint(x: 2560, y: 120))
        if let stageFrame = placement.stageFrame {
            for viewer in placement.viewerDisplays {
                #expect(stageFrame.intersects(viewer.frame) == false)
            }
        } else {
            Issue.record("Expected non-nil stageFrame for dual external viewer placement")
        }
    }
}
