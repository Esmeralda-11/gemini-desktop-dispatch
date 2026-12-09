@preconcurrency import ApplicationServices
import CoreGraphics
import CVirtualDisplayBridge
import Darwin
import Foundation
import GDDCore
@testable import GeminiAX
import os
import Testing

@_silgen_name("flock")
private func testPosixFlock(_ fd: Int32, _ operation: Int32) -> Int32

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
        state.withLock { s in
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

    func reconfigureVirtualDisplay(token: UUID, width: Int, height: Int, refreshRate: Double, hiDPI: Bool) throws {
        try state.withLock { s in
            if s.failNextReconfigure {
                s.failNextReconfigure = false
                s.eventLog.append("reconfigureVirtualDisplayFailed")
                throw VirtualStageError.virtualDisplayReconfigureFailed("simulated reconfigure failure")
            }
            guard let id = s.activeTokens[token],
                  let idx = s.displays.firstIndex(where: { $0.id == id }) else {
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
                throw VirtualStageError.virtualDisplayReconfigureFailed("simulated origin configuration failure")
            }
            for item in origins {
                if let idx = s.displays.firstIndex(where: { $0.id == item.displayID }) {
                    s.displays[idx].frame.x = item.origin.x
                    s.displays[idx].frame.y = item.origin.y
                }
            }
            let latestStageID = origins.last?.displayID ?? s.mainID
            let intendedMainID = origins.first(where: { $0.origin == StagePoint(x: 0, y: 0) })?.displayID ?? origins.first?.displayID ?? s.mainID

            if !s.initialConfigureDone {
                s.initialConfigureDone = true
                switch s.usurpation {
                case .none:
                    s.mainID = intendedMainID
                case .recoverAfterCorrection, .persistentUsurpation:
                    // Simulate rogue WindowServer promoting the newly attached virtual display to main!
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
                    // Simulate macOS AXUIElementSetAttributeValue returning .success while WindowServer clamps/ignores move!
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
                // Always lies with `true` (AXError.success) without moving the window off the primary screen.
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
            s.eventLog.append("setWindowSize(\(Int(size.width)),\(Int(size.height)))#\(s.setSizeCallCount)")
            guard var frame = s.windowFrame else { return false }
            frame.width = size.width
            frame.height = size.height
            s.windowFrame = frame
            return true
        }
    }
}

@Suite("VirtualStageManager Anti-Usurpation, 30ms Move Verification, Daemon IPC & Multi-Display FocusGuard", .serialized)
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

    /// Probes whether the current test runner Seatbelt profile allows filesystem `bind()` on `AF_UNIX`.
    private func isFilesystemUnixBindAllowed(in dir: URL) -> Bool {
        try? GDDPaths.ensurePrivateDirectory(dir)
        let probePath = dir.appendingPathComponent("probe.sock").path
        _ = Darwin.unlink(probePath)
        guard var addr = StageClient.makeUnixSockAddr(path: probePath) else { return false }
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

    /// Sends one `StageIPCRequest` through a real kernel `AF_UNIX` `socketpair` into `daemon.handleClientConnection`.
    private func sendOverUnixSocketPair(
        _ request: StageIPCRequest,
        to daemon: VirtualStageDaemon
    ) async throws -> StageIPCResponse {
        var fds: [Int32] = [-1, -1]
        #expect(Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
        let clientFD = fds[0]
        let serverFD = fds[1]
        defer { _ = Darwin.close(clientFD) }

        async let serverDone: Void = daemon.handleClientConnection(clientFD: serverFD)
        let clientResult = await Task.detached(priority: .userInitiated) {
            StageClient.exchange(request, overConnectedFD: clientFD, timeoutMilliseconds: 1_500)
        }.value
        await serverDone
        return try #require(clientResult.ipcResponse)
    }

    @Test("CVirtualDisplayBridge safe null/dimension guards and runtime probe do not crash or leak")
    func cVirtualDisplayBridgeNullAndBoundsSafety() {
        let avail1 = gdd_vd_is_available()
        let avail2 = gdd_vd_is_available()
        #expect(avail1 == avail2)
        #expect(gdd_vd_display_id(nil) == kCGNullDirectDisplay)
        gdd_vd_destroy(nil)

        // Verify lower/upper dimension bounds (320..7680 x 240..4320) & null out-pointer safety.
        for (badW, badH) in [(0 as UInt32, 0 as UInt32), (319, 240), (320, 239), (7681, 1080), (1920, 4321)] {
            var outID: CGDirectDisplayID = 99
            var rawErr: UnsafePointer<CChar>? = nil
            let handle = gdd_vd_create("InvalidTest", badW, badH, .nan, true, 1, 1, 1, &outID, &rawErr)
            #expect(handle == nil)
            #expect(outID == kCGNullDirectDisplay)
            #expect(rawErr != nil)
        }
        #expect(gdd_vd_create("NullOutPtrs", 100, 100, -10.0, false, 1, 1, 1, nil, nil) == nil)

        // Reconfigure boundary checks reject invalid dimensions without dereferencing handle.
        if let dummyPtr = OpaquePointer(bitPattern: 0x1) {
            var reconfigErr: UnsafePointer<CChar>? = nil
            #expect(gdd_vd_reconfigure(dummyPtr, 319, 240, 60.0, false, &reconfigErr) == false)
            #expect(reconfigErr != nil)
            reconfigErr = nil
            #expect(gdd_vd_reconfigure(dummyPtr, 7681, 1080, 60.0, false, &reconfigErr) == false)
            #expect(reconfigErr != nil)
        }
    }

    @Test("Dual-display anti-usurpation guard recovers within 2 retries and rolls back virtual display immediately on persistent usurpation")
    func antiUsurpationRecoveryAndRollback() async {
        // 1. Recoverable usurpation on 2nd corrective transaction -> keeps virtual stage online & mainID == 1.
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
        #expect(recoveredResp.status?.stageDisplay?.frame == StageRect(x: 1920, y: 1080, width: 1456, height: 944))
        #expect(recoverableHarness.state.withLock { $0.correctionCalls } == 2)
        #expect(recoverableHarness.state.withLock { $0.activeTokens.count } == 1)

        // 2. Persistent usurpation across all 2 corrective retries -> immediately destroys virtual screen & degrades to keep_behind!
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
        #expect(rolledBackResp.status?.degradedReason == StageFallbackReason.usurpedMainDisplayRollback.rawValue)
        #expect(persistentHarness.state.withLock { $0.activeTokens.isEmpty } == true)
        #expect(persistentHarness.mainDisplayID() == 1)

        // 3. Headless Mac builds primary (1920x1080 @ 0,0) + diagonal stage pair and dynamically resizes stage when window grows to 1600px!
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
        let pairResp = await headlessManager.ensureStage()
        #expect(pairResp.ok == true)
        #expect(pairResp.status?.onlineDisplayCount == 2)
        #expect(pairResp.status?.stageDisplay?.frame == StageRect(x: 1920, y: 1080, width: 1440, height: 900))

        // Widen Gemini.app window to 1600x900 -> parkGeminiWindow dynamically reconfigures stage to 1760x1024 and parks!
        headlessHarness.state.withLock { $0.windowFrame = StageRect(x: 40, y: 40, width: 1600, height: 900) }
        let resizedPark = await headlessManager.parkGeminiWindow()
        #expect(resizedPark.ok == true)
        #expect(resizedPark.status?.isGeminiParked == true)
        #expect(resizedPark.status?.stageDisplay?.frame.width == 1760)
        #expect(resizedPark.status?.stageDisplay?.frame.height == 1024)
    }

    @Test("Post-move strong verification catches silent AXError.success rejection, retries to success, and fails explicitly when permanently clamped")
    func postMoveStrongCoordinateVerificationAndRetry() async {
        // 1. First 2 AX position writes return true while WindowServer silently ignores them; 3rd attempt lands on stage!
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

        // 2. Permanent silent rejection: setGeminiWindowOrigin always returns true, but read-back stays at (80, 80).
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

    @Test("VirtualStageDaemon enforces 0600 lock/socket, single-instance guard, and recalls Gemini.app onto primary display BEFORE destroying virtual stage")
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
        let daemon = VirtualStageDaemon(stateDir: tempRoot, manager: manager)

        let createdStageID: UInt32
        if isFilesystemUnixBindAllowed(in: tempRoot) {
            // Full filesystem bind + StageClient path (runs on host VerifyGate & unsandboxed environments).
            let daemonTask = Task {
                try await daemon.run(installSignalHandlers: false)
            }
            let client = StageClient(stateDir: tempRoot, timeoutMilliseconds: 1_000)
            var ready = false
            for _ in 0..<40 {
                if !client.status().isUnavailable {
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

            // Duplicate daemon instance on same stateDir MUST fail immediately via stage.lock!
            let duplicateDaemon = VirtualStageDaemon(stateDir: tempRoot, manager: manager)
            do {
                try await duplicateDaemon.run(installSignalHandlers: false)
                Issue.record("Expected VirtualStageError.daemonAlreadyRunning")
            } catch let err as VirtualStageError {
                if case .daemonAlreadyRunning = err {} else {
                    Issue.record("Expected .daemonAlreadyRunning, got \(err)")
                }
            }

            let parkResp = try #require(client.park().ipcResponse)
            #expect(parkResp.ok == true)
            #expect(parkResp.status?.isGeminiParked == true)
            createdStageID = try #require(parkResp.status?.stageDisplay?.id)

            harness.state.withLock { $0.eventLog.removeAll() }

            let stopResp = try #require(client.stop().ipcResponse)
            #expect(stopResp.ok == true)
            try await daemonTask.value
        } else {
            // Seatbelt `(deny network*)` sandbox fallback: verify 0600 stage.lock mutual exclusion on disk
            // and drive the exact StageClient <-> VirtualStageDaemon wire framing over a kernel AF_UNIX socketpair!
            try daemon.acquireSingleInstanceLock()
            defer { daemon.cleanupDescriptors() }

            var lockStat = Darwin.stat()
            #expect(Darwin.lstat(daemon.lockPath, &lockStat) == 0)
            #expect((lockStat.st_mode & 0o777) == 0o600)

            let duplicateDaemon = VirtualStageDaemon(stateDir: tempRoot, manager: manager)
            #expect(throws: VirtualStageError.self) {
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
        let recallVerifyIdx = try #require(events.indices.filter { events[$0].hasPrefix("readWindowFrame(") && $0 > recallSetIdx }.first)
        let destroyIdx = try #require(events.firstIndex(of: "destroyVirtualDisplay(\(createdStageID))"))

        // Crucial invariant: recall write -> recall read-back verify -> destroy virtual display!
        #expect(recallSetIdx < recallVerifyIdx)
        #expect(recallVerifyIdx < destroyIdx)

        let finalFrame = try #require(harness.readGeminiWindowFrame())
        #expect(StageRect(x: 0, y: 0, width: 1920, height: 1080).contains(finalFrame.center) == true)
    }

    @Test("FocusGuard multi-display upgrade: zero primary raise on cross-screen virtual stage coexistence vs immediate raise on same-screen occlusion")
    func focusGuardMultiDisplayCoexistenceVsSameScreenOcclusion() async {
        // 1. GDD_STAGE_MODE environment resolution & full backward compatibility with GDD_BACKGROUND_HIDE / GDD_AUTO_HIDE.
        #expect(FocusGuard.backgroundWindowStrategy(environment: [:]) == .keepBehind)
        #expect(FocusGuard.backgroundWindowStrategy(environment: [:], virtualStageActive: true) == .virtualStage)
        #expect(FocusGuard.backgroundWindowStrategy(environment: ["GDD_STAGE_MODE": "auto"], virtualStageActive: false) == .keepBehind)
        #expect(FocusGuard.backgroundWindowStrategy(environment: ["GDD_STAGE_MODE": "auto"], virtualStageActive: true) == .virtualStage)
        #expect(FocusGuard.backgroundWindowStrategy(environment: ["GDD_STAGE_MODE": "virtual_stage"], virtualStageActive: false) == .virtualStage)
        #expect(FocusGuard.backgroundWindowStrategy(environment: ["GDD_STAGE_MODE": "keep_behind"], virtualStageActive: true) == .keepBehind)
        #expect(FocusGuard.backgroundWindowStrategy(environment: ["GDD_STAGE_MODE": "auto_hide"], virtualStageActive: true) == .autoHide)
        #expect(FocusGuard.isAutoHideEnabled(environment: ["GDD_STAGE_MODE": "auto_hide"]) == true)
        #expect(FocusGuard.isAutoHideEnabled(environment: ["GDD_STAGE_MODE": "virtual_stage"]) == false)
        #expect(FocusGuard.isAutoHideEnabled(environment: ["GDD_BACKGROUND_HIDE": "1"]) == true)

        // 2. Pure spatial Z-order overlap check (`isGeminiOverlappingAbovePreviousWindow`).
        let userPrimaryEntry = LayerZeroWindowEntry(
            pid: 4242,
            frame: CGRect(x: 60, y: 60, width: 1440, height: 900),
            displayID: 1
        )
        let geminiOnVirtualStageEntry = LayerZeroWindowEntry(
            pid: 9999,
            frame: CGRect(x: 2005, y: 1140, width: 1286, height: 820),
            displayID: 500
        )
        let geminiOnPrimaryOverlappingEntry = LayerZeroWindowEntry(
            pid: 9999,
            frame: CGRect(x: 200, y: 140, width: 1200, height: 780),
            displayID: 1
        )
        let geminiOnPrimarySideBySideEntry = LayerZeroWindowEntry(
            pid: 9999,
            frame: CGRect(x: 1520, y: 60, width: 380, height: 700),
            displayID: 1
        )
        let geminiStraddlingBoundaryEntry = LayerZeroWindowEntry(
            pid: 9999,
            frame: CGRect(x: 1400, y: 400, width: 800, height: 600),
            displayID: 500
        )

        // Cross-display coexistence (even when Gemini is topmost index 0 in CGWindowList!): returns FALSE -> zero raises!
        #expect(
            FocusGuard.isGeminiOverlappingAbovePreviousWindow(
                entries: [geminiOnVirtualStageEntry, userPrimaryEntry],
                previousPID: 4242,
                geminiPID: 9999
            ) == false
        )

        // Same-display overlapping + Gemini above -> TRUE!
        #expect(
            FocusGuard.isGeminiOverlappingAbovePreviousWindow(
                entries: [geminiOnPrimaryOverlappingEntry, userPrimaryEntry],
                previousPID: 4242,
                geminiPID: 9999
            ) == true
        )

        // Same-display non-overlapping + Gemini above -> TRUE (same display rule)!
        #expect(
            FocusGuard.isGeminiOverlappingAbovePreviousWindow(
                entries: [geminiOnPrimarySideBySideEntry, userPrimaryEntry],
                previousPID: 4242,
                geminiPID: 9999
            ) == true
        )

        // Different display IDs, but window physically straddles screen border and intersects user's window -> TRUE!
        #expect(
            FocusGuard.isGeminiOverlappingAbovePreviousWindow(
                entries: [geminiStraddlingBoundaryEntry, userPrimaryEntry],
                previousPID: 4242,
                geminiPID: 9999
            ) == true
        )

        // Same-display, but Gemini is BEHIND user's window -> FALSE!
        #expect(
            FocusGuard.isGeminiOverlappingAbovePreviousWindow(
                entries: [userPrimaryEntry, geminiOnPrimaryOverlappingEntry],
                previousPID: 4242,
                geminiPID: 9999
            ) == false
        )

        // 3. End-to-end FocusGuard runtime simulation with multi-display `layerZeroWindowEntries`.
        struct MultiScreenSim {
            var frontmost: FocusGuard.AppIdentity?
            var entries: [LayerZeroWindowEntry]
            var raisedPIDs: [pid_t] = []
            var restoredFrontmostPIDs: [pid_t] = []
        }

        let userApp = FocusGuard.AppIdentity(pid: 4242, bundleIdentifier: "com.google.antigravity")
        let sim = OSAllocatedUnfairLock<MultiScreenSim>(
            initialState: MultiScreenSim(
                frontmost: userApp,
                entries: [geminiOnVirtualStageEntry, userPrimaryEntry]
            )
        )

        let hooks = FocusGuard.RuntimeHooks(
            frontmostApp: { sim.withLock { $0.frontmost } },
            captureFocusedWindow: { _ in nil },
            isGeminiHidden: { _ in false },
            hideGemini: { _ in },
            restorePreviousApp: { pid, _, restoreFront, raiseWin in
                sim.withLock { s in
                    if restoreFront { s.restoredFrontmostPIDs.append(pid) }
                    if raiseWin { s.raisedPIDs.append(pid) }
                }
            },
            autoHideEnabled: { false },
            layerZeroWindowPIDs: { sim.withLock { $0.entries.map(\.pid) } },
            layerZeroWindowEntries: { sim.withLock { $0.entries } },
            geminiPIDOverride: { 9999 }
        )

        await FocusGuard.$testHooks.withValue(hooks) {
            let snap = FocusGuard.capture(geminiApp: nil)
            #expect(snap.previousAppPID == 4242)
            #expect(snap.previousWindowFrame == userPrimaryEntry.frame)
            #expect(snap.previousWindowDisplayID == 1)

            // Gemini sits at index 0 in global window list, but on virtual stage display 500 -> ZERO kAXRaiseAction!
            await FocusGuard.restoreIfStolenAsync(
                snap,
                geminiApp: nil,
                rehideIfWasHidden: false,
                verifyDelayNanoseconds: 5_000_000
            )
            #expect(sim.withLock { $0.raisedPIDs.isEmpty } == true)
            #expect(sim.withLock { $0.restoredFrontmostPIDs.isEmpty } == true)

            // Move Gemini onto primary display 1 above user's window -> FocusGuard raises user's window!
            sim.withLock { $0.entries = [geminiOnPrimaryOverlappingEntry, userPrimaryEntry] }
            await FocusGuard.restoreIfStolenAsync(
                snap,
                geminiApp: nil,
                rehideIfWasHidden: false,
                verifyDelayNanoseconds: 0
            )
            #expect(sim.withLock { $0.raisedPIDs } == [4242])
        }
    }

    @Test("GeminiDriver PID-isolated attached-folder cache hit, passive badge fallback, and PID-change invalidation")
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
        let driver = GeminiDriver(
            folderProvider: { sim.withLock { $0.authorized } },
            runningPIDOverride: { sim.withLock { $0.activePID } },
            passiveAttachedChipProbeOverride: {
                sim.withLock { state in
                    state.passiveProbeCount += 1
                    return state.passiveChipName
                }
            }
        )

        // 1. Cold cache + visible unambiguous badge "slot-3" resolves and warms cache for PID 1001.
        let expectedSlot3 = BookmarkReader.normalizePath("/tmp/gdd-pid-cache/slot-3")
        let hint1 = await driver.currentAttachedFolderHint()
        #expect(hint1 == expectedSlot3)
        #expect(sim.withLock { $0.passiveProbeCount } == 1)

        // 2. Subsequent call on same PID 1001 hits in-memory cache (0 passive AX probes!).
        sim.withLock { $0.passiveChipName = "slot-1" }
        let hint2 = await driver.currentAttachedFolderHint()
        #expect(hint2 == expectedSlot3)
        #expect(sim.withLock { $0.passiveProbeCount } == 1)

        // 3. Explicit mount update on PID 1001 overwrites cache cleanly.
        let expectedSlot1 = BookmarkReader.normalizePath("/tmp/gdd-pid-cache/slot-1")
        await driver.recordAttachedFolderForTesting(expectedSlot1, pid: 1001)
        #expect(await driver.currentAttachedFolderHint() == expectedSlot1)
        #expect(await driver.cachedAttachedFolder(for: 1001) == expectedSlot1)

        // 4. Gemini.app restarts under new PID 2002 -> PID 1001 cache invalidates automatically!
        sim.withLock {
            $0.activePID = 2002
            $0.passiveChipName = nil
        }
        #expect(await driver.currentAttachedFolderHint() == nil)
        #expect(await driver.cachedAttachedFolder(for: 1001) == nil)
        #expect(await driver.cachedAttachedFolder(for: 2002) == nil)

        // 5. Ambiguous badge name (two authorized folders sharing basename) never guesses -> returns nil.
        sim.withLock {
            $0.authorized = [
                AuthorizedFolderEntry(path: "/tmp/gdd-a/slot-3", name: "slot-3"),
                AuthorizedFolderEntry(path: "/tmp/gdd-b/slot-3", name: "slot-3"),
            ]
            $0.passiveChipName = "slot-3"
        }
        #expect(await driver.currentAttachedFolderHint() == nil)
    }

    @Test("GeminiDriver parkWindowOnStageIfEnabled, recallWindowToMainDisplay, and rescueWindowIfOffscreen obey strict single-screen no-op and offscreen self-healing")
    func geminiDriverStageParkRecallAndOffscreenRescueSemantics() async throws {
        defer { FocusGuard.clearVirtualStageActiveCache() }

        let mainDisplay = makePrimaryMacBookDisplay() // (0, 0, 1920, 1080)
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

        struct StageIPCStub {
            var daemonOnline: Bool = false
            var activeMode: StageMode = .virtualStage
            var isGeminiParked: Bool = false
            var env: [String: String] = [:]
            var sentActions: [StageIPCAction] = []
            var recallReasons: [String?] = []
        }

        let ipcStub = OSAllocatedUnfairLock<StageIPCStub>(initialState: StageIPCStub())
        let harness = MockStageHarness(
            displays: [mainDisplay],
            mainID: 1,
            windowFrame: StageRect(x: 120, y: 90, width: 1280, height: 800)
        )

        let driver = GeminiDriver(
            displayController: harness,
            windowPositioner: harness,
            stageClientOverride: { req, _ in
                ipcStub.withLock { stub in
                    stub.sentActions.append(req.action)
                    guard stub.daemonOnline else {
                        return .unavailable("Stage daemon offline.")
                    }
                    if req.action == .park {
                        stub.isGeminiParked = true
                        stub.activeMode = .virtualStage
                    } else if req.action == .recall {
                        stub.isGeminiParked = false
                        stub.recallReasons.append(req.reason)
                    }
                    let snap = StageStatusSnapshot(
                        daemonRunning: true,
                        daemonPID: 777,
                        virtualDisplayAvailable: true,
                        activeMode: stub.activeMode,
                        isHeadless: false,
                        mainDisplay: mainDisplay,
                        stageDisplay: secondaryStage,
                        isGeminiParked: stub.isGeminiParked,
                        onlineDisplayCount: 2
                    )
                    return .response(StageIPCResponse(ok: true, status: snap))
                }
            },
            environmentProvider: { ipcStub.withLock { $0.env } },
            stageMoveVerifyDelayNanoseconds: 0
        )

        // 1. Daemon offline: parkWindowOnStageIfEnabled exits immediately after status check (0 park calls).
        await driver.parkWindowOnStageIfEnabled()
        #expect(ipcStub.withLock { $0.sentActions } == [.status])

        // 2. Daemon online + virtualStage active + window currently unparked -> sends .park!
        ipcStub.withLock {
            $0.sentActions.removeAll()
            $0.daemonOnline = true
            $0.activeMode = .virtualStage
            $0.isGeminiParked = false
        }
        await driver.parkWindowOnStageIfEnabled()
        #expect(ipcStub.withLock { $0.sentActions } == [.status, .park])

        // Already parked on stage -> skips redundant .park IPC!
        ipcStub.withLock { $0.sentActions.removeAll() }
        await driver.parkWindowOnStageIfEnabled()
        #expect(ipcStub.withLock { $0.sentActions } == [.status])

        // Explicit GDD_STAGE_MODE=keep_behind -> skips .park even if unparked!
        ipcStub.withLock {
            $0.sentActions.removeAll()
            $0.isGeminiParked = false
            $0.env = ["GDD_STAGE_MODE": "keep_behind"]
        }
        await driver.parkWindowOnStageIfEnabled()
        #expect(ipcStub.withLock { $0.sentActions } == [.status])
        ipcStub.withLock { $0.env = [:] }

        // 3. recallWindowToMainDisplay while daemon online -> delegates via IPC .recall(reason:)!
        ipcStub.withLock { $0.sentActions.removeAll() }
        await driver.recallWindowToMainDisplay(reason: "needs_approval")
        #expect(ipcStub.withLock { $0.sentActions } == [.recall])
        #expect(ipcStub.withLock { $0.recallReasons } == ["needs_approval"])
        #expect(harness.state.withLock { $0.setOriginCallCount } == 0)

        // 4. Daemon offline + single-screen user (window already on main display) -> ZERO local move calls!
        ipcStub.withLock {
            $0.daemonOnline = false
            $0.sentActions.removeAll()
        }
        await driver.recallWindowToMainDisplay(reason: "setup")
        #expect(harness.state.withLock { $0.setOriginCallCount } == 0)

        // Daemon offline + window parked on secondary screen -> local VirtualStageManager fallback recalls to main display!
        harness.state.withLock {
            $0.displays = [mainDisplay, secondaryStage]
            $0.windowFrame = StageRect(x: 2000, y: 1150, width: 1280, height: 800)
        }
        await driver.recallWindowToMainDisplay(reason: "setup")
        #expect(harness.state.withLock { $0.setOriginCallCount } == 1)
        let recalledFrame = try #require(harness.readGeminiWindowFrame())
        #expect(mainDisplay.frame.contains(recalledFrame.center) == true)

        // 5. rescueWindowIfOffscreen:
        //    (a) Window on main display -> strictly NO-OP (0 moves)!
        harness.state.withLock { $0.setOriginCallCount = 0 }
        await driver.rescueWindowIfOffscreen()
        #expect(harness.state.withLock { $0.setOriginCallCount } == 0)

        //    (b) Window on an ONLINE secondary stage display -> strictly NO-OP (0 moves)!
        harness.state.withLock {
            $0.displays = [mainDisplay, secondaryStage]
            $0.windowFrame = StageRect(x: 2000, y: 1150, width: 1280, height: 800)
            $0.setOriginCallCount = 0
        }
        await driver.rescueWindowIfOffscreen()
        #expect(harness.state.withLock { $0.setOriginCallCount } == 0)

        //    (c) Secondary display unplugged / destroyed, leaving window stranded at (2000, 1150) off all online screens -> rescues to main display!
        harness.state.withLock {
            $0.displays = [mainDisplay]
            $0.setOriginCallCount = 0
        }
        await driver.rescueWindowIfOffscreen()
        #expect(harness.state.withLock { $0.setOriginCallCount } == 1)
        let rescuedFrame = try #require(harness.readGeminiWindowFrame())
        #expect(mainDisplay.frame.contains(rescuedFrame.center) == true)
    }

    @Test("FocusGuard short-TTL virtual-stage probe caches hot path and enforces .virtualStage (0 hide, 0 cross-screen raise)")
    func focusGuardShortTTLStageProbeAndVirtualStageZeroHideZeroRaise() async throws {
        FocusGuard.clearVirtualStageActiveCache()
        defer { FocusGuard.clearVirtualStageActiveCache() }

        let probeCalls = OSAllocatedUnfairLock<Int>(initialState: 0)
        let stageFlag = OSAllocatedUnfairLock<Bool>(initialState: true)

        // 1. Direct probeOverride + cache update verifies short-TTL hit without re-probing on hot path.
        let direct = FocusGuard.isVirtualStageCurrentlyActive(probeOverride: {
            probeCalls.withLock { $0 += 1 }
            return stageFlag.withLock { $0 }
        })
        #expect(direct == true)
        #expect(probeCalls.withLock { $0 } == 1)

        FocusGuard.updateVirtualStageActiveCache(true, ttlNanoseconds: 2_000_000_000)
        #expect(FocusGuard.isVirtualStageCurrentlyActive() == true)
        #expect(FocusGuard.liveBackgroundWindowStrategy(environment: [:]) == .virtualStage)
        #expect(FocusGuard.liveBackgroundWindowStrategy(environment: ["GDD_STAGE_MODE": "auto"]) == .virtualStage)
        #expect(FocusGuard.liveBackgroundWindowStrategy(environment: ["GDD_STAGE_MODE": "keep_behind"]) == .keepBehind)
        #expect(FocusGuard.liveBackgroundWindowStrategy(environment: ["GDD_STAGE_MODE": "auto_hide"]) == .autoHide)

        // 2. Inside active virtual-stage runtime: 0 hide() calls and 0 redundant cross-screen raises!
        struct StageFocusSim {
            var frontmost: FocusGuard.AppIdentity? = FocusGuard.AppIdentity(
                pid: 4242,
                bundleIdentifier: "com.google.antigravity"
            )
            var hideCalls: Int = 0
            var raisedPIDs: [pid_t] = []
            var restoredFrontPIDs: [pid_t] = []
        }

        let sim = OSAllocatedUnfairLock<StageFocusSim>(initialState: StageFocusSim())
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
            virtualStageActive: { true },
            environmentOverride: { ["GDD_STAGE_MODE": "auto"] },
            layerZeroWindowPIDs: { [9999, 4242] },
            layerZeroWindowEntries: nil,
            geminiPIDOverride: { 9999 }
        )

        await FocusGuard.$testHooks.withValue(hooks) {
            #expect(FocusGuard.liveBackgroundWindowStrategy() == .virtualStage)
            let snap = FocusGuard.capture(geminiApp: nil)
            await FocusGuard.restoreIfStolenAsync(
                snap,
                geminiApp: nil,
                rehideIfWasHidden: true,
                verifyDelayNanoseconds: 5_000_000
            )
            #expect(sim.withLock { $0.hideCalls } == 0)
            #expect(sim.withLock { $0.raisedPIDs.isEmpty } == true)
            #expect(sim.withLock { $0.restoredFrontPIDs.isEmpty } == true)
        }

        // 3. Host isolation regression: even while shared stage cache / live host stage.sock is active,
        //    RuntimeHooks with `virtualStageActive == nil` MUST stay isolated in `.keepBehind` (never leaking host stage state).
        var defaultHooks = hooks
        defaultHooks.virtualStageActive = nil
        defaultHooks.environmentOverride = nil
        defaultHooks.autoHideEnabled = { false }
        await FocusGuard.$testHooks.withValue(defaultHooks) {
            #expect(FocusGuard.isVirtualStageCurrentlyActive() == false)
            #expect(FocusGuard.liveBackgroundWindowStrategy() == .keepBehind)
            let snap = FocusGuard.capture(geminiApp: nil)
            await FocusGuard.restoreIfStolenAsync(
                snap,
                geminiApp: nil,
                rehideIfWasHidden: true,
                verifyDelayNanoseconds: 0
            )
            #expect(sim.withLock { $0.raisedPIDs } == [4242])
        }
    }

    @Test("Blind-review P0/P1 regressions: external Crisp shutdown recalls window, recallHold blocks passive re-park, and degrade clears activeStageDisplayID")
    func blindReviewP0P1StageHardeningRegressions() async throws {
        // 1. P0-3: Reusing external Crisp virtual stage (vendor 0xEEEE, 1440x900) -> shutdown() MUST recall Gemini.app back to main display!
        let mainDisp = DisplayInfo(
            id: 20,
            frame: StageRect(x: 0, y: 0, width: 1920, height: 1080),
            isMain: true,
            isBuiltin: false,
            vendorNumber: StageDisplayConstants.crispVendorID,
            name: "Main1080p"
        )
        let crispStage = DisplayInfo(
            id: 22,
            frame: StageRect(x: 1920, y: 1080, width: 1440, height: 900),
            isMain: false,
            isBuiltin: false,
            vendorNumber: StageDisplayConstants.crispVendorID,
            name: "GeminiStage"
        )
        let harness = MockStageHarness(
            displays: [mainDisp, crispStage],
            mainID: 20,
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
        #expect(parkResp.status?.reusedExternalDisplay == true)
        #expect(parkResp.status?.isGeminiParked == true)

        // 2. P0-2: Recalling for needs_approval activates recallHoldReason; passive auto-park MUST NOT kick window back to stage!
        let recallResp = await manager.recallGeminiWindow(reason: "needs_approval")
        #expect(recallResp.ok == true)
        #expect(recallResp.status?.recallHoldReason == "needs_approval")
        #expect(recallResp.status?.isGeminiParked == false)

        let passivePark = await manager.parkGeminiWindow(respectRecallHold: true)
        #expect(passivePark.ok == true)
        #expect(passivePark.status?.isGeminiParked == false)
        #expect(passivePark.status?.recallHoldReason == "needs_approval")

        // Explicit park clears recallHoldReason and parks again.
        let explicitPark = await manager.parkGeminiWindow(respectRecallHold: false)
        #expect(explicitPark.ok == true)
        #expect(explicitPark.status?.isGeminiParked == true)
        #expect(explicitPark.status?.recallHoldReason == nil)

        // Now shutdown while parked on reused external Crisp stage -> MUST move window back to mainDisplay (id=20)!
        let stopResp = await manager.shutdown(reason: "ipc_stop")
        #expect(stopResp.ok == true)
        let finalFrame = try #require(harness.readGeminiWindowFrame())
        #expect(mainDisp.frame.contains(finalFrame.center) == true)
        #expect(crispStage.frame.contains(finalFrame.center) == false)

        // 3. P1-3: When existing reused stage becomes too small and fallback to keepBehind happens,
        // activeStageDisplayID MUST be cleared so statusSnapshot never falsely reports .virtualStage.
        let tinyHarness = MockStageHarness(
            displays: [mainDisp, crispStage],
            mainID: 20,
            windowFrame: StageRect(x: 120, y: 120, width: 1286, height: 752),
            virtualDisplayAvailable: false
        )
        let manager2 = VirtualStageManager(
            displayController: tinyHarness,
            windowPositioner: tinyHarness,
            moveVerifyDelayNanoseconds: 0,
            topologySettleDelayNanoseconds: 0,
            daemonPID: 4321
        )
        let initialReuse = await manager2.ensureStage(requestedWindowSize: StageSize(width: 1286, height: 752))
        #expect(initialReuse.ok == true)
        #expect(initialReuse.status?.activeMode == StageMode.virtualStage)

        // Window grows wider than reused 1440px stage while CGVirtualDisplay is unavailable -> degrades cleanly to keepBehind!
        let degraded = await manager2.ensureStage(requestedWindowSize: StageSize(width: 1800, height: 900))
        #expect(degraded.ok == false)
        #expect(degraded.status?.activeMode == StageMode.keepBehind)
        #expect(degraded.status?.stageDisplay == nil)
    }

    @Test("StageActivationClassifier truth table covers idle summon, locked bounce + 150ms deferred Cmd+Tab, locked Dock passthrough, and 349ms vs 351ms tail window")
    func stageActivationClassifierFourWayTruthTableAnd349vs351TailWindow() throws {
        let mainFrame = StageRect(x: 0, y: 0, width: 1920, height: 1080)
        let visibleMain = StageRect(x: 0, y: 38, width: 1920, height: 972) // 70pt bottom Dock

        // 1. Idle gate -> immediate human summon without passthrough beacon.
        let idleDecision = StageActivationClassifier.classify(
            gateState: .idle,
            secondsSinceLastLeftClick: 4.5,
            cursorLocation: StagePoint(x: 800, y: 500),
            mainFrame: mainFrame,
            mainVisibleFrame: visibleMain
        )
        #expect(idleDecision == .summonImmediately(source: "human_activate", recordHumanSummon: false))

        // 2. Active lock + non-hotzone / stale click -> ignore automation bounce & schedule 150ms recheck.
        let lockedBounce = StageActivationClassifier.classify(
            gateState: .active,
            secondsSinceLastLeftClick: 0.05,
            cursorLocation: StagePoint(x: 900, y: 500),
            mainFrame: mainFrame,
            mainVisibleFrame: visibleMain
        )
        #expect(lockedBounce == .ignoreAndScheduleRecheck(afterMilliseconds: 150))

        // Stale click (>= 0.30s) even while cursor rests over Dock -> NOT treated as live click.
        let staleDockHover = StageActivationClassifier.classify(
            gateState: .active,
            secondsSinceLastLeftClick: 0.35,
            cursorLocation: StagePoint(x: 960, y: 1045),
            mainFrame: mainFrame,
            mainVisibleFrame: visibleMain
        )
        #expect(staleDockHover == .ignoreAndScheduleRecheck(afterMilliseconds: 150))

        // 150ms deferred recheck truth table: only summons when lock cleared AND Gemini stayed AX-frontmost while still parked.
        #expect(StageActivationClassifier.shouldSummonOnDeferredRecheck(gateState: .active, isGeminiFrontmost: true, isGeminiParkedOnStage: true) == false)
        #expect(StageActivationClassifier.shouldSummonOnDeferredRecheck(gateState: .idle, isGeminiFrontmost: false, isGeminiParkedOnStage: true) == false)
        #expect(StageActivationClassifier.shouldSummonOnDeferredRecheck(gateState: .idle, isGeminiFrontmost: true, isGeminiParkedOnStage: false) == false)
        #expect(StageActivationClassifier.shouldSummonOnDeferredRecheck(gateState: .idle, isGeminiFrontmost: true, isGeminiParkedOnStage: true) == true)

        // 3. Active lock (and tail debounce) + fresh left click (< 0.30s) in Dock or notification banner -> passthrough summon!
        let dockPassthrough = StageActivationClassifier.classify(
            gateState: .active,
            secondsSinceLastLeftClick: 0.08,
            cursorLocation: StagePoint(x: 960, y: 1050),
            mainFrame: mainFrame,
            mainVisibleFrame: visibleMain
        )
        #expect(dockPassthrough == .summonImmediately(source: "human_passthrough_dock", recordHumanSummon: true))

        let bannerPassthrough = StageActivationClassifier.classify(
            gateState: .tailDebounce,
            secondsSinceLastLeftClick: 0.12,
            cursorLocation: StagePoint(x: 1780, y: 60),
            mainFrame: mainFrame,
            mainVisibleFrame: visibleMain
        )
        #expect(bannerPassthrough == .summonImmediately(source: "human_passthrough_dock", recordHumanSummon: true))

        // 4. End-to-end 349ms vs 351ms tail window boundary with StageAutomationGate.
        let tempDir = URL(fileURLWithPath: "/tmp/gdd-tail-\(UUID().uuidString.prefix(8))", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let gate = StageAutomationGate(stateDir: tempDir)
        let lease = try #require(gate.beginAutomation(op: "ax_menu", nowMs: 50_000))
        gate.endAutomation(lease, nowMs: 50_100)

        // At +349ms (50_449ms): still in .tailDebounce -> suppresses late AppKit activation bounce!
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

        // At +351ms (50_451ms): tail window expired -> .idle -> immediate human_activate summon!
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

    @Test("Stage 2.0 five-state machine: side-by-side >=40% skip, frontmost anti-steal, releaseRecallHold, clamped summon memory, and sleep-wake rescue")
    func virtualStageManagerFiveStatesSideBySideAntiStealReleaseHoldSummonAndWakeRescue() async throws {
        let tempDir = URL(fileURLWithPath: "/tmp/gdd-stage2-\(UUID().uuidString.prefix(8))", isDirectory: true)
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
        let daemon = VirtualStageDaemon(stateDir: tempDir, manager: manager)

        // Initial state on primary display is .backgroundMain.
        let initSnap = await manager.statusSnapshot()
        #expect(initSnap.windowState == .backgroundMain)

        // 1. Frontmost human anti-steal: respectRecallHold=true while Gemini.app is frontmost MUST NOT snatch window!
        harness.state.withLock { $0.isFrontmost = true }
        let antiStealResp = await manager.parkGeminiWindow(respectRecallHold: true, visibleAreaRatio: 1.0)
        #expect(antiStealResp.ok == true)
        #expect(antiStealResp.status?.isGeminiParked == false)
        #expect(antiStealResp.status?.windowState == .foregroundMain)
        #expect(antiStealResp.status?.lastMainScreenFrame == preferredMainFrame)
        #expect(prefsStore.loadLastMainScreenFrame() == preferredMainFrame)
        #expect(harness.state.withLock { $0.setOriginCallCount } == 0)

        // 2. Side-by-side >= 0.40 protection: background on main screen with 70% and 40% exposure skips park & stays .backgroundMain!
        harness.state.withLock { $0.isFrontmost = false }
        let sideBySide70 = await manager.parkGeminiWindow(respectRecallHold: true, visibleAreaRatio: 0.70)
        #expect(sideBySide70.ok == true)
        #expect(sideBySide70.status?.isGeminiParked == false)
        #expect(sideBySide70.status?.windowState == .backgroundMain)

        let sideBySide40 = await manager.parkGeminiWindow(respectRecallHold: true, visibleAreaRatio: 0.40)
        #expect(sideBySide40.ok == true)
        #expect(sideBySide40.status?.isGeminiParked == false)
        #expect(sideBySide40.status?.windowState == .backgroundMain)
        #expect(harness.state.withLock { $0.setOriginCallCount } == 0)

        // 3. Heavily occluded (15% < 40%) proceeds to park onto diagonal virtual stage -> .cloakedOnStage!
        let parkedResp = await manager.parkGeminiWindow(respectRecallHold: true, visibleAreaRatio: 0.15)
        #expect(parkedResp.ok == true)
        #expect(parkedResp.status?.isGeminiParked == true)
        #expect(parkedResp.status?.windowState == .cloakedOnStage)
        // Stage coordinates MUST NEVER overwrite remembered primary-screen preference!
        #expect(prefsStore.loadLastMainScreenFrame() == preferredMainFrame)

        // 4. Approval recall -> .pinnedForHuman, followed by releaseRecallHold over Unix socket IPC -> .backgroundMain WITHOUT moving!
        let recallResp = await manager.recallGeminiWindow(reason: "needs_approval")
        #expect(recallResp.ok == true)
        #expect(recallResp.status?.windowState == .pinnedForHuman)
        #expect(recallResp.status?.recallHoldReason == "needs_approval")
        #expect(recallResp.status?.geminiWindowFrame == preferredMainFrame)

        let movesBeforeRelease = harness.state.withLock { $0.setOriginCallCount }
        // Mismatched release reason retains the hold.
        let mismatchRelease = try await sendOverUnixSocketPair(.releaseHold(reason: "setup"), to: daemon)
        #expect(mismatchRelease.ok == true)
        #expect(mismatchRelease.status?.recallHoldReason == "needs_approval")
        #expect(mismatchRelease.status?.windowState == .pinnedForHuman)

        // Matching release reason clears hold and switches to .backgroundMain while leaving window untouched on main screen!
        let matchedRelease = try await sendOverUnixSocketPair(.releaseHold(reason: "needs_approval"), to: daemon)
        #expect(matchedRelease.ok == true)
        #expect(matchedRelease.status?.recallHoldReason == nil)
        #expect(matchedRelease.status?.windowState == .backgroundMain)
        #expect(matchedRelease.status?.isGeminiParked == false)
        #expect(harness.state.withLock { $0.setOriginCallCount } == movesBeforeRelease)

        // 5. Park again, then simulate switching to a compact 1280x800 screen (visible height 700 < remembered 820)
        //    and summon via Unix socket IPC -> clamps size & origin, raises window, sets .foregroundMain!
        let repark = await manager.parkGeminiWindow(respectRecallHold: false)
        #expect(repark.status?.windowState == .cloakedOnStage)

        harness.state.withLock { s in
            s.displays[0].frame = StageRect(x: 0, y: 0, width: 1280, height: 800)
            s.visibleMainFrame = StageRect(x: 0, y: 38, width: 1280, height: 700)
            s.isFrontmost = false
        }
        let summonResp = try await sendOverUnixSocketPair(.summon(source: "human_passthrough_dock"), to: daemon)
        #expect(summonResp.ok == true)
        #expect(summonResp.status?.windowState == .foregroundMain)
        #expect(summonResp.status?.recallHoldReason == nil)
        #expect(summonResp.status?.geminiWindowFrame == StageRect(x: 0, y: 38, width: 1280, height: 700))
        #expect(harness.state.withLock { $0.setSizeCallCount } >= 1)
        #expect(harness.state.withLock { $0.revealAndRaiseCallCount } >= 1)
        #expect(harness.state.withLock { $0.isFrontmost } == true)

        // User switches away -> .foregroundMain transitions to .backgroundMain.
        await manager.noteGeminiDeactivated()
        harness.state.withLock { $0.isFrontmost = false }
        #expect(await manager.statusSnapshot().windowState == .backgroundMain)

        // 6. Sleep-wake topology reconciliation: restore 1920x1080 primary, park on stage, then drop virtual stage display
        //    so window is stranded offscreen -> reconcileTopologyAfterSystemEvent rescues back to preferredMainFrame!
        harness.state.withLock { s in
            s.displays[0].frame = StageRect(x: 0, y: 0, width: 1920, height: 1080)
            s.visibleMainFrame = StageRect(x: 0, y: 38, width: 1920, height: 972)
        }
        let parkedBeforeSleep = await manager.parkGeminiWindow(respectRecallHold: false)
        #expect(parkedBeforeSleep.status?.isGeminiParked == true)
        let stageIDBeforeSleep = try #require(parkedBeforeSleep.status?.stageDisplay?.id)

        // Simulate macOS wake losing the virtual display while leaving window coordinates stranded at ~(2000, 1140).
        harness.state.withLock { s in
            s.displays.removeAll { $0.id == stageIDBeforeSleep }
            s.activeTokens.removeAll()
        }
        let wakeResp = await manager.reconcileTopologyAfterSystemEvent(reason: "system_wake")
        #expect(wakeResp.ok == true)
        #expect(wakeResp.status?.stageDisplay == nil)
        #expect(wakeResp.status?.geminiWindowFrame == preferredMainFrame)
        #expect(wakeResp.status?.windowState == .backgroundMain)

        // 7. Hotplug physical right-side monitor overlapping active owned stage -> relocates stage diagonally & re-parks!
        let reparked = await manager.parkGeminiWindow(respectRecallHold: false)
        #expect(reparked.ok == true)
        #expect(reparked.status?.stageDisplay?.frame.origin == StagePoint(x: 1920, y: 1080))

        let hotpluggedRightDell = DisplayInfo(
            id: 77,
            frame: StageRect(x: 1920, y: 200, width: 2560, height: 1440),
            isMain: false,
            isBuiltin: false,
            vendorNumber: 0x10AC,
            name: "DELL U2723QE"
        )
        harness.state.withLock { $0.displays.append(hotpluggedRightDell) }
        let hotplugResp = await manager.reconcileTopologyAfterSystemEvent(reason: "screen_parameters_changed")
        #expect(hotplugResp.ok == true)
        let relocatedStage = try #require(hotplugResp.status?.stageDisplay)
        #expect(relocatedStage.frame.origin == StagePoint(x: 4480, y: 1640))
        #expect(relocatedStage.frame.intersects(hotpluggedRightDell.frame) == false)
        #expect(hotplugResp.status?.isGeminiParked == true)
        #expect(hotplugResp.status?.windowState == .cloakedOnStage)
    }

    @Test("FocusGuard human passthrough summon beacon yields foreground to human when summonMs >= capturedAtMs and restores normally on older beacon")
    func focusGuardHumanPassthroughSummonYieldVsStaleBeaconRestore() async {
        struct SummonSim {
            var frontmost: FocusGuard.AppIdentity?
            var entries: [LayerZeroWindowEntry]
            var summonMs: Int64? = nil
            var hideCalls: Int = 0
            var restoredFrontPIDs: [pid_t] = []
            var raisedPIDs: [pid_t] = []
        }

        let userApp = FocusGuard.AppIdentity(pid: 4242, bundleIdentifier: "com.google.antigravity")
        let geminiApp = FocusGuard.AppIdentity(pid: 9999, bundleIdentifier: AXClient.geminiBundleIdentifier)
        let geminiAboveEntry = LayerZeroWindowEntry(pid: 9999, frame: CGRect(x: 100, y: 80, width: 1200, height: 800), displayID: 1)
        let userEntry = LayerZeroWindowEntry(pid: 4242, frame: CGRect(x: 60, y: 60, width: 1400, height: 880), displayID: 1)

        let sim = OSAllocatedUnfairLock<SummonSim>(
            initialState: SummonSim(
                frontmost: geminiApp,
                entries: [geminiAboveEntry, userEntry],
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
            autoHideEnabled: { true },
            layerZeroWindowPIDs: { sim.withLock { $0.entries.map(\.pid) } },
            layerZeroWindowEntries: { sim.withLock { $0.entries } },
            geminiPIDOverride: { 9999 },
            latestHumanSummonMs: { sim.withLock { $0.summonMs } }
        )

        let snapAt50000 = FocusSnapshot(
            previousAppPID: 4242,
            previousBundleIdentifier: userApp.bundleIdentifier,
            previousWindow: nil,
            geminiWasHidden: true,
            previousWindowFrame: userEntry.frame,
            previousWindowDisplayID: 1,
            capturedAtMs: 50_000
        )

        await FocusGuard.$testHooks.withValue(hooks) {
            // 1. Exact boundary summonMs == capturedAtMs (50_000 >= 50_000): FocusGuard strictly yields foreground!
            await FocusGuard.restoreIfStolenAsync(
                snapAt50000,
                geminiApp: nil,
                rehideIfWasHidden: true,
                verifyDelayNanoseconds: 5_000_000
            )
            #expect(sim.withLock { $0.restoredFrontPIDs.isEmpty } == true)
            #expect(sim.withLock { $0.raisedPIDs.isEmpty } == true)
            #expect(sim.withLock { $0.hideCalls } == 0)

            // 2. Later passthrough click summonMs > capturedAtMs (50_180 >= 50_000): still strictly yields!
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

            // 3. Stale summonMs < capturedAtMs (49_999 < 50_000): normal anti-focus-steal restoration runs!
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

    @Test("FocusGuard.visibleAreaRatioOnMainDisplay computes 70% vs 15% exposure and drives GeminiDriver.parkWindowOnStageIfEnabled side-by-side protection")
    func visibleAreaRatio70Vs15AndGeminiDriverParkLinkage() async throws {
        defer { FocusGuard.clearVirtualStageActiveCache() }

        let mainCGRect = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        // Gemini window (1000x800) at x=660..1660 on 1920x1080 main display.
        let geminiEntry = LayerZeroWindowEntry(
            pid: 9999,
            frame: CGRect(x: 660, y: 100, width: 1000, height: 800),
            displayID: 1
        )
        // Left-half IDE window x=0..960 overlaps x=660..960 (300px), leaving 700/1000 = 70% unoccluded.
        let sideBySideIDE = LayerZeroWindowEntry(
            pid: 4242,
            frame: CGRect(x: 0, y: 0, width: 960, height: 1080),
            displayID: 1
        )
        // Wide IDE window x=0..1510 overlaps x=660..1510 (850px), leaving 150/1000 = 15% unoccluded.
        let coveringIDE = LayerZeroWindowEntry(
            pid: 4242,
            frame: CGRect(x: 0, y: 0, width: 1510, height: 1080),
            displayID: 1
        )

        let ratio70 = FocusGuard.visibleAreaRatioOnMainDisplay(
            forPID: 9999,
            in: [sideBySideIDE, geminiEntry],
            mainFrame: mainCGRect
        )
        #expect(abs(ratio70 - 0.70) < 0.0001)

        let ratio15 = FocusGuard.visibleAreaRatioOnMainDisplay(
            forPID: 9999,
            in: [coveringIDE, geminiEntry],
            mainFrame: mainCGRect
        )
        #expect(abs(ratio15 - 0.15) < 0.0001)

        // End-to-end linkage: GeminiDriver.parkWindowOnStageIfEnabled() -> VirtualStageDaemon -> VirtualStageManager
        let tempDir = URL(fileURLWithPath: "/tmp/gdd-vis-link-\(UUID().uuidString.prefix(8))", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let harness = MockStageHarness(
            displays: [makePrimaryMacBookDisplay()],
            mainID: 1,
            windowFrame: StageRect(geminiEntry.frame)
        )
        let manager = VirtualStageManager(
            displayController: harness,
            windowPositioner: harness,
            moveVerifyDelayNanoseconds: 0,
            topologySettleDelayNanoseconds: 0,
            daemonPID: 9191
        )
        _ = await manager.ensureStage()

        let entriesLock = OSAllocatedUnfairLock<[LayerZeroWindowEntry]>(initialState: [sideBySideIDE, geminiEntry])
        let forwardedParkRatios = OSAllocatedUnfairLock<[Double?]>(initialState: [])

        // Bridge StageClientHook directly to `VirtualStageDaemon` over a real Unix socketpair!
        let daemon = VirtualStageDaemon(stateDir: tempDir, manager: manager)
        let driver = GeminiDriver(
            displayController: harness,
            windowPositioner: harness,
            stageClientOverride: { req, _ in
                if req.action == .park {
                    forwardedParkRatios.withLock { $0.append(req.visibleAreaRatio) }
                }
                let sem = DispatchSemaphore(value: 0)
                let box = OSAllocatedUnfairLock<StageClientResult>(initialState: .unavailable)
                Task.detached {
                    var fds: [Int32] = [-1, -1]
                    guard Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else {
                        sem.signal()
                        return
                    }
                    let cfd = fds[0]
                    let sfd = fds[1]
                    defer { _ = Darwin.close(cfd) }
                    async let srv: Void = daemon.handleClientConnection(clientFD: sfd)
                    let res = StageClient.exchange(req, overConnectedFD: cfd, timeoutMilliseconds: 1_500)
                    await srv
                    box.withLock { $0 = res }
                    sem.signal()
                }
                sem.wait()
                return box.withLock { $0 }
            },
            environmentProvider: { ["GDD_STAGE_MODE": "auto"] },
            runningPIDOverride: { 9999 },
            stageMoveVerifyDelayNanoseconds: 0
        )

        let hooks = FocusGuard.RuntimeHooks(
            frontmostApp: { FocusGuard.AppIdentity(pid: 4242, bundleIdentifier: "com.google.antigravity") },
            captureFocusedWindow: { _ in nil },
            isGeminiHidden: { _ in false },
            hideGemini: { _ in },
            restorePreviousApp: { _, _, _, _ in },
            layerZeroWindowEntries: { entriesLock.withLock { $0 } },
            geminiPIDOverride: { 9999 }
        )

        await FocusGuard.$testHooks.withValue(hooks) {
            // 1. 70% exposure (>= 40%) -> forwards ~0.70, VirtualStageManager skips park and stays .backgroundMain!
            await driver.parkWindowOnStageIfEnabled()
            let snap70 = await manager.statusSnapshot()
            #expect(snap70.isGeminiParked == false)
            #expect(snap70.windowState == .backgroundMain)
            let firstRatio = try? #require(forwardedParkRatios.withLock { $0.first } ?? nil)
            #expect(abs((firstRatio ?? 0.0) - 0.70) < 0.0001)

            // 2. 15% exposure (< 40%) -> forwards ~0.15, VirtualStageManager parks onto virtual stage (.cloakedOnStage)!
            entriesLock.withLock { $0 = [coveringIDE, geminiEntry] }
            await driver.parkWindowOnStageIfEnabled()
            let snap15 = await manager.statusSnapshot()
            #expect(snap15.isGeminiParked == true)
            #expect(snap15.windowState == .cloakedOnStage)
            let secondRatio = try? #require(forwardedParkRatios.withLock { $0.last } ?? nil)
            #expect(abs((secondRatio ?? 0.0) - 0.15) < 0.0001)
        }

        // 3. Recall for needs_approval, then release via driver.releaseRecallHold(reason: "needs_approval").
        _ = await manager.recallGeminiWindow(reason: "needs_approval")
        #expect(await manager.statusSnapshot().recallHoldReason == "needs_approval")
        await driver.releaseRecallHold(reason: "needs_approval")
        let afterRelease = await manager.statusSnapshot()
        #expect(afterRelease.recallHoldReason == nil)
        #expect(afterRelease.windowState == .backgroundMain)
    }

    @Test("GeminiDriver.isUserActivelyUsingGeminiForeground detects active typing/recent HID and returns false when user switches away")
    func geminiDriverIsUserActivelyUsingGeminiForegroundSemantics() async {
        struct ForegroundActivitySim {
            var isFrontmost: Bool = true
            var hidIdleSeconds: Double = 1.5
            var hasDraft: Bool = false
            var ipcCalls: Int = 0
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
            stageClientOverride: { _, _ in
                sim.withLock { $0.ipcCalls += 1 }
                return .unavailable
            },
            hidIdleSecondsProvider: { sim.withLock { $0.hidIdleSeconds } },
            composerHasDraftOverride: { sim.withLock { $0.hasDraft } }
        )

        // 1. Frontmost + recent HID input (< 20s) -> true, and parkWindowOnStageIfEnabled skips without touching IPC!
        #expect(await driver.isUserActivelyUsingGeminiForeground() == true)
        await driver.parkWindowOnStageIfEnabled()
        #expect(sim.withLock { $0.ipcCalls } == 0)

        // 2. Frontmost + HID idle >= 20s + unsent composer draft -> STILL true!
        sim.withLock {
            $0.hidIdleSeconds = 35.0
            $0.hasDraft = true
        }
        #expect(await driver.isUserActivelyUsingGeminiForeground() == true)

        // 3. Frontmost + HID idle >= 20s + empty composer -> false.
        sim.withLock { $0.hasDraft = false }
        #expect(await driver.isUserActivelyUsingGeminiForeground() == false)

        // 4. User switches away from Gemini.app -> false even with fresh HID activity & draft text!
        harness.state.withLock { $0.isFrontmost = false }
        sim.withLock {
            $0.hidIdleSeconds = 0.2
            $0.hasDraft = true
        }
        #expect(await driver.isUserActivelyUsingGeminiForeground() == false)

        // 5. Pure draft selector distinguishes user text from placeholder labels.
        #expect(GeminiSelectors.hasUnsentComposerDraft(AXNode(role: "AXTextArea", description: "Ask Gemini", value: "")) == false)
        #expect(GeminiSelectors.hasUnsentComposerDraft(AXNode(role: "AXTextArea", description: "Ask Gemini", value: "Ask Gemini")) == false)
        #expect(GeminiSelectors.hasUnsentComposerDraft(AXNode(role: "AXTextArea", description: "问问 Gemini", value: "   \n ")) == false)
        #expect(GeminiSelectors.hasUnsentComposerDraft(AXNode(role: "AXTextArea", description: "Ask Gemini", value: "帮我检查这段并发逻辑")) == true)

        // 6. Injected StageAutomationGate critical section holds .active mid-flight and enters .tailDebounce on normal/error exit.
        let gateDir = URL(fileURLWithPath: "/tmp/gdd-drv-gate-\(UUID().uuidString.prefix(8))", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: gateDir) }
        let injectedGate = StageAutomationGate(stateDir: gateDir)
        let gatedDriver = GeminiDriver(
            displayController: harness,
            windowPositioner: harness,
            automationGate: injectedGate
        )
        #expect(injectedGate.probeState() == .idle)
        await gatedDriver.withAutomationCriticalSection(op: "submit_task") {
            #expect(injectedGate.probeState() == .active)
        }
        #expect(injectedGate.probeState() == .tailDebounce)
    }

    @Test("StageEventMonitor summons window recreated on virtual stage while frontmost and runs 3-step deferred Cmd+Tab ladder")
    @MainActor
    func stageEventMonitorWindowCreatedOnStageAndThreeStepDeferredLadder() async throws {
        let tempDir = URL(fileURLWithPath: "/tmp/gdd-mon-wave2-\(UUID().uuidString.prefix(8))", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let mainDisplay = makePrimaryMacBookDisplay()
        let rememberedFrame = StageRect(x: 160, y: 90, width: 1280, height: 800)
        let harness = MockStageHarness(
            displays: [mainDisplay],
            mainID: 1,
            windowFrame: rememberedFrame
        )
        harness.state.withLock { $0.visibleMainFrame = StageRect(x: 0, y: 38, width: 1920, height: 972) }

        let gate = StageAutomationGate(stateDir: tempDir)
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
            automationGate: gate,
            displayController: harness,
            windowPositioner: harness,
            deferredRecheckScheduleMilliseconds: [20, 40, 60]
        )
        defer { monitor.stop() }

        // 1. User closed window with Cmd+W and clicked Dock -> new window recreated at stage coordinates while idle & frontmost:
        //    kAXWindowCreatedNotification & kAXMainWindowChangedNotification immediately trigger summonToMainDisplay(source: "window_created_on_stage")!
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

        // 2. Three-step deferred Cmd+Tab ladder (step 1 still locked -> step 2 cleared -> summons on step 2/3):
        harness.state.withLock { $0.isFrontmost = false }
        _ = await manager.parkGeminiWindow()
        #expect(await manager.statusSnapshot().isGeminiParked == true)

        let lease = try #require(gate.beginAutomation(op: "submit_task"))
        harness.state.withLock { $0.isFrontmost = true }
        // Non-hotzone cursor + active gate -> schedules 3-step ladder [20ms, 40ms, 60ms].
        monitor.evaluateGeminiActivation(
            secondsSinceLastLeftClickOverride: 2.0,
            cursorLocationOverride: StagePoint(x: 700, y: 500)
        )

        // Keep lock held past step 1 (25ms > 20ms), then release with older timestamp so tailDebounce clears before step 2/3!
        try await Task.sleep(nanoseconds: 28_000_000)
        #expect(await manager.statusSnapshot().isGeminiParked == true)
        gate.endAutomation(lease, nowMs: StageAutomationGate.currentEpochMs() - 1_000)

        for _ in 0..<30 {
            if await manager.statusSnapshot().isGeminiParked == false { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let ladderSummoned = await manager.statusSnapshot()
        #expect(ladderSummoned.isGeminiParked == false)
        #expect(ladderSummoned.windowState == .foregroundMain)
    }

    @Test("Wave 1 & Daemon P0/P1 regressions: background screen-name cache, rescue-before-destroy on reconfigure/reconcile error, placeholder rollback, frontmost-on-stage state, concurrent IPC non-blocking, QueueKeeper.stopAndWait, and StageClient stop verification")
    @MainActor
    func wave1ScreenNameCacheRescueBeforeDestroyPlaceholderRollbackConcurrentIPCAndStopVerify() async throws {
        let tempDir = URL(fileURLWithPath: "/tmp/gdd-wave1-reg-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // 1. [P0] Background thread `LiveSystemDisplayController.currentScreenNamesByID()` reads main-thread cached names,
        //    preventing vendor-0 third-party virtual screens ("BetterDisplay Virtual") from losing their name and being misclassified as headless placeholders.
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
        #expect(StageTopologyPlanner.isHeadlessPlaceholderDisplay(vendorZeroNamed) == false)
        #expect(StageTopologyPlanner.isReusableVirtualStageDisplay(vendorZeroNamed) == true)

        // 2. [P0] `ensureStage` reconfigure failure & `reconcileTopologyAfterSystemEvent` relocation failure
        //    MUST rescue parked window onto surviving main display BEFORE `destroyVirtualDisplay`!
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

        // Trigger reconfigure failure while window is parked on stageID1 (and disable fallback creation to verify degrade) -> rescues to main BEFORE destroy!
        rescueHarness.state.withLock {
            $0.eventLog.removeAll()
            $0.failNextReconfigure = true
            $0.virtualDisplayAvailable = false
        }
        let reconfigFail = await rescueMgr.ensureStage(requestedWindowSize: StageSize(width: 1700, height: 960))
        #expect(reconfigFail.ok == false)
        #expect(reconfigFail.status?.activeMode == .keepBehind)
        let log1 = rescueHarness.state.withLock { $0.eventLog }
        let rescueMoveIdx1 = try #require(log1.firstIndex(where: { $0.hasPrefix("setWindowOrigin(") }))
        let destroyIdx1 = try #require(log1.firstIndex(of: "destroyVirtualDisplay(\(stageID1))"))
        #expect(rescueMoveIdx1 < destroyIdx1)
        #expect(mainDisp.frame.contains(try #require(rescueHarness.readGeminiWindowFrame()).center) == true)

        // Re-enable virtual display creation, re-park on fresh owned stage, then trigger `reconcileTopologyAfterSystemEvent` relocation failure -> rescues BEFORE destroy!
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
        let reconcileResp = await rescueMgr.reconcileTopologyAfterSystemEvent(reason: "screen_parameters_changed")
        #expect(reconcileResp.ok == true)
        #expect(reconcileResp.message?.contains("destroyed_unrelocatable_stage") == true)
        #expect(reconcileResp.status?.activeMode == .keepBehind)
        #expect(reconcileResp.status?.degradedReason == StageFallbackReason.displayConfigurationFailed.rawValue)
        let log2 = rescueHarness.state.withLock { $0.eventLog }
        let rescueMoveIdx2 = try #require(log2.firstIndex(where: { $0.hasPrefix("setWindowOrigin(") }))
        let destroyIdx2 = try #require(log2.firstIndex(of: "destroyVirtualDisplay(\(stageID2))"))
        #expect(rescueMoveIdx2 < destroyIdx2)
        #expect(mainDisp.frame.contains(try #require(rescueHarness.readGeminiWindowFrame()).center) == true)

        // 3. [P1] Headless placeholder origin rollback on `createAndActivateDisplays` persistent usurpation
        //    + `parkGeminiWindow` frontmost-on-stage preserving `.cloakedOnStage`.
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
        let restoredPlaceholder = try #require(placeholderHarness.onlineDisplays().first { $0.id == 90 })
        #expect(restoredPlaceholder.frame.origin == StagePoint(x: 320, y: 240))

        // Frontmost skip while window is STILL parked on stage keeps `.cloakedOnStage` (not `.foregroundMain`).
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
                automationGate: StageAutomationGate(stateDir: tempDir),
                displayController: rescueHarness,
                windowPositioner: rescueHarness
            )
            ephemeralMonitor.start()
        }

        // 5. [P1] `VirtualStageDaemon` concurrent client connections: a stalled half-open socket (300ms timeout)
        //    MUST NOT head-of-line block a concurrent `.status` IPC request!
        let daemon = VirtualStageDaemon(stateDir: tempDir, manager: rescueMgr)
        var stalledPair: [Int32] = [-1, -1]
        #expect(Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &stalledPair) == 0)
        defer { _ = Darwin.close(stalledPair[0]) }
        let stalledServerFD = stalledPair[1]
        let slowConnTask = Task.detached { await daemon.handleClientConnection(clientFD: stalledServerFD) }
        try await Task.sleep(nanoseconds: 15_000_000)

        let fastStartNs = DispatchTime.now().uptimeNanoseconds
        let fastStatus = try await sendOverUnixSocketPair(.status, to: daemon)
        let fastElapsedMs = Double(DispatchTime.now().uptimeNanoseconds - fastStartNs) / 1_000_000.0
        #expect(fastStatus.ok == true)
        #expect(fastElapsedMs < 200.0)
        await slowConnTask.value

        // 6. [P0-4] `QueueKeeper.stopAndWait` awaits in-flight tick completion before returning.
        let tickState = OSAllocatedUnfairLock<(started: Bool, finished: Bool)>(initialState: (false, false))
        let keeper = QueueKeeper(pollIntervalSeconds: 10.0) {
            tickState.withLock { $0.started = true }
            try? await Task.sleep(nanoseconds: 80_000_000)
            tickState.withLock { $0.finished = true }
        }
        keeper.start()
        for _ in 0..<40 {
            if tickState.withLock({ $0.started }) { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        await keeper.stopAndWait(timeoutSeconds: 2.0)
        #expect(tickState.withLock { $0.finished } == true)

        // 7. [P0/P1] `StageClient.derivedStateDir`, `waitUntilReady` early exit, and `stopAndAwaitRelease` verification.
        #expect(StageClient.derivedStateDir(socketPath: "/tmp/isolated-stage/stage.sock", lockPath: nil)?.path == "/tmp/isolated-stage")
        #expect(StageClient.derivedStateDir(socketPath: nil, lockPath: "/tmp/isolated-lock/stage.lock")?.path == "/tmp/isolated-lock")

        let client = StageClient(stateDir: tempDir)
        let readinessProbes = OSAllocatedUnfairLock<Int>(initialState: 0)
        let isReady = await client.waitUntilReady(maxAttempts: 40, intervalNanoseconds: 1_000_000) {
            let attempt = readinessProbes.withLock { count -> Int in
                count += 1
                return count
            }
            if attempt < 2 { return .unavailable("starting") }
            return .response(StageIPCResponse(ok: true, status: nil))
        }
        #expect(isReady == true)
        #expect(readinessProbes.withLock { $0 } == 2)

        // Symlink lock path -> immediate fast security error (no 5.5s spin!).
        let realLockTarget = tempDir.appendingPathComponent("target.lock")
        let symlinkLock = tempDir.appendingPathComponent("symlink.lock")
        try Data().write(to: realLockTarget)
        try FileManager.default.createSymbolicLink(at: symlinkLock, withDestinationURL: realLockTarget)
        let symlinkClient = StageClient(stateDir: tempDir, lockPath: symlinkLock.path)
        let symStartNs = DispatchTime.now().uptimeNanoseconds
        let symOutcome = await symlinkClient.stopAndAwaitRelease(
            timeoutNanoseconds: 2_000_000_000,
            pollNanoseconds: 10_000_000,
            stopProbe: { .unavailable }
        )
        if case .error = symOutcome {} else {
            Issue.record("Expected .error on symlink lock path, got \(symOutcome)")
        }
        #expect((DispatchTime.now().uptimeNanoseconds - symStartNs) < 500_000_000)

        // Actively held `flock(LOCK_EX)` past timeout -> explicit `.error` outcome (never lies `ok: true`!).
        let heldLockPath = tempDir.appendingPathComponent("held.lock").path
        let heldFD = Darwin.open(heldLockPath, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        #expect(heldFD >= 0)
        defer {
            _ = testPosixFlock(heldFD, LOCK_UN)
            _ = Darwin.close(heldFD)
        }
        #expect(testPosixFlock(heldFD, LOCK_EX | LOCK_NB) == 0)
        let heldClient = StageClient(stateDir: tempDir, lockPath: heldLockPath)
        let heldOutcome = await heldClient.stopAndAwaitRelease(
            timeoutNanoseconds: 80_000_000,
            pollNanoseconds: 20_000_000,
            stopProbe: { .response(StageIPCResponse(ok: true, status: nil)) }
        )
        if case .error(let msg) = heldOutcome {
            #expect(msg.contains("Timed out"))
        } else {
            Issue.record("Expected .error when stage lock stays held, got \(heldOutcome)")
        }

        // Once lock is released and socket does not exist -> `stopAndAwaitRelease` succeeds cleanly!
        _ = testPosixFlock(heldFD, LOCK_UN)
        let cleanOutcome = await heldClient.stopAndAwaitRelease(
            timeoutNanoseconds: 200_000_000,
            pollNanoseconds: 10_000_000,
            stopProbe: { .response(StageIPCResponse(ok: true, status: nil, message: "Stopped")) }
        )
        if case .stopped(let stoppedResp) = cleanOutcome {
            #expect(stoppedResp.ok == true)
        } else {
            Issue.record("Expected .stopped on clean lock/socket release, got \(cleanOutcome)")
        }
    }

    @Test("VirtualStageDaemon autoEnsureOnStart activates virtual stage and parks background Gemini window automatically on boot")
    func testDaemonAutoEnsureOnStartActivatesStage() async throws {
        let tempDir = URL(fileURLWithPath: "/tmp/gdd-ae-\(UUID().uuidString.prefix(8))", isDirectory: true)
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
        let sockPath = tempDir.appendingPathComponent("stage.sock").path
        let lockPath = tempDir.appendingPathComponent("stage.lock").path
        let daemon = VirtualStageDaemon(
            stateDir: tempDir,
            socketPath: sockPath,
            lockPath: lockPath,
            manager: mgr,
            queueKeeper: nil,
            autoEnsureOnStart: true
        )
        #expect(daemon.autoEnsureOnStart == true)

        if isFilesystemUnixBindAllowed(in: tempDir) {
            let runTask = Task { try await daemon.run(installSignalHandlers: false, useAppKitRunLoop: false) }
            defer {
                daemon.requestStop()
                runTask.cancel()
            }

            let client = StageClient(stateDir: tempDir, socketPath: sockPath, lockPath: lockPath, timeoutMilliseconds: 500)
            var activated = false
            for _ in 0..<40 {
                if case .response(let r) = client.status(),
                   r.status?.activeMode == .virtualStage,
                   r.status?.isGeminiParked == true {
                    activated = true
                    break
                }
                try await Task.sleep(nanoseconds: 25_000_000)
            }
            #expect(activated == true)

            _ = client.stop()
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

    @Test("x=1498 half-hanging window never short-circuits parkGeminiWindow, statusSnapshot reports isGeminiParked=false, and retry loop clamps inside 24px safe inset")
    func halfHanging1498WindowNeverShortCircuitsAndRetriesIntoSafeInset() async throws {
        let mainDisp = DisplayInfo(
            id: 20,
            frame: StageRect(x: 0, y: 0, width: 1920, height: 1080),
            isMain: true,
            isBuiltin: false,
            vendorNumber: StageDisplayConstants.crispVendorID,
            name: "Main1080p"
        )
        let crispStage = DisplayInfo(
            id: 22,
            frame: StageRect(x: 1920, y: 1080, width: 1440, height: 900),
            isMain: false,
            isBuiltin: false,
            vendorNumber: StageDisplayConstants.crispVendorID,
            name: "GeminiStage"
        )

        // 1. Window starts already half-hanging at x=1498 (center (2141, 1530) is inside crispStage, left 422px hangs offscreen):
        //    statusSnapshot MUST report isGeminiParked=false, and parkGeminiWindow MUST NOT short-circuit!
        let halfHangingFrame = StageRect(x: 1498, y: 1154, width: 1286, height: 752)
        let harness = MockStageHarness(
            displays: [mainDisp, crispStage],
            mainID: 20,
            windowFrame: halfHangingFrame
        )
        let manager = VirtualStageManager(
            displayController: harness,
            windowPositioner: harness,
            moveVerifyDelayNanoseconds: 0,
            topologySettleDelayNanoseconds: 0,
            maxWindowMoveAttempts: 3,
            daemonPID: 7373
        )

        let ensureResp = await manager.ensureStage(requestedWindowSize: halfHangingFrame.size)
        #expect(ensureResp.ok == true)
        #expect(ensureResp.status?.isGeminiParked == false)

        let parkResp = await manager.parkGeminiWindow()
        #expect(parkResp.ok == true)
        #expect(parkResp.message != "Gemini.app window is already parked on virtual stage.")
        #expect(harness.state.withLock { $0.setOriginCallCount } == 1)
        let parkedFrame = try #require(harness.readGeminiWindowFrame())
        #expect(parkedFrame == StageRect(x: 1997, y: 1154, width: 1286, height: 752))
        #expect(
            StageTopologyPlanner.isWindowFullyContained(
                parkedFrame,
                within: crispStage.frame,
                inset: StageTopologyPlanner.safeWindowInset
            ) == true
        )
        #expect(await manager.statusSnapshot().isGeminiParked == true)

        // Subsequent parkGeminiWindow DOES short-circuit cleanly once inside 24px safe inset.
        let alreadyParkedResp = await manager.parkGeminiWindow()
        #expect(alreadyParkedResp.ok == true)
        #expect(alreadyParkedResp.message == "Gemini.app window is already parked on virtual stage.")
        #expect(harness.state.withLock { $0.setOriginCallCount } == 1)

        // 2. First cross-diagonal move clamped by WindowServer to x=1498 -> retry loop catches half-hanging state and lands on attempt #2!
        let firstClampHarness = MockStageHarness(
            displays: [mainDisp, crispStage],
            mainID: 20,
            windowFrame: StageRect(x: 140, y: 90, width: 1286, height: 752),
            moveBehavior: .clampFirstMoveTo(StagePoint(x: 1498, y: 1154))
        )
        let retryManager = VirtualStageManager(
            displayController: firstClampHarness,
            windowPositioner: firstClampHarness,
            moveVerifyDelayNanoseconds: 0,
            topologySettleDelayNanoseconds: 0,
            maxWindowMoveAttempts: 3,
            daemonPID: 7374
        )
        let retryPark = await retryManager.parkGeminiWindow()
        #expect(retryPark.ok == true)
        #expect(retryPark.status?.isGeminiParked == true)
        #expect(firstClampHarness.state.withLock { $0.setOriginCallCount } == 2)
        let retryFinalFrame = try #require(firstClampHarness.readGeminiWindowFrame())
        #expect(
            StageTopologyPlanner.isWindowFullyContained(
                retryFinalFrame,
                within: crispStage.frame,
                inset: StageTopologyPlanner.safeWindowInset
            ) == true
        )

        // 3. Offline GeminiDriver.rescueWindowIfOffscreen rescues x=1498 half-hanging window onto primary display!
        firstClampHarness.state.withLock {
            $0.moveBehavior = .immediateSuccess
            $0.windowFrame = halfHangingFrame
            $0.setOriginCallCount = 0
        }
        let offlineDriver = GeminiDriver(
            displayController: firstClampHarness,
            windowPositioner: firstClampHarness,
            stageClientOverride: { _, _ in .unavailable("offline") },
            stageMoveVerifyDelayNanoseconds: 0
        )
        await offlineDriver.rescueWindowIfOffscreen()
        #expect(firstClampHarness.state.withLock { $0.setOriginCallCount } == 1)
        let rescued = try #require(firstClampHarness.readGeminiWindowFrame())
        #expect(StageTopologyPlanner.isWindowFullyContained(rescued, within: mainDisp.frame, inset: 0.0) == true)
    }

    @Test("StageEventMonitor Cursor Electronic Fence auto-syncs with VirtualStageManager, warps corner crossings to (1919, 1079), honors 12ms debounce & reused/env bypass, and cleans up on stop/deinit")
    @MainActor
    func stageEventMonitorCursorElectronicFenceLifecycleWarpDebounceAndTeardown() async throws {
        let tempDir = URL(fileURLWithPath: "/tmp/gdd-fence-\(UUID().uuidString.prefix(8))", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        struct FenceSim {
            var cursor = StagePoint(x: 960, y: 540)
            var nowNs: UInt64 = 100_000_000
            var env: [String: String] = [:]
            var warpedPoints: [StagePoint] = []
        }

        let sim = OSAllocatedUnfairLock<FenceSim>(initialState: FenceSim())
        let mainDisplay = makePrimaryMacBookDisplay() // 1920x1080 @ (0, 0)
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
        let gate = StageAutomationGate(stateDir: tempDir)
        let monitor = StageEventMonitor(
            manager: manager,
            automationGate: gate,
            displayController: harness,
            windowPositioner: harness,
            environmentProvider: { sim.withLock { $0.env } },
            cursorLocationProvider: { sim.withLock { $0.cursor } },
            cursorWarpHandler: { pt in sim.withLock { $0.warpedPoints.append(pt) } },
            uptimeNanosecondsProvider: { sim.withLock { $0.nowNs } },
            cursorFenceDebounceNanoseconds: 12_000_000
        )
        monitor.start()
        #expect(manager.cursorFenceObserverCountForTesting == 1)

        // 1. Before virtual stage is active: fence geometry is nil -> zero warps anywhere!
        #expect(monitor.cachedCursorFenceGeometryForTesting == nil)
        sim.withLock { $0.cursor = StagePoint(x: 1925, y: 1085) }
        #expect(monitor.evaluateCursorFence() == nil)
        #expect(sim.withLock { $0.warpedPoints.isEmpty } == true)

        // 2. Activate GDD-owned virtual stage -> fence geometry syncs synchronously before ensureStage returns!
        let ensureResp = await manager.ensureStage()
        #expect(ensureResp.ok == true)
        let geom = try #require(monitor.cachedCursorFenceGeometryForTesting)
        #expect(geom.mainFrame == StageRect(x: 0, y: 0, width: 1920, height: 1080))
        #expect(geom.stageFrame == StageRect(x: 1920, y: 1080, width: 1456, height: 944))
        #expect(geom.otherPhysicalFrames.isEmpty == true)

        // 3. Primary display interior, edges, and all 4 macOS hot corners (including (1919, 1079)) -> 0 warps!
        for pt in [
            StagePoint(x: 0, y: 0),
            StagePoint(x: 1919, y: 0),
            StagePoint(x: 0, y: 1079),
            StagePoint(x: 1919, y: 500),
            StagePoint(x: 1919, y: 1079),
            StagePoint(x: 800, y: 450),
        ] {
            sim.withLock { $0.cursor = pt }
            #expect(monitor.evaluateCursorFence() == nil)
        }
        #expect(sim.withLock { $0.warpedPoints.isEmpty } == true)

        // 4. Diagonal corner fling into (1920, 1080) -> instantaneous bounce back to (1919, 1079)!
        sim.withLock {
            $0.cursor = StagePoint(x: 1920, y: 1080)
            $0.nowNs = 200_000_000
        }
        #expect(monitor.evaluateCursorFence() == StagePoint(x: 1919, y: 1079))
        #expect(sim.withLock { $0.warpedPoints } == [StagePoint(x: 1919, y: 1079)])

        // 5. 12ms anti-oscillation deduplication: +5ms (< 12ms) suppresses duplicate warp; +13ms (>= 12ms) warps cleanly!
        sim.withLock {
            $0.cursor = StagePoint(x: 1955, y: 1120)
            $0.nowNs = 205_000_000 // +5ms < 12ms
        }
        #expect(monitor.evaluateCursorFence() == nil)
        #expect(sim.withLock { $0.warpedPoints.count } == 1)

        sim.withLock { $0.nowNs = 213_000_000 } // +13ms >= 12ms
        #expect(monitor.evaluateCursorFence() == StagePoint(x: 1919, y: 1079))
        #expect(sim.withLock { $0.warpedPoints } == [StagePoint(x: 1919, y: 1079), StagePoint(x: 1919, y: 1079)])

        // 6. Hotplug real external monitor + topology reconcile -> updates otherPhysicalFrames & relocated stageFrame!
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
        #expect(dualGeom.stageFrame.origin == StagePoint(x: 4480, y: 1440))

        // Moving onto the real external monitor triggers 0 warps!
        sim.withLock {
            $0.cursor = StagePoint(x: 2400, y: 600)
            $0.nowNs = 300_000_000
        }
        #expect(monitor.evaluateCursorFence() == nil)
        #expect(sim.withLock { $0.warpedPoints.count } == 2)

        // 7. Shutting down virtual stage disables fence immediately (0 warps).
        _ = await manager.shutdown(reason: "ipc_stop")
        #expect(monitor.cachedCursorFenceGeometryForTesting == nil)
        sim.withLock {
            $0.cursor = StagePoint(x: 4500, y: 1460)
            $0.nowNs = 400_000_000
        }
        #expect(monitor.evaluateCursorFence() == nil)
        #expect(sim.withLock { $0.warpedPoints.count } == 2)

        // 8. Reused external virtual display (e.g. Crisp 0xEEEE) keeps fence disabled (`nil`) so external screen stays usable!
        let crispStage = DisplayInfo(
            id: 88,
            frame: StageRect(x: 1920, y: 1080, width: 1600, height: 1000),
            isMain: false,
            isBuiltin: false,
            vendorNumber: StageDisplayConstants.crispVendorID,
            name: "Crisp Virtual Display"
        )
        harness.state.withLock { $0.displays = [mainDisplay, crispStage] }
        let reuseResp = await manager.ensureStage()
        #expect(reuseResp.ok == true)
        #expect(reuseResp.status?.reusedExternalDisplay == true)
        #expect(monitor.cachedCursorFenceGeometryForTesting == nil)
        sim.withLock {
            $0.cursor = StagePoint(x: 1950, y: 1120)
            $0.nowNs = 500_000_000
        }
        #expect(monitor.evaluateCursorFence() == nil)
        #expect(sim.withLock { $0.warpedPoints.count } == 2)

        // 9. stop() tears down global monitor & observer cleanly; GDD_DISABLE_CURSOR_FENCE=1 bypasses monitoring; deinit leaks 0 observers!
        monitor.stop()
        #expect(manager.cursorFenceObserverCountForTesting == 0)
        #expect(monitor.cachedCursorFenceGeometryForTesting == nil)

        _ = await manager.shutdown(reason: "reset_for_owned")
        harness.state.withLock { $0.displays = [mainDisplay] }
        _ = await manager.ensureStage()

        // Escape hatch GDD_DISABLE_CURSOR_FENCE=1:
        #expect(StageEventMonitor.isCursorFenceEnabled(environment: [:]) == true)
        #expect(StageEventMonitor.isCursorFenceEnabled(environment: ["GDD_DISABLE_CURSOR_FENCE": "0"]) == true)
        #expect(StageEventMonitor.isCursorFenceEnabled(environment: ["GDD_DISABLE_CURSOR_FENCE": "1"]) == false)

        let disabledMonitor = StageEventMonitor(
            manager: manager,
            automationGate: gate,
            displayController: harness,
            windowPositioner: harness,
            environmentProvider: { ["GDD_DISABLE_CURSOR_FENCE": "1"] },
            cursorLocationProvider: { StagePoint(x: 1930, y: 1090) },
            cursorWarpHandler: { pt in sim.withLock { $0.warpedPoints.append(pt) } }
        )
        disabledMonitor.start()
        #expect(manager.cursorFenceObserverCountForTesting == 0)
        #expect(disabledMonitor.cachedCursorFenceGeometryForTesting == nil)
        #expect(disabledMonitor.evaluateCursorFence() == nil)
        disabledMonitor.stop()

        // Ephemeral monitor started when stage is ALREADY active syncs immediately on start(), and deinit without stop() cleans up 100%!
        do {
            let ephemeral = StageEventMonitor(
                manager: manager,
                automationGate: gate,
                displayController: harness,
                windowPositioner: harness,
                cursorLocationProvider: { StagePoint(x: 1930, y: 1090) },
                cursorWarpHandler: { pt in sim.withLock { $0.warpedPoints.append(pt) } }
            )
            ephemeral.start()
            #expect(manager.cursorFenceObserverCountForTesting == 1)
            #expect(ephemeral.cachedCursorFenceGeometryForTesting != nil)
            #expect(ephemeral.evaluateCursorFence() == StagePoint(x: 1919, y: 1079))
        }
        #expect(manager.cursorFenceObserverCountForTesting == 0)
        #expect(sim.withLock { $0.warpedPoints.count } == 3)
    }
}
