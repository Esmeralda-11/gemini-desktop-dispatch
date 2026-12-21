@preconcurrency import ApplicationServices
import CVirtualDisplayBridge
import CoreGraphics
import Darwin
import Foundation
import GDDCore
import Testing
import os

@testable import GeminiAX

@_silgen_name("flock")
private func testPosixFlock(_ fd: Int32, _ operation: Int32) -> Int32

private actor StageTestStubDriver: GeminiDriving {
    func doctor(includeModels: Bool, includeFolders: Bool) async -> DoctorReport {
        DoctorReport(
            ok: true, appInstalled: true, appRunning: true, axTrusted: true, focusPreserved: true)
    }
    func submit(_ request: SubmitRequest) async throws -> SubmitResult {
        SubmitResult(
            conversation: ConversationRef(id: "c_stage_stub", title: "StageStub"),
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

// MARK: - Deterministic Test Doubles for SystemDisplayControlling & GeminiWindowPositioning

private final class MockStageHarness: SystemDisplayControlling, GeminiWindowPositioning, Sendable {
    enum UsurpationBehavior: Sendable {
        case none
        /// Virtual stage usurps mainDisplayID on creation, then yields back to primary on correction attempt `attempt`.
        case recoverAfterCorrection(attempt: Int)
        /// Virtual stage stubbornly keeps usurping mainDisplayID across all correction attempts.
        case persistentUsurpation
    }

    enum WindowMoveBehavior: Sendable {
        case immediateSuccess
        /// First `count` calls to `setGeminiWindowOrigin` return `true` (`AXError.success`) while silently leaving window unmoved!
        case silentRejectFirst(count: Int)
        /// First call clamps window to an intermediate half-hanging origin (e.g. `x=1498`); subsequent retry lands cleanly!
        case clampFirstMoveTo(StagePoint)
        /// Every `setGeminiWindowOrigin` call returns `true` (`AXError.success`) while clamping window onto primary screen!
        case alwaysSilentlyRejected
    }

    struct State {
        var virtualDisplayAvailable: Bool = true
        var displays: [DisplayInfo]
        var mainID: UInt32
        var nextGeneratedDisplayID: UInt32 = 500
        var activeTokens: [UUID: UInt32] = [:]
        var usurpation: UsurpationBehavior = .none
        var correctionCalls: Int = 0
        var initialConfigureDone: Bool = false

        var windowFrame: StageRect?
        var visibleMainFrame: StageRect?
        var isFrontmost: Bool = false
        var moveBehavior: WindowMoveBehavior = .immediateSuccess
        var setOriginCallCount: Int = 0
        var setSizeCallCount: Int = 0
        var revealAndRaiseCallCount: Int = 0
        var failNextReconfigure: Bool = false
        var failNextConfigureOrigins: Bool = false
        var failNextCreateVirtualDisplay: Bool = false
        var destroyedDisplayIDs: [UInt32] = []
        var eventLog: [String] = []
    }

    let state: OSAllocatedUnfairLock<State>

    init(
        displays: [DisplayInfo],
        mainID: UInt32,
        windowFrame: StageRect?,
        virtualDisplayAvailable: Bool = true,
        usurpation: UsurpationBehavior = .none,
        moveBehavior: WindowMoveBehavior = .immediateSuccess
    ) {
        self.state = OSAllocatedUnfairLock(
            initialState: State(
                virtualDisplayAvailable: virtualDisplayAvailable,
                displays: displays,
                mainID: mainID,
                usurpation: usurpation,
                windowFrame: windowFrame,
                moveBehavior: moveBehavior
            )
        )
    }

    var isVirtualDisplayAvailable: Bool {
        state.withLock { $0.virtualDisplayAvailable }
    }

    func onlineDisplays() -> [DisplayInfo] {
        state.withLock { s in
            s.displays.map { d in
                var copy = d
                copy.isMain = (d.id == s.mainID)
                return copy
            }
        }
    }

    func mainDisplayID() -> UInt32 {
        state.withLock { $0.mainID }
    }

    func createVirtualDisplay(_ spec: VirtualDisplaySpec) throws -> VirtualDisplayAllocation {
        let shouldFail = state.withLock { s -> Bool in
            guard s.failNextCreateVirtualDisplay else { return false }
            s.failNextCreateVirtualDisplay = false
            return true
        }
        if shouldFail {
            throw VirtualStageError.virtualDisplayCreateFailed(
                "Simulated 2nd virtual display creation failure.")
        }
        return state.withLock { s in
            let newID = s.nextGeneratedDisplayID
            s.nextGeneratedDisplayID += 1
            let token = UUID()
            s.activeTokens[token] = newID
            let info = DisplayInfo(
                id: newID,
                frame: StageRect(x: 0, y: 0, width: Double(spec.width), height: Double(spec.height)),
                isMain: false,
                isBuiltin: false,
                vendorNumber: spec.vendorID,
                modelNumber: spec.productID,
                serialNumber: spec.serialNumber,
                name: spec.name
            )
            s.displays.append(info)
            s.eventLog.append("createVirtualDisplay(\(newID),\(spec.width)x\(spec.height))")
            return VirtualDisplayAllocation(token: token, displayID: newID)
        }
    }

    func reconfigureVirtualDisplay(
        token: UUID, width: Int, height: Int, refreshRate: Double, hiDPI: Bool
    ) throws {
        try state.withLock { s in
            if s.failNextReconfigure {
                s.failNextReconfigure = false
                s.eventLog.append("reconfigureVirtualDisplayFailed")
                throw VirtualStageError.virtualDisplayReconfigureFailed("simulated reconfigure failure")
            }
            guard let id = s.activeTokens[token],
                let idx = s.displays.firstIndex(where: { $0.id == id })
            else {
                throw VirtualStageError.virtualDisplayReconfigureFailed("unknown token")
            }
            s.displays[idx].frame.width = Double(width)
            s.displays[idx].frame.height = Double(height)
            s.eventLog.append("reconfigureVirtualDisplay(\(id),\(width)x\(height))")
        }
    }

    func destroyVirtualDisplay(token: UUID) {
        state.withLock { s in
            guard let id = s.activeTokens.removeValue(forKey: token) else { return }
            s.destroyedDisplayIDs.append(id)
            s.displays.removeAll { $0.id == id }
            if s.mainID == id, let first = s.displays.first {
                s.mainID = first.id
            }
            s.eventLog.append("destroyVirtualDisplay(\(id))")
        }
    }

    func configureDisplayOrigins(_ origins: [(displayID: UInt32, origin: StagePoint)]) throws {
        try state.withLock { s in
            if s.failNextConfigureOrigins {
                s.failNextConfigureOrigins = false
                s.eventLog.append("configureDisplayOriginsFailed")
                throw VirtualStageError.virtualDisplayReconfigureFailed(
                    "simulated origin configuration failure")
            }
            for item in origins {
                if let idx = s.displays.firstIndex(where: { $0.id == item.displayID }) {
                    s.displays[idx].frame.x = item.origin.x
                    s.displays[idx].frame.y = item.origin.y
                }
            }
            let latestStageID = origins.last?.displayID ?? s.mainID
            let intendedMainID =
                origins.first(where: { $0.origin == StagePoint(x: 0, y: 0) })?.displayID ?? origins.first?
                .displayID ?? s.mainID

            if !s.initialConfigureDone {
                s.initialConfigureDone = true
                switch s.usurpation {
                case .none:
                    s.mainID = intendedMainID
                case .recoverAfterCorrection, .persistentUsurpation:
                    s.mainID = latestStageID
                }
            } else {
                s.correctionCalls += 1
                switch s.usurpation {
                case .none:
                    s.mainID = intendedMainID
                case .recoverAfterCorrection(let targetAttempt):
                    if s.correctionCalls >= targetAttempt {
                        s.mainID = intendedMainID
                    } else {
                        s.mainID = latestStageID
                    }
                case .persistentUsurpation:
                    s.mainID = latestStageID
                }
            }
            s.eventLog.append("configureDisplayOrigins(main=\(s.mainID))")
        }
    }

    func readGeminiWindowFrame() -> StageRect? {
        state.withLock { s in
            if let f = s.windowFrame {
                s.eventLog.append("readWindowFrame(\(Int(f.x)),\(Int(f.y)))")
            }
            return s.windowFrame
        }
    }

    @discardableResult
    func setGeminiWindowOrigin(_ origin: StagePoint) -> Bool {
        state.withLock { s in
            s.setOriginCallCount += 1
            let attempt = s.setOriginCallCount
            s.eventLog.append("setWindowOrigin(\(Int(origin.x)),\(Int(origin.y)))#\(attempt)")
            guard var frame = s.windowFrame else { return false }

            switch s.moveBehavior {
            case .immediateSuccess:
                frame.x = origin.x
                frame.y = origin.y
                s.windowFrame = frame
                return true
            case .silentRejectFirst(let rejectCount):
                if attempt <= rejectCount {
                    return true
                }
                frame.x = origin.x
                frame.y = origin.y
                s.windowFrame = frame
                return true
            case .clampFirstMoveTo(let clampedOrigin):
                if attempt == 1 {
                    frame.x = clampedOrigin.x
                    frame.y = clampedOrigin.y
                    s.windowFrame = frame
                    return true
                }
                frame.x = origin.x
                frame.y = origin.y
                s.windowFrame = frame
                return true
            case .alwaysSilentlyRejected:
                return true
            }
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
            s.eventLog.append("revealAndRaiseWindow#\(s.revealAndRaiseCallCount)")
            return true
        }
    }

    @discardableResult
    func setGeminiWindowSize(_ size: StageSize) -> Bool {
        state.withLock { s in
            s.setSizeCallCount += 1
            s.eventLog.append(
                "setWindowSize(\(Int(size.width)),\(Int(size.height)))#\(s.setSizeCallCount)")
            guard var frame = s.windowFrame else { return false }
            frame.width = size.width
            frame.height = size.height
            s.windowFrame = frame
            return true
        }
    }
}

@Suite(
    "VirtualStageManager Anti-Usurpation, 30ms Move Verification, Unified GDDDaemon RPC & Multi-Display FocusGuard",
    .serialized)
struct VirtualStageAndFocusTests {
    private func makePrimaryMacBookDisplay() -> DisplayInfo {
        DisplayInfo(
            id: 1,
            frame: StageRect(x: 0, y: 0, width: 1920, height: 1080),
            isMain: true,
            isBuiltin: true,
            vendorNumber: 0x0610,
            modelNumber: 0xA050,
            name: "Built-in Retina Display"
        )
    }

    private func makeTestDaemon(
        stateDir: URL,
        socketPath: String? = nil,
        lockPath: String? = nil,
        manager: VirtualStageManager,
        autoEnsureOnStart: Bool = false
    ) throws -> GDDDaemon {
        try GDDDaemon(
            stateDir: stateDir,
            slotsRoot: stateDir.appendingPathComponent("slots", isDirectory: true),
            socketPath: socketPath,
            lockPath: lockPath,
            manager: manager,
            driver: StageTestStubDriver(),
            upgradeWatcher: nil,
            enableBackgroundKeeper: false,
            autoEnsureOnStart: autoEnsureOnStart,
            recoverOnStart: false
        )
    }

    /// Probes whether the current test runner Seatbelt profile allows filesystem `bind()` on `AF_UNIX`.
    private func isFilesystemUnixBindAllowed(in dir: URL) -> Bool {
        try? GDDPaths.ensurePrivateDirectory(dir)
        let probePath = dir.appendingPathComponent("probe.sock").path
        _ = Darwin.unlink(probePath)
        guard var addr = UnixSocketIO.makeSockAddr(path: probePath) else { return false }
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer {
            _ = Darwin.close(fd)
            _ = Darwin.unlink(probePath)
        }
        let rc = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        return rc == 0
    }

    /// Sends one `StageDirective` wrapped in a `DaemonRPCRequest(.stage)` through a real kernel `AF_UNIX` `socketpair` into `daemon.handleClientConnection`.
    private func sendOverUnixSocketPair(
        _ directive: StageDirective,
        to daemon: GDDDaemon
    ) async throws -> StageOutcome {
        var fds: [Int32] = [-1, -1]
        #expect(Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
        let clientFD = fds[0]
        let serverFD = fds[1]
        defer { _ = Darwin.close(clientFD) }

        let rpc = DaemonRPCRequest(method: .stage, identity: .resolved(), stageDirective: directive)
        async let serverDone: Void = daemon.handleClientConnection(clientFD: serverFD)
        let clientResult = await DaemonClient.exchangeAsync(
            rpc, overConnectedFD: clientFD, timeoutMilliseconds: 1_500)
        await serverDone
        let resp = try clientResult.get()
        return try #require(resp.stageOutcome)
    }

    @Test("CVirtualDisplayBridge safe null/dimension guards and runtime probe do not crash or leak")
    func cVirtualDisplayBridgeNullAndBoundsSafety() {
        let avail1 = gdd_vd_is_available()
        let avail2 = gdd_vd_is_available()
        #expect(avail1 == avail2)
        #expect(gdd_vd_display_id(nil) == kCGNullDirectDisplay)
        gdd_vd_destroy(nil)

        for (badW, badH) in [
            (0 as UInt32, 0 as UInt32), (319, 240), (320, 239), (7681, 1080), (1920, 4321),
        ] {
            var outID: CGDirectDisplayID = 99
            var rawErr: UnsafePointer<CChar>? = nil
            let handle = gdd_vd_create("InvalidTest", badW, badH, .nan, true, 1, 1, 1, &outID, &rawErr)
            #expect(handle == nil)
            #expect(outID == kCGNullDirectDisplay)
            #expect(rawErr != nil)
        }
        #expect(gdd_vd_create("NullOutPtrs", 100, 100, -10.0, false, 1, 1, 1, nil, nil) == nil)

        if let dummyPtr = OpaquePointer(bitPattern: 0x1) {
            var reconfigErr: UnsafePointer<CChar>? = nil
            #expect(gdd_vd_reconfigure(dummyPtr, 319, 240, 60.0, false, &reconfigErr) == false)
            #expect(reconfigErr != nil)
            reconfigErr = nil
            #expect(gdd_vd_reconfigure(dummyPtr, 7681, 1080, 60.0, false, &reconfigErr) == false)
            #expect(reconfigErr != nil)
        }
    }

    @Test(
        "Dual-display anti-usurpation guard recovers within 2 retries and rolls back virtual display immediately on persistent usurpation"
    )
    func antiUsurpationRecoveryAndRollback() async {
        let recoverableHarness = MockStageHarness(
            displays: [makePrimaryMacBookDisplay()],
            mainID: 1,
            windowFrame: StageRect(x: 120, y: 100, width: 1286, height: 820),
            usurpation: .recoverAfterCorrection(attempt: 2)
        )
        let recoverableManager = VirtualStageManager(
            displayController: recoverableHarness,
            windowPositioner: recoverableHarness,
            moveVerifyDelayNanoseconds: 0,
            topologySettleDelayNanoseconds: 0,
            maxMainDisplayCorrections: 2
        )
        let recoveredResp = await recoverableManager.ensureStage()
        #expect(recoveredResp.ok == true)
        #expect(recoveredResp.status?.activeMode == .virtualStage)
        #expect(recoveredResp.status?.mainDisplay?.id == 1)
        #expect(
            recoveredResp.status?.stageDisplay?.frame
                == StageRect(x: 1920, y: 108, width: 1376, height: 864))
        #expect(recoveredResp.status?.attachedEdge == .right)
        #expect(recoveredResp.status?.cornerMargins == StageCornerMargins(top: 108, bottom: 108))
        #expect(recoverableHarness.state.withLock { $0.correctionCalls } == 2)
        #expect(recoverableHarness.state.withLock { $0.activeTokens.count } == 1)

        let persistentHarness = MockStageHarness(
            displays: [makePrimaryMacBookDisplay()],
            mainID: 1,
            windowFrame: StageRect(x: 120, y: 100, width: 1286, height: 820),
            usurpation: .persistentUsurpation
        )
        let rollbackManager = VirtualStageManager(
            displayController: persistentHarness,
            windowPositioner: persistentHarness,
            moveVerifyDelayNanoseconds: 0,
            topologySettleDelayNanoseconds: 0,
            maxMainDisplayCorrections: 2
        )
        let rolledBackResp = await rollbackManager.ensureStage()
        #expect(rolledBackResp.ok == false)
        #expect(rolledBackResp.errorCode == StageFallbackReason.usurpedMainDisplayRollback.rawValue)
        #expect(rolledBackResp.status?.activeMode == .keepBehind)
        #expect(
            rolledBackResp.status?.degradedReason
                == StageFallbackReason.usurpedMainDisplayRollback.rawValue)
        #expect(persistentHarness.state.withLock { $0.activeTokens.isEmpty } == true)
        #expect(persistentHarness.mainDisplayID() == 1)

        let headlessHarness = MockStageHarness(
            displays: [],
            mainID: 0,
            windowFrame: StageRect(x: 0, y: 0, width: 1024, height: 700)
        )
        let headlessManager = VirtualStageManager(
            displayController: headlessHarness,
            windowPositioner: headlessHarness,
            moveVerifyDelayNanoseconds: 0,
            topologySettleDelayNanoseconds: 0
        )
        let canvasResp = await headlessManager.ensureStage()
        #expect(canvasResp.ok == true)
        #expect(canvasResp.status?.onlineDisplayCount == 1)
        #expect(
            canvasResp.status?.stageDisplay?.frame == StageRect(x: 0, y: 0, width: 1920, height: 1080))
        #expect(canvasResp.status?.attachedEdge == nil)
        #expect(canvasResp.status?.cornerMargins == nil)

        headlessHarness.state.withLock {
            $0.windowFrame = StageRect(x: 40, y: 40, width: 1600, height: 900)
        }
        let resizedPark = await headlessManager.parkGeminiWindow()
        #expect(resizedPark.ok == true)
        #expect(resizedPark.status?.isGeminiParked == true)
        #expect(resizedPark.status?.onlineDisplayCount == 1)
        #expect(
            resizedPark.status?.stageDisplay?.frame == StageRect(x: 0, y: 0, width: 1920, height: 1080))
    }

    @Test(
        "Post-move strong verification catches silent AXError.success rejection, retries to success, and fails explicitly when permanently clamped"
    )
    func postMoveStrongCoordinateVerificationAndRetry() async {
        let flakyMoveHarness = MockStageHarness(
            displays: [makePrimaryMacBookDisplay()],
            mainID: 1,
            windowFrame: StageRect(x: 80, y: 80, width: 1286, height: 820),
            moveBehavior: .silentRejectFirst(count: 2)
        )
        let retryManager = VirtualStageManager(
            displayController: flakyMoveHarness,
            windowPositioner: flakyMoveHarness,
            moveVerifyDelayNanoseconds: 1_000_000,
            topologySettleDelayNanoseconds: 0,
            maxWindowMoveAttempts: 3
        )
        let parkOK = await retryManager.parkGeminiWindow()
        #expect(parkOK.ok == true)
        #expect(parkOK.status?.isGeminiParked == true)
        #expect(flakyMoveHarness.state.withLock { $0.setOriginCallCount } == 3)

        let clampedHarness = MockStageHarness(
            displays: [makePrimaryMacBookDisplay()],
            mainID: 1,
            windowFrame: StageRect(x: 80, y: 80, width: 1286, height: 820),
            moveBehavior: .alwaysSilentlyRejected
        )
        let clampedManager = VirtualStageManager(
            displayController: clampedHarness,
            windowPositioner: clampedHarness,
            moveVerifyDelayNanoseconds: 1_000_000,
            topologySettleDelayNanoseconds: 0,
            maxWindowMoveAttempts: 3
        )
        let parkFail = await clampedManager.parkGeminiWindow()
        #expect(parkFail.ok == false)
        #expect(parkFail.errorCode == StageFallbackReason.windowParkVerificationFailed.rawValue)
        #expect(parkFail.status?.isGeminiParked == false)
        #expect(clampedHarness.state.withLock { $0.setOriginCallCount } == 3)
    }

    @Test(
        "GDDDaemon enforces 0600 lock/socket, single-instance guard, and recalls Gemini.app onto primary display BEFORE destroying virtual stage"
    )
    func daemonUnixSocketIPCSingleInstanceAndRecallBeforeDestroyOrder() async throws {
        let tempRoot = URL(
            fileURLWithPath: "/tmp/gdd-stage-\(UUID().uuidString.prefix(8))",
            isDirectory: true
        )
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let harness = MockStageHarness(
            displays: [makePrimaryMacBookDisplay()],
            mainID: 1,
            windowFrame: StageRect(x: 100, y: 100, width: 1280, height: 800)
        )
        let manager = VirtualStageManager(
            displayController: harness,
            windowPositioner: harness,
            moveVerifyDelayNanoseconds: 1_000_000,
            topologySettleDelayNanoseconds: 0,
            daemonPID: Darwin.getpid()
        )
        let daemon = try makeTestDaemon(stateDir: tempRoot, manager: manager)

        let createdStageID: UInt32
        if isFilesystemUnixBindAllowed(in: tempRoot) {
            let daemonTask = Task {
                try await daemon.run(installSignalHandlers: false)
            }
            let client = DaemonClient(
                stateDir: tempRoot, timeoutMilliseconds: 1_000, enableAutoBootstrap: false)
            var ready = false
            for _ in 0..<40 {
                if (try? await client.ping()) != nil {
                    ready = true
                    break
                }
                try await Task.sleep(nanoseconds: 20_000_000)
            }
            #expect(ready == true)

            var sockStat = Darwin.stat()
            #expect(Darwin.lstat(daemon.socketPath, &sockStat) == 0)
            #expect((sockStat.st_mode & 0o777) == 0o600)

            var lockStat = Darwin.stat()
            #expect(Darwin.lstat(daemon.lockPath, &lockStat) == 0)
            #expect((lockStat.st_mode & 0o777) == 0o600)

            let duplicateDaemon = try makeTestDaemon(stateDir: tempRoot, manager: manager)
            do {
                try await duplicateDaemon.run(installSignalHandlers: false)
                Issue.record("Expected GDDDaemonError.daemonAlreadyRunning")
            } catch let err as GDDDaemonError {
                if case .daemonAlreadyRunning = err {
                } else {
                    Issue.record("Expected .daemonAlreadyRunning, got \(err)")
                }
            }

            let parkResp = try await client.stage(.park)
            #expect(parkResp.ok == true)
            #expect(parkResp.status?.isGeminiParked == true)
            createdStageID = try #require(parkResp.status?.stageDisplay?.id)

            harness.state.withLock { $0.eventLog.removeAll() }

            let shutdownResp = try await client.call(
                DaemonRPCRequest(method: .shutdown, identity: .resolved()))
            #expect(shutdownResp.ok == true)
            try await daemonTask.value
        } else {
            try daemon.acquireSingleInstanceLock()
            defer { daemon.cleanupDescriptors() }

            var lockStat = Darwin.stat()
            #expect(Darwin.lstat(daemon.lockPath, &lockStat) == 0)
            #expect((lockStat.st_mode & 0o777) == 0o600)

            let duplicateDaemon = try makeTestDaemon(stateDir: tempRoot, manager: manager)
            #expect(throws: GDDDaemonError.self) {
                try duplicateDaemon.acquireSingleInstanceLock()
            }

            let statusResp = try await sendOverUnixSocketPair(.status, to: daemon)
            #expect(statusResp.ok == true)

            let parkResp = try await sendOverUnixSocketPair(.park, to: daemon)
            #expect(parkResp.ok == true)
            #expect(parkResp.status?.isGeminiParked == true)
            createdStageID = try #require(parkResp.status?.stageDisplay?.id)

            harness.state.withLock { $0.eventLog.removeAll() }

            let stopResp = try await sendOverUnixSocketPair(.stop, to: daemon)
            #expect(stopResp.ok == true)
        }

        let events = harness.state.withLock { $0.eventLog }
        let recallSetIdx = try #require(events.firstIndex(where: { $0.hasPrefix("setWindowOrigin(") }))
        let recallVerifyIdx = try #require(
            events.indices.filter { events[$0].hasPrefix("readWindowFrame(") && $0 > recallSetIdx }.first)
        let destroyIdx = try #require(events.firstIndex(of: "destroyVirtualDisplay(\(createdStageID))"))

        // Crucial invariant: recall write -> recall read-back verify -> destroy virtual display!
        #expect(recallSetIdx < recallVerifyIdx)
        #expect(recallVerifyIdx < destroyIdx)

        let finalFrame = try #require(harness.readGeminiWindowFrame())
        #expect(StageRect(x: 0, y: 0, width: 1920, height: 1080).contains(finalFrame.center) == true)
    }

    @Test(
        "FocusGuard pure-fallback keep-behind focus restorer: zero raise when focus unstolen, immediate restore on stolen focus, and original hidden-state restore"
    )
    func focusGuardPureFallbackKeepBehindAndOriginalHiddenRestore() async {
        let extracted = FocusGuard.extractWindowFrame(
            from: ["X": 60, "Y": 80, "Width": 1280, "Height": 820] as [String: Any])
        #expect(extracted == CGRect(x: 60, y: 80, width: 1280, height: 820))

        struct FallbackFocusSim {
            var frontmost: FocusGuard.AppIdentity?
            var geminiHidden: Bool = false
            var hideCalls: Int = 0
            var raisedPIDs: [pid_t] = []
            var restoredFrontmostPIDs: [pid_t] = []
        }

        let userApp = FocusGuard.AppIdentity(pid: 4242, bundleIdentifier: "com.google.antigravity")
        let geminiApp = FocusGuard.AppIdentity(
            pid: 9999, bundleIdentifier: AXClient.geminiBundleIdentifier)
        let sim = OSAllocatedUnfairLock<FallbackFocusSim>(
            initialState: FallbackFocusSim(frontmost: userApp))

        let hooks = FocusGuard.RuntimeHooks(
            frontmostApp: { sim.withLock { $0.frontmost } },
            captureFocusedWindow: { _ in nil },
            isGeminiHidden: { _ in sim.withLock { $0.geminiHidden } },
            hideGemini: { _ in
                sim.withLock {
                    $0.hideCalls += 1
                    $0.geminiHidden = true
                }
            },
            restorePreviousApp: { pid, _, restoreFront, raiseWin in
                sim.withLock { s in
                    if restoreFront { s.restoredFrontmostPIDs.append(pid) }
                    if raiseWin { s.raisedPIDs.append(pid) }
                    s.frontmost = userApp
                }
            },
            geminiPIDOverride: { 9999 }
        )

        await FocusGuard.$testHooks.withValue(hooks) {
            let snap = FocusGuard.capture(geminiApp: nil)
            #expect(snap.previousAppPID == 4242)
            #expect(snap.geminiWasHidden == false)

            await FocusGuard.restoreIfStolenAsync(
                snap,
                geminiApp: nil,
                rehideIfWasHidden: true,
                verifyDelayNanoseconds: 5_000_000
            )
            #expect(sim.withLock { $0.raisedPIDs.isEmpty } == true)
            #expect(sim.withLock { $0.restoredFrontmostPIDs.isEmpty } == true)
            #expect(sim.withLock { $0.hideCalls } == 0)

            sim.withLock { $0.frontmost = geminiApp }
            await FocusGuard.restoreIfStolenAsync(
                snap,
                geminiApp: nil,
                rehideIfWasHidden: true,
                verifyDelayNanoseconds: 0
            )
            #expect(sim.withLock { $0.restoredFrontmostPIDs } == [4242])
            #expect(sim.withLock { $0.raisedPIDs } == [4242])
            #expect(sim.withLock { $0.hideCalls } == 0)

            sim.withLock {
                $0.frontmost = userApp
                $0.geminiHidden = true
            }
            let hiddenSnap = FocusGuard.capture(geminiApp: nil)
            #expect(hiddenSnap.geminiWasHidden == true)

            sim.withLock {
                $0.geminiHidden = false
                $0.frontmost = geminiApp
            }
            await FocusGuard.restoreIfStolenAsync(
                hiddenSnap,
                geminiApp: nil,
                rehideIfWasHidden: true,
                verifyDelayNanoseconds: 0
            )
            #expect(sim.withLock { $0.hideCalls } == 1)
            #expect(sim.withLock { $0.restoredFrontmostPIDs } == [4242, 4242])
        }
    }

    @Test(
        "GeminiDriver PID-isolated attached-folder cache hit, passive badge fallback, and PID-change invalidation"
    )
    func geminiDriverPIDIsolatedAttachedFolderCacheAndPassiveBadgeFallback() async {
        struct DriverHintSim {
            var activePID: pid_t? = 1001
            var passiveChipName: String? = "slot-3"
            var passiveProbeCount: Int = 0
            var authorized: [AuthorizedFolderEntry] = [
                AuthorizedFolderEntry(path: "/tmp/gdd-pid-cache/slot-1", name: "slot-1"),
                AuthorizedFolderEntry(path: "/tmp/gdd-pid-cache/slot-3", name: "slot-3"),
            ]
        }

        let sim = OSAllocatedUnfairLock<DriverHintSim>(initialState: DriverHintSim())
        let driver = GeminiDriver(folderProvider: { sim.withLock { $0.authorized } })
        let probeHint: @Sendable () async -> String? = {
            await driver.resolveAttachedFolderHint(pid: sim.withLock { $0.activePID }) {
                sim.withLock { state in
                    state.passiveProbeCount += 1
                    return state.passiveChipName
                }
            }
        }

        let expectedSlot3 = BookmarkReader.normalizePath("/tmp/gdd-pid-cache/slot-3")
        let hint1 = await probeHint()
        #expect(hint1 == expectedSlot3)
        #expect(sim.withLock { $0.passiveProbeCount } == 1)

        sim.withLock { $0.passiveChipName = "slot-1" }
        let hint2 = await probeHint()
        #expect(hint2 == expectedSlot3)
        #expect(sim.withLock { $0.passiveProbeCount } == 1)

        let expectedSlot1 = BookmarkReader.normalizePath("/tmp/gdd-pid-cache/slot-1")
        await driver.recordAttachedFolderForTesting(expectedSlot1, pid: 1001)
        #expect(await probeHint() == expectedSlot1)
        #expect(await driver.cachedAttachedFolder(for: 1001) == expectedSlot1)

        sim.withLock {
            $0.activePID = 2002
            $0.passiveChipName = nil
        }
        #expect(await probeHint() == nil)
        #expect(await driver.cachedAttachedFolder(for: 1001) == nil)
        #expect(await driver.cachedAttachedFolder(for: 2002) == nil)

        sim.withLock {
            $0.authorized = [
                AuthorizedFolderEntry(path: "/tmp/gdd-a/slot-3", name: "slot-3"),
                AuthorizedFolderEntry(path: "/tmp/gdd-b/slot-3", name: "slot-3"),
            ]
            $0.passiveChipName = "slot-3"
        }
        #expect(await probeHint() == nil)
    }

    @Test(
        "GeminiDriver parkWindowOnStageIfEnabled, recallWindowToMainDisplay, and rescueWindowIfOffscreen obey strict single-screen no-op and offscreen self-healing"
    )
    func geminiDriverStageParkRecallAndOffscreenRescueSemantics() async throws {
        let mainDisplay = makePrimaryMacBookDisplay()
        let secondaryStage = DisplayInfo(
            id: 500,
            frame: StageRect(x: 1920, y: 1080, width: 1440, height: 900),
            isMain: false,
            isBuiltin: false,
            vendorNumber: StageDisplayConstants.gddVendorID,
            modelNumber: StageDisplayConstants.gddStageProductID,
            serialNumber: StageDisplayConstants.gddStageSerialNumber,
            name: StageDisplayConstants.stageDisplayName
        )

        struct StageDirectiveStub {
            var daemonOnline: Bool = false
            var activeMode: StageMode = .virtualStage
            var isGeminiParked: Bool = false
            var env: [String: String] = [:]
            var sentActions: [StageAction] = []
            var recallReasons: [String?] = []
        }

        struct MockStageController: StageControlling {
            let stub: OSAllocatedUnfairLock<StageDirectiveStub>
            let mainDisplay: DisplayInfo
            let secondaryStage: DisplayInfo

            func statusSnapshot(daemonRunning: Bool) async -> StageStatusSnapshot {
                stub.withLock { s in
                    StageStatusSnapshot(
                        daemonRunning: daemonRunning && s.daemonOnline,
                        daemonPID: 777,
                        virtualDisplayAvailable: true,
                        activeMode: s.activeMode,
                        isHeadless: false,
                        mainDisplay: mainDisplay,
                        stageDisplay: secondaryStage,
                        isGeminiParked: s.isGeminiParked,
                        onlineDisplayCount: 2
                    )
                }
            }

            func handle(_ req: StageDirective) async -> StageOutcome {
                stub.withLock { s in
                    s.sentActions.append(req.action)
                    guard s.daemonOnline else {
                        return StageOutcome(ok: false, status: nil)
                    }
                    if req.action == .park {
                        s.isGeminiParked = true
                        s.activeMode = .virtualStage
                    } else if req.action == .recall {
                        s.isGeminiParked = false
                        s.recallReasons.append(req.reason)
                    }
                    let snap = StageStatusSnapshot(
                        daemonRunning: true,
                        daemonPID: 777,
                        virtualDisplayAvailable: true,
                        activeMode: s.activeMode,
                        isHeadless: false,
                        mainDisplay: mainDisplay,
                        stageDisplay: secondaryStage,
                        isGeminiParked: s.isGeminiParked,
                        onlineDisplayCount: 2
                    )
                    return StageOutcome(ok: true, status: snap)
                }
            }
        }

        let ipcStub = OSAllocatedUnfairLock<StageDirectiveStub>(initialState: StageDirectiveStub())
        let harness = MockStageHarness(
            displays: [mainDisplay],
            mainID: 1,
            windowFrame: StageRect(x: 120, y: 90, width: 1280, height: 800)
        )

        let driver = GeminiDriver(
            displayController: harness,
            windowPositioner: harness,
            stageController: MockStageController(
                stub: ipcStub, mainDisplay: mainDisplay, secondaryStage: secondaryStage),
            environmentProvider: { ipcStub.withLock { $0.env } }
        )

        // 1. Stage controller offline: parkWindowOnStageIfEnabled exits immediately after status check (0 park calls).
        await driver.parkWindowOnStageIfEnabled()
        #expect(ipcStub.withLock { $0.sentActions } == [.status])

        // 2. Stage controller online + virtualStage active + window currently unparked -> sends .park!
        ipcStub.withLock {
            $0.sentActions.removeAll()
            $0.daemonOnline = true
            $0.activeMode = .virtualStage
            $0.isGeminiParked = false
        }
        await driver.parkWindowOnStageIfEnabled()
        #expect(ipcStub.withLock { $0.sentActions } == [.status, .park])

        // Already parked on stage -> skips redundant .park!
        ipcStub.withLock { $0.sentActions.removeAll() }
        await driver.parkWindowOnStageIfEnabled()
        #expect(ipcStub.withLock { $0.sentActions } == [.status])

        // 3. recallWindowToMainDisplay while online -> delegates via .recall(reason:)!
        ipcStub.withLock { $0.sentActions.removeAll() }
        await driver.recallWindowToMainDisplay(reason: "needs_approval")
        #expect(ipcStub.withLock { $0.sentActions } == [.recall])
        #expect(ipcStub.withLock { $0.recallReasons } == ["needs_approval"])
        #expect(harness.state.withLock { $0.setOriginCallCount } == 0)

        // 4. Offline + single-screen user (window already on main display) -> ZERO local move calls!
        ipcStub.withLock {
            $0.daemonOnline = false
            $0.sentActions.removeAll()
        }
        await driver.recallWindowToMainDisplay(reason: "setup")
        #expect(harness.state.withLock { $0.setOriginCallCount } == 0)

        // Offline + window parked on secondary screen -> local fallback recalls to main display!
        harness.state.withLock {
            $0.displays = [mainDisplay, secondaryStage]
            $0.windowFrame = StageRect(x: 2000, y: 1150, width: 1280, height: 800)
        }
        await driver.recallWindowToMainDisplay(reason: "setup")
        #expect(harness.state.withLock { $0.setOriginCallCount } == 1)
        let recalledFrame = try #require(harness.readGeminiWindowFrame())
        #expect(mainDisplay.frame.contains(recalledFrame.center) == true)

        // 5. rescueWindowIfOffscreen:
        harness.state.withLock { $0.setOriginCallCount = 0 }
        await driver.rescueWindowIfOffscreen()
        #expect(harness.state.withLock { $0.setOriginCallCount } == 0)

        harness.state.withLock {
            $0.displays = [mainDisplay, secondaryStage]
            $0.windowFrame = StageRect(x: 2000, y: 1150, width: 1280, height: 800)
            $0.setOriginCallCount = 0
        }
        await driver.rescueWindowIfOffscreen()
        #expect(harness.state.withLock { $0.setOriginCallCount } == 0)

        harness.state.withLock {
            $0.displays = [mainDisplay]
            $0.setOriginCallCount = 0
        }
        await driver.rescueWindowIfOffscreen()
        #expect(harness.state.withLock { $0.setOriginCallCount } == 1)
        let rescuedFrame = try #require(harness.readGeminiWindowFrame())
        #expect(mainDisplay.frame.contains(rescuedFrame.center) == true)
    }

    @Test(
        "Blind-review P0/P1 regressions: shutdown recalls window before teardown, recallHold blocks passive re-park, and unavailable virtual display degrades cleanly"
    )
    func blindReviewP0P1StageHardeningRegressions() async throws {
        let mainDisp = makePrimaryMacBookDisplay()
        let harness = MockStageHarness(
            displays: [mainDisp],
            mainID: 1,
            windowFrame: StageRect(x: 120, y: 120, width: 1286, height: 752)
        )
        let manager = VirtualStageManager(
            displayController: harness,
            windowPositioner: harness,
            moveVerifyDelayNanoseconds: 0,
            topologySettleDelayNanoseconds: 0,
            daemonPID: 4321
        )

        let parkResp = await manager.parkGeminiWindow()
        #expect(parkResp.ok == true)
        #expect(parkResp.status?.reusedExternalDisplay == false)
        #expect(parkResp.status?.isGeminiParked == true)

        let recallResp = await manager.recallGeminiWindow(reason: "needs_approval")
        #expect(recallResp.ok == true)
        #expect(recallResp.status?.recallHoldReason == "needs_approval")
        #expect(recallResp.status?.isGeminiParked == false)

        let passivePark = await manager.parkGeminiWindow(respectRecallHold: true)
        #expect(passivePark.ok == true)
        #expect(passivePark.status?.isGeminiParked == false)
        #expect(passivePark.status?.recallHoldReason == "needs_approval")

        let explicitPark = await manager.parkGeminiWindow(respectRecallHold: false)
        #expect(explicitPark.ok == true)
        #expect(explicitPark.status?.isGeminiParked == true)
        #expect(explicitPark.status?.recallHoldReason == nil)
        let stageFrame = try #require(explicitPark.status?.stageDisplay?.frame)

        let stopResp = await manager.shutdown(reason: "ipc_stop")
        #expect(stopResp.ok == true)
        let finalFrame = try #require(harness.readGeminiWindowFrame())
        #expect(mainDisp.frame.contains(finalFrame.center) == true)
        #expect(stageFrame.contains(finalFrame.center) == false)

        let unavailableHarness = MockStageHarness(
            displays: [mainDisp],
            mainID: 1,
            windowFrame: StageRect(x: 120, y: 120, width: 1286, height: 752),
            virtualDisplayAvailable: false
        )
        let manager2 = VirtualStageManager(
            displayController: unavailableHarness,
            windowPositioner: unavailableHarness,
            moveVerifyDelayNanoseconds: 0,
            topologySettleDelayNanoseconds: 0,
            daemonPID: 4321
        )
        let degraded = await manager2.ensureStage(
            requestedWindowSize: StageSize(width: 1800, height: 900))
        #expect(degraded.ok == false)
        #expect(degraded.status?.activeMode == StageMode.keepBehind)
        #expect(degraded.status?.stageDisplay == nil)
    }

    @Test(
        "StageActivationClassifier truth table covers idle summon, locked bounce + 150ms deferred Cmd+Tab, locked Dock passthrough, and 349ms vs 351ms tail window"
    )
    func stageActivationClassifierFourWayTruthTableAnd349vs351TailWindow() {
        let mainFrame = StageRect(x: 0, y: 0, width: 1920, height: 1080)
        let visibleMain = StageRect(x: 0, y: 38, width: 1920, height: 972)

        let idleDecision = StageActivationClassifier.classify(
            gateState: .idle,
            secondsSinceLastLeftClick: 4.5,
            cursorLocation: StagePoint(x: 800, y: 500),
            mainFrame: mainFrame,
            mainVisibleFrame: visibleMain
        )
        #expect(idleDecision == .summonImmediately(source: "human_activate", recordHumanSummon: false))

        let lockedBounce = StageActivationClassifier.classify(
            gateState: .active,
            secondsSinceLastLeftClick: 0.05,
            cursorLocation: StagePoint(x: 900, y: 500),
            mainFrame: mainFrame,
            mainVisibleFrame: visibleMain
        )
        #expect(lockedBounce == .ignoreAndScheduleRecheck(afterMilliseconds: 150))

        let staleDockHover = StageActivationClassifier.classify(
            gateState: .active,
            secondsSinceLastLeftClick: 0.35,
            cursorLocation: StagePoint(x: 960, y: 1045),
            mainFrame: mainFrame,
            mainVisibleFrame: visibleMain
        )
        #expect(staleDockHover == .ignoreAndScheduleRecheck(afterMilliseconds: 150))

        #expect(
            StageActivationClassifier.shouldSummonOnDeferredRecheck(
                gateState: .active, isGeminiFrontmost: true, isGeminiParkedOnStage: true) == false)
        #expect(
            StageActivationClassifier.shouldSummonOnDeferredRecheck(
                gateState: .idle, isGeminiFrontmost: false, isGeminiParkedOnStage: true) == false)
        #expect(
            StageActivationClassifier.shouldSummonOnDeferredRecheck(
                gateState: .idle, isGeminiFrontmost: true, isGeminiParkedOnStage: false) == false)
        #expect(
            StageActivationClassifier.shouldSummonOnDeferredRecheck(
                gateState: .idle, isGeminiFrontmost: true, isGeminiParkedOnStage: true) == true)

        let dockPassthrough = StageActivationClassifier.classify(
            gateState: .active,
            secondsSinceLastLeftClick: 0.08,
            cursorLocation: StagePoint(x: 960, y: 1050),
            mainFrame: mainFrame,
            mainVisibleFrame: visibleMain
        )
        #expect(
            dockPassthrough
                == .summonImmediately(source: "human_passthrough_dock", recordHumanSummon: true))

        let bannerPassthrough = StageActivationClassifier.classify(
            gateState: .tailDebounce,
            secondsSinceLastLeftClick: 0.12,
            cursorLocation: StagePoint(x: 1780, y: 60),
            mainFrame: mainFrame,
            mainVisibleFrame: visibleMain
        )
        #expect(
            bannerPassthrough
                == .summonImmediately(source: "human_passthrough_dock", recordHumanSummon: true))

        // End-to-end 349ms vs 351ms tail window boundary with in-process `StageAutomationState`.
        let gate = StageAutomationState()
        gate.begin(nowMs: 50_000)
        gate.end(nowMs: 50_100)

        let stateAt349 = gate.probeState(nowMs: 50_449, tailDebounceMs: 350)
        #expect(stateAt349 == .tailDebounce)
        #expect(
            StageActivationClassifier.classify(
                gateState: stateAt349,
                secondsSinceLastLeftClick: 1.2,
                cursorLocation: StagePoint(x: 600, y: 400),
                mainFrame: mainFrame,
                mainVisibleFrame: visibleMain
            ) == .ignoreAndScheduleRecheck(afterMilliseconds: 150)
        )

        let stateAt351 = gate.probeState(nowMs: 50_451, tailDebounceMs: 350)
        #expect(stateAt351 == .idle)
        #expect(
            StageActivationClassifier.classify(
                gateState: stateAt351,
                secondsSinceLastLeftClick: 1.2,
                cursorLocation: StagePoint(x: 600, y: 400),
                mainFrame: mainFrame,
                mainVisibleFrame: visibleMain
            ) == .summonImmediately(source: "human_activate", recordHumanSummon: false)
        )
    }

    @Test(
        "Stage 2.0 five-state machine: side-by-side >=40% skip, frontmost anti-steal, releaseRecallHold, clamped summon memory, and sleep-wake rescue"
    )
    func virtualStageManagerFiveStatesSideBySideAntiStealReleaseHoldSummonAndWakeRescue() async throws {
        let tempDir = URL(
            fileURLWithPath: "/tmp/gdd-stage2-\(UUID().uuidString.prefix(8))", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let prefsStore = StageWindowPrefsStore(stateDir: tempDir)

        let preferredMainFrame = StageRect(x: 180, y: 96, width: 1280, height: 820)
        let harness = MockStageHarness(
            displays: [makePrimaryMacBookDisplay()],
            mainID: 1,
            windowFrame: preferredMainFrame
        )
        harness.state.withLock {
            $0.visibleMainFrame = StageRect(x: 0, y: 38, width: 1920, height: 972)
        }
        let manager = VirtualStageManager(
            displayController: harness,
            windowPositioner: harness,
            prefsStore: prefsStore,
            moveVerifyDelayNanoseconds: 0,
            topologySettleDelayNanoseconds: 0,
            daemonPID: 8888
        )
        let daemon = try makeTestDaemon(stateDir: tempDir, manager: manager)

        let initSnap = await manager.statusSnapshot()
        #expect(initSnap.windowState == .backgroundMain)

        harness.state.withLock { $0.isFrontmost = true }
        let antiStealResp = await manager.parkGeminiWindow(respectRecallHold: true)
        #expect(antiStealResp.ok == true)
        #expect(antiStealResp.status?.isGeminiParked == false)
        #expect(antiStealResp.status?.windowState == .foregroundMain)
        #expect(antiStealResp.status?.lastMainScreenFrame == preferredMainFrame)
        #expect(prefsStore.loadLastMainScreenFrame() == preferredMainFrame)
        #expect(harness.state.withLock { $0.setOriginCallCount } == 0)

        harness.state.withLock { $0.isFrontmost = false }
        let parkedResp = await manager.parkGeminiWindow(respectRecallHold: true)
        #expect(parkedResp.ok == true)
        #expect(parkedResp.status?.isGeminiParked == true)
        #expect(parkedResp.status?.windowState == .cloakedOnStage)
        #expect(prefsStore.loadLastMainScreenFrame() == preferredMainFrame)

        let recallResp = await manager.recallGeminiWindow(reason: "needs_approval")
        #expect(recallResp.ok == true)
        #expect(recallResp.status?.windowState == .pinnedForHuman)
        #expect(recallResp.status?.recallHoldReason == "needs_approval")
        #expect(recallResp.status?.geminiWindowFrame == preferredMainFrame)

        let movesBeforeRelease = harness.state.withLock { $0.setOriginCallCount }
        let mismatchRelease = try await sendOverUnixSocketPair(
            .releaseHold(reason: "setup"), to: daemon)
        #expect(mismatchRelease.ok == true)
        #expect(mismatchRelease.status?.recallHoldReason == "needs_approval")
        #expect(mismatchRelease.status?.windowState == .pinnedForHuman)

        let matchedRelease = try await sendOverUnixSocketPair(
            .releaseHold(reason: "needs_approval"), to: daemon)
        #expect(matchedRelease.ok == true)
        #expect(matchedRelease.status?.recallHoldReason == nil)
        #expect(matchedRelease.status?.windowState == .backgroundMain)
        #expect(matchedRelease.status?.isGeminiParked == false)
        #expect(harness.state.withLock { $0.setOriginCallCount } == movesBeforeRelease)

        let repark = await manager.parkGeminiWindow(respectRecallHold: false)
        #expect(repark.status?.windowState == .cloakedOnStage)

        harness.state.withLock { s in
            s.displays[0].frame = StageRect(x: 0, y: 0, width: 1280, height: 800)
            s.visibleMainFrame = StageRect(x: 0, y: 38, width: 1280, height: 700)
            s.isFrontmost = false
        }
        let summonResp = try await sendOverUnixSocketPair(
            .summon(source: "human_passthrough_dock"), to: daemon)
        #expect(summonResp.ok == true)
        #expect(summonResp.status?.windowState == .foregroundMain)
        #expect(summonResp.status?.recallHoldReason == nil)
        #expect(
            summonResp.status?.geminiWindowFrame == StageRect(x: 0, y: 38, width: 1280, height: 700))
        #expect(harness.state.withLock { $0.setSizeCallCount } >= 1)
        #expect(harness.state.withLock { $0.revealAndRaiseCallCount } >= 1)
        #expect(harness.state.withLock { $0.isFrontmost } == true)

        await manager.noteGeminiDeactivated()
        harness.state.withLock { $0.isFrontmost = false }
        #expect(await manager.statusSnapshot().windowState == .backgroundMain)

        harness.state.withLock { s in
            s.displays[0].frame = StageRect(x: 0, y: 0, width: 1920, height: 1080)
            s.visibleMainFrame = StageRect(x: 0, y: 38, width: 1920, height: 972)
        }
        let parkedBeforeSleep = await manager.parkGeminiWindow(respectRecallHold: false)
        #expect(parkedBeforeSleep.status?.isGeminiParked == true)
        let stageIDBeforeSleep = try #require(parkedBeforeSleep.status?.stageDisplay?.id)

        harness.state.withLock { s in
            s.displays.removeAll { $0.id == stageIDBeforeSleep }
            s.activeTokens.removeAll()
        }
        let wakeResp = await manager.reconcileTopologyAfterSystemEvent(reason: "system_wake")
        #expect(wakeResp.ok == true)
        #expect(wakeResp.status?.stageDisplay == nil)
        #expect(wakeResp.status?.geminiWindowFrame == preferredMainFrame)
        #expect(wakeResp.status?.windowState == .backgroundMain)

        let reparked = await manager.parkGeminiWindow(respectRecallHold: false)
        #expect(reparked.ok == true)
        #expect(
            reparked.status?.stageDisplay?.frame == StageRect(x: 1920, y: 108, width: 1360, height: 864))

        let hotpluggedRightDell = DisplayInfo(
            id: 77,
            frame: StageRect(x: 1920, y: 200, width: 2560, height: 1440),
            isMain: false,
            isBuiltin: false,
            vendorNumber: 0x10AC,
            name: "DELL U2723QE"
        )
        harness.state.withLock { $0.displays.append(hotpluggedRightDell) }
        let hotplugResp = await manager.reconcileTopologyAfterSystemEvent(
            reason: "screen_parameters_changed")
        #expect(hotplugResp.ok == true)
        let relocatedStage = try #require(hotplugResp.status?.stageDisplay)
        #expect(relocatedStage.frame == StageRect(x: 4480, y: 472, width: 1360, height: 896))
        #expect(relocatedStage.frame.intersects(hotpluggedRightDell.frame) == false)
        #expect(hotplugResp.status?.isGeminiParked == true)
        #expect(hotplugResp.status?.windowState == .cloakedOnStage)
    }

    @Test(
        "FocusGuard human passthrough summon beacon yields foreground to human when summonMs >= capturedAtMs and restores normally on older beacon"
    )
    func focusGuardHumanPassthroughSummonYieldVsStaleBeaconRestore() async {
        struct SummonSim {
            var frontmost: FocusGuard.AppIdentity?
            var summonMs: Int64? = nil
            var hideCalls: Int = 0
            var restoredFrontPIDs: [pid_t] = []
            var raisedPIDs: [pid_t] = []
        }

        let userApp = FocusGuard.AppIdentity(pid: 4242, bundleIdentifier: "com.google.antigravity")
        let geminiApp = FocusGuard.AppIdentity(
            pid: 9999, bundleIdentifier: AXClient.geminiBundleIdentifier)
        let sim = OSAllocatedUnfairLock<SummonSim>(
            initialState: SummonSim(
                frontmost: geminiApp,
                summonMs: 50_000
            )
        )

        let hooks = FocusGuard.RuntimeHooks(
            frontmostApp: { sim.withLock { $0.frontmost } },
            captureFocusedWindow: { _ in nil },
            isGeminiHidden: { _ in false },
            hideGemini: { _ in sim.withLock { $0.hideCalls += 1 } },
            restorePreviousApp: { pid, _, restoreFront, raiseWin in
                sim.withLock { s in
                    if restoreFront { s.restoredFrontPIDs.append(pid) }
                    if raiseWin { s.raisedPIDs.append(pid) }
                }
            },
            geminiPIDOverride: { 9999 },
            latestHumanSummonMs: { sim.withLock { $0.summonMs } }
        )

        let snapAt50000 = FocusSnapshot(
            previousAppPID: 4242,
            previousBundleIdentifier: userApp.bundleIdentifier,
            previousWindow: nil,
            geminiWasHidden: true,
            capturedAtMs: 50_000
        )

        await FocusGuard.$testHooks.withValue(hooks) {
            await FocusGuard.restoreIfStolenAsync(
                snapAt50000,
                geminiApp: nil,
                rehideIfWasHidden: true,
                verifyDelayNanoseconds: 5_000_000
            )
            #expect(sim.withLock { $0.restoredFrontPIDs.isEmpty } == true)
            #expect(sim.withLock { $0.raisedPIDs.isEmpty } == true)
            #expect(sim.withLock { $0.hideCalls } == 0)

            sim.withLock { $0.summonMs = 50_180 }
            await FocusGuard.restoreIfStolenAsync(
                snapAt50000,
                geminiApp: nil,
                rehideIfWasHidden: true,
                verifyDelayNanoseconds: 5_000_000
            )
            #expect(sim.withLock { $0.restoredFrontPIDs.isEmpty } == true)
            #expect(sim.withLock { $0.raisedPIDs.isEmpty } == true)
            #expect(sim.withLock { $0.hideCalls } == 0)

            sim.withLock { $0.summonMs = 49_999 }
            await FocusGuard.restoreIfStolenAsync(
                snapAt50000,
                geminiApp: nil,
                rehideIfWasHidden: true,
                verifyDelayNanoseconds: 0
            )
            #expect(sim.withLock { $0.restoredFrontPIDs } == [4242])
            #expect(sim.withLock { $0.raisedPIDs } == [4242])
            #expect(sim.withLock { $0.hideCalls } == 1)
        }
    }

    @Test("VirtualStageManager + GeminiDriver preserve park & approval hold semantics")
    func geminiDriverParkAndApprovalHoldLinkage() async throws {
        let geminiRect = StageRect(x: 660, y: 100, width: 1000, height: 800)

        let harness = MockStageHarness(
            displays: [makePrimaryMacBookDisplay()],
            mainID: 1,
            windowFrame: geminiRect
        )
        let manager = VirtualStageManager(
            displayController: harness,
            windowPositioner: harness,
            moveVerifyDelayNanoseconds: 0,
            topologySettleDelayNanoseconds: 0,
            daemonPID: 9191
        )
        _ = await manager.ensureStage()

        let driver = GeminiDriver(
            displayController: harness,
            windowPositioner: harness,
            stageController: manager
        )
        await driver.parkWindowOnStageIfEnabled()
        let snapParked = await manager.statusSnapshot()
        #expect(snapParked.isGeminiParked == true)
        #expect(snapParked.windowState == .cloakedOnStage)

        _ = await manager.recallGeminiWindow(reason: "needs_approval")
        #expect(await manager.statusSnapshot().recallHoldReason == "needs_approval")
        #expect(await driver.hasRecallHold() == true)
        await driver.releaseRecallHold(reason: "needs_approval")
        let afterRelease = await manager.statusSnapshot()
        #expect(afterRelease.recallHoldReason == nil)
        #expect(afterRelease.windowState == .backgroundMain)
    }

    @Test(
        "GeminiDriver foreground user activity detection honors HID idle threshold, unsent composer draft, and automation critical section"
    )
    func geminiDriverIsUserActivelyUsingGeminiForegroundSemantics() async {
        struct ForegroundActivitySim {
            var hidIdleSeconds: Double = 1.5
            var hasDraft: Bool = false
            var ipcCalls: Int = 0
        }

        struct CountingStageController: StageControlling {
            let sim: OSAllocatedUnfairLock<ForegroundActivitySim>
            func handle(_ directive: StageDirective) async -> StageOutcome {
                _ = directive
                sim.withLock { $0.ipcCalls += 1 }
                return StageOutcome(ok: false, status: nil)
            }
            func statusSnapshot(daemonRunning: Bool) async -> StageStatusSnapshot {
                StageStatusSnapshot(
                    daemonRunning: daemonRunning, virtualDisplayAvailable: false, activeMode: .keepBehind,
                    isHeadless: false)
            }
        }

        let sim = OSAllocatedUnfairLock<ForegroundActivitySim>(initialState: ForegroundActivitySim())
        let harness = MockStageHarness(
            displays: [makePrimaryMacBookDisplay()],
            mainID: 1,
            windowFrame: StageRect(x: 100, y: 80, width: 1280, height: 800)
        )
        harness.state.withLock { $0.isFrontmost = true }

        let driver = GeminiDriver(
            displayController: harness,
            windowPositioner: harness,
            stageController: CountingStageController(sim: sim)
        )
        let probeActivity: @Sendable () async -> Bool = {
            await driver.evaluateForegroundUserActivity(
                hidIdleSeconds: sim.withLock { $0.hidIdleSeconds }
            ) {
                sim.withLock { $0.hasDraft }
            }
        }

        #expect(await probeActivity() == true)

        sim.withLock {
            $0.hidIdleSeconds = 35.0
            $0.hasDraft = true
        }
        #expect(await probeActivity() == true)

        sim.withLock { $0.hasDraft = false }
        #expect(await probeActivity() == false)

        harness.state.withLock { $0.isFrontmost = false }
        sim.withLock {
            $0.hidIdleSeconds = 0.2
            $0.hasDraft = true
        }
        #expect(await probeActivity() == false)
        await driver.parkWindowOnStageIfEnabled()
        #expect(sim.withLock { $0.ipcCalls } == 1)

        #expect(
            GeminiSelectors.hasUnsentComposerDraft(
                AXNode(role: "AXTextArea", description: "Ask Gemini", value: "")) == false)
        #expect(
            GeminiSelectors.hasUnsentComposerDraft(
                AXNode(role: "AXTextArea", description: "Ask Gemini", value: "Ask Gemini")) == false)
        #expect(
            GeminiSelectors.hasUnsentComposerDraft(
                AXNode(role: "AXTextArea", description: "问问 Gemini", value: "   \n ")) == false)
        #expect(
            GeminiSelectors.hasUnsentComposerDraft(
                AXNode(role: "AXTextArea", description: "Ask Gemini", value: "帮我检查这段并发逻辑")) == true)

        let injectedState = StageAutomationState()
        let gatedDriver = GeminiDriver(
            displayController: harness,
            windowPositioner: harness,
            automationState: injectedState
        )
        #expect(injectedState.probeState() == .idle)
        await gatedDriver.withAutomationCriticalSection {
            #expect(injectedState.probeState() == .active)
        }
        #expect(injectedState.probeState() == .tailDebounce)
    }

    @Test(
        "StageEventMonitor summons window recreated on virtual stage while frontmost and runs 3-step deferred Cmd+Tab ladder"
    )
    @MainActor
    func stageEventMonitorWindowCreatedOnStageAndThreeStepDeferredLadder() async throws {
        let mainDisplay = makePrimaryMacBookDisplay()
        let rememberedFrame = StageRect(x: 160, y: 90, width: 1280, height: 800)
        let harness = MockStageHarness(
            displays: [mainDisplay],
            mainID: 1,
            windowFrame: rememberedFrame
        )
        harness.state.withLock {
            $0.visibleMainFrame = StageRect(x: 0, y: 38, width: 1920, height: 972)
        }

        let gate = StageAutomationState()
        let manager = VirtualStageManager(
            displayController: harness,
            windowPositioner: harness,
            moveVerifyDelayNanoseconds: 0,
            topologySettleDelayNanoseconds: 0,
            daemonPID: 5151
        )
        _ = await manager.parkGeminiWindow()
        #expect(await manager.statusSnapshot().isGeminiParked == true)

        let monitor = StageEventMonitor(
            manager: manager,
            automationState: gate,
            displayController: harness,
            windowPositioner: harness,
            deferredRecheckScheduleMilliseconds: [20, 40, 60]
        )
        defer { monitor.stop() }

        harness.state.withLock { $0.isFrontmost = true }
        monitor.handleAXNotification(kAXWindowCreatedNotification)
        for _ in 0..<25 {
            if await manager.statusSnapshot().isGeminiParked == false { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let summonedNewWin = await manager.statusSnapshot()
        #expect(summonedNewWin.isGeminiParked == false)
        #expect(summonedNewWin.windowState == .foregroundMain)
        #expect(summonedNewWin.geminiWindowFrame == rememberedFrame)

        harness.state.withLock { $0.isFrontmost = false }
        _ = await manager.parkGeminiWindow()
        #expect(await manager.statusSnapshot().isGeminiParked == true)
        harness.state.withLock { $0.isFrontmost = true }
        monitor.handleAXNotification(kAXMainWindowChangedNotification)
        for _ in 0..<25 {
            if await manager.statusSnapshot().isGeminiParked == false { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        #expect(await manager.statusSnapshot().isGeminiParked == false)

        harness.state.withLock { $0.isFrontmost = false }
        _ = await manager.parkGeminiWindow()
        #expect(await manager.statusSnapshot().isGeminiParked == true)

        gate.begin()
        harness.state.withLock { $0.isFrontmost = true }
        monitor.evaluateGeminiActivation(
            secondsSinceLastLeftClickOverride: 2.0,
            cursorLocationOverride: StagePoint(x: 700, y: 500)
        )

        try await Task.sleep(nanoseconds: 28_000_000)
        #expect(await manager.statusSnapshot().isGeminiParked == true)
        gate.end(nowMs: StageAutomationState.currentEpochMs() - 1_000)

        for _ in 0..<30 {
            if await manager.statusSnapshot().isGeminiParked == false { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let ladderSummoned = await manager.statusSnapshot()
        #expect(ladderSummoned.isGeminiParked == false)
        #expect(ladderSummoned.windowState == .foregroundMain)

    }

    @Test(
        "Wave 1 & GDDDaemon P0/P1 regressions: background screen-name cache, rescue-before-destroy on reconfigure/reconcile error, placeholder rollback, frontmost-on-stage state, concurrent RPC non-blocking, in-flight drain, and lock verification"
    )
    @MainActor
    func wave1ScreenNameCacheRescueBeforeDestroyPlaceholderRollbackConcurrentIPCAndStopVerify()
        async throws
    {
        let tempDir = URL(
            fileURLWithPath: "/tmp/gdd-wave1-reg-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // 1. [P0] Background thread `LiveSystemDisplayController.currentScreenNamesByID()` reads main-thread cached names.
        LiveSystemDisplayController.seedCachedScreenNamesForTesting([777: "BetterDisplay Virtual"])
        let bgNames = await Task.detached { LiveSystemDisplayController.currentScreenNamesByID() }.value
        #expect(bgNames[777] == "BetterDisplay Virtual")
        let vendorZeroNamed = DisplayInfo(
            id: 777,
            frame: StageRect(x: 0, y: 0, width: 1920, height: 1080),
            isMain: true,
            isBuiltin: false,
            vendorNumber: 0,
            modelNumber: 0,
            name: bgNames[777]
        )
        #expect(vendorZeroNamed.role == .externalVirtualViewer)
        #expect(StageTopologyPlanner.isInactiveOrDummyDisplay(vendorZeroNamed) == false)
        #expect(StageTopologyPlanner.isHeadlessEnvironment(displays: [vendorZeroNamed]) == false)

        // 2. [P0] `ensureStage` reconfigure failure & `reconcileTopologyAfterSystemEvent` relocation failure rescue BEFORE `destroyVirtualDisplay`!
        let mainDisp = makePrimaryMacBookDisplay()
        let rescueHarness = MockStageHarness(
            displays: [mainDisp],
            mainID: 1,
            windowFrame: StageRect(x: 120, y: 90, width: 1200, height: 780)
        )
        let rescueMgr = VirtualStageManager(
            displayController: rescueHarness,
            windowPositioner: rescueHarness,
            moveVerifyDelayNanoseconds: 0,
            topologySettleDelayNanoseconds: 0,
            daemonPID: 6161
        )
        let parked1 = await rescueMgr.parkGeminiWindow()
        #expect(parked1.ok == true && parked1.status?.isGeminiParked == true)
        let stageID1 = try #require(parked1.status?.stageDisplay?.id)

        rescueHarness.state.withLock {
            $0.eventLog.removeAll()
            $0.failNextReconfigure = true
            $0.virtualDisplayAvailable = false
        }
        let reconfigFail = await rescueMgr.ensureStage(
            requestedWindowSize: StageSize(width: 1700, height: 960))
        #expect(reconfigFail.ok == false)
        #expect(reconfigFail.status?.activeMode == .keepBehind)
        let log1 = rescueHarness.state.withLock { $0.eventLog }
        let rescueMoveIdx1 = try #require(log1.firstIndex(where: { $0.hasPrefix("setWindowOrigin(") }))
        let destroyIdx1 = try #require(log1.firstIndex(of: "destroyVirtualDisplay(\(stageID1))"))
        #expect(rescueMoveIdx1 < destroyIdx1)
        #expect(
            mainDisp.frame.contains(try #require(rescueHarness.readGeminiWindowFrame()).center) == true)

        rescueHarness.state.withLock { $0.virtualDisplayAvailable = true }
        let parked2 = await rescueMgr.parkGeminiWindow()
        #expect(parked2.ok == true && parked2.status?.isGeminiParked == true)
        let stageID2 = try #require(parked2.status?.stageDisplay?.id)
        let overlappingMonitor = DisplayInfo(
            id: 88,
            frame: StageRect(x: 1920, y: 900, width: 2560, height: 1440),
            isMain: false,
            isBuiltin: false,
            vendorNumber: 0x10AC,
            name: "DELL Overlap"
        )
        rescueHarness.state.withLock {
            $0.displays.append(overlappingMonitor)
            $0.eventLog.removeAll()
            $0.failNextConfigureOrigins = true
        }
        let reconcileResp = await rescueMgr.reconcileTopologyAfterSystemEvent(
            reason: "screen_parameters_changed")
        #expect(reconcileResp.ok == true)
        #expect(reconcileResp.message?.contains("destroyed_unrelocatable_stage") == true)
        #expect(reconcileResp.status?.activeMode == .keepBehind)
        #expect(
            reconcileResp.status?.degradedReason
                == StageFallbackReason.displayConfigurationFailed.rawValue)
        let log2 = rescueHarness.state.withLock { $0.eventLog }
        let rescueMoveIdx2 = try #require(log2.firstIndex(where: { $0.hasPrefix("setWindowOrigin(") }))
        let destroyIdx2 = try #require(log2.firstIndex(of: "destroyVirtualDisplay(\(stageID2))"))
        #expect(rescueMoveIdx2 < destroyIdx2)
        #expect(
            mainDisp.frame.contains(try #require(rescueHarness.readGeminiWindowFrame()).center) == true)

        // 3. [P1] Headless placeholder origin rollback + `parkGeminiWindow` frontmost-on-stage preserving `.cloakedOnStage`.
        let dummyPlaceholder = DisplayInfo(
            id: 90,
            frame: StageRect(x: 320, y: 240, width: 1024, height: 768),
            isMain: true,
            isBuiltin: false,
            vendorNumber: 0,
            modelNumber: 0,
            name: nil
        )
        let placeholderHarness = MockStageHarness(
            displays: [dummyPlaceholder],
            mainID: 90,
            windowFrame: StageRect(x: 340, y: 260, width: 900, height: 640),
            usurpation: .persistentUsurpation
        )
        let placeholderMgr = VirtualStageManager(
            displayController: placeholderHarness,
            windowPositioner: placeholderHarness,
            moveVerifyDelayNanoseconds: 0,
            topologySettleDelayNanoseconds: 0,
            maxMainDisplayCorrections: 1
        )
        let rbResp = await placeholderMgr.ensureStage()
        #expect(rbResp.ok == false)
        let restoredPlaceholder = try #require(
            placeholderHarness.onlineDisplays().first { $0.id == 90 })
        #expect(restoredPlaceholder.frame.origin == StagePoint(x: 320, y: 240))

        rescueHarness.state.withLock { $0.displays.removeAll { $0.id == 88 } }
        let parked3 = await rescueMgr.parkGeminiWindow()
        #expect(parked3.status?.windowState == .cloakedOnStage)
        rescueHarness.state.withLock { $0.isFrontmost = true }
        let frontmostOnStage = await rescueMgr.parkGeminiWindow(respectRecallHold: true)
        #expect(frontmostOnStage.status?.windowState == .cloakedOnStage)
        rescueHarness.state.withLock { $0.isFrontmost = false }

        // 4. [P1] `StageEventMonitor` `deinit` without `stop()` cleans up safely without crashing or leaking.
        do {
            let ephemeralMonitor = StageEventMonitor(
                manager: rescueMgr,
                automationState: StageAutomationState(),
                displayController: rescueHarness,
                windowPositioner: rescueHarness
            )
            ephemeralMonitor.start()
        }

        // 5. [P1] `GDDDaemon` concurrent client connections: a stalled half-open socket MUST NOT head-of-line block a concurrent `.status` RPC!
        let daemon = try makeTestDaemon(stateDir: tempDir, manager: rescueMgr)
        var stalledPair: [Int32] = [-1, -1]
        #expect(Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &stalledPair) == 0)
        let stalledClientFD = stalledPair[0]
        let stalledServerFD = stalledPair[1]
        let slowConnTask = Task.detached {
            await daemon.handleClientConnection(clientFD: stalledServerFD)
        }
        try await Task.sleep(nanoseconds: 15_000_000)

        let fastStartNs = DispatchTime.now().uptimeNanoseconds
        let fastStatus = try await sendOverUnixSocketPair(.status, to: daemon)
        let fastElapsedMs = Double(DispatchTime.now().uptimeNanoseconds - fastStartNs) / 1_000_000.0
        #expect(fastStatus.ok == true)
        #expect(fastElapsedMs < 200.0)
        _ = Darwin.close(stalledClientFD)
        await slowConnTask.value

        // 6. [P0-4] Single-engine `GDDEngine` background keeper tick + `waitForInFlightDrain` clean drain semantics.
        let keeperResult = await daemon.engine.tickBackgroundKeeper()
        #expect(keeperResult.harvestedIds.isEmpty == true)
        #expect(await daemon.engine.waitForInFlightDrain(timeoutNanoseconds: 100_000_000) == true)

        // 7. [P0/P1] `DaemonClient.buildBootstrapDaemonArguments` isolation & `GDDDaemon.isLockHeld` symlink/flock verification.
        let customArgs = DaemonClient.buildBootstrapDaemonArguments(
            stateDir: tempDir, socketPath: tempDir.appendingPathComponent("custom.sock").path)
        #expect(customArgs.contains("--state-dir"))
        #expect(customArgs.contains("--socket"))

        let realLockTarget = tempDir.appendingPathComponent("target.lock")
        let symlinkLock = tempDir.appendingPathComponent("symlink.lock")
        try Data().write(to: realLockTarget)
        try FileManager.default.createSymbolicLink(at: symlinkLock, withDestinationURL: realLockTarget)
        let symlinkDaemon = try makeTestDaemon(
            stateDir: tempDir, lockPath: symlinkLock.path, manager: rescueMgr)
        #expect(throws: GDDDaemonError.self) {
            try symlinkDaemon.acquireSingleInstanceLock()
        }

        let heldLockPath = tempDir.appendingPathComponent("held.lock").path
        let heldFD = Darwin.open(heldLockPath, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        #expect(heldFD >= 0)
        defer {
            _ = testPosixFlock(heldFD, LOCK_UN)
            _ = Darwin.close(heldFD)
        }
        #expect(testPosixFlock(heldFD, LOCK_EX | LOCK_NB) == 0)
        let contenderDaemon = try makeTestDaemon(
            stateDir: tempDir, lockPath: heldLockPath, manager: rescueMgr)
        #expect(throws: GDDDaemonError.self) {
            try contenderDaemon.acquireSingleInstanceLock()
        }

        _ = testPosixFlock(heldFD, LOCK_UN)
        try contenderDaemon.acquireSingleInstanceLock()
        contenderDaemon.cleanupDescriptors()
    }

    @Test(
        "GDDDaemon autoEnsureOnStart activates virtual stage and parks background Gemini window automatically on boot"
    )
    func testDaemonAutoEnsureOnStartActivatesStage() async throws {
        let tempDir = URL(
            fileURLWithPath: "/tmp/gdd-ae-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let main = DisplayInfo(
            id: 1,
            frame: StageRect(x: 0, y: 0, width: 1920, height: 1080),
            isMain: true,
            isBuiltin: false,
            vendorNumber: 0x0610,
            modelNumber: 1,
            serialNumber: 1,
            name: "Studio Display"
        )
        let harness = MockStageHarness(
            displays: [main],
            mainID: 1,
            windowFrame: StageRect(x: 100, y: 120, width: 1200, height: 800)
        )
        let mgr = VirtualStageManager(
            displayController: harness,
            windowPositioner: harness,
            prefsStore: StageWindowPrefsStore(stateDir: tempDir),
            moveVerifyDelayNanoseconds: 0,
            topologySettleDelayNanoseconds: 0
        )
        let sockPath = tempDir.appendingPathComponent("gdd.sock").path
        let lockPath = tempDir.appendingPathComponent("gdd.lock").path
        let daemon = try makeTestDaemon(
            stateDir: tempDir,
            socketPath: sockPath,
            lockPath: lockPath,
            manager: mgr,
            autoEnsureOnStart: true
        )
        #expect(daemon.autoEnsureOnStart == true)

        if isFilesystemUnixBindAllowed(in: tempDir) {
            let runTask = Task { try await daemon.run(installSignalHandlers: false) }
            defer {
                daemon.requestStop()
                runTask.cancel()
            }

            let client = DaemonClient(
                stateDir: tempDir, socketPath: sockPath, timeoutMilliseconds: 500,
                enableAutoBootstrap: false)
            var activated = false
            for _ in 0..<40 {
                if let r = try? await client.stage(.status),
                    r.status?.activeMode == .virtualStage,
                    r.status?.isGeminiParked == true
                {
                    activated = true
                    break
                }
                try await Task.sleep(nanoseconds: 25_000_000)
            }
            #expect(activated == true)

            _ = try? await client.call(DaemonRPCRequest(method: .shutdown, identity: .resolved()))
            try await runTask.value
        } else {
            try daemon.acquireSingleInstanceLock()
            defer { daemon.cleanupDescriptors() }

            let ensureResp = try await sendOverUnixSocketPair(.ensure(), to: daemon)
            #expect(ensureResp.ok == true)
            let parkResp = try await sendOverUnixSocketPair(.park(respectRecallHold: true), to: daemon)
            #expect(parkResp.ok == true)
            #expect(parkResp.status?.activeMode == .virtualStage)
            #expect(parkResp.status?.isGeminiParked == true)
            let stopResp = try await sendOverUnixSocketPair(.stop, to: daemon)
            #expect(stopResp.ok == true)
        }
    }

    @Test(
        "x=1498 half-hanging window never short-circuits parkGeminiWindow, statusSnapshot reports isGeminiParked=false, and retry loop clamps inside 24px safe inset"
    )
    func halfHanging1498WindowNeverShortCircuitsAndRetriesIntoSafeInset() async throws {
        let prefsDir = URL(
            fileURLWithPath: "/tmp/gdd-1498-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: prefsDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: prefsDir) }
        let cornerPrefs = StageUserPrefsStore(stateDir: prefsDir)
        _ = cornerPrefs.update { $0.edge = .corner }

        let mainDisp = makePrimaryMacBookDisplay()
        let halfHangingFrame = StageRect(x: 1498, y: 1154, width: 1286, height: 752)
        let harness = MockStageHarness(
            displays: [mainDisp],
            mainID: 1,
            windowFrame: halfHangingFrame
        )
        let manager = VirtualStageManager(
            displayController: harness,
            windowPositioner: harness,
            stagePrefsStore: cornerPrefs,
            moveVerifyDelayNanoseconds: 0,
            topologySettleDelayNanoseconds: 0,
            maxWindowMoveAttempts: 3,
            daemonPID: 7373
        )

        let ensureResp = await manager.ensureStage(requestedWindowSize: halfHangingFrame.size)
        #expect(ensureResp.ok == true)
        #expect(ensureResp.status?.isGeminiParked == false)
        let stageFrame = try #require(ensureResp.status?.stageDisplay?.frame)

        let parkResp = await manager.parkGeminiWindow()
        #expect(parkResp.ok == true)
        #expect(parkResp.message != "Gemini.app window is already parked on virtual stage.")
        #expect(harness.state.withLock { $0.setOriginCallCount } == 1)
        let parkedFrame = try #require(harness.readGeminiWindowFrame())
        #expect(
            StageTopologyPlanner.isWindowFullyContained(
                parkedFrame,
                within: stageFrame,
                inset: StageTopologyPlanner.safeWindowInset
            ) == true
        )
        #expect(await manager.statusSnapshot().isGeminiParked == true)

        let alreadyParkedResp = await manager.parkGeminiWindow()
        #expect(alreadyParkedResp.ok == true)
        #expect(alreadyParkedResp.message == "Gemini.app window is already parked on virtual stage.")
        #expect(harness.state.withLock { $0.setOriginCallCount } == 1)

        let firstClampHarness = MockStageHarness(
            displays: [mainDisp],
            mainID: 1,
            windowFrame: StageRect(x: 140, y: 90, width: 1286, height: 752),
            moveBehavior: .clampFirstMoveTo(StagePoint(x: 1498, y: 1154))
        )
        let retryManager = VirtualStageManager(
            displayController: firstClampHarness,
            windowPositioner: firstClampHarness,
            stagePrefsStore: cornerPrefs,
            moveVerifyDelayNanoseconds: 0,
            topologySettleDelayNanoseconds: 0,
            maxWindowMoveAttempts: 3,
            daemonPID: 7374
        )
        let retryPark = await retryManager.parkGeminiWindow()
        #expect(retryPark.ok == true)
        #expect(retryPark.status?.isGeminiParked == true)
        #expect(firstClampHarness.state.withLock { $0.setOriginCallCount } == 2)
        let retryStageFrame = try #require(retryPark.status?.stageDisplay?.frame)
        let retryFinalFrame = try #require(firstClampHarness.readGeminiWindowFrame())
        #expect(
            StageTopologyPlanner.isWindowFullyContained(
                retryFinalFrame,
                within: retryStageFrame,
                inset: StageTopologyPlanner.safeWindowInset
            ) == true
        )

        let stageID = try #require(retryPark.status?.stageDisplay?.id)
        firstClampHarness.state.withLock {
            $0.displays.removeAll { $0.id == stageID }
            $0.moveBehavior = .immediateSuccess
            $0.windowFrame = halfHangingFrame
            $0.setOriginCallCount = 0
        }
        let offlineDriver = GeminiDriver(
            displayController: firstClampHarness,
            windowPositioner: firstClampHarness,
            stageController: nil
        )
        await offlineDriver.rescueWindowIfOffscreen()
        #expect(firstClampHarness.state.withLock { $0.setOriginCallCount } == 1)
        let rescued = try #require(firstClampHarness.readGeminiWindowFrame())
        #expect(
            StageTopologyPlanner.isWindowFullyContained(rescued, within: mainDisp.frame, inset: 0.0)
                == true)
    }

    @Test(
        "StageEventMonitor Cursor Electronic Fence auto-syncs with VirtualStageManager, warps corner crossings to (1919, 1079), honors 12ms debounce & reused/env bypass, and cleans up on stop/deinit"
    )
    @MainActor
    func stageEventMonitorCursorElectronicFenceLifecycleWarpDebounceAndTeardown() async throws {
        struct FenceSim {
            var cursor = StagePoint(x: 960, y: 540)
            var nowNs: UInt64 = 100_000_000
            var env: [String: String] = [:]
            var warpedPoints: [StagePoint] = []
        }

        let sim = OSAllocatedUnfairLock<FenceSim>(initialState: FenceSim())
        let mainDisplay = makePrimaryMacBookDisplay()
        let harness = MockStageHarness(
            displays: [mainDisplay],
            mainID: 1,
            windowFrame: StageRect(x: 120, y: 90, width: 1286, height: 820)
        )
        let manager = VirtualStageManager(
            displayController: harness,
            windowPositioner: harness,
            moveVerifyDelayNanoseconds: 0,
            topologySettleDelayNanoseconds: 0,
            daemonPID: 8282
        )
        let gate = StageAutomationState()
        let monitor = StageEventMonitor(
            manager: manager,
            automationState: gate,
            displayController: harness,
            windowPositioner: harness,
            cursorLocationProvider: { sim.withLock { $0.cursor } },
            cursorWarpHandler: { pt in sim.withLock { $0.warpedPoints.append(pt) } },
            uptimeNanosecondsProvider: { sim.withLock { $0.nowNs } },
            cursorFenceDebounceNanoseconds: 12_000_000
        )
        monitor.start()
        #expect(manager.cursorFenceObserverCountForTesting == 1)

        #expect(monitor.cachedCursorFenceGeometryForTesting == nil)
        sim.withLock { $0.cursor = StagePoint(x: 1925, y: 1085) }
        #expect(monitor.evaluateCursorFence() == nil)
        #expect(sim.withLock { $0.warpedPoints.isEmpty } == true)

        let ensureResp = await manager.ensureStage()
        #expect(ensureResp.ok == true)
        let geom = try #require(monitor.cachedCursorFenceGeometryForTesting)
        #expect(geom.mainFrame == StageRect(x: 0, y: 0, width: 1920, height: 1080))
        #expect(geom.stageFrame == StageRect(x: 1920, y: 108, width: 1376, height: 864))
        #expect(geom.attachedEdge == .right)
        #expect(geom.otherPhysicalFrames.isEmpty == true)

        for pt in [
            StagePoint(x: 0, y: 0),
            StagePoint(x: 1919, y: 0),
            StagePoint(x: 0, y: 1079),
            StagePoint(x: 1919, y: 500),
            StagePoint(x: 1919, y: 1079),
            StagePoint(x: 1925, y: 1080),  // Protected by 108pt pure physical corner wall!
            StagePoint(x: 800, y: 450),
        ] {
            sim.withLock { $0.cursor = pt }
            #expect(monitor.evaluateCursorFence() == nil)
        }
        #expect(sim.withLock { $0.warpedPoints.isEmpty } == true)

        sim.withLock {
            $0.cursor = StagePoint(x: 1920, y: 500)
            $0.nowNs = 200_000_000
        }
        #expect(monitor.evaluateCursorFence() == StagePoint(x: 1919, y: 500))
        #expect(sim.withLock { $0.warpedPoints } == [StagePoint(x: 1919, y: 500)])

        // Rapid high-Hz second crossing 5ms later MUST ALSO single-axis clamp without throttling!
        sim.withLock {
            $0.cursor = StagePoint(x: 1955, y: 520)
            $0.nowNs = 205_000_000
        }
        #expect(monitor.evaluateCursorFence() == StagePoint(x: 1919, y: 520))
        #expect(
            sim.withLock { $0.warpedPoints } == [
                StagePoint(x: 1919, y: 500), StagePoint(x: 1919, y: 520),
            ])

        // Once cursor is back inside main screen at t=213ms, zero spurious warps happen:
        sim.withLock {
            $0.cursor = StagePoint(x: 1919, y: 1079)
            $0.nowNs = 213_000_000
        }
        #expect(monitor.evaluateCursorFence() == nil)
        #expect(sim.withLock { $0.warpedPoints.count } == 2)

        let externalDell = DisplayInfo(
            id: 77,
            frame: StageRect(x: 1920, y: 0, width: 2560, height: 1440),
            isMain: false,
            isBuiltin: false,
            vendorNumber: 0x10AC,
            name: "DELL U2723QE"
        )
        harness.state.withLock { $0.displays.append(externalDell) }
        _ = await manager.reconcileTopologyAfterSystemEvent(reason: "screen_parameters_changed")
        let dualGeom = try #require(monitor.cachedCursorFenceGeometryForTesting)
        #expect(dualGeom.otherPhysicalFrames == [externalDell.frame])
        #expect(dualGeom.stageFrame == StageRect(x: 4480, y: 272, width: 1376, height: 896))

        sim.withLock {
            $0.cursor = StagePoint(x: 2400, y: 600)
            $0.nowNs = 300_000_000
        }
        #expect(monitor.evaluateCursorFence() == nil)
        #expect(sim.withLock { $0.warpedPoints.count } == 2)

        _ = await manager.shutdown(reason: "ipc_stop")
        #expect(monitor.cachedCursorFenceGeometryForTesting == nil)
        sim.withLock {
            $0.cursor = StagePoint(x: 4500, y: 1460)
            $0.nowNs = 400_000_000
        }
        #expect(monitor.evaluateCursorFence() == nil)
        #expect(sim.withLock { $0.warpedPoints.count } == 2)

        monitor.stop()
        #expect(manager.cursorFenceObserverCountForTesting == 0)
        #expect(monitor.cachedCursorFenceGeometryForTesting == nil)

        harness.state.withLock { $0.displays = [mainDisplay] }
        _ = await manager.ensureStage()

        let disabledMonitor = StageEventMonitor(
            manager: manager,
            automationState: gate,
            displayController: harness,
            windowPositioner: harness,
            cursorFenceEnabled: false,
            cursorLocationProvider: { StagePoint(x: 1930, y: 540) },
            cursorWarpHandler: { pt in sim.withLock { $0.warpedPoints.append(pt) } }
        )
        disabledMonitor.start()
        #expect(manager.cursorFenceObserverCountForTesting == 0)
        #expect(disabledMonitor.cachedCursorFenceGeometryForTesting == nil)
        #expect(disabledMonitor.evaluateCursorFence() == nil)
        disabledMonitor.stop()

        do {
            let ephemeral = StageEventMonitor(
                manager: manager,
                automationState: gate,
                displayController: harness,
                windowPositioner: harness,
                cursorLocationProvider: { StagePoint(x: 1930, y: 540) },
                cursorWarpHandler: { pt in sim.withLock { $0.warpedPoints.append(pt) } }
            )
            ephemeral.start()
            #expect(manager.cursorFenceObserverCountForTesting == 1)
            #expect(ephemeral.cachedCursorFenceGeometryForTesting != nil)
            #expect(ephemeral.evaluateCursorFence() == StagePoint(x: 1919, y: 540))
        }
        #expect(manager.cursorFenceObserverCountForTesting == 0)
        #expect(sim.withLock { $0.warpedPoints.count } == 3)
    }

    @Test(
        "Single-display Scenario A: active disconnect transitions single stage to 1920x1080 HeadlessCanvas"
    )
    func testRemoteSingleDisplayStageCollisionScenarioAPromotesAndCreatesSecondStage() async throws {
        let physicalMain = DisplayInfo(
            id: 1,
            frame: StageRect(x: 0, y: 0, width: 1512, height: 982),
            isMain: true,
            isBuiltin: true,
            vendorNumber: 0x0610,
            name: "Built-in Retina Display"
        )
        let harness = MockStageHarness(
            displays: [physicalMain],
            mainID: 1,
            windowFrame: StageRect(x: 100, y: 120, width: 1200, height: 800)
        )
        let manager = VirtualStageManager(
            displayController: harness,
            windowPositioner: harness,
            moveVerifyDelayNanoseconds: 0,
            topologySettleDelayNanoseconds: 0,
            daemonPID: 1234
        )

        let parked = await manager.parkGeminiWindow()
        #expect(parked.ok == true)
        let originalStage = try #require(parked.status?.stageDisplay)
        #expect(originalStage.id != physicalMain.id)
        #expect(parked.status?.isGeminiParked == true)
        #expect(parked.status?.activeMode == .virtualStage)

        // Simulate physical display disconnect while an in-flight workload is active.
        manager.setObservedWorkloadCount(1)
        harness.state.withLock { s in
            s.displays = [
                DisplayInfo(
                    id: originalStage.id,
                    frame: StageRect(
                        x: 0,
                        y: 0,
                        width: originalStage.frame.width,
                        height: originalStage.frame.height
                    ),
                    isMain: true,
                    isBuiltin: false,
                    vendorNumber: StageDisplayConstants.gddVendorID,
                    modelNumber: StageDisplayConstants.gddStageProductID,
                    serialNumber: StageDisplayConstants.gddStageSerialNumber,
                    name: StageDisplayConstants.stageDisplayName
                )
            ]
            s.mainID = originalStage.id
            s.windowFrame = StageRect(x: 40, y: 40, width: 1200, height: 800)
        }

        // Before reconcile: statusSnapshot rejects main-stage collision while still in .isolatedStage lease.
        let preReconcile = await manager.statusSnapshot(daemonRunning: true)
        #expect(preReconcile.activeMode == .keepBehind)
        #expect(preReconcile.stageDisplay == nil)
        #expect(preReconcile.isGeminiParked == false)

        // Reconcile transitions originalStage in-place to 1920x1080 HeadlessCanvas without creating a 2nd display!
        let rec = await manager.reconcileTopologyAfterSystemEvent(reason: "screen_parameters_changed")
        #expect(rec.ok == true)
        #expect(harness.state.withLock { $0.activeTokens.count } == 1)
        #expect(!harness.state.withLock({ $0.destroyedDisplayIDs }).contains(originalStage.id))

        let post = try #require(rec.status)
        #expect(post.onlineDisplayCount == 1)
        #expect(post.isHeadless == true)
        let canvas = try #require(post.stageDisplay)
        #expect(canvas.id == originalStage.id)
        #expect(canvas.frame == StageRect(x: 0, y: 0, width: 1920, height: 1080))
        #expect(post.activeMode == .virtualStage)
        #expect(post.isGeminiParked == true)
        let migratedWin = try #require(harness.state.withLock { $0.windowFrame })
        #expect(
            StageTopologyPlanner.isWindowFullyContained(
                migratedWin,
                within: canvas.frame,
                inset: StageTopologyPlanner.safeWindowInset
            )
        )
    }

    @Test(
        "Single-display Scenario B: idle physical disconnect immediately destroys virtual stage to 0 displays"
    )
    func testRemoteSingleDisplayStageCollisionScenarioBDegradesSafelyWithoutDestroyingSoleMain()
        async throws
    {
        let physicalMain = DisplayInfo(
            id: 1,
            frame: StageRect(x: 0, y: 0, width: 1512, height: 982),
            isMain: true,
            isBuiltin: true,
            vendorNumber: 0x0610,
            name: "Built-in Retina Display"
        )
        let harness = MockStageHarness(
            displays: [physicalMain],
            mainID: 1,
            windowFrame: StageRect(x: 100, y: 120, width: 1200, height: 800)
        )
        let manager = VirtualStageManager(
            displayController: harness,
            windowPositioner: harness,
            moveVerifyDelayNanoseconds: 0,
            topologySettleDelayNanoseconds: 0,
            daemonPID: 1234
        )

        let parked = await manager.parkGeminiWindow()
        #expect(parked.ok == true)
        let originalStage = try #require(parked.status?.stageDisplay)

        // Disconnect physical display with 0 active render demand -> destroys virtual display to 0!
        harness.state.withLock { s in
            s.displays = [
                DisplayInfo(
                    id: originalStage.id,
                    frame: StageRect(
                        x: 0,
                        y: 0,
                        width: originalStage.frame.width,
                        height: originalStage.frame.height
                    ),
                    isMain: true,
                    isBuiltin: false,
                    vendorNumber: StageDisplayConstants.gddVendorID,
                    modelNumber: StageDisplayConstants.gddStageProductID,
                    serialNumber: StageDisplayConstants.gddStageSerialNumber,
                    name: StageDisplayConstants.stageDisplayName
                )
            ]
            s.mainID = originalStage.id
            s.windowFrame = StageRect(x: 40, y: 40, width: 1200, height: 800)
        }

        let rec = await manager.reconcileTopologyAfterSystemEvent(reason: "screen_parameters_changed")
        #expect(rec.ok == true)
        #expect(rec.message?.contains("destroyed_stage_on_headless_idle") == true)
        #expect(harness.state.withLock({ $0.destroyedDisplayIDs }).contains(originalStage.id))
        #expect(harness.state.withLock { $0.activeTokens.isEmpty } == true)
        #expect(harness.onlineDisplays().isEmpty == true)

        let snap = await manager.statusSnapshot(daemonRunning: true)
        #expect(snap.activeMode == .keepBehind)
        #expect(snap.stageDisplay == nil)
        #expect(snap.isGeminiParked == false)
        #expect(snap.onlineDisplayCount == 0)
    }

    @Test(
        "Remote single-display stage collision Scenario C: statusSnapshot and parkGeminiWindow never report .virtualStage or .cloakedOnStage when stageDisplay.id == mainDisplay.id"
    )
    func testRemoteSingleDisplayStageCollisionScenarioCRejectsMainCollisionInStatusAndPark()
        async throws
    {
        let physicalMain = DisplayInfo(
            id: 1,
            frame: StageRect(x: 0, y: 0, width: 1696, height: 960),
            isMain: true,
            isBuiltin: true,
            vendorNumber: 0x0610,
            name: "Built-in"
        )
        let harness = MockStageHarness(
            displays: [physicalMain],
            mainID: 1,
            windowFrame: StageRect(x: 50, y: 50, width: 1200, height: 800)
        )
        let manager = VirtualStageManager(
            displayController: harness,
            windowPositioner: harness,
            moveVerifyDelayNanoseconds: 0,
            topologySettleDelayNanoseconds: 0,
            daemonPID: 1234
        )

        let ensured = await manager.ensureStage()
        #expect(ensured.ok == true)
        let stageID = try #require(ensured.status?.stageDisplay?.id)

        harness.state.withLock { s in
            s.displays = [
                DisplayInfo(
                    id: stageID,
                    frame: StageRect(x: 0, y: 0, width: 1696, height: 960),
                    isMain: true,
                    isBuiltin: false,
                    vendorNumber: StageDisplayConstants.gddVendorID,
                    modelNumber: StageDisplayConstants.gddStageProductID,
                    serialNumber: StageDisplayConstants.gddStageSerialNumber,
                    name: StageDisplayConstants.stageDisplayName
                )
            ]
            s.mainID = stageID
            s.virtualDisplayAvailable = false
            s.windowFrame = StageRect(x: 50, y: 50, width: 1200, height: 800)
        }

        let snap = await manager.statusSnapshot(daemonRunning: true)
        #expect(snap.activeMode == .keepBehind)
        #expect(snap.stageDisplay == nil)
        #expect(snap.isGeminiParked == false)

        let parkOut = await manager.parkGeminiWindow(respectRecallHold: false)
        #expect(parkOut.ok == false)
        #expect(parkOut.status?.activeMode == .keepBehind)
        #expect(parkOut.status?.stageDisplay == nil)
        #expect(parkOut.status?.isGeminiParked == false)
        #expect(parkOut.status?.windowState != .cloakedOnStage)
        #expect(!harness.state.withLock({ $0.destroyedDisplayIDs }).contains(stageID))
    }

    @Test(
        "Single-display lifecycle: headless canvas with dummy placeholder, manual stop, and physical reconnect"
    )
    func testM3Round1ToDeskSingleDisplayNoBlackScreenStateMachineAndPhysicalReconnect() async throws {
        let physicalMain = DisplayInfo(
            id: 1,
            frame: StageRect(x: 0, y: 0, width: 1920, height: 1080),
            isMain: true,
            isBuiltin: true,
            vendorNumber: 0x0610,
            name: "Built-in Retina Display"
        )
        let dummyPlaceholder = DisplayInfo(
            id: 90,
            frame: StageRect(x: -600, y: 0, width: 600, height: 400),
            isMain: false,
            isBuiltin: false,
            vendorNumber: 0,
            modelNumber: 0,
            name: "Headless Dummy"
        )
        let harness = MockStageHarness(
            displays: [physicalMain],
            mainID: 1,
            windowFrame: StageRect(x: 120, y: 100, width: 1200, height: 800)
        )
        let manager = VirtualStageManager(
            displayController: harness,
            windowPositioner: harness,
            moveVerifyDelayNanoseconds: 0,
            topologySettleDelayNanoseconds: 0,
            maxMainDisplayCorrections: 1,
            daemonPID: 4242
        )

        let initialPark = await manager.parkGeminiWindow()
        #expect(initialPark.ok == true)
        let soleStage = try #require(initialPark.status?.stageDisplay)
        #expect(soleStage.serialNumber == StageDisplayConstants.gddStageSerialNumber)

        manager.setObservedWorkloadCount(1)
        harness.state.withLock { s in
            s.displays = [
                DisplayInfo(
                    id: soleStage.id,
                    frame: StageRect(
                        x: 0,
                        y: 0,
                        width: soleStage.frame.width,
                        height: soleStage.frame.height
                    ),
                    isMain: true,
                    isBuiltin: false,
                    vendorNumber: StageDisplayConstants.gddVendorID,
                    modelNumber: StageDisplayConstants.gddStageProductID,
                    serialNumber: StageDisplayConstants.gddStageSerialNumber,
                    name: StageDisplayConstants.stageDisplayName
                ),
                dummyPlaceholder,
            ]
            s.mainID = soleStage.id
            s.windowFrame = StageRect(x: 40, y: 40, width: 1200, height: 800)
        }

        let collidedSnap = await manager.statusSnapshot(daemonRunning: true)
        #expect(collidedSnap.stageDisplay == nil)
        #expect(collidedSnap.windowState == .degradedKeepBehind)

        // Reconcile keeps the single fixed-identity 0x4744:0x4402 display as 1920x1080 HeadlessCanvas.
        let headlessOut = await manager.reconcileTopologyAfterSystemEvent(
            reason: "disconnect_with_dummy_placeholder"
        )
        #expect(headlessOut.ok == true)
        let canvas = try #require(headlessOut.status?.stageDisplay)
        #expect(canvas.id == soleStage.id)
        #expect(canvas.serialNumber == StageDisplayConstants.gddStageSerialNumber)
        #expect(canvas.frame == StageRect(x: 0, y: 0, width: 1920, height: 1080))
        #expect(headlessOut.status?.isGeminiParked == true)
        #expect(harness.state.withLock { $0.activeTokens.count } == 1)

        // Manual stop destroys the single virtual display and keeps daemonRunning == true.
        let manualStop = await manager.handle(.stop)
        #expect(manualStop.ok == true)
        #expect(manualStop.status?.daemonRunning == true)
        #expect(manualStop.status?.degradedReason == "manual_stage_off")
        #expect(manualStop.status?.activeMode == .keepBehind)
        #expect(harness.state.withLock({ $0.destroyedDisplayIDs }).contains(soleStage.id))
        #expect(harness.state.withLock { $0.activeTokens.isEmpty } == true)

        // Re-enable headless canvas, then reconnect physicalMain while headless canvas holds isMain == true:
        let reensured = await manager.ensureStage()
        #expect(reensured.ok == true)
        let canvas2 = try #require(reensured.status?.stageDisplay)
        #expect(canvas2.serialNumber == StageDisplayConstants.gddStageSerialNumber)
        _ = await manager.parkGeminiWindow()

        harness.state.withLock { s in
            s.displays.removeAll { $0.id == dummyPlaceholder.id }
            s.displays.append(
                DisplayInfo(
                    id: physicalMain.id,
                    frame: StageRect(x: 1920, y: 0, width: 1920, height: 1080),
                    isMain: false,
                    isBuiltin: true,
                    vendorNumber: 0x0610,
                    name: "Built-in Retina Display"
                )
            )
            s.mainID = canvas2.id
        }
        let reconnectOut = await manager.reconcileTopologyAfterSystemEvent(reason: "macbook_lid_opened")
        #expect(reconnectOut.ok == true)
        #expect(reconnectOut.message?.contains("restored_non_stage_main_display") == true)
        #expect(harness.mainDisplayID() == physicalMain.id)
        #expect(harness.state.withLock { $0.activeTokens.count } == 1)
        #expect(reconnectOut.status?.mainDisplay?.id == physicalMain.id)
        #expect(reconnectOut.status?.stageDisplay?.id == canvas2.id)
        #expect(reconnectOut.status?.activeMode == .virtualStage)
        #expect(reconnectOut.status?.isGeminiParked == true)

        // Foreground / pinnedForHuman window stays on physicalMain on reconnect rather than hiding on stage:
        for checkPinned in [true, false] {
            let fgHarness = MockStageHarness(
                displays: [physicalMain],
                mainID: 1,
                windowFrame: StageRect(x: 100, y: 100, width: 1200, height: 800)
            )
            let fgManager = VirtualStageManager(
                displayController: fgHarness,
                windowPositioner: fgHarness,
                moveVerifyDelayNanoseconds: 0,
                topologySettleDelayNanoseconds: 0,
                daemonPID: 5151
            )
            fgManager.setObservedWorkloadCount(1)
            let pOut = await fgManager.parkGeminiWindow()
            let st1 = try #require(pOut.status?.stageDisplay)
            if checkPinned {
                _ = await fgManager.recallGeminiWindow(reason: "needs_approval")
            } else {
                _ = await fgManager.summonToMainDisplay(source: "human_activate")
                fgHarness.state.withLock { $0.isFrontmost = true }
            }
            fgHarness.state.withLock { s in
                s.displays = [
                    DisplayInfo(
                        id: st1.id,
                        frame: StageRect(x: 0, y: 0, width: 1920, height: 1080),
                        isMain: true,
                        isBuiltin: false,
                        vendorNumber: StageDisplayConstants.gddVendorID,
                        modelNumber: StageDisplayConstants.gddStageProductID,
                        serialNumber: StageDisplayConstants.gddStageSerialNumber,
                        name: StageDisplayConstants.stageDisplayName
                    ),
                    DisplayInfo(
                        id: physicalMain.id,
                        frame: StageRect(x: 1920, y: 0, width: 1920, height: 1080),
                        isMain: false,
                        isBuiltin: true,
                        vendorNumber: 0x0610,
                        name: "Built-in Retina Display"
                    ),
                ]
                s.mainID = st1.id
                s.windowFrame = StageRect(x: 60, y: 60, width: 1200, height: 800)
            }
            let fgRec = await fgManager.reconcileTopologyAfterSystemEvent(
                reason: "reconnect_human_visible")
            #expect(fgRec.ok == true)
            let isolated = try #require(fgRec.status?.stageDisplay)
            #expect(isolated.id == st1.id)
            #expect(fgRec.status?.isGeminiParked == false)
            #expect(fgRec.status?.windowState == (checkPinned ? .pinnedForHuman : .foregroundMain))
            let humanWin = try #require(fgHarness.readGeminiWindowFrame())
            #expect(StageRect(x: 0, y: 0, width: 1920, height: 1080).contains(humanWin.center))
            #expect(!isolated.frame.contains(humanWin.center))
        }
    }

    // MARK: - v5.2.0 CursorWallController, StageSystemEnvironmentResolver, Persistent Prefs & In-Place Migration Tests

    @Test(
        "v5.2.0 CursorWallController: eventMask, single-axis CGEvent mutation, automation magic & hotkey passthrough, timeout re-enable, 10s >5 circuit breaker, NSEvent 12ms fallback, and dedicated thread teardown"
    )
    @MainActor
    func v520CursorWallControllerHotPathMagicHotkeyTimeoutSelfHealCircuitBreakerAndFallback()
        async throws
    {
        // 1. Subscribed event mask covers mouse move/drag + click/scroll (for zero-warp stage protection)
        //    and ZERO keyboard events (never subscribes to keyDown, keyUp, or flagsChanged).
        let expectedMask: CGEventMask =
            (1 << CGEventType.mouseMoved.rawValue)
            | (1 << CGEventType.leftMouseDragged.rawValue)
            | (1 << CGEventType.rightMouseDragged.rawValue)
            | (1 << CGEventType.otherMouseDragged.rawValue)
            | (1 << CGEventType.leftMouseDown.rawValue)
            | (1 << CGEventType.leftMouseUp.rawValue)
            | (1 << CGEventType.rightMouseDown.rawValue)
            | (1 << CGEventType.rightMouseUp.rawValue)
            | (1 << CGEventType.otherMouseDown.rawValue)
            | (1 << CGEventType.otherMouseUp.rawValue)
            | (1 << CGEventType.scrollWheel.rawValue)
        #expect(CursorWallController.subscribedEventMask == expectedMask)
        #expect((CursorWallController.subscribedEventMask & (1 << CGEventType.keyDown.rawValue)) == 0)
        #expect((CursorWallController.subscribedEventMask & (1 << CGEventType.keyUp.rawValue)) == 0)
        #expect(
            (CursorWallController.subscribedEventMask & (1 << CGEventType.flagsChanged.rawValue)) == 0)

        struct WallSim {
            var nowNs: UInt64 = 1_000_000_000
            var cursor = StagePoint(x: 500, y: 500)
            var warps: [StagePoint] = []
            var enableCalls: [Bool] = []
            var diagnostics: [CursorWallDiagnosticState] = []
        }
        let sim = OSAllocatedUnfairLock<WallSim>(initialState: WallSim())

        let geom = CursorFenceGeometry(
            stageFrame: StageRect(x: 1920, y: 108, width: 1360, height: 864),
            mainFrame: StageRect(x: 0, y: 0, width: 1920, height: 1080),
            otherPhysicalFrames: [StageRect(x: -1920, y: 0, width: 1920, height: 1080)],
            attachedEdge: .right,
            hostFrame: StageRect(x: 0, y: 0, width: 1920, height: 1080)
        )

        // 2. Dedicated `.userInteractive` CFRunLoop thread start/stop with real dummy CFMachPort:
        let ctrl = CursorWallController(
            allowSessionEventTap: true,
            tapCreator: { _, _ in
                var ctx = CFMachPortContext(
                    version: 0, info: nil, retain: nil, release: nil, copyDescription: nil)
                return CFMachPortCreate(kCFAllocatorDefault, { _, _, _, _ in }, &ctx, nil)
            },
            tapEnabler: { _, en in sim.withLock { $0.enableCalls.append(en) } },
            cursorLocationProvider: { sim.withLock { $0.cursor } },
            warpHandler: { pt in sim.withLock { $0.warps.append(pt) } },
            uptimeNanosecondsProvider: { sim.withLock { $0.nowNs } },
            fallbackDebounceNanoseconds: 12_000_000,
            diagnosticsSink: { d in sim.withLock { $0.diagnostics.append(d) } }
        )
        ctrl.start(installFallbackMonitorOnMainThread: false)
        ctrl.updateSnapshot(
            CursorWallFastSnapshot(geometry: geom, cursorWallEnabled: true, passthroughHotkey: .ctrlOpt))
        #expect(
            ctrl.diagnosticState
                == CursorWallDiagnosticState(backend: .cgeventtap, isActive: true, isTripped: false))
        #expect(sim.withLock { $0.enableCalls } == [true])

        // 3. Simulated CGEvents: interior & secondary display pass-through, single-axis seam clamp + event.location rewrite,
        //    automation magic passthrough, and `ctrl+opt` / `opt` / `none` hotkey passthrough.
        let interiorEv = try #require(
            CGEvent(
                mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: CGPoint(x: 900, y: 500),
                mouseButton: .left))
        #expect(ctrl.handleSimulatedEvent(type: .mouseMoved, event: interiorEv) == nil)
        #expect(sim.withLock { $0.warps.isEmpty } == true)

        let leftScreenEv = try #require(
            CGEvent(
                mouseEventSource: nil, mouseType: .mouseMoved,
                mouseCursorPosition: CGPoint(x: -800, y: 400), mouseButton: .left))
        #expect(ctrl.handleSimulatedEvent(type: .mouseMoved, event: leftScreenEv) == nil)

        let seamDragEv = try #require(
            CGEvent(
                mouseEventSource: nil, mouseType: .leftMouseDragged,
                mouseCursorPosition: CGPoint(x: 1948, y: 420), mouseButton: .left))
        let clampedPt = ctrl.handleSimulatedEvent(type: .leftMouseDragged, event: seamDragEv)
        #expect(clampedPt == StagePoint(x: 1919, y: 420))
        #expect(StagePoint(seamDragEv.location) == StagePoint(x: 1919, y: 420))
        #expect(sim.withLock { $0.warps } == [StagePoint(x: 1919, y: 420)])

        // Automation magic event (`gddAutomationEventMagic` in `.eventSourceUserData`) passes straight through!
        let autoEv = try #require(
            CGEvent(
                mouseEventSource: nil, mouseType: .mouseMoved,
                mouseCursorPosition: CGPoint(x: 2100, y: 500), mouseButton: .left))
        autoEv.setIntegerValueField(
            .eventSourceUserData, value: StageDisplayConstants.gddAutomationEventMagic)
        #expect(ctrl.handleSimulatedEvent(type: .mouseMoved, event: autoEv) == nil)
        #expect(StagePoint(autoEv.location) == StagePoint(x: 2100, y: 500))

        // `ctrl+opt` passthrough hotkey:
        let ctrlOptEv = try #require(
            CGEvent(
                mouseEventSource: nil, mouseType: .mouseMoved,
                mouseCursorPosition: CGPoint(x: 2050, y: 500), mouseButton: .left))
        ctrlOptEv.flags = [.maskControl, .maskAlternate]
        #expect(ctrl.handleSimulatedEvent(type: .mouseMoved, event: ctrlOptEv) == nil)

        // Plain `opt` alone does NOT bypass when hotkey is `ctrl+opt`, DOES bypass when switched to `.opt`, and NEVER bypasses when `.none`:
        let optOnlyEv = try #require(
            CGEvent(
                mouseEventSource: nil, mouseType: .mouseMoved,
                mouseCursorPosition: CGPoint(x: 2050, y: 510), mouseButton: .left))
        optOnlyEv.flags = [.maskAlternate]
        #expect(
            ctrl.handleSimulatedEvent(type: .mouseMoved, event: optOnlyEv) == StagePoint(x: 1919, y: 510))

        ctrl.updateSnapshot(
            CursorWallFastSnapshot(geometry: geom, cursorWallEnabled: true, passthroughHotkey: .opt))
        let optPassEv = try #require(
            CGEvent(
                mouseEventSource: nil, mouseType: .mouseMoved,
                mouseCursorPosition: CGPoint(x: 2050, y: 515), mouseButton: .left))
        optPassEv.flags = [.maskAlternate]
        #expect(ctrl.handleSimulatedEvent(type: .mouseMoved, event: optPassEv) == nil)

        ctrl.updateSnapshot(
            CursorWallFastSnapshot(
                geometry: geom, cursorWallEnabled: true, passthroughHotkey: StagePassthroughHotkey.none))
        let blockedCtrlOptEv = try #require(
            CGEvent(
                mouseEventSource: nil, mouseType: .mouseMoved,
                mouseCursorPosition: CGPoint(x: 2050, y: 525), mouseButton: .left))
        blockedCtrlOptEv.flags = [.maskControl, .maskAlternate]
        #expect(
            ctrl.handleSimulatedEvent(type: .mouseMoved, event: blockedCtrlOptEv)
                == StagePoint(x: 1919, y: 525))

        // 4. Timeout self-healing (1..5 timeouts re-enable immediately) + 6th timeout within 10s trips circuit breaker!
        sim.withLock { $0.enableCalls.removeAll() }
        let dummyEv = try #require(
            CGEvent(
                mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: .zero,
                mouseButton: .left))
        for step in 1...5 {
            sim.withLock { $0.nowNs = 2_000_000_000 + UInt64(step) * 500_000_000 }  // within 10s window
            _ = ctrl.handleSimulatedEvent(type: .tapDisabledByTimeout, event: dummyEv)
        }
        #expect(sim.withLock { $0.enableCalls } == [true, true, true, true, true])
        #expect(ctrl.diagnosticState.isTripped == false)
        #expect(ctrl.diagnosticState.isActive == true)

        // 6th timeout within 10s (> 5) trips circuit breaker and disables wall safely so OS mouse never freezes!
        sim.withLock { $0.nowNs = 5_000_000_000 }
        _ = ctrl.handleSimulatedEvent(type: .tapDisabledByTimeout, event: dummyEv)
        #expect(sim.withLock { $0.enableCalls.last } == false)
        #expect(
            ctrl.diagnosticState
                == CursorWallDiagnosticState(backend: .disabled, isActive: false, isTripped: true))

        let postTripEv = try #require(
            CGEvent(
                mouseEventSource: nil, mouseType: .mouseMoved,
                mouseCursorPosition: CGPoint(x: 2050, y: 530), mouseButton: .left))
        #expect(ctrl.handleSimulatedEvent(type: .mouseMoved, event: postTripEv) == nil)

        // Explicit `resetCircuitBreaker: true` (e.g. `gdd stage wall on` or `gdd stage on`) resets circuit breaker and re-enables tap!
        ctrl.updateSnapshot(
            CursorWallFastSnapshot(geometry: geom, cursorWallEnabled: true, passthroughHotkey: .ctrlOpt),
            resetCircuitBreaker: true
        )
        #expect(
            ctrl.diagnosticState
                == CursorWallDiagnosticState(backend: .cgeventtap, isActive: true, isTripped: false))
        #expect(sim.withLock { $0.enableCalls.last } == true)

        // Clean teardown stops background CFRunLoop thread cleanly.
        ctrl.stop()
        #expect(ctrl.diagnosticState.backend == .disabled)

        // 5. Graceful fallback when `CGEventTapCreate` returns `nil`: installs `NSEvent` monitor with `12ms` debounce!
        sim.withLock {
            $0.warps.removeAll()
            $0.nowNs = 10_000_000_000
            $0.cursor = StagePoint(x: 1940, y: 600)
        }
        let fallbackCtrl = CursorWallController(
            allowSessionEventTap: true,
            tapCreator: { _, _ in nil },
            cursorLocationProvider: { sim.withLock { $0.cursor } },
            warpHandler: { pt in sim.withLock { $0.warps.append(pt) } },
            uptimeNanosecondsProvider: { sim.withLock { $0.nowNs } },
            fallbackDebounceNanoseconds: 12_000_000
        )
        fallbackCtrl.updateSnapshot(
            CursorWallFastSnapshot(geometry: geom, cursorWallEnabled: true, passthroughHotkey: .ctrlOpt))
        fallbackCtrl.start(installFallbackMonitorOnMainThread: true)
        #expect(fallbackCtrl.diagnosticState.backend == .nseventFallback)

        // First tick warps; second tick +5ms (< 12ms) is debounced; third tick +13ms warps!
        #expect(fallbackCtrl.evaluateFallbackMonitorTick() == StagePoint(x: 1919, y: 600))
        sim.withLock { $0.nowNs += 5_000_000 }
        #expect(fallbackCtrl.evaluateFallbackMonitorTick() == nil)
        sim.withLock { $0.nowNs += 8_000_000 }
        #expect(fallbackCtrl.evaluateFallbackMonitorTick() == StagePoint(x: 1919, y: 600))
        #expect(sim.withLock { $0.warps.count } == 2)
        fallbackCtrl.stop()
    }

    @Test(
        "v5.2.0 StageSystemEnvironmentResolver, persistent stage off across park/driver/daemon restart, stage on restore, in-place edge migration, and sleep/0-display wall pause"
    )
    func
        v520PersistentStageOffAcrossParkDriverAndDaemonRestartInPlaceEdgeMigrationAndSleepZeroDisplayPause()
        async throws
    {
        let tempDir = URL(
            fileURLWithPath: "/tmp/gdd-v52-mgr-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // 1. StageSystemEnvironmentResolver Dock orientation cross-validation & hot corner action codes:
        let main1080 = StageRect(x: 0, y: 0, width: 1920, height: 1080)
        #expect(StageSystemEnvironmentResolver.isHotCornerActionEnabled(nil) == false)
        #expect(StageSystemEnvironmentResolver.isHotCornerActionEnabled(0) == false)
        #expect(StageSystemEnvironmentResolver.isHotCornerActionEnabled(1) == false)  // 1 = '-' disabled in macOS Dock
        #expect(StageSystemEnvironmentResolver.isHotCornerActionEnabled(2) == true)  // Mission Control
        #expect(StageSystemEnvironmentResolver.isHotCornerActionEnabled(4) == true)  // Desktop
        #expect(
            StageSystemEnvironmentResolver.resolveDockOrientation(
                defaultsOrientation: .bottom,
                mainFrame: main1080,
                visibleMainFrame: StageRect(x: 72, y: 38, width: 1848, height: 1042)
            ) == .left
        )
        #expect(
            StageSystemEnvironmentResolver.resolveDockOrientation(
                defaultsOrientation: .bottom,
                mainFrame: main1080,
                visibleMainFrame: StageRect(x: 0, y: 38, width: 1848, height: 1042)
            ) == .right
        )
        #expect(
            StageSystemEnvironmentResolver.resolveDockOrientation(
                defaultsOrientation: .left,
                mainFrame: main1080,
                visibleMainFrame: StageRect(x: 0, y: 38, width: 1920, height: 1042)  // auto-hidden Dock -> trusts defaults!
            ) == .left
        )

        // 2. Setup VirtualStageManager + StageUserPrefsStore + injected environment:
        let stagePrefsStore = StageUserPrefsStore(stateDir: tempDir)
        let winPrefsStore = StageWindowPrefsStore(stateDir: tempDir)
        let envState = OSAllocatedUnfairLock(
            initialState: StageSystemEnvironment(
                dockOrientation: .bottom, hotCorners: .allEnabled, axTrusted: true))
        let harness = MockStageHarness(
            displays: [makePrimaryMacBookDisplay()],
            mainID: 1,
            windowFrame: StageRect(x: 160, y: 100, width: 1280, height: 800)
        )
        let manager = VirtualStageManager(
            displayController: harness,
            windowPositioner: harness,
            prefsStore: winPrefsStore,
            stagePrefsStore: stagePrefsStore,
            systemEnvironmentReader: { _, _ in envState.withLock { $0 } },
            moveVerifyDelayNanoseconds: 0,
            topologySettleDelayNanoseconds: 0,
            daemonPID: 9520
        )

        // Initial park places adaptive stage on `.right` `(1920, 108, 1360, 864)`.
        let initialPark = await manager.parkGeminiWindow()
        #expect(initialPark.ok == true)
        let stageID = try #require(initialPark.status?.stageDisplay?.id)
        #expect(initialPark.status?.attachedEdge == .right)
        #expect(
            initialPark.status?.stageDisplay?.frame
                == StageRect(x: 1920, y: 108, width: 1360, height: 864))

        // 3. In-place `gdd stage edge left` / `top` / `corner` relocates WITHOUT destroying virtual display (zero flicker)!
        harness.state.withLock { $0.destroyedDisplayIDs.removeAll() }
        let edgeLeftOut = await manager.handle(.configure(edge: .left, reason: "cli_stage_edge"))
        #expect(edgeLeftOut.ok == true)
        #expect(edgeLeftOut.status?.stageDisplay?.id == stageID)
        #expect(edgeLeftOut.status?.attachedEdge == .left)
        #expect(
            edgeLeftOut.status?.stageDisplay?.frame
                == StageRect(x: -1360, y: 108, width: 1360, height: 864))
        #expect(edgeLeftOut.status?.isGeminiParked == true)
        #expect(stagePrefsStore.loadPrefs().edge == .left)

        let edgeTopOut = await manager.handle(.configure(edge: .top, reason: "cli_stage_edge"))
        #expect(edgeTopOut.ok == true)
        #expect(edgeTopOut.status?.stageDisplay?.id == stageID)
        #expect(edgeTopOut.status?.attachedEdge == .top)
        #expect(
            edgeTopOut.status?.stageDisplay?.frame == StageRect(x: 280, y: -720, width: 1360, height: 720)
        )
        #expect(edgeTopOut.status?.isGeminiParked == true)

        let edgeCornerOut = await manager.handle(.configure(edge: .corner, reason: "cli_stage_edge"))
        #expect(edgeCornerOut.ok == true)
        #expect(edgeCornerOut.status?.stageDisplay?.id == stageID)
        #expect(edgeCornerOut.status?.attachedEdge == .diagonalCorner)
        #expect(
            edgeCornerOut.status?.stageDisplay?.frame
                == StageRect(x: 1920, y: 1080, width: 1440, height: 900))
        #expect(harness.state.withLock { $0.destroyedDisplayIDs.isEmpty } == true)

        // 4. `willSleep` pauses fast cursor wall snapshot; wake unpauses it:
        #expect(manager.currentFastSnapshot.isEnabled == true)
        manager.setSleepPaused(true)
        #expect(manager.currentFastSnapshot.isEnabled == false)
        _ = await manager.reconcileTopologyAfterSystemEvent(reason: "system_wake")
        #expect(manager.currentFastSnapshot.isEnabled == true)

        // 5. Persistent `gdd stage off` (`backend = .none`) recalls window, destroys stage, persists to `config.json`,
        //    and NEVER auto-resurrects on `parkGeminiWindow(respectRecallHold: true)`, `GeminiDriver.parkWindowOnStageIfEnabled()`,
        //    or a brand-new `VirtualStageManager` + `GDDDaemon(autoEnsureOnStart: true)` restart!
        let offOut = await manager.handle(
            .configure(backend: StageBackendPreference.none, reason: "cli_stage_off"))
        #expect(offOut.ok == true)
        #expect(offOut.status?.activeMode == .keepBehind)
        #expect(offOut.status?.stageDisplay == nil)
        #expect(stagePrefsStore.loadSavedPrefs()?.backend == StageBackendPreference.none)

        let autoParkWhileOff = await manager.parkGeminiWindow(respectRecallHold: true)
        #expect(autoParkWhileOff.ok == true)
        #expect(autoParkWhileOff.status?.stageDisplay == nil)
        #expect(harness.state.withLock { $0.activeTokens.isEmpty } == true)

        let driver = GeminiDriver(
            displayController: harness,
            windowPositioner: harness,
            stageController: manager,
            stagePrefsStore: stagePrefsStore
        )
        await driver.parkWindowOnStageIfEnabled()
        #expect(await manager.statusSnapshot().stageDisplay == nil)

        // Simulate daemon restart reading persisted `config.json` (`backend == .none`):
        let restartedManager = VirtualStageManager(
            displayController: harness,
            windowPositioner: harness,
            prefsStore: winPrefsStore,
            stagePrefsStore: stagePrefsStore,
            systemEnvironmentReader: { _, _ in envState.withLock { $0 } },
            moveVerifyDelayNanoseconds: 0,
            topologySettleDelayNanoseconds: 0,
            daemonPID: 9521
        )
        #expect(await restartedManager.isBackendDisabledByPrefs() == true)
        let autoParkAfterRestart = await restartedManager.parkGeminiWindow(respectRecallHold: true)
        #expect(autoParkAfterRestart.status?.stageDisplay == nil)

        if isFilesystemUnixBindAllowed(in: tempDir) {
            let sockPath = tempDir.appendingPathComponent("restart.sock").path
            let lockPath = tempDir.appendingPathComponent("restart.lock").path
            let restartedDaemon = try makeTestDaemon(
                stateDir: tempDir, socketPath: sockPath, lockPath: lockPath,
                manager: restartedManager, autoEnsureOnStart: true
            )
            let runTask = Task { try await restartedDaemon.run(installSignalHandlers: false) }
            defer {
                restartedDaemon.requestStop()
                runTask.cancel()
            }
            let client = DaemonClient(
                stateDir: tempDir, socketPath: sockPath, timeoutMilliseconds: 500,
                enableAutoBootstrap: false)
            for _ in 0..<30 {
                if (try? await client.ping()) != nil { break }
                try await Task.sleep(nanoseconds: 20_000_000)
            }
            try await Task.sleep(nanoseconds: 60_000_000)
            let stAfterBoot = try await client.stage(.status)
            #expect(stAfterBoot.status?.stageDisplay == nil)
            #expect(stAfterBoot.status?.activeMode == .keepBehind)
            _ = try? await client.call(DaemonRPCRequest(method: .shutdown, identity: .resolved()))
            try await runTask.value
        }

        // 6. Calling `gdd stage on` (`.configure(backend: .auto, edge: .auto)`) restores `backend = .auto` on disk and brings stage back online!
        let reOnOut = await restartedManager.handle(
            .configure(backend: .auto, edge: .auto, reason: "cli_stage_on"))
        #expect(reOnOut.ok == true)
        #expect(reOnOut.status?.activeMode == .virtualStage)
        #expect(reOnOut.status?.stageDisplay != nil)
        #expect(stagePrefsStore.loadSavedPrefs()?.backend == .auto)

        // 7. Daemon shutdown (`.stop` with `daemon_shutdown` reason) does NOT clobber `backend = .auto` into `.none`!
        _ = await restartedManager.handle(StageDirective(action: .stop, reason: "daemon_shutdown"))
        #expect(stagePrefsStore.loadSavedPrefs()?.backend == .auto)

        // 8. Zero physical displays (headless pair) keeps cursor air-wall paused (`currentFenceGeometry == nil`)!
        let headlessHarness = MockStageHarness(
            displays: [], mainID: 0, windowFrame: StageRect(x: 0, y: 0, width: 1024, height: 700))
        let headlessMgr = VirtualStageManager(
            displayController: headlessHarness,
            windowPositioner: headlessHarness,
            moveVerifyDelayNanoseconds: 0,
            topologySettleDelayNanoseconds: 0
        )
        let headlessEnsured = await headlessMgr.ensureStage()
        #expect(headlessEnsured.ok == true)
        #expect(headlessMgr.currentFastSnapshot.isEnabled == false)
    }

    @Test(
        "V5.2 Secondary-display 30pt menu bar clearance: parking 1521x827 window onto 1600x864 right-edge stage succeeds with full 24px bottom inset"
    )
    func testSecondaryDisplayMenuBarClearanceOnAdaptiveSideStage() async throws {
        final class MenuBarClampingPositioner: GeminiWindowPositioning, @unchecked Sendable {
            private let harness: MockStageHarness
            private let secondaryMenuBarHeight: Double
            init(harness: MockStageHarness, secondaryMenuBarHeight: Double = 30.0) {
                self.harness = harness
                self.secondaryMenuBarHeight = secondaryMenuBarHeight
            }
            func readGeminiWindowFrame() -> StageRect? { harness.readGeminiWindowFrame() }
            func visibleMainDisplayFrame() -> StageRect? { harness.visibleMainDisplayFrame() }
            func isGeminiFrontmost() -> Bool { harness.isGeminiFrontmost() }
            func revealAndRaiseGeminiWindow() -> Bool { harness.revealAndRaiseGeminiWindow() }
            func setGeminiWindowSize(_ size: StageSize) -> Bool { harness.setGeminiWindowSize(size) }
            func setGeminiWindowOrigin(_ origin: StagePoint) -> Bool {
                var clamped = origin
                if let stage = harness.onlineDisplays().first(where: { !$0.isMain }),
                    origin.x >= stage.frame.minX - 1.0 && origin.x < stage.frame.maxX
                {
                    let minAllowedY = stage.frame.minY + secondaryMenuBarHeight
                    if clamped.y < minAllowedY { clamped.y = minAllowedY }
                }
                return harness.setGeminiWindowOrigin(clamped)
            }
        }

        let main = DisplayInfo(
            id: 6, frame: StageRect(x: 0, y: 0, width: 1920, height: 1080), isMain: true,
            isBuiltin: false, vendorNumber: 0x61A9, name: "Mi 27 NU")
        let harness = MockStageHarness(
            displays: [main], mainID: 6, windowFrame: StageRect(x: 366, y: 130, width: 1521, height: 827))
        let pos = MenuBarClampingPositioner(harness: harness, secondaryMenuBarHeight: 30.0)
        let manager = VirtualStageManager(
            displayController: harness,
            windowPositioner: pos,
            moveVerifyDelayNanoseconds: 0,
            topologySettleDelayNanoseconds: 0,
            daemonPID: 66222
        )

        let parked = await manager.parkGeminiWindow(respectRecallHold: false)
        #expect(parked.ok == true)
        #expect(parked.status?.activeMode == .virtualStage)
        #expect(parked.status?.attachedEdge == .right)
        #expect(
            parked.status?.stageDisplay?.frame == StageRect(x: 1920, y: 108, width: 1600, height: 864))
        #expect(parked.status?.isGeminiParked == true)
        #expect(parked.status?.windowState == .cloakedOnStage)
        #expect(parked.status?.degradedReason == nil)
        let wf = try #require(parked.status?.geminiWindowFrame)
        #expect(wf.minY >= 108.0 + 30.0)
        #expect(wf.maxY <= 108.0 + 864.0 - StageTopologyPlanner.safeWindowInset + 2.0)

        // Recalling restores original main-screen frame height (827):
        let recalled = await manager.recallGeminiWindow(reason: "verify_restore")
        #expect(recalled.ok == true)
        let restored = try #require(recalled.status?.geminiWindowFrame)
        #expect(restored.height == 827.0)
    }

    @Test(
        "V5.2 blind-review F2/F4/F5 regressions: fallback passthrough hotkey works, off-stage move failure never inflates topClearance, and park never overrides persistent stage off"
    )
    func testBlindReviewF2F4F5Regressions() async throws {
        // F2: Fallback monitor respects live modifierFlagsProvider for ctrl+opt passthrough hotkey:
        let host = StageRect(x: 0, y: 0, width: 1920, height: 1080)
        let stage = StageRect(x: 1920, y: 108, width: 1600, height: 864)
        let flagsBox = OSAllocatedUnfairLock<UInt64>(initialState: 0)
        let warpedBox = OSAllocatedUnfairLock<[StagePoint]>(initialState: [])
        let nowBox = OSAllocatedUnfairLock<UInt64>(initialState: 1_000_000_000)
        let wall = CursorWallController(
            allowSessionEventTap: false,
            cursorLocationProvider: { StagePoint(x: 1950, y: 400) },
            modifierFlagsProvider: { flagsBox.withLock { $0 } },
            warpHandler: { pt in warpedBox.withLock { $0.append(pt) } },
            uptimeNanosecondsProvider: { nowBox.withLock { $0 } },
            fallbackDebounceNanoseconds: 12_000_000
        )
        wall.updateSnapshot(
            CursorWallFastSnapshot(
                geometry: CursorFenceGeometry(
                    stageFrame: stage, mainFrame: host, attachedEdge: .right, hostFrame: host),
                cursorWallEnabled: true,
                passthroughHotkey: .ctrlOpt
            ))
        // Without hotkey: warps back to seam x=1919:
        #expect(wall.evaluateFallbackMonitorTick() == StagePoint(x: 1919, y: 400))
        // With ctrl+opt held (after debounce window): passes through without warping:
        nowBox.withLock { $0 += 20_000_000 }
        flagsBox.withLock { $0 = CGEventFlags([.maskControl, .maskAlternate]).rawValue }
        #expect(wall.evaluateFallbackMonitorTick() == nil)
        #expect(warpedBox.withLock { $0.count } == 1)

        // F4: When initial move onto a top-extended stage (`y = -120`) fails and leaves window on main screen (`x = 50, y = 120`),
        //     `relocateWindow` MUST NOT treat `120 - (-120) = 240pt` as menu bar clearance and shrink window down to 456pt!
        final class RejectFirstMovePositioner: GeminiWindowPositioning, @unchecked Sendable {
            private let harness: MockStageHarness
            private let attempts = OSAllocatedUnfairLock<Int>(initialState: 0)
            init(harness: MockStageHarness) { self.harness = harness }
            func readGeminiWindowFrame() -> StageRect? { harness.readGeminiWindowFrame() }
            func visibleMainDisplayFrame() -> StageRect? { harness.visibleMainDisplayFrame() }
            func isGeminiFrontmost() -> Bool { harness.isGeminiFrontmost() }
            func revealAndRaiseGeminiWindow() -> Bool { harness.revealAndRaiseGeminiWindow() }
            func setGeminiWindowSize(_ size: StageSize) -> Bool { harness.setGeminiWindowSize(size) }
            func setGeminiWindowOrigin(_ origin: StagePoint) -> Bool {
                let n = attempts.withLock { v -> Int in
                    v += 1
                    return v
                }
                if n == 1 { return false }
                return harness.setGeminiWindowOrigin(origin)
            }
        }
        let compact = DisplayInfo(
            id: 1,
            frame: StageRect(x: 0, y: 0, width: 1024, height: 640),
            isMain: true,
            isBuiltin: true,
            vendorNumber: 0x0610,
            name: "Scaled 1024x640"
        )
        let harnessF4 = MockStageHarness(
            displays: [compact],
            mainID: 1,
            windowFrame: StageRect(x: 50, y: 120, width: 900, height: 600)
        )
        let posF4 = RejectFirstMovePositioner(harness: harnessF4)
        let mgrF4 = VirtualStageManager(
            displayController: harnessF4,
            windowPositioner: posF4,
            systemEnvironmentReader: { _, _ in
                StageSystemEnvironment(
                    dockOrientation: .bottom,
                    hotCorners: HotCornerConfig(
                        topLeft: false,
                        topRight: false,
                        bottomLeft: true,
                        bottomRight: true
                    ),
                    axTrusted: true)
            },
            moveVerifyDelayNanoseconds: 0,
            topologySettleDelayNanoseconds: 0
        )
        let parkF4 = await mgrF4.parkGeminiWindow(respectRecallHold: false)
        #expect(parkF4.ok == true)
        #expect((parkF4.status?.geminiWindowFrame?.height ?? 0) >= 600.0)

        // F5: Persistent `stage off` (`backend = .none`) blocks BOTH auto-park and explicit `gdd stage park`!
        let tempDir = URL(
            fileURLWithPath: "/tmp/gdd-f5-park-\(UUID().uuidString.prefix(8))", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let prefsStore = StageUserPrefsStore(stateDir: tempDir)
        let main1080 = DisplayInfo(
            id: 6,
            frame: host,
            isMain: true,
            isBuiltin: false,
            vendorNumber: 0x61A9,
            name: "Mi 27 NU"
        )
        let harnessF5 = MockStageHarness(
            displays: [main1080],
            mainID: 6,
            windowFrame: StageRect(x: 200, y: 120, width: 1200, height: 760)
        )
        let mgrF5 = VirtualStageManager(
            displayController: harnessF5,
            windowPositioner: harnessF5,
            stagePrefsStore: prefsStore,
            moveVerifyDelayNanoseconds: 0,
            topologySettleDelayNanoseconds: 0
        )
        let offOut = await mgrF5.handle(
            .configure(backend: StageBackendPreference.none, reason: "cli_stage_off"))
        #expect(offOut.ok == true)
        let explicitParkWhileOff = await mgrF5.handle(.park)
        #expect(explicitParkWhileOff.ok == false)
        #expect(explicitParkWhileOff.errorCode == "STAGE_DISABLED_BY_PREFS")
        #expect(explicitParkWhileOff.status?.stageDisplay == nil)
        #expect(prefsStore.loadSavedPrefs()?.backend == StageBackendPreference.none)

        // R5 P1-4: Headless canvas persists `gdd stage edge left|corner` for external viewer sessions
        // while keeping pure-headless canvas at 1920x1080 @ (0, 0), then applies edge upon viewer connect.
        let headlessPrefsDir = URL(
            fileURLWithPath: "/tmp/gdd-r5-headless-edge-\(UUID().uuidString.prefix(8))", isDirectory: true
        )
        defer { try? FileManager.default.removeItem(at: headlessPrefsDir) }
        let headlessPrefs = StageUserPrefsStore(stateDir: headlessPrefsDir)
        let headlessEdgeHarness = MockStageHarness(
            displays: [], mainID: 0, windowFrame: StageRect(x: 120, y: 120, width: 1286, height: 800))
        let headlessEdgeMgr = VirtualStageManager(
            displayController: headlessEdgeHarness,
            windowPositioner: headlessEdgeHarness,
            stagePrefsStore: headlessPrefs,
            moveVerifyDelayNanoseconds: 0,
            topologySettleDelayNanoseconds: 0
        )
        let hEnsure = await headlessEdgeMgr.ensureStage()
        #expect(hEnsure.ok == true)
        #expect(hEnsure.status?.onlineDisplayCount == 1)
        #expect(hEnsure.status?.attachedEdge == nil)
        #expect(hEnsure.status?.stageDisplay?.frame == StageRect(x: 0, y: 0, width: 1920, height: 1080))

        let hLeft = await headlessEdgeMgr.handle(.configure(edge: .left, reason: "cli_stage_edge"))
        #expect(hLeft.ok == true)
        #expect(headlessPrefs.loadPrefs().edge == .left)
        #expect(hLeft.status?.stageDisplay?.frame == StageRect(x: 0, y: 0, width: 1920, height: 1080))

        let hCorner = await headlessEdgeMgr.handle(.configure(edge: .corner, reason: "cli_stage_edge"))
        #expect(hCorner.ok == true)
        #expect(headlessPrefs.loadPrefs().edge == .corner)
        headlessEdgeHarness.state.withLock { s in
            s.displays.append(main1080)
            s.mainID = main1080.id
        }
        let connectedOut = await headlessEdgeMgr.reconcileTopologyAfterSystemEvent(
            reason: "viewer_connected")
        #expect(connectedOut.ok == true)
        #expect(connectedOut.status?.attachedEdge == .diagonalCorner)
        #expect(connectedOut.status?.stageDisplay?.frame.origin == StagePoint(x: 1920, y: 1080))
    }

    @Test(
        "Dock/NotificationCenter bundle ID matching is locale-independent and foreground/re-click fallbacks recall parked Gemini"
    )
    @MainActor
    func bundleIDSurfaceMatchingAndForegroundReclickRecallFallbacks() async throws {
        // 1. Bundle ID matching works on localized Chinese macOS ("程序坞" / "通知中心") and rejects spoofed layer-0 "Dock".
        let dockBounds: [String: Any] = ["X": 0.0, "Y": 0.0, "Width": 1920.0, "Height": 1080.0]
        let bannerBounds: [String: Any] = ["X": 1580.0, "Y": 32.0, "Width": 330.0, "Height": 96.0]
        let fakeAppBounds: [String: Any] = ["X": 0.0, "Y": 980.0, "Width": 1920.0, "Height": 100.0]

        let chineseDockList: [[String: Any]] = [
            [
                kCGWindowAlpha as String: NSNumber(value: 1.0),
                kCGWindowBounds as String: dockBounds,
                kCGWindowOwnerName as String: "程序坞",
                kCGWindowOwnerPID as String: NSNumber(value: 1001),
                kCGWindowLayer as String: NSNumber(value: 20),
            ]
        ]
        #expect(
            StageEventMonitor.isCursorOverDockOrNotificationWindow(
                at: StagePoint(x: 960, y: 1050),
                windowList: chineseDockList,
                bundleIdentifierForPID: { $0 == 1001 ? "com.apple.dock" : nil }
            ) == true
        )

        let chineseNotificationList: [[String: Any]] = [
            [
                kCGWindowAlpha as String: NSNumber(value: 1.0),
                kCGWindowBounds as String: bannerBounds,
                kCGWindowOwnerName as String: "通知中心",
                kCGWindowOwnerPID as String: NSNumber(value: 1002),
                kCGWindowLayer as String: NSNumber(value: 25),
            ]
        ]
        #expect(
            StageEventMonitor.isCursorOverDockOrNotificationWindow(
                at: StagePoint(x: 1740, y: 72),
                windowList: chineseNotificationList,
                bundleIdentifierForPID: { $0 == 1002 ? "com.apple.notificationcenterui" : nil }
            ) == true
        )

        let spoofedDockList: [[String: Any]] = [
            [
                kCGWindowAlpha as String: NSNumber(value: 1.0),
                kCGWindowBounds as String: fakeAppBounds,
                kCGWindowOwnerName as String: "Dock",
                kCGWindowOwnerPID as String: NSNumber(value: 2001),
                kCGWindowLayer as String: NSNumber(value: 0),
            ]
        ]
        #expect(
            StageEventMonitor.isCursorOverDockOrNotificationWindow(
                at: StagePoint(x: 960, y: 1050),
                windowList: spoofedDockList,
                bundleIdentifierForPID: { $0 == 2001 ? "com.example.spoofed" : nil }
            ) == false
        )

        // Layer-0 normal app covering a point above Dock/NotificationCenter blocks match.
        let coveredByNormalAppList: [[String: Any]] = [
            [
                kCGWindowAlpha as String: NSNumber(value: 1.0),
                kCGWindowBounds as String: fakeAppBounds,
                kCGWindowOwnerName as String: "App",
                kCGWindowOwnerPID as String: NSNumber(value: 2002),
                kCGWindowLayer as String: NSNumber(value: 0),
            ],
            [
                kCGWindowAlpha as String: NSNumber(value: 1.0),
                kCGWindowBounds as String: dockBounds,
                kCGWindowOwnerName as String: "程序坞",
                kCGWindowOwnerPID as String: NSNumber(value: 1001),
                kCGWindowLayer as String: NSNumber(value: 20),
            ],
        ]
        #expect(
            StageEventMonitor.isCursorOverDockOrNotificationWindow(
                at: StagePoint(x: 960, y: 1050),
                windowList: coveredByNormalAppList,
                bundleIdentifierForPID: { pid in
                    if pid == 2002 { return "com.example.normalapp" }
                    if pid == 1001 { return "com.apple.dock" }
                    return nil
                }
            ) == false
        )

        // 2. Re-clicking Dock while Gemini is ALREADY frontmost & parked recalls window even under active automation.
        let mainDisplay = makePrimaryMacBookDisplay()
        let rememberedFrame = StageRect(x: 160, y: 90, width: 1280, height: 800)
        let harness = MockStageHarness(displays: [mainDisplay], mainID: 1, windowFrame: rememberedFrame)
        harness.state.withLock {
            $0.visibleMainFrame = StageRect(x: 0, y: 38, width: 1920, height: 972)
        }
        let gate = StageAutomationState()
        let manager = VirtualStageManager(
            displayController: harness,
            windowPositioner: harness,
            automationState: gate,
            moveVerifyDelayNanoseconds: 0,
            topologySettleDelayNanoseconds: 0,
            daemonPID: 7171
        )
        _ = await manager.parkGeminiWindow()
        #expect(await manager.statusSnapshot().isGeminiParked == true)

        let monitor = StageEventMonitor(
            manager: manager,
            automationState: gate,
            displayController: harness,
            windowPositioner: harness,
            dockReclickSettleNanoseconds: 15_000_000,
            idleFallbackDelayNanoseconds: 20_000_000,
            systemSummonSurfaceResolver: { pt in pt.y >= 1010 }
        )
        monitor.start()
        defer { monitor.stop() }

        // 2a. User clicks another app in Dock -> Gemini deactivates before settle -> must NOT summon Gemini.
        gate.begin()
        harness.state.withLock { $0.isFrontmost = true }
        monitor.handleGlobalLeftMouseUp(cursorLocationOverride: StagePoint(x: 960, y: 1050))
        harness.state.withLock { $0.isFrontmost = false }
        try await Task.sleep(nanoseconds: 40_000_000)
        #expect(await manager.statusSnapshot().isGeminiParked == true)

        // 2b. User re-clicks Gemini in Dock -> Gemini stays frontmost through settle -> summons immediately.
        harness.state.withLock { $0.isFrontmost = true }
        monitor.handleGlobalLeftMouseUp(cursorLocationOverride: StagePoint(x: 960, y: 1050))
        for _ in 0..<30 {
            if await manager.statusSnapshot().isGeminiParked == false { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        #expect(await manager.statusSnapshot().isGeminiParked == false)
        #expect(await manager.statusSnapshot().windowState == .foregroundMain)
        #expect(gate.latestHumanSummonMs() != nil)
        gate.end(nowMs: StageAutomationState.currentEpochMs() - 1_000)

        // 3. Automation ends while Gemini is already frontmost & parked -> idle-release fallback recalls window.
        harness.state.withLock { $0.isFrontmost = false }
        _ = await manager.parkGeminiWindow()
        #expect(await manager.statusSnapshot().isGeminiParked == true)

        gate.begin()
        harness.state.withLock { $0.isFrontmost = true }
        // While automation is active, idle-only keeper fallback must NOT touch the window.
        let skippedWhileActive = await manager.summonIfFrontmostAndParkedWhileIdle()
        #expect(skippedWhileActive == nil)
        #expect(await manager.statusSnapshot().isGeminiParked == true)

        // Once automation ends cleanly (past tail debounce), registered idleReleaseHandler triggers fallback summon.
        gate.end(nowMs: StageAutomationState.currentEpochMs() - 1_000)
        for _ in 0..<30 {
            if await manager.statusSnapshot().isGeminiParked == false { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        #expect(await manager.statusSnapshot().isGeminiParked == false)
        #expect(await manager.statusSnapshot().windowState == .foregroundMain)

        // 4. Direct keeper fallback recalls frontmost+parked Gemini when idle, and preserves non-frontmost parked state.
        harness.state.withLock { $0.isFrontmost = false }
        _ = await manager.parkGeminiWindow()
        #expect(await manager.summonIfFrontmostAndParkedWhileIdle() == nil)
        #expect(await manager.statusSnapshot().isGeminiParked == true)

        harness.state.withLock { $0.isFrontmost = true }
        let recalled = await manager.summonIfFrontmostAndParkedWhileIdle(
            source: "foreground_parked_keeper")
        #expect(recalled?.ok == true)
        #expect(await manager.statusSnapshot().isGeminiParked == false)
        #expect(await manager.statusSnapshot().windowState == .foregroundMain)

        // 5. P1-2 blind-review guard: Gemini Dock item attribute classifier rejects folder stacks / Trash / other apps,
        //    NotificationCenter banners do not satisfy Dock-reclick check, and re-click preserves recallHoldReason.
        #expect(
            StageEventMonitor.isGeminiDockItemAttributes(
                role: "AXDockItem", subrole: "AXApplicationDockItem", title: "Gemini",
                urlPath: "/Applications/Gemini.app/") == true)
        #expect(
            StageEventMonitor.isGeminiDockItemAttributes(
                role: "AXDockItem", subrole: "AXFolderDockItem", title: "Downloads",
                urlPath: "/Users/test/Downloads") == false)
        #expect(
            StageEventMonitor.isGeminiDockItemAttributes(
                role: "AXDockItem", subrole: "AXTrashDockItem", title: "Trash", urlPath: nil) == false)
        #expect(
            StageEventMonitor.isGeminiDockItemAttributes(
                role: "AXDockItem", subrole: "AXApplicationDockItem", title: "Safari",
                urlPath: "/Applications/Safari.app/") == false)
        #expect(
            StageEventMonitor.isCursorOverGeminiDockItem(
                at: StagePoint(x: 1850, y: 120),
                windowList: [
                    [
                        kCGWindowAlpha as String: NSNumber(value: 1.0),
                        kCGWindowBounds as String: CGRect(x: 1550, y: 40, width: 350, height: 120)
                            .dictionaryRepresentation,
                        kCGWindowOwnerPID as String: NSNumber(value: 2002),
                        kCGWindowLayer as String: NSNumber(value: 25),
                    ]
                ],
                bundleIdentifierForPID: { $0 == 2002 ? "com.apple.notificationcenterui" : nil }) == false)

        // Re-click while an active recallHoldReason ("needs_approval") is held MUST preserve recallHoldReason!
        harness.state.withLock { $0.isFrontmost = false }
        _ = await manager.parkGeminiWindow()
        _ = await manager.recallGeminiWindow(reason: "needs_approval")
        #expect(await manager.statusSnapshot().recallHoldReason == "needs_approval")
        _ = await manager.summonToMainDisplayPreservingRecallHold(source: "human_dock_reclick_fallback")
        #expect(await manager.statusSnapshot().recallHoldReason == "needs_approval")
    }

    @Test(
        "v5.4 Wave C: CursorWallController 8ms/2pt warp throttle preserves event.location clamp and hot-upgrades nseventFallback -> cgeventtap on axTrusted recovery"
    )
    func waveCCursorWallWarpThrottleAndHotUpgradeOnAXRecovery() async throws {
        struct SimState: Sendable {
            var nowNs: UInt64 = 1_000_000_000
            var warps: [StagePoint] = []
            var allowTapCreation: Bool = false
            var axTrusted: Bool = false
        }
        let sim = OSAllocatedUnfairLock<SimState>(initialState: SimState())
        let geom = CursorFenceGeometry(
            stageFrame: StageRect(x: 1920, y: 120, width: 1440, height: 840),
            mainFrame: StageRect(x: 0, y: 0, width: 1920, height: 1080),
            attachedEdge: .right,
            hostFrame: StageRect(x: 0, y: 0, width: 1920, height: 1080)
        )
        let ctrl = CursorWallController(
            allowSessionEventTap: true,
            tapCreator: { _, _ in
                guard sim.withLock({ $0.allowTapCreation }) else { return nil }
                var ctx = CFMachPortContext(
                    version: 0, info: nil, retain: nil, release: nil, copyDescription: nil)
                return CFMachPortCreate(kCFAllocatorDefault, { _, _, _, _ in }, &ctx, nil)
            },
            tapEnabler: { _, _ in },
            warpHandler: { pt in sim.withLock { $0.warps.append(pt) } },
            uptimeNanosecondsProvider: { sim.withLock { $0.nowNs } }
        )
        ctrl.updateSnapshot(
            CursorWallFastSnapshot(geometry: geom, cursorWallEnabled: true, passthroughHotkey: .ctrlOpt))

        // 1. Hot-path warp throttle (8ms / >= 2pt): event.location is ALWAYS rewritten, while warpHandler IPC is throttled.
        let ev1 = try #require(
            CGEvent(
                mouseEventSource: nil, mouseType: .mouseMoved,
                mouseCursorPosition: CGPoint(x: 1950, y: 400), mouseButton: .left))
        #expect(ctrl.handleSimulatedEvent(type: .mouseMoved, event: ev1) == StagePoint(x: 1919, y: 400))
        #expect(StagePoint(ev1.location) == StagePoint(x: 1919, y: 400))
        #expect(sim.withLock { $0.warps.count } == 1)

        // +3ms (< 8ms) with big Y move: event.location clamped, warp throttled.
        sim.withLock { $0.nowNs += 3_000_000 }
        let ev2 = try #require(
            CGEvent(
                mouseEventSource: nil, mouseType: .mouseMoved,
                mouseCursorPosition: CGPoint(x: 1960, y: 420), mouseButton: .left))
        #expect(ctrl.handleSimulatedEvent(type: .mouseMoved, event: ev2) == StagePoint(x: 1919, y: 420))
        #expect(StagePoint(ev2.location) == StagePoint(x: 1919, y: 420))
        #expect(sim.withLock { $0.warps.count } == 1)

        // +9ms (>= 8ms) but < 2pt delta (400 -> 401): event.location clamped, warp still suppressed.
        sim.withLock { $0.nowNs += 6_000_000 }
        let ev3 = try #require(
            CGEvent(
                mouseEventSource: nil, mouseType: .mouseMoved,
                mouseCursorPosition: CGPoint(x: 1960, y: 401), mouseButton: .left))
        #expect(ctrl.handleSimulatedEvent(type: .mouseMoved, event: ev3) == StagePoint(x: 1919, y: 401))
        #expect(StagePoint(ev3.location) == StagePoint(x: 1919, y: 401))
        #expect(sim.withLock { $0.warps.count } == 1)

        // +9ms total (>= 8ms) with >= 2pt delta (400 -> 405): warp executes!
        let ev4 = try #require(
            CGEvent(
                mouseEventSource: nil, mouseType: .mouseMoved,
                mouseCursorPosition: CGPoint(x: 1960, y: 405), mouseButton: .left))
        #expect(ctrl.handleSimulatedEvent(type: .mouseMoved, event: ev4) == StagePoint(x: 1919, y: 405))
        #expect(sim.withLock { $0.warps.count } == 2)

        // +35ms (>= 32ms resync safety net) even at 0pt delta: warp executes!
        sim.withLock { $0.nowNs += 35_000_000 }
        let ev5 = try #require(
            CGEvent(
                mouseEventSource: nil, mouseType: .mouseMoved,
                mouseCursorPosition: CGPoint(x: 1960, y: 405), mouseButton: .left))
        #expect(ctrl.handleSimulatedEvent(type: .mouseMoved, event: ev5) == StagePoint(x: 1919, y: 405))
        #expect(sim.withLock { $0.warps.count } == 3)

        // 2. Automatic hot-upgrade from .nseventFallback -> .cgeventtap when Accessibility trust recovers!
        await MainActor.run {
            ctrl.start(installFallbackMonitorOnMainThread: true)
        }
        #expect(ctrl.diagnosticState.backend == .nseventFallback)
        #expect(ctrl.tryUpgradeToEventTapIfNeeded() == false)
        #expect(ctrl.diagnosticState.backend == .nseventFallback)

        let harness = MockStageHarness(
            displays: [makePrimaryMacBookDisplay()],
            mainID: 1,
            windowFrame: StageRect(x: 200, y: 120, width: 1100, height: 800)
        )
        let manager = VirtualStageManager(
            displayController: harness,
            windowPositioner: harness,
            systemEnvironmentReader: { _, _ in
                StageSystemEnvironment(
                    dockOrientation: .bottom, hotCorners: HotCornerConfig(),
                    axTrusted: sim.withLock { $0.axTrusted })
            },
            moveVerifyDelayNanoseconds: 0,
            topologySettleDelayNanoseconds: 0
        )
        let subId = UUID()
        let wallCtrlRef = ctrl
        manager.updateWallDiagnostics(ctrl.diagnosticState)
        manager.registerWallBindings(
            subscriberID: subId,
            sink: { snap, reset in wallCtrlRef.updateSnapshot(snap, resetCircuitBreaker: reset) },
            upgradeIfNeeded: {
                if wallCtrlRef.tryUpgradeToEventTapIfNeeded() {
                    manager.updateWallDiagnostics(wallCtrlRef.diagnosticState)
                }
            }
        )
        _ = await manager.ensureStage()
        #expect(await manager.statusSnapshot().cursorWallBackend == CursorWallBackend.nseventFallback)

        // Simulate user granting Accessibility trust -> next ensureStage() hot-upgrades immediately to .cgeventtap!
        sim.withLock {
            $0.allowTapCreation = true
            $0.axTrusted = true
        }
        _ = await manager.ensureStage()
        #expect(ctrl.diagnosticState.backend == .cgeventtap)
        #expect(await manager.statusSnapshot().cursorWallBackend == CursorWallBackend.cgeventtap)
        ctrl.stop()
    }

    @Test(
        "CursorWallFastSnapshot.evaluatePoint enforces single-axis seams, diagonal nearest-display clamp, hot corners, and NaN/Infinity guards"
    )
    func cursorWallFastSnapshotSeamDiagonalHotCornersAndNaNGuards() {
        let host = StageRect(x: 0, y: 0, width: 1920, height: 1080)
        func makeSnap(
            stage: StageRect, main: StageRect = host, others: [StageRect] = [],
            edge: StageAttachedEdge? = nil, hostFrame: StageRect? = nil
        ) -> CursorWallFastSnapshot {
            CursorWallFastSnapshot(
                geometry: CursorFenceGeometry(
                    stageFrame: stage, mainFrame: main, otherPhysicalFrames: others,
                    attachedEdge: edge, hostFrame: hostFrame),
                cursorWallEnabled: true, passthroughHotkey: .ctrlOpt)
        }
        // Right, left, top single-axis seams preserve glide axis.
        let rightSnap = makeSnap(stage: StageRect(x: 1920, y: 108, width: 1360, height: 864))
        #expect(
            rightSnap.evaluatePoint(x: 1942, y: 315, flagsRaw: 0, userData: 0)
                == StagePoint(x: 1919, y: 315))
        let leftSnap = makeSnap(stage: StageRect(x: -1360, y: 108, width: 1360, height: 864))
        #expect(
            leftSnap.evaluatePoint(x: -30, y: 612, flagsRaw: 0, userData: 0) == StagePoint(x: 0, y: 612))
        let topSnap = makeSnap(stage: StageRect(x: 280, y: -720, width: 1360, height: 720))
        #expect(
            topSnap.evaluatePoint(x: 745, y: -24, flagsRaw: 0, userData: 0) == StagePoint(x: 745, y: 0))

        // Diagonal corner & all 4 macOS hot corners preserved.
        let diagSnap = makeSnap(stage: StageRect(x: 1920, y: 1080, width: 1440, height: 900))
        #expect(
            diagSnap.evaluatePoint(x: 1955, y: 1120, flagsRaw: 0, userData: 0)
                == StagePoint(x: 1919, y: 1079))
        for safePt in [
            StagePoint(x: 0, y: 0), StagePoint(x: 1919, y: 0), StagePoint(x: 0, y: 1079),
            StagePoint(x: 1919, y: 1079),
        ] {
            #expect(diagSnap.evaluatePoint(x: safePt.x, y: safePt.y, flagsRaw: 0, userData: 0) == nil)
        }

        // Dual physical monitors: never intercepts real secondary display, clamps diagonal stage to nearest physical monitor.
        let rightMonitor = StageRect(x: 1920, y: 0, width: 2560, height: 1440)
        let dualDiagSnap = makeSnap(
            stage: StageRect(x: 4480, y: 1440, width: 1600, height: 1024), others: [rightMonitor])
        #expect(dualDiagSnap.evaluatePoint(x: 2600, y: 720, flagsRaw: 0, userData: 0) == nil)
        #expect(
            dualDiagSnap.evaluatePoint(x: 4484, y: 1445, flagsRaw: 0, userData: 0)
                == StagePoint(x: 4479, y: 1439))

        // NaN / Infinity / invalid frame guards return nil.
        #expect(diagSnap.evaluatePoint(x: .nan, y: 1085, flagsRaw: 0, userData: 0) == nil)
        #expect(diagSnap.evaluatePoint(x: 1925, y: .infinity, flagsRaw: 0, userData: 0) == nil)
        let invalidSnap = makeSnap(stage: StageRect(x: .nan, y: 1080, width: 1440, height: 900))
        #expect(invalidSnap.isEnabled == false)
        #expect(invalidSnap.evaluatePoint(x: 1925, y: 1085, flagsRaw: 0, userData: 0) == nil)
    }
}
