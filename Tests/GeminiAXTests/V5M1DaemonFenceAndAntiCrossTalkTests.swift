import Darwin
import Foundation
import Testing
import os
@testable import GDDCore
@testable import GeminiAX

private final class V5DisplayAndWindowHarness: SystemDisplayControlling, GeminiWindowPositioning, @unchecked Sendable {
    struct State {
        var displays: [DisplayInfo]
        var mainID: UInt32
        var virtualDisplayAvailable = true
        var nextDisplayID: UInt32 = 800
        var windowFrame: StageRect?
        var frontmost = false
        var setOriginCalls: [StagePoint] = []
        var setSizeCalls: [StageSize] = []
        var partialClampFirstMoveToX: Double? = nil
    }

    let state: OSAllocatedUnfairLock<State>

    init(displays: [DisplayInfo], windowFrame: StageRect?, frontmost: Bool = false) {
        let mainID = displays.first(where: \.isMain)?.id ?? displays.first?.id ?? 1
        self.state = OSAllocatedUnfairLock(initialState: State(
            displays: displays,
            mainID: mainID,
            windowFrame: windowFrame,
            frontmost: frontmost
        ))
    }

    var isVirtualDisplayAvailable: Bool {
        state.withLock { $0.virtualDisplayAvailable }
    }

    func onlineDisplays() -> [DisplayInfo] {
        state.withLock { $0.displays }
    }

    func mainDisplayID() -> UInt32 {
        state.withLock { $0.mainID }
    }

    func createVirtualDisplay(_ spec: VirtualDisplaySpec) throws -> VirtualDisplayAllocation {
        state.withLock { s in
            let id = s.nextDisplayID
            s.nextDisplayID += 1
            let info = DisplayInfo(
                id: id,
                frame: StageRect(x: 0, y: 0, width: Double(spec.width), height: Double(spec.height)),
                isMain: s.displays.isEmpty,
                isBuiltin: false,
                vendorNumber: spec.vendorID,
                modelNumber: spec.productID,
                serialNumber: spec.serialNumber,
                name: spec.name
            )
            s.displays.append(info)
            if info.isMain { s.mainID = id }
            return VirtualDisplayAllocation(displayID: id)
        }
    }

    func reconfigureVirtualDisplay(token: UUID, width: Int, height: Int, refreshRate: Double, hiDPI: Bool) throws {}

    func configureDisplayOrigins(_ origins: [(displayID: UInt32, origin: StagePoint)]) throws {
        state.withLock { s in
            for (id, origin) in origins {
                if let idx = s.displays.firstIndex(where: { $0.id == id }) {
                    let old = s.displays[idx]
                    s.displays[idx] = DisplayInfo(
                        id: old.id,
                        frame: StageRect(origin: origin, size: old.frame.size),
                        isMain: origin.x == 0 && origin.y == 0,
                        isBuiltin: old.isBuiltin,
                        vendorNumber: old.vendorNumber,
                        modelNumber: old.modelNumber,
                        serialNumber: old.serialNumber,
                        name: old.name
                    )
                }
            }
            if let zero = s.displays.first(where: { $0.frame.origin == StagePoint(x: 0, y: 0) }) {
                s.mainID = zero.id
            }
        }
    }

    func destroyVirtualDisplay(token: UUID) {}

    func readGeminiWindowFrame() -> StageRect? {
        state.withLock { $0.windowFrame }
    }

    func setGeminiWindowOrigin(_ origin: StagePoint) -> Bool {
        state.withLock { s in
            s.setOriginCalls.append(origin)
            guard let cur = s.windowFrame else { return false }
            if let forcedX = s.partialClampFirstMoveToX {
                s.partialClampFirstMoveToX = nil
                s.windowFrame = StageRect(origin: StagePoint(x: forcedX, y: origin.y), size: cur.size)
            } else {
                s.windowFrame = StageRect(origin: origin, size: cur.size)
            }
            return true
        }
    }

    func setGeminiWindowSize(_ size: StageSize) -> Bool {
        state.withLock { s in
            s.setSizeCalls.append(size)
            guard let cur = s.windowFrame else { return false }
            s.windowFrame = StageRect(origin: cur.origin, size: size)
            return true
        }
    }

    func isGeminiFrontmost() -> Bool {
        state.withLock { $0.frontmost }
    }

    func revealAndRaiseGeminiWindow() -> Bool { true }

    func visibleMainDisplayFrame() -> StageRect? {
        state.withLock { s in
            s.displays.first(where: { $0.id == s.mainID })?.frame
        }
    }
}

private actor DaemonStubDriver: GeminiDriving {
    func doctor(includeModels: Bool, includeFolders: Bool) async -> DoctorReport {
        DoctorReport(ok: true, appInstalled: true, appRunning: true, axTrusted: true, focusPreserved: true)
    }
    func submit(_ request: SubmitRequest) async throws -> SubmitResult {
        SubmitResult(
            conversation: ConversationRef(id: "c_daemon_stub", title: "Stub", isTemporary: true),
            appliedModel: request.model,
            appliedLevel: request.level,
            appliedMode: request.mode,
            appliedFolder: request.folder
        )
    }
    func read(_ conversation: ConversationRef) async throws -> TurnState {
        .done(markdown: "daemon stub ok", steps: [])
    }
}

@Suite("V5.0 M2: GDDDaemon Unified Host, Cursor Electronic Fence Consolidation, Direct Stage Clamp & Anti-Cross-Talk View Guards")
struct V5M1DaemonFenceAndAntiCrossTalkTests {
    private func makeTempDir(_ prefix: String) throws -> URL {
        let dir = URL(fileURLWithPath: "/tmp", isDirectory: true)
            .appendingPathComponent("\(prefix)-\(UUID().uuidString.prefix(10).lowercased())", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test("GDDDaemon hosts GDDEngine + VirtualStageManager over AF_UNIX connections on gdd.sock and StageEventMonitor consolidates Cursor Electronic Fence with zero leaks")
    func gddDaemonWireHostingAndCursorElectronicFenceLifecycle() async throws {
        let root = try makeTempDir("gdd-v5-daemon")
        defer { try? FileManager.default.removeItem(at: root) }
        let stateDir = root.appendingPathComponent("state", isDirectory: true)

        let mainDisp = DisplayInfo(
            id: 1,
            frame: StageRect(x: 0, y: 0, width: 1920, height: 1080),
            isMain: true,
            isBuiltin: true,
            vendorNumber: 0x0610,
            name: "Built-in Retina Display"
        )
        let leftExternal = DisplayInfo(
            id: 2,
            frame: StageRect(x: -1920, y: 0, width: 1920, height: 1080),
            isMain: false,
            isBuiltin: false,
            vendorNumber: 0x1E6D,
            name: "LG UltraFine"
        )
        let harness = V5DisplayAndWindowHarness(
            displays: [mainDisp, leftExternal],
            windowFrame: StageRect(x: 160, y: 120, width: 1280, height: 760)
        )
        let manager = VirtualStageManager(
            displayController: harness,
            windowPositioner: harness,
            prefsStore: StageWindowPrefsStore(stateDir: stateDir),
            moveVerifyDelayNanoseconds: 0,
            topologySettleDelayNanoseconds: 0,
            daemonPID: 9191
        )
        let daemon = try GDDDaemon(
            stateDir: stateDir,
            slotsRoot: root.appendingPathComponent("slots", isDirectory: true),
            manager: manager,
            driver: DaemonStubDriver(),
            upgradeWatcher: nil,
            enableBackgroundKeeper: false,
            autoEnsureOnStart: false,
            recoverOnStart: false
        )

        // 1. Test `GDDDaemon.handleClientConnection` over real kernel `AF_UNIX` `socketpair` for unified `DaemonRPCRequest(.stage)`.
        func roundTrip(_ writeClient: (Int32) -> Void) async -> Data {
            var pair: [Int32] = [-1, -1]
            _ = Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &pair)
            let cfd = pair[0], sfd = pair[1]
            let serverTask = Task {
                await daemon.handleClientConnection(clientFD: sfd)
            }
            UnixSocketIO.configureNoSigPipe(cfd)
            writeClient(cfd)
            _ = Darwin.shutdown(cfd, SHUT_WR)
            let deadline = DispatchTime.now().uptimeNanoseconds + 2_000_000_000
            let out = DaemonClient.readLargeLineFrame(from: cfd, deadlineNs: deadline) ?? Data()
            _ = Darwin.close(cfd)
            await serverTask.value
            return out
        }

        let ensureRPC = try JSONEncoder().encode(DaemonRPCRequest(
            method: .stage,
            identity: DaemonClientIdentity(clientKind: .antigravity, sessionId: "sess-stage-1"),
            stageDirective: .ensure(windowSize: StageSize(width: 1280, height: 760))
        ))
        let ensureRaw = await roundTrip { fd in
            _ = UnixSocketIO.writeLineFrame(ensureRPC, to: fd, deadlineNs: DispatchTime.now().uptimeNanoseconds + 1_000_000_000)
        }
        let ensureResp = try JSONDecoder().decode(DaemonRPCResponse.self, from: ensureRaw)
        #expect(ensureResp.ok == true)
        #expect(ensureResp.stageOutcome?.status?.activeMode == .virtualStage)

        let parkRPC = try JSONEncoder().encode(DaemonRPCRequest(
            method: .stage,
            identity: DaemonClientIdentity(clientKind: .antigravity, sessionId: "sess-stage-1"),
            stageDirective: .park(respectRecallHold: false)
        ))
        let parkRaw = await roundTrip { fd in
            _ = UnixSocketIO.writeLineFrame(parkRPC, to: fd, deadlineNs: DispatchTime.now().uptimeNanoseconds + 1_000_000_000)
        }
        let parkResp = try JSONDecoder().decode(DaemonRPCResponse.self, from: parkRaw)
        #expect(parkResp.ok == true)
        #expect(parkResp.stageOutcome?.status?.isGeminiParked == true)

        // 2. Consolidate Cursor Electronic Fence inside single main-thread `StageEventMonitor` bound to `daemon.manager`.
        let cursorPos = OSAllocatedUnfairLock(initialState: StagePoint(x: 500, y: 500))
        let warpedPoints = OSAllocatedUnfairLock<[StagePoint]>(initialState: [])
        let clockNs = OSAllocatedUnfairLock<UInt64>(initialState: 1_000_000_000)

        let monitor = await MainActor.run {
            let mon = StageEventMonitor(
                manager: daemon.manager,
                automationState: StageAutomationState(),
                displayController: harness,
                windowPositioner: harness,
                environmentProvider: { [:] },
                cursorLocationProvider: { cursorPos.withLock { $0 } },
                cursorWarpHandler: { pt in warpedPoints.withLock { $0.append(pt) } },
                uptimeNanosecondsProvider: { clockNs.withLock { $0 += 20_000_000; return $0 } },
                cursorFenceDebounceNanoseconds: 12_000_000
            )
            mon.start()
            mon.start() // Idempotent second start MUST NOT double-register!
            return mon
        }
        #expect(daemon.manager.cursorFenceObserverCountForTesting == 1)

        // 4 main-screen hot corners -> NEVER intercepted!
        for corner in [
            StagePoint(x: 0, y: 0),
            StagePoint(x: 1919, y: 0),
            StagePoint(x: 0, y: 1079),
            StagePoint(x: 1919, y: 1079),
        ] {
            cursorPos.withLock { $0 = corner }
            #expect(monitor.evaluateCursorFence() == nil)
        }
        // Real secondary physical external display `(-1920..0, 0..1080)` -> NEVER intercepted!
        cursorPos.withLock { $0 = StagePoint(x: -600, y: 400) }
        #expect(monitor.evaluateCursorFence() == nil)

        // Diagonal bottom-right fling into virtual stage `(1926, 1086)` -> instantly clamped back to `(1919, 1079)`!
        cursorPos.withLock { $0 = StagePoint(x: 1926, y: 1086) }
        let clamped = monitor.evaluateCursorFence()
        #expect(clamped == StagePoint(x: 1919, y: 1079))
        #expect(warpedPoints.withLock { $0 } == [StagePoint(x: 1919, y: 1079)])

        // Hotplug / sleep-wake topology reconcile keeps fence synchronized without observer leak!
        _ = await daemon.manager.reconcileTopologyAfterSystemEvent(reason: "hotplug_test")
        #expect(daemon.manager.cursorFenceObserverCountForTesting == 1)
        cursorPos.withLock { $0 = StagePoint(x: 1940, y: 1120) }
        #expect(monitor.evaluateCursorFence() == StagePoint(x: 1919, y: 1079))

        // `GDD_DISABLE_CURSOR_FENCE=1` completely bypasses fence registration.
        let disabledMonitor = await MainActor.run {
            let mon = StageEventMonitor(
                manager: daemon.manager,
                automationState: StageAutomationState(),
                displayController: harness,
                windowPositioner: harness,
                environmentProvider: { ["GDD_DISABLE_CURSOR_FENCE": "1"] },
                cursorLocationProvider: { StagePoint(x: 1940, y: 1120) },
                cursorWarpHandler: { _ in Issue.record("Disabled cursor fence must never warp") }
            )
            mon.start()
            return mon
        }
        #expect(disabledMonitor.evaluateCursorFence() == nil)

        // Clean stop on both monitors leaves 0 observers on `daemon.manager`!
        await MainActor.run {
            disabledMonitor.stop()
            monitor.stop()
        }
        #expect(daemon.manager.cursorFenceObserverCountForTesting == 0)
    }

    @Test("Direct in-memory stageController path enforces 24px full-rect containment clamp, strict persistent sidebar conv_id selection, and temporary chat view anti-blind-read guard")
    func directStageController24pxClampAndStrictSidebarAndTempViewGuards() async throws {
        let mainDisp = DisplayInfo(
            id: 1,
            frame: StageRect(x: 0, y: 0, width: 1920, height: 1080),
            isMain: true,
            isBuiltin: true,
            name: "Main"
        )
        let harness = V5DisplayAndWindowHarness(
            displays: [mainDisp],
            windowFrame: StageRect(x: 100, y: 100, width: 1280, height: 760)
        )
        let manager = VirtualStageManager(
            displayController: harness,
            windowPositioner: harness,
            moveVerifyDelayNanoseconds: 0,
            topologySettleDelayNanoseconds: 0,
            daemonPID: 5151
        )
        _ = await manager.ensureStage(requestedWindowSize: StageSize(width: 1280, height: 760))

        // Driver wired directly to `manager` in memory (`stageController: manager`) — ZERO socket IPC!
        let driver = GeminiDriver(
            displayController: harness,
            windowPositioner: harness,
            stageController: manager,
            stageMoveVerifyDelayNanoseconds: 0
        )
        await driver.parkWindowOnStageIfEnabled()
        let stageSnap = await manager.statusSnapshot(daemonRunning: true)
        #expect(stageSnap.isGeminiParked == true)
        let stageDisp = try #require(stageSnap.stageDisplay)

        // 1. Simulate window drifting to `x=1498` with an oversized width (`stageWidth - 20`, violating 24px*2=48px safe interior)
        //    AND WindowServer partially clamping the 1st `setGeminiWindowOrigin` back to `x=1498`!
        harness.state.withLock { s in
            s.windowFrame = StageRect(
                x: 1498,
                y: stageDisp.frame.minY + 10,
                width: stageDisp.frame.width - 20,
                height: stageDisp.frame.height - 20
            )
            s.setOriginCalls.removeAll()
            s.setSizeCalls.removeAll()
            s.partialClampFirstMoveToX = 1498
        }

        let didClamp = await driver.clampWindowForPopupMenuIfNeeded(force: false, settleNanoseconds: 0)
        #expect(didClamp == true)
        let finalFrame = try #require(harness.readGeminiWindowFrame())
        #expect(StageTopologyPlanner.isWindowFullyContained(
            finalFrame,
            within: stageDisp.frame,
            inset: StageTopologyPlanner.safeWindowInset
        ))
        #expect(harness.state.withLock { $0.setSizeCalls.count } == 1)
        #expect(harness.state.withLock { $0.setOriginCalls.count } == 2)

        // 2. Strict `GeminiDriver.verifyAndSelectSidebarConversation` anti-cross-conversation guard:
        do {
            try await GeminiDriver.verifyAndSelectSidebarConversation(
                convID: "pending-unconfirmed-id",
                pollIntervalNanoseconds: 0,
                readState: { ([], false) },
                expandSidebar: {},
                exitTemporaryChatIfActive: {},
                pressTargetButton: { true }
            )
            Issue.record("Expected transientWindowLost for pending- conversation ID")
        } catch let err as DriverError {
            #expect(err.isRecoverableTransient == true)
        }

        struct SidebarSim {
            var tempChatActive = true
            var selectedId: String? = "c_other_ask"
            var exitedTempCount = 0
            var pressCount = 0
        }
        let sim = OSAllocatedUnfairLock(initialState: SidebarSim())
        try await GeminiDriver.verifyAndSelectSidebarConversation(
            convID: "c_slot_2",
            maxVerifyPolls: 4,
            pollIntervalNanoseconds: 0,
            readState: {
                sim.withLock { s in
                    let convs = [
                        SidebarConversation(id: "c_other_ask", title: "Other", selected: s.selectedId == "c_other_ask", ready: true, needsAttention: false),
                        SidebarConversation(id: "c_slot_2", title: "Slot 2", selected: s.selectedId == "c_slot_2", ready: true, needsAttention: false),
                    ]
                    return (convs, s.tempChatActive)
                }
            },
            expandSidebar: {},
            exitTemporaryChatIfActive: {
                sim.withLock {
                    $0.exitedTempCount += 1
                    $0.tempChatActive = false
                }
            },
            pressTargetButton: {
                sim.withLock {
                    $0.pressCount += 1
                    $0.selectedId = "c_slot_2"
                }
                return true
            }
        )
        let simAfter = sim.withLock { $0 }
        #expect(simAfter.exitedTempCount == 1)
        #expect(simAfter.pressCount == 1)
        #expect(simAfter.selectedId == "c_slot_2")
        #expect(simAfter.tempChatActive == false)

        // When click fails to transition sidebar selection away from `c_other_ask`, MUST throw `DriverError.transientWindowLost`!
        do {
            try await GeminiDriver.verifyAndSelectSidebarConversation(
                convID: "c_slot_2",
                maxVerifyPolls: 3,
                pollIntervalNanoseconds: 0,
                readState: {
                    (
                        [
                            SidebarConversation(id: "c_other_ask", title: "Other", selected: true, ready: true, needsAttention: false),
                            SidebarConversation(id: "c_slot_2", title: "Slot 2", selected: false, ready: true, needsAttention: false),
                        ],
                        false
                    )
                },
                expandSidebar: {},
                exitTemporaryChatIfActive: {},
                pressTargetButton: { true }
            )
            Issue.record("Expected transientWindowLost when target convID never becomes selected")
        } catch let err as DriverError {
            if case .transientWindowLost(let msg) = err {
                #expect(msg.contains("c_slot_2"))
            } else {
                Issue.record("Expected transientWindowLost, got \(err)")
            }
        }

        // 3. Explicit Temporary Chat (`isTemporary == true`) anti-cross-talk DOM read guard (`validateTemporaryConversationView`):
        //    - Active matching Temporary Chat with no selected sidebar conversation -> succeeds cleanly.
        try GeminiDriver.validateTemporaryConversationView(
            requestedConvId: "ephemeral-ask-1",
            trackedActiveTempConvId: "ephemeral-ask-1",
            isTempChatUIActive: true,
            selectedSidebarConvId: nil
        )

        //    - View switched away from Temporary Chat (`isTempChatUIActive == false`) -> refuses blind DOM read!
        do {
            try GeminiDriver.validateTemporaryConversationView(
                requestedConvId: "ephemeral-ask-1",
                trackedActiveTempConvId: "ephemeral-ask-1",
                isTempChatUIActive: false,
                selectedSidebarConvId: nil
            )
            Issue.record("Expected conversationNotFound when Temporary Chat UI is no longer active")
        } catch let DriverError.conversationNotFound(msg) {
            #expect(msg.contains("refusing blind DOM read"))
        }

        //    - Active Temporary Chat with residual `NSOutlineView` selection does NOT false-kill (Carbon P1-4):
        try GeminiDriver.validateTemporaryConversationView(
            requestedConvId: "ephemeral-ask-1",
            trackedState: .active("ephemeral-ask-1"),
            isTempChatUIActive: true,
            selectedSidebarConvId: "c_slot_1"
        )

        //    - Unknown-after-restart state with persistent sidebar conversation selected -> refuses blind DOM read!
        do {
            try GeminiDriver.validateTemporaryConversationView(
                requestedConvId: "ephemeral-ask-1",
                trackedState: .unknownAfterRestart,
                isTempChatUIActive: true,
                selectedSidebarConvId: "c_slot_1"
            )
            Issue.record("Expected conversationNotFound when sidebar conversation stole view focus after restart")
        } catch let DriverError.conversationNotFound(msg) {
            #expect(msg.contains("c_slot_1"))
            #expect(msg.contains("refusing blind DOM read"))
        }

        //    - Tombstone `.exitedToPersistent` blocks stale temp handle even if user manually opened a new personal temp chat!
        do {
            try GeminiDriver.validateTemporaryConversationView(
                requestedConvId: "ephemeral-ask-1",
                trackedState: .exitedToPersistent,
                isTempChatUIActive: true,
                selectedSidebarConvId: nil
            )
            Issue.record("Expected conversationNotFound when Temporary Chat was exited to persistent")
        } catch let DriverError.conversationNotFound(msg) {
            #expect(msg.contains("exited to a persistent conversation"))
            #expect(msg.contains("refusing blind DOM read"))
        }

        //    - Superseded by a newer Temporary Chat (`trackedActiveTempConvId != requestedConvId`) -> refuses blind DOM read!
        do {
            try GeminiDriver.validateTemporaryConversationView(
                requestedConvId: "ephemeral-ask-1",
                trackedActiveTempConvId: "ephemeral-ask-2",
                isTempChatUIActive: true,
                selectedSidebarConvId: nil
            )
            Issue.record("Expected conversationNotFound when Temporary Chat was superseded")
        } catch let DriverError.conversationNotFound(msg) {
            #expect(msg.contains("ephemeral-ask-2"))
            #expect(msg.contains("refusing blind DOM read"))
        }
    }
}
