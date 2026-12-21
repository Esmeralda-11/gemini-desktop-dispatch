@preconcurrency import ApplicationServices
import CVirtualDisplayBridge
import CoreGraphics
import Darwin
import Foundation
import GDDCore
import Testing
import os

@testable import GeminiAX

private actor LifecycleStubDriver: GeminiDriving {
    func doctor(includeModels: Bool, includeFolders: Bool) async -> DoctorReport {
        DoctorReport(
            ok: true,
            appInstalled: true,
            appRunning: true,
            axTrusted: true,
            focusPreserved: true
        )
    }

    func submit(_ request: SubmitRequest) async throws -> SubmitResult {
        SubmitResult(
            conversation: ConversationRef(id: "c_lifecycle_stub", title: "LifecycleStub"),
            appliedModel: request.model,
            appliedLevel: request.level,
            appliedMode: request.mode,
            appliedFolder: request.folder
        )
    }

    func read(_ conversation: ConversationRef) async throws -> TurnState {
        .done(markdown: "ok", steps: [])
    }
}

private final class LifecycleStageHarness: SystemDisplayControlling, GeminiWindowPositioning,
    Sendable
{
    enum MirrorBehavior: Sendable {
        case none
        case unmirrorOnRequest
        case stubbornMirror
    }

    struct State {
        var virtualDisplayAvailable = true
        var displays: [DisplayInfo]
        var mainID: UInt32
        var nextGeneratedDisplayID: UInt32 = 800
        var activeTokens: [UUID: UInt32] = [:]
        var maxConcurrentTokens: Int = 0
        var mirrorBehavior: MirrorBehavior = .unmirrorOnRequest
        var unmirrorRequests: [[UInt32]] = []
        var originRequests: [[(displayID: UInt32, origin: StagePoint)]] = []
        var destroyedDisplayIDs: [UInt32] = []
        var windowFrame: StageRect?
        var visibleMainFrame: StageRect?
        var isFrontmost = false
        var revealAndRaiseCallCount = 0
        var eventLog: [String] = []
    }

    let state: OSAllocatedUnfairLock<State>

    init(
        displays: [DisplayInfo],
        mainID: UInt32,
        windowFrame: StageRect?,
        mirrorBehavior: MirrorBehavior = .unmirrorOnRequest
    ) {
        self.state = OSAllocatedUnfairLock(
            initialState: State(
                displays: displays,
                mainID: mainID,
                mirrorBehavior: mirrorBehavior,
                windowFrame: windowFrame
            )
        )
    }

    var isVirtualDisplayAvailable: Bool {
        state.withLock { $0.virtualDisplayAvailable }
    }

    func onlineDisplays() -> [DisplayInfo] {
        state.withLock { s in
            let ownedIDs = Set(s.activeTokens.values)
            return s.displays.map { d in
                var copy = d
                copy.isMain = (d.id == s.mainID)
                return copy.reclassified(ownedStageIDs: ownedIDs)
            }
        }
    }

    func mainDisplayID() -> UInt32 {
        state.withLock { $0.mainID }
    }

    func createVirtualDisplay(_ spec: VirtualDisplaySpec) throws -> VirtualDisplayAllocation {
        state.withLock { s in
            let newID = s.nextGeneratedDisplayID
            s.nextGeneratedDisplayID += 1
            let token = UUID()
            s.activeTokens[token] = newID
            s.maxConcurrentTokens = max(s.maxConcurrentTokens, s.activeTokens.count)
            if s.displays.isEmpty {
                s.mainID = newID
            }
            let info = DisplayInfo(
                id: newID,
                frame: StageRect(x: 0, y: 0, width: Double(spec.width), height: Double(spec.height)),
                isMain: s.mainID == newID,
                isBuiltin: false,
                vendorNumber: spec.vendorID,
                modelNumber: spec.productID,
                serialNumber: spec.serialNumber,
                name: spec.name,
                hasPhysicalFramebuffer: false,
                ownedStageIDs: [newID]
            )
            s.displays.append(info)
            s.eventLog.append("create(\(newID),\(spec.width)x\(spec.height))")
            return VirtualDisplayAllocation(token: token, displayID: newID)
        }
    }

    func reconfigureVirtualDisplay(
        token: UUID,
        width: Int,
        height: Int,
        refreshRate: Double,
        hiDPI: Bool
    ) throws {
        _ = refreshRate
        _ = hiDPI
        try state.withLock { s in
            guard let id = s.activeTokens[token],
                let idx = s.displays.firstIndex(where: { $0.id == id })
            else {
                throw VirtualStageError.virtualDisplayReconfigureFailed("unknown token")
            }
            s.displays[idx].frame.width = Double(width)
            s.displays[idx].frame.height = Double(height)
            s.eventLog.append("reconfigure(\(id),\(width)x\(height))")
        }
    }

    func destroyVirtualDisplay(token: UUID) {
        state.withLock { s in
            guard let id = s.activeTokens.removeValue(forKey: token) else { return }
            s.destroyedDisplayIDs.append(id)
            s.displays.removeAll { $0.id == id }
            if s.mainID == id {
                s.mainID = s.displays.first?.id ?? 0
            }
            s.eventLog.append("destroy(\(id))")
        }
    }

    func configureDisplayOrigins(_ origins: [(displayID: UInt32, origin: StagePoint)]) throws {
        try configureDisplayTopology(origins: origins, unmirrorDisplayIDs: [])
    }

    func configureDisplayTopology(
        origins: [(displayID: UInt32, origin: StagePoint)],
        unmirrorDisplayIDs: [UInt32]
    ) throws {
        state.withLock { s in
            s.unmirrorRequests.append(unmirrorDisplayIDs)
            s.originRequests.append(origins)
            let unmirrorSet = Set(unmirrorDisplayIDs)
            if s.mirrorBehavior == .unmirrorOnRequest, !unmirrorSet.isEmpty {
                for idx in s.displays.indices {
                    if unmirrorSet.contains(s.displays[idx].id)
                        || unmirrorSet.contains(s.displays[idx].mirrorsDisplayID)
                    {
                        s.displays[idx].isInMirrorSet = false
                        s.displays[idx].mirrorsDisplayID = 0
                    }
                }
            }
            for item in origins {
                guard let idx = s.displays.firstIndex(where: { $0.id == item.displayID }) else {
                    continue
                }
                if s.mirrorBehavior == .stubbornMirror && s.displays[idx].isInMirrorSet {
                    continue
                }
                s.displays[idx].frame.x = item.origin.x
                s.displays[idx].frame.y = item.origin.y
            }
            if let mainEntry = origins.first(where: { $0.origin == StagePoint(x: 0, y: 0) })
                ?? origins.first
            {
                let targetLockedInMirror =
                    s.mirrorBehavior == .stubbornMirror
                    && (s.displays.first(where: { $0.id == mainEntry.displayID })?.isInMirrorSet == true)
                if !targetLockedInMirror {
                    s.mainID = mainEntry.displayID
                }
            }
            s.eventLog.append("topology(main=\(s.mainID),unmirror=\(unmirrorDisplayIDs))")
        }
    }

    func readGeminiWindowFrame() -> StageRect? {
        state.withLock { $0.windowFrame }
    }

    @discardableResult
    func setGeminiWindowOrigin(_ origin: StagePoint) -> Bool {
        state.withLock { s in
            guard var f = s.windowFrame else { return false }
            f.x = origin.x
            f.y = origin.y
            s.windowFrame = f
            s.eventLog.append("moveWindow(\(Int(origin.x)),\(Int(origin.y)))")
            return true
        }
    }

    func visibleMainDisplayFrame() -> StageRect? {
        state.withLock { $0.visibleMainFrame }
    }

    func isGeminiFrontmost() -> Bool {
        state.withLock { $0.isFrontmost }
    }

    @discardableResult
    func revealAndRaiseGeminiWindow() -> Bool {
        state.withLock { s in
            s.revealAndRaiseCallCount += 1
            s.isFrontmost = true
            s.eventLog.append("revealAndRaise")
            return true
        }
    }

    @discardableResult
    func setGeminiWindowSize(_ size: StageSize) -> Bool {
        state.withLock { s in
            guard var f = s.windowFrame else { return false }
            f.width = size.width
            f.height = size.height
            s.windowFrame = f
            s.eventLog.append("resizeWindow(\(Int(size.width)),\(Int(size.height)))")
            return true
        }
    }
}

private final class MockPowerDriver: PowerAssertionDriving, Sendable {
    struct State: Sendable {
        var nextID: UInt32 = 100
        var activeAssertions: [UInt32: PowerAssertionKind] = [:]
        var activeActivities: Set<UUID> = []
        var createdLog: [(UInt32, PowerAssertionKind, String)] = []
        var releasedIDs: [UInt32] = []
    }

    let state = OSAllocatedUnfairLock<State>(initialState: State())

    func createAssertion(kind: PowerAssertionKind, reason: String) -> UInt32? {
        state.withLock { s in
            let id = s.nextID
            s.nextID += 1
            s.activeAssertions[id] = kind
            s.createdLog.append((id, kind, reason))
            return id
        }
    }

    func releaseAssertion(id: UInt32) {
        state.withLock { s in
            _ = s.activeAssertions.removeValue(forKey: id)
            s.releasedIDs.append(id)
        }
    }

    func beginProcessActivity(reason: String) -> (any Sendable)? {
        _ = reason
        let tok = UUID()
        _ = state.withLock { $0.activeActivities.insert(tok) }
        return tok
    }

    func endProcessActivity(_ token: any Sendable) {
        guard let tok = token as? UUID else { return }
        _ = state.withLock { $0.activeActivities.remove(tok) }
    }
}

@Suite(
    "v5.8 Headless Single-Canvas Lease, NetEase UU Remote Lifecycle, 0ms Freeze, FocusGuard & Power",
    .serialized)
struct HeadlessAndUURemoteLifecycleTests {
    @Test(
        "Pure headless idle holds 0 displays, leases 1 on-demand 1920x1080 canvas, and reclaims on idle"
    )
    func pureHeadlessZeroIdleOnDemandSingleCanvasAndGraceReclamation() async throws {
        let tempDir = URL(
            fileURLWithPath: "/tmp/gdd-v57-headless-\(UUID().uuidString.prefix(8))",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let nowBox = OSAllocatedUnfairLock<UInt64>(initialState: 1_000_000_000)
        let savedMainFrame = StageRect(x: 180, y: 96, width: 1280, height: 800)
        let winPrefs = StageWindowPrefsStore(stateDir: tempDir)
        #expect(winPrefs.saveLastMainScreenFrame(savedMainFrame, updatedAtMs: 100) == true)

        let harness = LifecycleStageHarness(
            displays: [],
            mainID: 0,
            windowFrame: StageRect(x: 40, y: 40, width: 1280, height: 800)
        )
        let manager = VirtualStageManager(
            displayController: harness,
            windowPositioner: harness,
            prefsStore: winPrefs,
            stagePrefsStore: StageUserPrefsStore(stateDir: tempDir),
            moveVerifyDelayNanoseconds: 0,
            topologySettleDelayNanoseconds: 0,
            headlessIdleGraceNanoseconds: 5_000_000_000,
            uptimeNanosecondsProvider: { nowBox.withLock { $0 } },
            daemonPID: 5701
        )

        // 1. Pure headless idle starts at 0 virtual displays (UU Remote can detect true 0-display host).
        let bootSnap = await manager.statusSnapshot()
        #expect(bootSnap.isHeadless == true)
        #expect(bootSnap.onlineDisplayCount == 0)
        #expect(bootSnap.stageDisplay == nil)
        #expect(bootSnap.activeMode == .keepBehind)
        #expect(harness.state.withLock { $0.activeTokens.isEmpty } == true)

        // `gdd stage on` (`backend: .auto`) while pure headless & idle ALSO keeps 0 virtual displays!
        let stageOnIdle = await manager.handle(.configure(backend: .auto, reason: "cli_stage_on"))
        #expect(stageOnIdle.ok == true)
        #expect(harness.state.withLock { $0.activeTokens.isEmpty } == true)

        // 2. On-demand park/ensure leases ONLY 1 virtual display (0x4744:0x4402:0x4744_0002) at 1920x1080 @ (0, 0).
        let parked = await manager.parkGeminiWindow()
        #expect(parked.ok == true)
        #expect(await manager.currentLeaseMode == .headlessCanvas)
        #expect(harness.state.withLock { $0.activeTokens.count } == 1)
        #expect(harness.state.withLock { $0.maxConcurrentTokens } == 1)
        let canvas = try #require(parked.status?.stageDisplay)
        #expect(canvas.vendorNumber == StageDisplayConstants.gddVendorID)
        #expect(canvas.modelNumber == StageDisplayConstants.gddStageProductID)
        #expect(canvas.serialNumber == StageDisplayConstants.gddStageSerialNumber)
        #expect(canvas.frame == StageRect(x: 0, y: 0, width: 1920, height: 1080))
        #expect(parked.status?.isHeadless == true)
        #expect(parked.status?.cursorWallActive == false)
        #expect(parked.status?.cursorWallBackend == .disabled)
        #expect(manager.currentFastSnapshot.isEnabled == false)

        // 3. Headless canvas NEVER pollutes `lastMainScreenFrame` and NEVER calls `revealAndRaiseGeminiWindow`.
        #expect(
            await manager.recordMainScreenWindowFrameIfValid(
                StageRect(x: 0, y: 0, width: 1200, height: 800)
            ) == false
        )
        #expect(winPrefs.loadLastMainScreenFrame() == savedMainFrame)
        _ = await manager.summonToMainDisplay(source: "headless_summon_probe")
        _ = await manager.recallGeminiWindow(reason: "headless_recall_probe")
        #expect(harness.state.withLock { $0.revealAndRaiseCallCount } == 0)

        // 4. Before grace expires or while in-flight workload > 0, canvas is retained, then reclaimed to 0!
        nowBox.withLock { $0 += 2_000_000_000 }
        #expect(await manager.reclaimHeadlessCanvasIfIdle() == false)
        #expect(harness.state.withLock { $0.activeTokens.count } == 1)

        manager.setObservedWorkloadCount(1)
        nowBox.withLock { $0 += 10_000_000_000 }
        #expect(await manager.reclaimHeadlessCanvasIfIdle() == false)
        #expect(harness.state.withLock { $0.activeTokens.count } == 1)

        manager.setObservedWorkloadCount(0)
        nowBox.withLock { $0 += 6_000_000_000 }
        #expect(await manager.reclaimHeadlessCanvasIfIdle() == true)
        #expect(await manager.currentLeaseMode == .none)
        #expect(harness.state.withLock { $0.activeTokens.isEmpty } == true)
        #expect(await manager.statusSnapshot().onlineDisplayCount == 0)
    }

    @Test(
        "Apple Silicon 0ms 4-way DisplayRole classifies PnP IDs, clamshell, sleep, GDD stage, and UU Remote"
    )
    func appleSiliconKernelTruthAndFourWayDisplayRoleClassifier() {
        #expect(KernelPhysicalFramebufferTruth.decodePnPManufacturerID("APP") == 0x0610)
        #expect(KernelPhysicalFramebufferTruth.decodePnPManufacturerID("DEL") == 0x10AC)
        #expect(KernelPhysicalFramebufferTruth.decodePnPManufacturerID("bad!") == nil)
        #expect(KernelPhysicalFramebufferTruth.decodePnPManufacturerID(nil) == nil)
        #expect(gdd_vd_is_terminated(nil) == true)

        let truth = KernelPhysicalFramebufferTruth(
            isClamshellClosed: true,
            physicalVendorProducts: [
                .init(vendor: 0x10AC, product: 0xD0B3)
            ],
            physicalVendors: [0x10AC],
            productNamesByKey: [.init(vendor: 0x10AC, product: 0xD0B3): "DELL U2723QE"]
        )
        #expect(truth.hasPhysicalPort(vendorNumber: 0x10AC, modelNumber: 0xD0B3) == true)
        #expect(truth.hasPhysicalPort(vendorNumber: 0, modelNumber: 0) == false)
        #expect(
            truth.hasPhysicalPort(vendorNumber: StageDisplayConstants.gddVendorID, modelNumber: 0x4402)
                == false)

        // Closed-clamshell MacBook builtin screen -> .inactiveOrDummy
        let closedBuiltin = DisplayInfo(
            id: 1,
            frame: StageRect(x: 0, y: 0, width: 1512, height: 982),
            isMain: true,
            isBuiltin: true,
            vendorNumber: 0x0610,
            isClamshellClosed: truth.isClamshellClosed
        )
        #expect(closedBuiltin.role == .inactiveOrDummy)

        // NetEase UU Remote virtual display (vendor=0, model=0, name=nil, no physical port) -> .externalVirtualViewer
        let uuRemote = DisplayInfo(
            id: 42,
            frame: StageRect(x: 0, y: 0, width: 1920, height: 1080),
            isMain: true,
            isBuiltin: false,
            vendorNumber: 0,
            modelNumber: 0,
            name: nil,
            isClamshellClosed: truth.isClamshellClosed,
            hasPhysicalFramebuffer: truth.hasPhysicalPort(vendorNumber: 0, modelNumber: 0)
        )
        #expect(uuRemote.role == .externalVirtualViewer)
        #expect(uuRemote.role.isHumanViewer == true)

        let viewers = StageTopologyPlanner.extractViewerDisplays(from: [closedBuiltin, uuRemote])
        #expect(viewers.map(\.id) == [42])
        #expect(
            StageTopologyPlanner.isHeadlessEnvironment(displays: [closedBuiltin, uuRemote]) == false)
    }

    @Test(
        "NetEase UU Remote lifecycle: diagonal zero-warp air-wall, resize, self-heal, and MirrorSet handling"
    )
    func uuRemoteConnectDiagonalZeroWarpResizeDisconnectAndMirrorSetHandling() async throws {
        let nowBox = OSAllocatedUnfairLock<UInt64>(initialState: 1_000_000_000)
        let warpsBox = OSAllocatedUnfairLock<[StagePoint]>(initialState: [])

        let harness = LifecycleStageHarness(
            displays: [],
            mainID: 0,
            windowFrame: StageRect(x: 100, y: 90, width: 1280, height: 800)
        )
        let manager = VirtualStageManager(
            displayController: harness,
            windowPositioner: harness,
            moveVerifyDelayNanoseconds: 0,
            topologySettleDelayNanoseconds: 0,
            uptimeNanosecondsProvider: { nowBox.withLock { $0 } },
            daemonPID: 5702
        )

        let wall = CursorWallController(
            allowSessionEventTap: true,
            tapCreator: { _, _ in
                var ctx = CFMachPortContext(
                    version: 0, info: nil, retain: nil, release: nil, copyDescription: nil)
                return CFMachPortCreate(kCFAllocatorDefault, { _, _, _, _ in }, &ctx, nil)
            },
            tapEnabler: { _, _ in },
            warpHandler: { pt in warpsBox.withLock { $0.append(pt) } },
            uptimeNanosecondsProvider: { nowBox.withLock { $0 } },
            circuitCooldownNanoseconds: 30_000_000_000,
            diagnosticsSink: { diag in manager.updateWallDiagnostics(diag) }
        )
        wall.start(installFallbackMonitorOnMainThread: false)
        defer { wall.stop() }
        manager.registerWallBindings(
            subscriberID: UUID(),
            sink: { snap, reset in wall.updateSnapshot(snap, resetCircuitBreaker: reset) }
        )

        // 1. NetEase UU Remote connects (`name == nil`, `vendorNumber == 0`, `1920x1080`) on true 0-display Mac mini:
        let uuDisplay1080 = DisplayInfo(
            id: 301,
            frame: StageRect(x: 0, y: 0, width: 1920, height: 1080),
            isMain: true,
            isBuiltin: false,
            vendorNumber: 0,
            modelNumber: 0,
            name: nil,
            hasPhysicalFramebuffer: false
        )
        harness.state.withLock { s in
            s.displays = [uuDisplay1080]
            s.mainID = 301
        }

        let parkedOnUU = await manager.parkGeminiWindow()
        #expect(parkedOnUU.ok == true)
        #expect(harness.mainDisplayID() == 301)
        let uuAfterPark = try #require(harness.onlineDisplays().first { $0.id == 301 })
        #expect(uuAfterPark.frame.origin == StagePoint(x: 0, y: 0))
        #expect(parkedOnUU.status?.attachedEdge == .diagonalCorner)
        let stageOnUU = try #require(parkedOnUU.status?.stageDisplay)
        #expect(stageOnUU.frame.origin == StagePoint(x: 1920, y: 1080))
        #expect(harness.state.withLock { $0.maxConcurrentTokens } == 1)

        // 2. Remote zero-warp air-wall: `allowHardwareWarp == false` clamps CGEvent.location in-place with 0 warps!
        #expect(manager.currentFastSnapshot.isEnabled == true)
        #expect(manager.currentFastSnapshot.allowHardwareWarp == false)
        let crossEv = try #require(
            CGEvent(
                mouseEventSource: nil,
                mouseType: .mouseMoved,
                mouseCursorPosition: CGPoint(x: 1960, y: 1120),
                mouseButton: .left
            )
        )
        let clamped = wall.handleSimulatedEvent(type: .mouseMoved, event: crossEv)
        #expect(clamped == StagePoint(x: 1919, y: 1079))
        #expect(StagePoint(crossEv.location) == StagePoint(x: 1919, y: 1079))
        #expect(warpsBox.withLock { $0.isEmpty } == true)

        // 3. Dynamic UU Remote client resolution switch (`1920x1080` -> `2560x1440`) relocates stage in-place:
        harness.state.withLock { s in
            if let idx = s.displays.firstIndex(where: { $0.id == 301 }) {
                s.displays[idx].frame = StageRect(x: 0, y: 0, width: 2560, height: 1440)
            }
        }
        let resizedOut = await manager.reconcileTopologyAfterSystemEvent(
            reason: "uu_client_resolution_2k")
        #expect(resizedOut.ok == true)
        #expect(resizedOut.status?.stageDisplay?.id == stageOnUU.id)
        #expect(resizedOut.status?.stageDisplay?.frame.origin == StagePoint(x: 2560, y: 1440))
        #expect(harness.state.withLock { $0.maxConcurrentTokens } == 1)

        // 4. Circuit-breaker 30s cooldown self-healing (capped at 3 auto-recoveries per hour):
        let dummyEv = try #require(
            CGEvent(
                mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: .zero,
                mouseButton: .left)
        )
        for recoveryRound in 1...3 {
            for step in 1...6 {
                nowBox.withLock { $0 += 500_000_000 }
                _ = wall.handleSimulatedEvent(type: .tapDisabledByTimeout, event: dummyEv)
                _ = step
            }
            #expect(wall.diagnosticState.isTripped == true)
            nowBox.withLock { $0 += 10_000_000_000 }
            #expect(wall.attemptCooldownSelfHealIfEligible() == false)
            nowBox.withLock { $0 += 25_000_000_000 }
            #expect(
                wall.attemptCooldownSelfHealIfEligible() == true, "Round \(recoveryRound) should self-heal")
            #expect(wall.diagnosticState.isTripped == false)
        }
        // 4th trip within the same hour stays tripped until 1h window passes or manual reset:
        for _ in 1...6 {
            nowBox.withLock { $0 += 500_000_000 }
            _ = wall.handleSimulatedEvent(type: .tapDisabledByTimeout, event: dummyEv)
        }
        #expect(wall.diagnosticState.isTripped == true)
        nowBox.withLock { $0 += 35_000_000_000 }
        #expect(wall.attemptCooldownSelfHealIfEligible() == false)
        wall.updateSnapshot(manager.currentFastSnapshot, resetCircuitBreaker: true)
        #expect(wall.diagnosticState.isTripped == false)

        // 5. UU Remote disconnects while idle -> immediately destroys virtual display back to 0 displays!
        harness.state.withLock { s in
            s.displays.removeAll { $0.id == 301 }
            if let first = s.displays.first {
                s.mainID = first.id
                s.displays[0].frame.x = 0
                s.displays[0].frame.y = 0
            }
        }
        let discIdle = await manager.reconcileTopologyAfterSystemEvent(reason: "uu_remote_disconnected")
        #expect(discIdle.ok == true)
        #expect(harness.state.withLock { $0.activeTokens.isEmpty } == true)
        #expect(discIdle.status?.onlineDisplayCount == 0)

        // 6. Headless active task leases single 1920x1080 canvas, then UU Remote reconnects in macOS `MirrorSet`:
        //    6a. Auto-unmirrors, restores UU Remote to (0, 0) main, and isolates stage at (1920, 1080)!
        _ = await manager.parkGeminiWindow()
        let activeCanvasID = try #require(await manager.statusSnapshot().stageDisplay?.id)
        harness.state.withLock { s in
            s.mirrorBehavior = .unmirrorOnRequest
            for idx in s.displays.indices where s.displays[idx].id == activeCanvasID {
                s.displays[idx].isInMirrorSet = true
                s.displays[idx].mirrorsDisplayID = 302
            }
            s.displays.append(
                DisplayInfo(
                    id: 302,
                    frame: StageRect(x: 0, y: 0, width: 1920, height: 1080),
                    isMain: false,
                    isBuiltin: false,
                    vendorNumber: 0,
                    name: nil,
                    isInMirrorSet: true,
                    mirrorsDisplayID: activeCanvasID,
                    hasPhysicalFramebuffer: false
                )
            )
            s.mainID = activeCanvasID
        }
        let unmirrored = await manager.reconcileTopologyAfterSystemEvent(
            reason: "uu_reconnect_mirrored")
        #expect(unmirrored.ok == true)
        #expect(unmirrored.message?.contains("unmirrored_and_isolated_stage") == true)
        #expect(harness.mainDisplayID() == 302)
        #expect(unmirrored.status?.activeMode == .virtualStage)
        #expect(unmirrored.status?.stageDisplay?.id == activeCanvasID)
        #expect(unmirrored.status?.stageDisplay?.frame.origin == StagePoint(x: 1920, y: 1080))
        #expect(harness.state.withLock { $0.maxConcurrentTokens } == 1)

        //    6b. Stubborn MirrorSet refusal: rescues Gemini.app to external viewer FIRST, then destroys stage!
        harness.state.withLock { s in
            s.eventLog.removeAll()
            s.mirrorBehavior = .stubbornMirror
            s.mainID = 302
            for idx in s.displays.indices {
                s.displays[idx].frame.x = 0
                s.displays[idx].frame.y = 0
                s.displays[idx].isInMirrorSet = true
                s.displays[idx].mirrorsDisplayID = (s.displays[idx].id == 302) ? activeCanvasID : 302
            }
            s.windowFrame = StageRect(x: 80, y: 80, width: 1200, height: 760)
        }
        let stubbornOut = await manager.reconcileTopologyAfterSystemEvent(reason: "uu_stubborn_mirror")
        #expect(stubbornOut.ok == true)
        #expect(stubbornOut.message?.contains("destroyed_mirrored_stage") == true)
        #expect(stubbornOut.status?.activeMode == .keepBehind)
        #expect(stubbornOut.status?.stageDisplay == nil)
        #expect(harness.state.withLock { $0.activeTokens.isEmpty } == true)
        let log = harness.state.withLock { $0.eventLog }
        let destroyIdx = try #require(log.firstIndex(of: "destroy(\(activeCanvasID))"))
        if let moveIdx = log.firstIndex(where: { $0.hasPrefix("moveWindow(") }) {
            #expect(moveIdx < destroyIdx)
        }
    }

    @Test(
        "StageEventMonitor .beginConfigurationFlag freezes wall & frame at 0ms with 80ms reconcile debounce"
    )
    @MainActor
    func beginConfigurationZeroMillisecondFreezeAndAntiPollution() async throws {
        #expect(StageEventMonitor.defaultTopologyDebounceNanoseconds == 80_000_000)

        let tempDir = URL(
            fileURLWithPath: "/tmp/gdd-v57-freeze-\(UUID().uuidString.prefix(8))",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let winPrefs = StageWindowPrefsStore(stateDir: tempDir)
        let cleanMainFrame = StageRect(x: 220, y: 110, width: 1280, height: 800)
        #expect(winPrefs.saveLastMainScreenFrame(cleanMainFrame, updatedAtMs: 500) == true)

        let physMain = DisplayInfo(
            id: 1,
            frame: StageRect(x: 0, y: 0, width: 1920, height: 1080),
            isMain: true,
            isBuiltin: true,
            vendorNumber: 0x0610,
            name: "Built-in Retina Display"
        )
        let warpsBox = OSAllocatedUnfairLock<[StagePoint]>(initialState: [])
        let harness = LifecycleStageHarness(
            displays: [physMain],
            mainID: 1,
            windowFrame: cleanMainFrame
        )
        let manager = VirtualStageManager(
            displayController: harness,
            windowPositioner: harness,
            prefsStore: winPrefs,
            moveVerifyDelayNanoseconds: 0,
            topologySettleDelayNanoseconds: 0,
            daemonPID: 5703
        )
        let monitor = StageEventMonitor(
            manager: manager,
            displayController: harness,
            windowPositioner: harness,
            cursorLocationProvider: { StagePoint(x: 1935, y: 500) },
            cursorWarpHandler: { pt in warpsBox.withLock { $0.append(pt) } },
            allowLiveSessionEventTap: false
        )
        monitor.start()
        defer { monitor.stop() }

        _ = await manager.parkGeminiWindow()
        #expect(manager.currentFastSnapshot.isEnabled == true)
        #expect(monitor.evaluateCursorFence() == StagePoint(x: 1919, y: 500))
        #expect(warpsBox.withLock { $0.count } == 1)

        // Fire `.beginConfigurationFlag`: 0ms synchronous freeze disables wall & blocks frame writes!
        monitor.handleDisplayReconfiguration(flags: [.beginConfigurationFlag])
        #expect(manager.isTopologyReconfigurationFrozen == true)
        #expect(manager.currentFastSnapshot.isEnabled == false)
        #expect(monitor.evaluateCursorFence() == nil)
        #expect(warpsBox.withLock { $0.count } == 1)

        let pollutedTransient = StageRect(x: 0, y: 38, width: 1024, height: 680)
        #expect(await manager.recordMainScreenWindowFrameIfValid(pollutedTransient) == false)
        #expect(winPrefs.loadLastMainScreenFrame() == cleanMainFrame)

        // Reconcile completes and lifts the freeze automatically:
        _ = await manager.reconcileTopologyAfterSystemEvent(reason: "cg_display_reconfigured")
        #expect(manager.isTopologyReconfigurationFrozen == false)
        #expect(manager.currentFastSnapshot.isEnabled == true)
    }

    @Test(
        "FocusGuard never yanks focus backward on third-party switch and isolates @TaskLocal batch scopes"
    )
    func focusGuardZeroBounceThirdPartySwitchAndTaskLocalBatchIsolation() async {
        struct FocusSim: Sendable {
            var frontmost: FocusGuard.AppIdentity?
            var restoredPIDs: [pid_t] = []
            var hideCalls: Int = 0
        }

        let appOld = FocusGuard.AppIdentity(pid: 1111, bundleIdentifier: "com.apple.Terminal")
        let appNew = FocusGuard.AppIdentity(pid: 2222, bundleIdentifier: "com.apple.Safari")
        let appGemini = FocusGuard.AppIdentity(
            pid: 9999, bundleIdentifier: AXClient.geminiBundleIdentifier)
        let sim = OSAllocatedUnfairLock<FocusSim>(initialState: FocusSim(frontmost: appOld))

        let hooks = FocusGuard.RuntimeHooks(
            frontmostApp: { sim.withLock { $0.frontmost } },
            captureFocusedWindow: { _ in nil },
            isGeminiHidden: { _ in false },
            hideGemini: { _ in sim.withLock { $0.hideCalls += 1 } },
            restorePreviousApp: { pid, _, restoreFront, _ in
                if restoreFront {
                    sim.withLock { $0.restoredPIDs.append(pid) }
                }
            },
            geminiPIDOverride: { 9999 }
        )

        await FocusGuard.$testHooks.withValue(hooks) {
            // 1. Capture while user is in Terminal (1111), then user switches to Safari (2222) during automation:
            //    releasing FocusGuard MUST NOT yank focus back to Terminal (1111)!
            await FocusGuard.withBatchScope {
                #expect(FocusGuard.isBatchScopeActive == true)
                sim.withLock { $0.frontmost = appNew }
            }
            #expect(FocusGuard.isBatchScopeActive == false)
            #expect(sim.withLock { $0.restoredPIDs.isEmpty } == true)

            // 2. When Gemini (9999) actually stole focus, restores previous app (2222) once with zero 80ms bounce:
            await FocusGuard.withBatchScope {
                sim.withLock { $0.frontmost = appGemini }
            }
            #expect(sim.withLock { $0.restoredPIDs } == [2222])

            // 3. Concurrent sibling tasks do NOT leak `isBatchScopeActive` into each other:
            let (enteredStream, enteredCont) = AsyncStream.makeStream(of: Void.self)
            let observedOutside = await withTaskGroup(of: Bool.self) { group -> Bool in
                group.addTask {
                    await FocusGuard.withBatchScope {
                        enteredCont.yield(())
                        enteredCont.finish()
                        try? await Task.sleep(nanoseconds: 30_000_000)
                        return FocusGuard.isBatchScopeActive
                    }
                }
                var iter = enteredStream.makeAsyncIterator()
                _ = await iter.next()
                let siblingSeesBatch = FocusGuard.isBatchScopeActive
                _ = await group.next()
                return siblingSeesBatch
            }
            #expect(observedOutside == false)
        }
    }

    @Test(
        "PowerAssertionController holds ref-counted sleep assertion, bounded display wake, and 0 idle footprint"
    )
    func powerAssertionControllerRefCountTimeoutAndDaemonIdleBoot() async throws {
        let driver = MockPowerDriver()
        let gate = StageAutomationState()
        let headlessFlag = OSAllocatedUnfairLock<Bool>(initialState: true)
        let power = PowerAssertionController(
            driver: driver,
            automationState: gate,
            isHeadlessOrDisplayAsleepProvider: { headlessFlag.withLock { $0 } },
            displayAssertionMaxNanoseconds: 60_000_000
        )

        // 1. Completely idle -> 0 assertions, 0 process activities.
        #expect(power.snapshot.isCompletelyIdleZeroFootprint == true)

        // 2. Overlapping execution leases + synced workload count hold exactly 1 system sleep assertion:
        let lease1 = power.acquireExecutionLease()
        let lease2 = power.acquireExecutionLease()
        power.syncInFlightWorkloadCount(2)
        #expect(power.snapshot.holdingSystemSleepAssertion == true)
        #expect(power.snapshot.holdingProcessActivity == true)
        let sysCount = driver.state.withLock {
            $0.activeAssertions.values.filter { $0 == .preventUserIdleSystemSleep }.count
        }
        #expect(sysCount == 1)

        power.releaseExecutionLease(lease1)
        #expect(power.snapshot.holdingSystemSleepAssertion == true)
        power.releaseExecutionLease(lease2)
        #expect(power.snapshot.holdingSystemSleepAssertion == true)
        power.syncInFlightWorkloadCount(0)
        #expect(power.snapshot.isCompletelyIdleZeroFootprint == true)

        // 3. Headless UI automation pulses `PreventUserIdleDisplaySleep` and auto-releases on timeout or `gate.end()`:
        gate.begin(nowMs: 10_000)
        #expect(power.snapshot.holdingDisplaySleepAssertion == true)
        try await Task.sleep(nanoseconds: 110_000_000)
        #expect(power.snapshot.holdingDisplaySleepAssertion == false)
        gate.end(nowMs: 10_200)
        #expect(power.snapshot.isCompletelyIdleZeroFootprint == true)

        // When an awake human display is present (`headlessFlag == false`), no display assertion is created:
        headlessFlag.withLock { $0 = false }
        gate.begin(nowMs: 20_000)
        #expect(power.snapshot.holdingDisplaySleepAssertion == false)
        gate.end(nowMs: 20_100)

        // 4. `GDDDaemon(autoEnsureOnStart: true)` on pure headless idle keeps 0 virtual displays & 0 power assertions:
        let tempDir = URL(
            fileURLWithPath: "/tmp/gdd-v57-daemon-idle-\(UUID().uuidString.prefix(8))",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let harness = LifecycleStageHarness(displays: [], mainID: 0, windowFrame: nil)
        let manager = VirtualStageManager(
            displayController: harness,
            windowPositioner: harness,
            moveVerifyDelayNanoseconds: 0,
            topologySettleDelayNanoseconds: 0
        )
        let daemon = try GDDDaemon(
            stateDir: tempDir,
            slotsRoot: tempDir.appendingPathComponent("slots", isDirectory: true),
            manager: manager,
            driver: LifecycleStubDriver(),
            powerController: power,
            upgradeWatcher: nil,
            enableBackgroundKeeper: false,
            autoEnsureOnStart: true,
            recoverOnStart: false
        )
        daemon.syncPowerAndWorkloadAssertions()
        #expect(daemon.powerController.snapshot.isCompletelyIdleZeroFootprint == true)
        #expect(harness.state.withLock { $0.activeTokens.isEmpty } == true)
    }

    @Test(
        "StageStatusSnapshot preserves all exact 25 JSON field keys for gdd-daily-audit compatibility")
    func stageStatusSnapshotPreservesExact25JSONFieldKeys() throws {
        let disp = DisplayInfo(
            id: 1,
            frame: StageRect(x: 0, y: 0, width: 1920, height: 1080),
            isMain: true,
            isBuiltin: true,
            vendorNumber: 0x0610,
            name: "Built-in"
        )
        let stage = DisplayInfo(
            id: 500,
            frame: StageRect(x: 1920, y: 108, width: 1360, height: 864),
            isMain: false,
            isBuiltin: false,
            vendorNumber: StageDisplayConstants.gddVendorID,
            modelNumber: StageDisplayConstants.gddStageProductID,
            serialNumber: StageDisplayConstants.gddStageSerialNumber,
            name: StageDisplayConstants.stageDisplayName
        )
        let snap = StageStatusSnapshot(
            daemonRunning: true,
            daemonPID: 4242,
            virtualDisplayAvailable: true,
            activeMode: .virtualStage,
            isHeadless: false,
            reusedExternalDisplay: false,
            mainDisplay: disp,
            stageDisplay: stage,
            geminiWindowFrame: StageRect(x: 1960, y: 150, width: 1280, height: 760),
            isGeminiParked: true,
            recallHoldReason: "hold",
            degradedReason: "none",
            onlineDisplayCount: 2,
            windowState: .cloakedOnStage,
            lastMainScreenFrame: StageRect(x: 100, y: 80, width: 1280, height: 760),
            attachedEdge: .right,
            hostDisplayID: 1,
            cornerMargins: StageCornerMargins(top: 108, bottom: 108),
            cursorWallBackend: .cgeventtap,
            cursorWallActive: true,
            cursorWallTripped: false,
            dockOrientation: .bottom,
            hotCorners: .allEnabled,
            stagePrefs: StageUserPrefs(updatedAtMs: 123),
            axTrusted: true
        )
        let raw = try JSONEncoder().encode(snap)
        let jsonObj = try #require(
            JSONSerialization.jsonObject(with: raw) as? [String: Any]
        )
        let expected25Keys: Set<String> = [
            "daemonRunning",
            "daemonPID",
            "virtualDisplayAvailable",
            "activeMode",
            "isHeadless",
            "reusedExternalDisplay",
            "mainDisplay",
            "stageDisplay",
            "geminiWindowFrame",
            "isGeminiParked",
            "recallHoldReason",
            "degradedReason",
            "onlineDisplayCount",
            "windowState",
            "lastMainScreenFrame",
            "attachedEdge",
            "hostDisplayID",
            "cornerMargins",
            "cursorWallBackend",
            "cursorWallActive",
            "cursorWallTripped",
            "dockOrientation",
            "hotCorners",
            "stagePrefs",
            "axTrusted",
        ]
        #expect(jsonObj.keys.count == 25)
        #expect(Set(jsonObj.keys) == expected25Keys)
    }

    @Test(
        "v5.8 zero-warp swallows stage clicks/scrolls, fast-passes physical screens, and reports honest fallback"
    )
    @MainActor
    func v58ZeroWarpClickScrollSwallowAndHonestNSEventFallbackDiagnostics() async throws {
        let mainRect = StageRect(x: 0, y: 0, width: 1920, height: 1080)
        let stageRect = StageRect(x: 1920, y: 1080, width: 1440, height: 900)
        let warps = OSAllocatedUnfairLock<[StagePoint]>(initialState: [])

        let ctrl = CursorWallController(
            allowSessionEventTap: true,
            tapCreator: { _, _ in
                var ctx = CFMachPortContext(
                    version: 0, info: nil, retain: nil, release: nil, copyDescription: nil)
                return CFMachPortCreate(kCFAllocatorDefault, { _, _, _, _ in }, &ctx, nil)
            },
            tapEnabler: { _, _ in },
            warpHandler: { pt in warps.withLock { $0.append(pt) } }
        )
        ctrl.start(installFallbackMonitorOnMainThread: false)
        defer { ctrl.stop() }

        // 1. Zero-warp mode (allowHardwareWarp == false): clicks & scrolls inside stageRect return nil (swallowed),
        //    while viewer clicks, automation magic, and passthrough hotkey pass straight through.
        let zeroWarpGeom = CursorFenceGeometry(
            stageFrame: stageRect,
            mainFrame: mainRect,
            attachedEdge: .diagonalCorner,
            hostFrame: mainRect,
            allowHardwareWarp: false
        )
        ctrl.updateSnapshot(
            CursorWallFastSnapshot(
                geometry: zeroWarpGeom,
                cursorWallEnabled: true,
                passthroughHotkey: .ctrlOpt
            )
        )

        // 1a. Direct click+drag+release inside stageFrame: all 3 events are paired & swallowed (zero orphan drags).
        let pairedClickSets: [(CGEventType, CGEventType, CGEventType, CGMouseButton)] = [
            (.leftMouseDown, .leftMouseDragged, .leftMouseUp, .left),
            (.rightMouseDown, .rightMouseDragged, .rightMouseUp, .right),
            (.otherMouseDown, .otherMouseDragged, .otherMouseUp, .center),
        ]
        for (downType, dragType, upType, btn) in pairedClickSets {
            let stageDown = try #require(
                CGEvent(
                    mouseEventSource: nil,
                    mouseType: downType,
                    mouseCursorPosition: CGPoint(x: 2100, y: 1300),
                    mouseButton: btn
                )
            )
            #expect(ctrl.processTapCallback(type: downType, event: stageDown) == nil)

            let stageDrag = try #require(
                CGEvent(
                    mouseEventSource: nil,
                    mouseType: dragType,
                    mouseCursorPosition: CGPoint(x: 2150, y: 1320),
                    mouseButton: btn
                )
            )
            #expect(ctrl.processTapCallback(type: dragType, event: stageDrag) == nil)

            let stageUp = try #require(
                CGEvent(
                    mouseEventSource: nil,
                    mouseType: upType,
                    mouseCursorPosition: CGPoint(x: 2160, y: 1330),
                    mouseButton: btn
                )
            )
            #expect(ctrl.processTapCallback(type: upType, event: stageUp) == nil)

            // 1b. Main-screen down -> drag into stage -> release in stage MUST clamp & deliver mouseUp (zero sticky drag!).
            let viewerDown = try #require(
                CGEvent(
                    mouseEventSource: nil,
                    mouseType: downType,
                    mouseCursorPosition: CGPoint(x: 800, y: 500),
                    mouseButton: btn
                )
            )
            #expect(ctrl.processTapCallback(type: downType, event: viewerDown) != nil)

            let crossDrag = try #require(
                CGEvent(
                    mouseEventSource: nil,
                    mouseType: dragType,
                    mouseCursorPosition: CGPoint(x: 2120, y: 1310),
                    mouseButton: btn
                )
            )
            #expect(ctrl.processTapCallback(type: dragType, event: crossDrag) != nil)
            #expect(crossDrag.location.x < mainRect.maxX)

            let crossUp = try #require(
                CGEvent(
                    mouseEventSource: nil,
                    mouseType: upType,
                    mouseCursorPosition: CGPoint(x: 2120, y: 1310),
                    mouseButton: btn
                )
            )
            #expect(ctrl.processTapCallback(type: upType, event: crossUp) != nil)
            #expect(crossUp.location.x < mainRect.maxX)
        }

        let stageScroll = try #require(
            CGEvent(
                scrollWheelEvent2Source: nil,
                units: .pixel,
                wheelCount: 1,
                wheel1: -12,
                wheel2: 0,
                wheel3: 0
            )
        )
        stageScroll.location = CGPoint(x: 2100, y: 1300)
        #expect(ctrl.processTapCallback(type: .scrollWheel, event: stageScroll) == nil)

        stageScroll.location = CGPoint(x: 600, y: 400)
        #expect(ctrl.processTapCallback(type: .scrollWheel, event: stageScroll) != nil)

        let magicClick = try #require(
            CGEvent(
                mouseEventSource: nil,
                mouseType: .leftMouseDown,
                mouseCursorPosition: CGPoint(x: 2100, y: 1300),
                mouseButton: .left
            )
        )
        magicClick.setIntegerValueField(
            .eventSourceUserData, value: StageDisplayConstants.gddAutomationEventMagic)
        #expect(ctrl.processTapCallback(type: .leftMouseDown, event: magicClick) != nil)

        let hotkeyClick = try #require(
            CGEvent(
                mouseEventSource: nil,
                mouseType: .leftMouseDown,
                mouseCursorPosition: CGPoint(x: 2100, y: 1300),
                mouseButton: .left
            )
        )
        hotkeyClick.flags = [.maskControl, .maskAlternate]
        #expect(ctrl.processTapCallback(type: .leftMouseDown, event: hotkeyClick) != nil)
        #expect(warps.withLock { $0.isEmpty } == true)

        // 2. Physical mode (allowHardwareWarp == true): click/scroll fast-passes in O(1) without swallowing.
        let physGeom = CursorFenceGeometry(
            stageFrame: stageRect,
            mainFrame: mainRect,
            attachedEdge: .diagonalCorner,
            hostFrame: mainRect,
            allowHardwareWarp: true
        )
        ctrl.updateSnapshot(
            CursorWallFastSnapshot(
                geometry: physGeom,
                cursorWallEnabled: true,
                passthroughHotkey: .ctrlOpt
            )
        )
        let physStageClick = try #require(
            CGEvent(
                mouseEventSource: nil,
                mouseType: .leftMouseDown,
                mouseCursorPosition: CGPoint(x: 2100, y: 1300),
                mouseButton: .left
            )
        )
        #expect(ctrl.processTapCallback(type: .leftMouseDown, event: physStageClick) != nil)

        // 3. Honest .nseventFallback diagnostics when !allowHardwareWarp:
        //    read-only NSEvent monitor with warp disabled cannot intercept -> isActive == false!
        let uuViewer = DisplayInfo(
            id: 301,
            frame: mainRect,
            isMain: true,
            isBuiltin: false,
            vendorNumber: 0,
            name: nil,
            hasPhysicalFramebuffer: false
        )
        let harness = LifecycleStageHarness(
            displays: [uuViewer],
            mainID: 301,
            windowFrame: StageRect(x: 80, y: 80, width: 1200, height: 760)
        )
        let manager = VirtualStageManager(
            displayController: harness,
            windowPositioner: harness,
            moveVerifyDelayNanoseconds: 0,
            topologySettleDelayNanoseconds: 0,
            daemonPID: 5801
        )
        let fallbackCtrl = CursorWallController(
            allowSessionEventTap: true,
            tapCreator: { _, _ in nil },
            diagnosticsSink: { diag in manager.updateWallDiagnostics(diag) }
        )
        fallbackCtrl.start(installFallbackMonitorOnMainThread: true)
        defer { fallbackCtrl.stop() }
        manager.registerWallBindings(
            subscriberID: UUID(),
            sink: { snap, reset in fallbackCtrl.updateSnapshot(snap, resetCircuitBreaker: reset) }
        )
        let parked = await manager.parkGeminiWindow()
        #expect(parked.ok == true)
        #expect(fallbackCtrl.diagnosticState.backend == .nseventFallback)
        #expect(fallbackCtrl.diagnosticState.isActive == false)
        let snap = await manager.statusSnapshot()
        #expect(snap.cursorWallBackend == .nseventFallback)
        #expect(snap.cursorWallActive == false)
    }

    @Test(
        "v5.8 PowerAssertionController 45s cap, shutdown observer detach, display TOCTOU & independent sleep handles"
    )
    func v58PowerAssertionShutdownDisplayTOCTOUAndIndependentHandles() async {
        #expect(PowerAssertionController.defaultDisplayAssertionMaxNanoseconds == 45_000_000_000)

        final class ScriptedPowerDriver: PowerAssertionDriving, @unchecked Sendable {
            var nextID: UInt32 = 1
            var failNextSystemSleepCreate = false
            var failNextProcessActivity = false
            var onCreateDisplayAssertion: (() -> Void)?
            var systemCreateCalls = 0
            var activityBeginCalls = 0
            var activeAssertions: [UInt32: PowerAssertionKind] = [:]
            var activeActivities: Set<UUID> = []

            func createAssertion(kind: PowerAssertionKind, reason: String) -> UInt32? {
                _ = reason
                if kind == .preventUserIdleSystemSleep {
                    systemCreateCalls += 1
                    if failNextSystemSleepCreate {
                        failNextSystemSleepCreate = false
                        return nil
                    }
                } else if kind == .preventUserIdleDisplaySleep {
                    onCreateDisplayAssertion?()
                }
                let id = nextID
                nextID += 1
                activeAssertions[id] = kind
                return id
            }

            func releaseAssertion(id: UInt32) {
                _ = activeAssertions.removeValue(forKey: id)
            }

            func beginProcessActivity(reason: String) -> (any Sendable)? {
                _ = reason
                activityBeginCalls += 1
                if failNextProcessActivity {
                    failNextProcessActivity = false
                    return nil
                }
                let tok = UUID()
                activeActivities.insert(tok)
                return tok
            }

            func endProcessActivity(_ token: any Sendable) {
                if let tok = token as? UUID {
                    activeActivities.remove(tok)
                }
            }
        }

        let driver = ScriptedPowerDriver()
        let gate = StageAutomationState()

        // 1. Independent creation of systemAssertionID and processActivityToken:
        driver.failNextSystemSleepCreate = true
        let power = PowerAssertionController(
            driver: driver,
            automationState: gate,
            isHeadlessOrDisplayAsleepProvider: { true }
        )
        let lease = power.acquireExecutionLease()
        #expect(power.snapshot.holdingSystemSleepAssertion == false)
        #expect(power.snapshot.holdingProcessActivity == true)
        #expect(driver.systemCreateCalls == 1)
        #expect(driver.activityBeginCalls == 1)

        // Next reconcile creates ONLY the missing systemAssertionID without re-creating processActivityToken!
        power.syncInFlightWorkloadCount(1)
        #expect(power.snapshot.holdingSystemSleepAssertion == true)
        #expect(power.snapshot.holdingProcessActivity == true)
        #expect(driver.systemCreateCalls == 2)
        #expect(driver.activityBeginCalls == 1)
        #expect(driver.activeActivities.count == 1)
        power.releaseExecutionLease(lease)
        power.syncInFlightWorkloadCount(0)
        #expect(power.snapshot.isCompletelyIdleZeroFootprint == true)

        // 2. Display assertion TOCTOU: automation ends mid-createAssertion -> immediately releases new assertion!
        driver.onCreateDisplayAssertion = {
            gate.end(nowMs: 50_000)
        }
        gate.begin(nowMs: 49_900)
        #expect(power.snapshot.holdingDisplaySleepAssertion == false)
        #expect(driver.activeAssertions.isEmpty == true)
        driver.onCreateDisplayAssertion = nil

        // 3. Explicit shutdown() sets isShutdown, unregisters automation observers, and blocks late re-acquisition:
        let activeLease = power.acquireExecutionLease()
        gate.begin(nowMs: 60_000)
        #expect(power.snapshot.holdingSystemSleepAssertion == true)
        #expect(power.snapshot.holdingDisplaySleepAssertion == true)

        power.shutdown()
        #expect(power.isShutdown == true)
        #expect(power.snapshot.isCompletelyIdleZeroFootprint == true)
        #expect(driver.activeAssertions.isEmpty == true)
        #expect(driver.activeActivities.isEmpty == true)

        gate.end(nowMs: 60_100)
        gate.begin(nowMs: 60_200)
        _ = power.acquireExecutionLease()
        power.syncInFlightWorkloadCount(3)
        power.releaseExecutionLease(activeLease)
        #expect(power.snapshot.isCompletelyIdleZeroFootprint == true)
        #expect(driver.activeAssertions.isEmpty == true)
    }

    @Test(
        "v5.8 closed-clamshell built-in panel vendor exclusion prevents virtual display modelNumber==0 spoofing"
    )
    func v58ClosedClamshellBuiltinVendorExclusionAndModelZeroSpoofRejection() {
        var closedLaptopTruth = KernelPhysicalFramebufferTruth(isClamshellClosed: true)
        // Closed built-in Apple panel (0x0610:0xA050) is excluded upon recording:
        closedLaptopTruth.recordPhysicalFramebuffer(
            vendor: 0x0610,
            product: 0xA050,
            isBuiltInPanel: true,
            productName: "Color LCD"
        )
        #expect(closedLaptopTruth.physicalVendorProducts.isEmpty == true)
        #expect(closedLaptopTruth.physicalVendors.isEmpty == true)
        #expect(closedLaptopTruth.hasPhysicalPort(vendorNumber: 0x0610, modelNumber: 0xA050) == false)
        #expect(closedLaptopTruth.hasPhysicalPort(vendorNumber: 0x0610, modelNumber: 0) == false)

        // Even if an external monitor (e.g. Dell 0x10AC:0xD0B3 or Studio Display 0x0610:0xAE2F) is connected,
        // a virtual display with modelNumber == 0 MUST NOT match via vendor-only fallback!
        closedLaptopTruth.recordPhysicalFramebuffer(
            vendor: 0x0610,
            product: 0xAE2F,
            isBuiltInPanel: false,
            productName: "Studio Display"
        )
        closedLaptopTruth.recordPhysicalFramebuffer(
            vendor: 0x0610,
            product: 0xA050,
            isBuiltInPanel: false,
            productName: "Leaked Builtin Entry"
        )
        closedLaptopTruth.excludeClosedClamshellBuiltin(vendor: 0x0610, product: 0xA050)
        #expect(closedLaptopTruth.hasPhysicalPort(vendorNumber: 0x0610, modelNumber: 0xAE2F) == true)
        #expect(closedLaptopTruth.hasPhysicalPort(vendorNumber: 0x0610, modelNumber: 0xA050) == false)
        #expect(closedLaptopTruth.hasPhysicalPort(vendorNumber: 0x0610, modelNumber: 0) == false)
    }

    @Test(
        "v5.8.1 human-to-human mirror set (laptop + projector) stays intact while virtual stage isolates cleanly"
    )
    func v581HumanMirrorSetPreservedWhileStageRemainsIsolated() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("gdd-v581-human-mirror-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let macbook = DisplayInfo(
            id: 10,
            frame: StageRect(x: 0, y: 0, width: 1920, height: 1080),
            isMain: true,
            isBuiltin: true,
            vendorNumber: 0x0610,
            modelNumber: 0xA050,
            name: "Built-in Display",
            isInMirrorSet: true,
            mirrorsDisplayID: 0,
            hasPhysicalFramebuffer: true
        )
        let projector = DisplayInfo(
            id: 20,
            frame: StageRect(x: 0, y: 0, width: 1920, height: 1080),
            isMain: false,
            isBuiltin: false,
            vendorNumber: 0x10AC,
            modelNumber: 0x4123,
            name: "Conference Projector",
            isInMirrorSet: true,
            mirrorsDisplayID: 10,
            hasPhysicalFramebuffer: true
        )

        let harness = LifecycleStageHarness(
            displays: [macbook, projector],
            mainID: 10,
            windowFrame: StageRect(x: 100, y: 100, width: 1200, height: 760),
            mirrorBehavior: .unmirrorOnRequest
        )
        let manager = VirtualStageManager(
            displayController: harness,
            windowPositioner: harness,
            prefsStore: StageWindowPrefsStore(stateDir: dir),
            moveVerifyDelayNanoseconds: 0,
            topologySettleDelayNanoseconds: 0,
            headlessIdleGraceNanoseconds: 10_000_000
        )

        let ensured = await manager.ensureStage()
        #expect(ensured.ok == true)
        #expect(ensured.status?.activeMode == .virtualStage)
        let stageID = try #require(ensured.status?.stageDisplay?.id)

        // 1. unmirrorRequests MUST target ONLY stageID (never human displays 10 or 20),
        //    and originRequests MUST skip human mirror slave 20.
        let (unmirrorReqs, originReqs, liveDisplays) = harness.state.withLock {
            ($0.unmirrorRequests, $0.originRequests, $0.displays)
        }
        #expect(unmirrorReqs.allSatisfy { $0 == [stageID] })
        #expect(originReqs.allSatisfy { req in !req.contains(where: { $0.displayID == 20 }) })

        let liveProjector = try #require(liveDisplays.first(where: { $0.id == 20 }))
        #expect(liveProjector.isInMirrorSet == true)
        #expect(liveProjector.mirrorsDisplayID == 10)

        // 2. Subsequent system event reconcile MUST NOT false-trigger wasMirrored or tear down human mirror!
        harness.state.withLock {
            $0.unmirrorRequests.removeAll()
            $0.originRequests.removeAll()
        }
        let reconciled = await manager.reconcileTopologyAfterSystemEvent(
            reason: "projector_steady_state")
        #expect(reconciled.ok == true)
        #expect(harness.state.withLock { $0.unmirrorRequests.isEmpty } == true)
        #expect(harness.state.withLock { $0.originRequests.isEmpty } == true)
        let postProjector = try #require(
            harness.state.withLock { $0.displays.first(where: { $0.id == 20 }) })
        #expect(postProjector.isInMirrorSet == true)
        #expect(postProjector.mirrorsDisplayID == 10)
    }
}
