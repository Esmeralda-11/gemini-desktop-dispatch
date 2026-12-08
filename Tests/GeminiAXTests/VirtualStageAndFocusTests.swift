import CoreGraphics
import CVirtualDisplayBridge
import Darwin
import Foundation
import GDDCore
@testable import GeminiAX
import os
import Testing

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
        var moveBehavior: WindowMoveBehavior = .immediateSuccess
        var setOriginCallCount: Int = 0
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
        state.withLock { s in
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
            case .alwaysSilentlyRejected:
                // Always lies with `true` (AXError.success) without moving the window off the primary screen.
                return true
            }
        }
    }
}

@Suite("VirtualStageManager Anti-Usurpation, 30ms Move Verification, Daemon IPC & Multi-Display FocusGuard")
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
        let _ = gdd_vd_is_available()
        #expect(gdd_vd_display_id(nil) == kCGNullDirectDisplay)
        gdd_vd_destroy(nil)

        var outID: CGDirectDisplayID = 99
        var rawErr: UnsafePointer<CChar>? = nil
        let handle = gdd_vd_create("InvalidTest", 0, 0, 60.0, true, 1, 1, 1, &outID, &rawErr)
        #expect(handle == nil)
        #expect(outID == kCGNullDirectDisplay)
        #expect(rawErr != nil)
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
}
