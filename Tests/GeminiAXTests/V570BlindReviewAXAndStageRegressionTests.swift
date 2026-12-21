@preconcurrency import ApplicationServices
import CVirtualDisplayBridge
import CoreGraphics
import Foundation
import GDDCore
import ImageIO
import Testing
import UniformTypeIdentifiers
import os

@testable import GeminiAX

private final class ReconfigFailureStageHarness: SystemDisplayControlling, GeminiWindowPositioning,
    Sendable
{
    struct State {
        var virtualDisplayAvailable = true
        var displays: [DisplayInfo]
        var mainID: UInt32
        var nextGeneratedDisplayID: UInt32 = 900
        var activeTokens: [UUID: UInt32] = [:]
        var failReconfigureCount: Int = 0
        var originRequests: [[(displayID: UInt32, origin: StagePoint)]] = []
        var eventLog: [String] = []
        var windowFrame: StageRect?
        var isFrontmost = false
    }

    let state: OSAllocatedUnfairLock<State>

    init(displays: [DisplayInfo], mainID: UInt32, windowFrame: StageRect?) {
        self.state = OSAllocatedUnfairLock(
            initialState: State(
                displays: displays,
                mainID: mainID,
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
            if s.displays.isEmpty { s.mainID = newID }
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
            if s.failReconfigureCount > 0 {
                s.failReconfigureCount -= 1
                s.eventLog.append("reconfigure_failed(\(width)x\(height))")
                throw VirtualStageError.virtualDisplayReconfigureFailed("applySettings returned false")
            }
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
        _ = unmirrorDisplayIDs
        state.withLock { s in
            s.originRequests.append(origins)
            for item in origins {
                if let idx = s.displays.firstIndex(where: { $0.id == item.displayID }) {
                    s.displays[idx].frame.x = item.origin.x
                    s.displays[idx].frame.y = item.origin.y
                }
            }
            if let zero = origins.first(where: { $0.origin == StagePoint(x: 0, y: 0) }) ?? origins.first {
                s.mainID = zero.displayID
            }
            s.eventLog.append("topology(main=\(s.mainID))")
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

    @discardableResult
    func setGeminiWindowSize(_ size: StageSize) -> Bool {
        state.withLock { s in
            guard var f = s.windowFrame else { return false }
            f.width = size.width
            f.height = size.height
            s.windowFrame = f
            return true
        }
    }

    func visibleMainDisplayFrame() -> StageRect? { nil }
    func isGeminiFrontmost() -> Bool { state.withLock { $0.isFrontmost } }
    @discardableResult
    func revealAndRaiseGeminiWindow() -> Bool { true }
}

private final class PasteRestoreMockPasteboard: PasteboardAccessing, @unchecked Sendable {
    struct State {
        var count: Int = 20
        var items: [PasteboardItemSnapshot]
        var restoreCalls: Int = 0
        var clearCalls: Int = 0
        var transientWrites: Int = 0
    }

    let state: OSAllocatedUnfairLock<State>

    init(initialItems: [PasteboardItemSnapshot]) {
        self.state = OSAllocatedUnfairLock(initialState: State(items: initialItems))
    }

    var changeCount: Int { state.withLock { $0.count } }

    func snapshotItems(maxTotalBytes: Int) -> PasteboardSnapshot {
        _ = maxTotalBytes
        return state.withLock { s in
            let total = s.items.reduce(0) { acc, item in
                acc + item.typesAndData.reduce(0) { $0 + $1.data.count }
            }
            return PasteboardSnapshot(items: s.items, totalBytes: total)
        }
    }

    @discardableResult
    func clearContents() -> Int {
        state.withLock { s in
            s.count += 1
            s.clearCalls += 1
            s.items = []
            return s.count
        }
    }

    @discardableResult
    func writeFileURL(_ url: URL) -> Int {
        state.withLock { s in
            s.count += 1
            s.items = [PasteboardItemSnapshot(typesAndData: [("public.file-url", url.dataRepresentation)])]
            return s.count
        }
    }

    @discardableResult
    func writeTransientReferenceImage(data: Data, imageUTI: String, fileURL: URL) -> Int {
        state.withLock { s in
            s.count += 1
            s.transientWrites += 1
            s.items = [
                PasteboardItemSnapshot(typesAndData: [
                    (imageUTI, data),
                    ("public.file-url", fileURL.dataRepresentation),
                ])
            ]
            return s.count
        }
    }

    func readImageData() -> Data? { nil }

    @discardableResult
    func restore(_ snapshot: PasteboardSnapshot) -> Bool {
        state.withLock { s in
            s.count += 1
            s.restoreCalls += 1
            s.items = snapshot.items
            return true
        }
    }

    func simulateUserCopy(_ text: String) {
        state.withLock { s in
            s.count += 1
            s.items = [
                PasteboardItemSnapshot(typesAndData: [("public.utf8-plain-text", Data(text.utf8))])
            ]
        }
    }
}

@Suite("v5.8 Dual Blind-Review AX & Stage Regressions: Groups 1b, 1c, 2, 3, 4, 6 & 7")
struct V570BlindReviewAXAndStageRegressionTests {
    private func makeTinyPNG(at url: URL) throws {
        let cs = CGColorSpaceCreateDeviceRGB()
        let ctx = try #require(
            CGContext(
                data: nil,
                width: 32,
                height: 32,
                bitsPerComponent: 8,
                bytesPerRow: 128,
                space: cs,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )
        )
        ctx.setFillColor(red: 0.3, green: 0.6, blue: 0.9, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: 32, height: 32))
        let img = try #require(ctx.makeImage())
        let buf = NSMutableData()
        let dest = try #require(
            CGImageDestinationCreateWithData(buf, UTType.png.identifier as CFString, 1, nil)
        )
        CGImageDestinationAddImage(dest, img, nil)
        #expect(CGImageDestinationFinalize(dest))
        try (buf as Data).write(to: url, options: .atomic)
    }

    @Test(
        "Groups 1b & 1c: pre-existing modal protects approval dialog & readOnce blocks modal cross-talk"
    )
    func group1bAnd1cPreExistingModalProtectionAndReadModalAttribution() async throws {
        // 1b. Pre-existing blocking modal in MentionSelectionOps throws recoverable transientWindowLost
        //     BEFORE clearing composer, typing '@', or calling dismissUnexpectedModalsIfPresent!
        let clearCalls = OSAllocatedUnfairLock<Int>(initialState: 0)
        let typedQueries = OSAllocatedUnfairLock<[String]>(initialState: [])
        let dismissModalCalls = OSAllocatedUnfairLock<Int>(initialState: 0)

        do {
            _ = try await GeminiDriver.driveConnectedAppMentionSelection(
                rawConnectedApp: "Google Workspace",
                prompt: "Read unread inbox",
                ops: GeminiDriver.MentionSelectionOps(
                    now: { 0 },
                    sleep: { _ in },
                    ensureNoPreExistingBlockingModal: {
                        throw DriverError.windowBlockedByModal(
                            "Gemini.app window is blocked by an open modal dialog."
                        )
                    },
                    focusAndClearComposer: { clearCalls.withLock { $0 += 1 } },
                    typeMentionQuery: { q in typedQueries.withLock { $0.append(q) } },
                    findOpenPopover: { nil as String? },
                    snapshotPopover: { _ in AXNode(role: "AXPopover") },
                    dismissPopover: { _ in },
                    findMatchingOptionButton: { _, _ in nil as String? },
                    pressOptionButton: { (_: String) in .success },
                    dismissUnexpectedModalsIfPresent: {
                        dismissModalCalls.withLock { $0 += 1 }
                        return true
                    },
                    appendPromptBodyAtCaret: { _ in }
                )
            )
            Issue.record("Expected transientWindowLost when pre-existing blocking modal is present")
        } catch let err as DriverError {
            #expect(err.isRecoverableTransient == true)
            #expect(err.localizedDescription.contains("blocked by an open modal"))
        }
        #expect(clearCalls.withLock { $0 } == 0)
        #expect(typedQueries.withLock { $0.isEmpty })
        #expect(dismissModalCalls.withLock { $0 } == 0)

        // 1c. resolveWindowModalAttribution attributes approval modal ONLY when active sidebar selection
        //     matches targetConversationId and right pane is NOT in temporary chat!
        let oauthSheet = AXNode(
            role: "AXSheet",
            title: "Connect Google Workspace",
            children: [
                AXNode(role: "AXStaticText", value: "Allow Gemini to access your Workspace account?"),
                AXNode(role: "AXButton", title: "Allow", enabled: true),
                AXNode(role: "AXButton", title: "Cancel", enabled: true),
            ]
        )
        let orphanDeleteSheet = AXNode(
            role: "AXSheet",
            children: [
                AXNode(role: "AXStaticText", value: "删除此对话？"),
                AXNode(role: "AXButton", title: "取消", enabled: true),
                AXNode(role: "AXButton", title: "删除", enabled: true),
            ]
        )

        // Same conversation selected -> returns .needsApproval!
        let sameConvTurn = try GeminiDriver.resolveWindowModalAttribution(
            modalSnapshots: [oauthSheet],
            targetConversationId: "c_conv_a",
            selectedSidebarConversationId: "c_conv_a",
            isShowingTemporaryChat: false
        )
        if case .needsApproval(let prompt, let buttons) = sameConvTurn {
            #expect(prompt.contains("Allow Gemini"))
            #expect(buttons == ["Allow", "Cancel"])
        } else {
            Issue.record("Expected .needsApproval for matching conversation A, got \(String(describing: sameConvTurn))")
        }

        // Different conversation B polled while conversation A's modal is open -> throws transientWindowLost!
        #expect(throws: DriverError.self) {
            _ = try GeminiDriver.resolveWindowModalAttribution(
                modalSnapshots: [oauthSheet],
                targetConversationId: "c_conv_b",
                selectedSidebarConversationId: "c_conv_a",
                isShowingTemporaryChat: false
            )
        }

        // Temporary chat or nil sidebar selection with open modal -> throws transientWindowLost!
        #expect(throws: DriverError.self) {
            _ = try GeminiDriver.resolveWindowModalAttribution(
                modalSnapshots: [oauthSheet],
                targetConversationId: "c_conv_a",
                selectedSidebarConversationId: "c_conv_a",
                isShowingTemporaryChat: true
            )
        }
        #expect(throws: DriverError.self) {
            _ = try GeminiDriver.resolveWindowModalAttribution(
                modalSnapshots: [oauthSheet],
                targetConversationId: "c_conv_a",
                selectedSidebarConversationId: nil,
                isShowingTemporaryChat: false
            )
        }

        // Orphan sidebar delete sheet alone is ignored (returns nil, zero false cross-talk error).
        let deleteOnly = try GeminiDriver.resolveWindowModalAttribution(
            modalSnapshots: [orphanDeleteSheet],
            targetConversationId: "c_conv_b",
            selectedSidebarConversationId: "c_conv_a",
            isShowingTemporaryChat: false
        )
        #expect(deleteOnly == nil)

        // executeReadWithTransientReconnect fast-fails immediately (1 attempt) on modal block error!
        let modalReadAttempts = OSAllocatedUnfairLock<Int>(initialState: 0)
        do {
            _ = try await GeminiDriver.executeReadWithTransientReconnect(
                backoffNanoseconds: [10_000_000, 10_000_000, 10_000_000],
                operation: {
                    modalReadAttempts.withLock { $0 += 1 }
                    throw DriverError.windowBlockedByModal(
                        "Gemini.app window is blocked by an open modal dialog for another conversation."
                    )
                }
            )
            Issue.record("Expected fast passthrough throw on modal block")
        } catch let err as DriverError {
            #expect(err.isRecoverableTransient == true)
            #expect(err.errorCode == "WINDOW_BLOCKED_BY_MODAL")
        }
        #expect(modalReadAttempts.withLock { $0 } == 1)
    }

    @Test(
        "Group 2: paste transaction restores user clipboard on timeout, fallback error, and Task cancel"
    )
    func group2ClipboardRestoreOnTimeoutThrowAndCancellation() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("gdd-v57-grp2-\(UUID().uuidString)")
        let stageDir = root.appendingPathComponent("staging", isDirectory: true)
        try fm.createDirectory(at: stageDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let imgURL = root.appendingPathComponent("ref.png")
        try makeTinyPNG(at: imgURL)

        let origClip = [
            PasteboardItemSnapshot(
                typesAndData: [("public.utf8-plain-text", Data("important-user-clipboard".utf8))]
            )
        ]

        // 1. Both primary triggerPaste and fallbackPaste fail to mount (.unmounted timeout):
        //    user clipboard MUST be restored inside the lock before returning!
        let pb1 = PasteRestoreMockPasteboard(initialItems: origClip)
        let guard1 = ClipboardGuard(
            pasteboard: pb1,
            idleThresholdSeconds: 0,
            maxIdleBackoffSeconds: 0,
            harvestBreathingGapSeconds: 0,
            stagingDirectory: stageDir,
            sleepFn: { _ in }
        )
        let fallbackCalls = OSAllocatedUnfairLock<Int>(initialState: 0)
        let unmountedOut = try await guard1.executeReferenceImagePasteTransaction(
            imagePath: imgURL.path,
            skipIdleWait: true,
            mountPollTimeoutSeconds: 0.06,
            mountPollIntervalSeconds: 0.02,
            fallbackTriggerDelaySeconds: 0.02,
            triggerPaste: { _ in true },
            fallbackPaste: { _ in
                fallbackCalls.withLock { $0 += 1 }
            },
            hasMountedOrUploading: { false }
        )
        #expect(fallbackCalls.withLock { $0 } == 1)
        #expect(unmountedOut.mountedOrUploading == false)
        #expect(unmountedOut.clipboardRestored == true)
        #expect(pb1.state.withLock { $0.restoreCalls } == 1)
        #expect(pb1.state.withLock { $0.items } == origClip)
        ImageTranscoder.cleanupStagedReferenceFiles([unmountedOut.stagedFileURL])

        // 2. triggerPaste throws mid-flight -> catch block restores user clipboard and removes staged temp file!
        struct TriggerPasteFailure: Error {}
        let pb2 = PasteRestoreMockPasteboard(initialItems: origClip)
        let guard2 = ClipboardGuard(
            pasteboard: pb2,
            idleThresholdSeconds: 0,
            maxIdleBackoffSeconds: 0,
            harvestBreathingGapSeconds: 0,
            stagingDirectory: stageDir,
            sleepFn: { _ in }
        )
        await #expect(throws: TriggerPasteFailure.self) {
            _ = try await guard2.executeReferenceImagePasteTransaction(
                imagePath: imgURL.path,
                skipIdleWait: true,
                triggerPaste: { _ in throw TriggerPasteFailure() },
                hasMountedOrUploading: { false }
            )
        }
        #expect(pb2.state.withLock { $0.restoreCalls } == 1)
        #expect(pb2.state.withLock { $0.items } == origClip)
        #expect(((try? fm.contentsOfDirectory(atPath: stageDir.path)) ?? []).isEmpty)

        // 3. Task cancellation during mount polling -> restores user clipboard & cleans staged temp file,
        //    unless user copied fresh text mid-flight (in which case fresh user text is preserved!).
        let pb3 = PasteRestoreMockPasteboard(initialItems: origClip)
        let guard3 = ClipboardGuard(
            pasteboard: pb3,
            idleThresholdSeconds: 0,
            maxIdleBackoffSeconds: 0,
            harvestBreathingGapSeconds: 0,
            stagingDirectory: stageDir,
            sleepFn: { _ in throw CancellationError() }
        )
        await #expect(throws: CancellationError.self) {
            _ = try await guard3.executeReferenceImagePasteTransaction(
                imagePath: imgURL.path,
                skipIdleWait: true,
                mountPollTimeoutSeconds: 1.0,
                mountPollIntervalSeconds: 0.02,
                triggerPaste: { _ in true },
                hasMountedOrUploading: { false }
            )
        }
        #expect(pb3.state.withLock { $0.restoreCalls } == 1)
        #expect(pb3.state.withLock { $0.items } == origClip)
        #expect(((try? fm.contentsOfDirectory(atPath: stageDir.path)) ?? []).isEmpty)

        let pb4 = PasteRestoreMockPasteboard(initialItems: origClip)
        let guard4 = ClipboardGuard(
            pasteboard: pb4,
            idleThresholdSeconds: 0,
            maxIdleBackoffSeconds: 0,
            harvestBreathingGapSeconds: 0,
            stagingDirectory: stageDir,
            sleepFn: { _ in throw CancellationError() }
        )
        await #expect(throws: CancellationError.self) {
            _ = try await guard4.executeReferenceImagePasteTransaction(
                imagePath: imgURL.path,
                skipIdleWait: true,
                mountPollTimeoutSeconds: 1.0,
                mountPollIntervalSeconds: 0.02,
                triggerPaste: { _ in
                    pb4.simulateUserCopy("user-copied-during-cancel")
                    return true
                },
                hasMountedOrUploading: { false }
            )
        }
        #expect(pb4.state.withLock { $0.restoreCalls } == 0)
        #expect(
            pb4.state.withLock { $0.items.first?.typesAndData.first?.data }
                == Data("user-copied-during-cancel".utf8)
        )
    }

    @Test(
        "Group 3: reconfigure failure destroys/recreates stage & non-zero main origin normalizes in Round 1"
    )
    func group3ReconfigureFailureDestroyRecreateAndRound1OriginNormalization() async throws {
        let harness = ReconfigFailureStageHarness(
            displays: [],
            mainID: 0,
            windowFrame: StageRect(x: 80, y: 80, width: 1200, height: 760)
        )
        let manager = VirtualStageManager(
            displayController: harness,
            windowPositioner: harness,
            moveVerifyDelayNanoseconds: 0,
            topologySettleDelayNanoseconds: 0,
            daemonPID: 5730
        )

        // 1. Lease headless 1920x1080 canvas at (0, 0):
        let headlessOut = await manager.parkGeminiWindow()
        #expect(headlessOut.ok == true)
        let oldHeadlessID = try #require(headlessOut.status?.stageDisplay?.id)
        #expect(headlessOut.status?.stageDisplay?.frame == StageRect(x: 0, y: 0, width: 1920, height: 1080))

        // 2. Connect a 1440x900 external viewer initially placed by macOS at non-zero origin (1920, 0)
        //    while the headless canvas still occupies (0, 0), AND force reconfigureVirtualDisplay to FAIL!
        let externalViewer = DisplayInfo(
            id: 501,
            frame: StageRect(x: 1920, y: 0, width: 1440, height: 900),
            isMain: false,
            isBuiltin: false,
            vendorNumber: 0,
            modelNumber: 0,
            name: nil,
            hasPhysicalFramebuffer: false
        )
        harness.state.withLock { s in
            s.displays.append(externalViewer)
            s.failReconfigureCount = 1
            s.originRequests.removeAll()
            s.eventLog.removeAll()
        }

        let reconciled = await manager.reconcileTopologyAfterSystemEvent(
            reason: "external_1440x900_connected_reconfig_fail"
        )
        #expect(reconciled.ok == true)
        #expect(reconciled.status?.activeMode == .virtualStage)
        let recreatedStage = try #require(reconciled.status?.stageDisplay)
        // Old 1920x1080 virtual display MUST have been destroyed and replaced with a fresh smaller display!
        #expect(recreatedStage.id != oldHeadlessID)
        #expect(Int(recreatedStage.frame.width) <= 1440)
        #expect(Int(recreatedStage.frame.height) <= 900)
        #expect(reconciled.status?.attachedEdge == .diagonalCorner)

        // Round-1 configureDisplayTopology MUST normalize viewer 501 to (0, 0) AND shift stage origin to (1440, 900)
        // in the VERY FIRST topology call (not offset by +1920 to 3360)!
        let firstTopologyReq = try #require(harness.state.withLock { $0.originRequests.first })
        let round1MainOrigin = firstTopologyReq.first(where: { $0.displayID == 501 })?.origin
        let round1StageOrigin = firstTopologyReq.first(where: { $0.displayID == recreatedStage.id })?.origin
        #expect(round1MainOrigin == StagePoint(x: 0, y: 0))
        #expect(round1StageOrigin == StagePoint(x: 1440, y: 900))
        #expect(recreatedStage.frame.origin == StagePoint(x: 1440, y: 900))

        // Follow-up reconcile is idempotent (0 extra creates/destroys — breaks any 80ms callback storm!).
        harness.state.withLock { $0.eventLog.removeAll() }
        let steady = await manager.reconcileTopologyAfterSystemEvent(reason: "steady_state_followup")
        #expect(steady.ok == true)
        #expect(steady.status?.stageDisplay?.id == recreatedStage.id)
        let followLog = harness.state.withLock { $0.eventLog }
        #expect(!followLog.contains { $0.hasPrefix("create(") || $0.hasPrefix("destroy(") })
    }

    @Test(
        "Groups 4, 6 & 7: orphan delete guard, bridge lock safety & generation freeze timeout self-heal"
    )
    func groups4And6And7OrphanModalGuardBridgeSafetyAndFreezeGenerationSelfHeal() async throws {
        // Group 4: Active sidebarDeleteTracker blocks dismissOrphanSidebarDeleteModals immediately;
        //          and withAutomationCriticalSection increments/decrements StageAutomationState depth symmetrically.
        let gate = StageAutomationState()
        let driver = GeminiDriver(folderProvider: { [] }, automationState: gate)
        driver.sidebarDeleteTracker.begin()
        #expect(await driver.dismissOrphanSidebarDeleteModals() == 0)
        driver.sidebarDeleteTracker.end()

        let observedStateInsideGate = await driver.withAutomationCriticalSection {
            gate.probeState()
        }
        #expect(observedStateInsideGate == .active)
        #expect(gate.probeState() != .active)

        // Group 6: C bridge null/boundary safety & LiveSystemDisplayController lock-free C query.
        #expect(gdd_vd_is_terminated(nil) == true)
        let liveDisplayCtrl = LiveSystemDisplayController()
        _ = liveDisplayCtrl.onlineDisplays()

        // Group 7: Generation-counted freeze ignores stale unfreeze from earlier overlapping reconcile
        //          AND fallback timeout actively unfreezes + pushes enabled CursorWallFastSnapshot!
        let physMain = DisplayInfo(
            id: 1,
            frame: StageRect(x: 0, y: 0, width: 1920, height: 1080),
            isMain: true,
            isBuiltin: true,
            vendorNumber: 0x0610,
            name: "Built-in Retina Display"
        )
        let harness = ReconfigFailureStageHarness(
            displays: [physMain],
            mainID: 1,
            windowFrame: StageRect(x: 120, y: 100, width: 1280, height: 760)
        )
        let manager = VirtualStageManager(
            displayController: harness,
            windowPositioner: harness,
            moveVerifyDelayNanoseconds: 0,
            topologySettleDelayNanoseconds: 0,
            reconfigFreezeTimeoutNanoseconds: 50_000_000,
            daemonPID: 5770
        )
        let pushedSnapshots = OSAllocatedUnfairLock<[CursorWallFastSnapshot]>(initialState: [])
        manager.registerWallBindings(
            subscriberID: UUID(),
            sink: { snap, _ in pushedSnapshots.withLock { $0.append(snap) } }
        )

        _ = await manager.parkGeminiWindow()
        #expect(manager.currentFastSnapshot.isEnabled == true)

        // 7a. Overlapping freeze generations: stale gen1 end MUST NOT unfreeze active gen2!
        let gen1 = manager.beginTopologyReconfigurationFreeze()
        #expect(manager.isTopologyReconfigurationFrozen == true)
        #expect(manager.currentFastSnapshot.isEnabled == false)

        let gen2 = manager.beginTopologyReconfigurationFreeze()
        #expect(gen2 > gen1)
        manager.endTopologyReconfigurationFreeze(generation: gen1)
        #expect(manager.isTopologyReconfigurationFrozen == true)
        #expect(manager.currentFastSnapshot.isEnabled == false)

        manager.endTopologyReconfigurationFreeze(generation: gen2)
        #expect(manager.isTopologyReconfigurationFrozen == false)
        #expect(manager.currentFastSnapshot.isEnabled == true)

        // 7b. Missing completion callback: fallback timeout (50ms) actively unfreezes AND pushes enabled snapshot!
        pushedSnapshots.withLock { $0.removeAll() }
        _ = manager.beginTopologyReconfigurationFreeze()
        #expect(manager.currentFastSnapshot.isEnabled == false)
        #expect(pushedSnapshots.withLock { $0.last?.isEnabled } == false)

        try await Task.sleep(nanoseconds: 120_000_000)
        // Verify the subscriber ALREADY received isEnabled == true before any manual status query!
        #expect(pushedSnapshots.withLock { $0.last?.isEnabled } == true)
        #expect(manager.isTopologyReconfigurationFrozen == false)
        #expect(manager.currentFastSnapshot.isEnabled == true)
    }

    @Test(
        "v5.8 P0-2 & P1-4: 2-viewer headless exit shifts all viewers, rejects 2nd overlap & reparks recreate"
    )
    func v58MultiViewerHeadlessExitSecondaryOverlapRejectionAndEnsureRecreateRepark() async throws {
        let harness = ReconfigFailureStageHarness(
            displays: [],
            mainID: 0,
            windowFrame: StageRect(x: 80, y: 80, width: 1200, height: 760)
        )
        let manager = VirtualStageManager(
            displayController: harness,
            windowPositioner: harness,
            moveVerifyDelayNanoseconds: 0,
            topologySettleDelayNanoseconds: 0,
            maxMainDisplayCorrections: 1,
            daemonPID: 5810
        )

        // 1. Lease headless 1920x1080 canvas at (0, 0) and park Gemini.app:
        let headlessPark = await manager.parkGeminiWindow()
        #expect(headlessPark.ok == true)
        #expect(headlessPark.status?.isHeadless == true)

        // 2. Connect TWO external displays at shifted origins (1920, 0) and (4480, 0) while canvas holds (0, 0):
        let viewer1 = DisplayInfo(
            id: 501,
            frame: StageRect(x: 1920, y: 0, width: 2560, height: 1440),
            isMain: false,
            isBuiltin: false,
            vendorNumber: 0x10AC,
            modelNumber: 0xD0B3,
            name: "DELL Primary"
        )
        let viewer2 = DisplayInfo(
            id: 502,
            frame: StageRect(x: 4480, y: 0, width: 1920, height: 1080),
            isMain: false,
            isBuiltin: false,
            vendorNumber: 0x10AC,
            modelNumber: 0xD0B4,
            name: "DELL Secondary"
        )
        harness.state.withLock { s in
            s.displays.append(contentsOf: [viewer1, viewer2])
            s.originRequests.removeAll()
        }

        let reconciled = await manager.reconcileTopologyAfterSystemEvent(
            reason: "two_external_monitors_connected"
        )
        #expect(reconciled.ok == true)
        let firstOrigins = try #require(harness.state.withLock { $0.originRequests.first })
        #expect(firstOrigins.first(where: { $0.displayID == 501 })?.origin == StagePoint(x: 0, y: 0))
        #expect(firstOrigins.first(where: { $0.displayID == 502 })?.origin == StagePoint(x: 2560, y: 0))
        let isolatedStage = try #require(reconciled.status?.stageDisplay)
        let liveDisplays = harness.onlineDisplays()
        let live501 = try #require(liveDisplays.first { $0.id == 501 })
        let live502 = try #require(liveDisplays.first { $0.id == 502 })
        #expect(live501.frame.origin == StagePoint(x: 0, y: 0))
        #expect(live502.frame.origin == StagePoint(x: 2560, y: 0))
        #expect(isolatedStage.frame.intersects(live501.frame) == false)
        #expect(isolatedStage.frame.intersects(live502.frame) == false)
        #expect(reconciled.status?.isGeminiParked == true)

        // 3. ensureStage recreate fallback MUST re-park Gemini.app onto the newly recreated stage:
        let oldStageID = isolatedStage.id
        harness.state.withLock { $0.failReconfigureCount = 1 }
        let ensuredRecreate = await manager.ensureStage(
            requestedWindowSize: StageSize(width: 1520, height: 840)
        )
        #expect(ensuredRecreate.ok == true)
        let recreated = try #require(ensuredRecreate.status?.stageDisplay)
        #expect(recreated.id != oldStageID)
        #expect(ensuredRecreate.status?.isGeminiParked == true)
        #expect(ensuredRecreate.status?.windowState == .cloakedOnStage)

        // 4. Secondary-viewer overlap detection: if stage overlaps viewer 502 (even with 0 overlap on main 501),
        //    isStageIsolatedFromViewer & isolatedStage MUST reject it!
        harness.state.withLock { s in
            if let idx = s.displays.firstIndex(where: { $0.id == recreated.id }) {
                s.displays[idx].frame.x = 2600
                s.displays[idx].frame.y = 40
            }
        }
        let check = await manager.isStageIsolatedFromViewer(mainID: 501, stageID: recreated.id)
        #expect(check.ok == false)
        #expect(check.mainUsurped == false)
        #expect(check.mirrorOrOverlap == true)
        #expect(await manager.statusSnapshot().stageDisplay == nil)
    }

    @Test(
        "v5.8 P1-3 & P1-4: self-triggered .beginConfigurationFlag never hangs freeze & FIFO queue serializes mutations"
    )
    @MainActor
    func v58SelfTriggeredBeginConfigUnfreezesAndFIFOTransactionSerializes() async throws {
        final class SelfCallbackAndSlowStageHarness: SystemDisplayControlling, GeminiWindowPositioning,
            @unchecked Sendable
        {
            let inner: ReconfigFailureStageHarness
            var onTopologyMutation: (@Sendable () -> Void)?
            private let txGate = OSAllocatedUnfairLock<(active: Int, maxOverlap: Int)>(
                initialState: (0, 0)
            )
            var maxConcurrentTokens = 0

            init(displays: [DisplayInfo], mainID: UInt32, windowFrame: StageRect?) {
                self.inner = ReconfigFailureStageHarness(
                    displays: displays,
                    mainID: mainID,
                    windowFrame: windowFrame
                )
            }

            private func recordMutationCallback() {
                txGate.withLock { g in
                    g.active += 1
                    g.maxOverlap = max(g.maxOverlap, g.active)
                }
                onTopologyMutation?()
                txGate.withLock { g in g.active -= 1 }
            }

            var observedMaxOverlap: Int { txGate.withLock { $0.maxOverlap } }
            var isVirtualDisplayAvailable: Bool { inner.isVirtualDisplayAvailable }
            func onlineDisplays() -> [DisplayInfo] { inner.onlineDisplays() }
            func mainDisplayID() -> UInt32 { inner.mainDisplayID() }

            func createVirtualDisplay(_ spec: VirtualDisplaySpec) throws -> VirtualDisplayAllocation {
                recordMutationCallback()
                let alloc = try inner.createVirtualDisplay(spec)
                let count = inner.state.withLock { $0.activeTokens.count }
                maxConcurrentTokens = max(maxConcurrentTokens, count)
                return alloc
            }

            func reconfigureVirtualDisplay(
                token: UUID,
                width: Int,
                height: Int,
                refreshRate: Double,
                hiDPI: Bool
            ) throws {
                recordMutationCallback()
                try inner.reconfigureVirtualDisplay(
                    token: token,
                    width: width,
                    height: height,
                    refreshRate: refreshRate,
                    hiDPI: hiDPI
                )
            }

            func destroyVirtualDisplay(token: UUID) {
                recordMutationCallback()
                inner.destroyVirtualDisplay(token: token)
            }

            func configureDisplayOrigins(_ origins: [(displayID: UInt32, origin: StagePoint)]) throws {
                recordMutationCallback()
                try inner.configureDisplayOrigins(origins)
            }

            func configureDisplayTopology(
                origins: [(displayID: UInt32, origin: StagePoint)],
                unmirrorDisplayIDs: [UInt32]
            ) throws {
                recordMutationCallback()
                try inner.configureDisplayTopology(
                    origins: origins,
                    unmirrorDisplayIDs: unmirrorDisplayIDs
                )
            }

            func readGeminiWindowFrame() -> StageRect? { inner.readGeminiWindowFrame() }
            func setGeminiWindowOrigin(_ origin: StagePoint) -> Bool {
                inner.setGeminiWindowOrigin(origin)
            }
            func setGeminiWindowSize(_ size: StageSize) -> Bool { inner.setGeminiWindowSize(size) }
            func visibleMainDisplayFrame() -> StageRect? { nil }
            func isGeminiFrontmost() -> Bool { inner.isGeminiFrontmost() }
            func revealAndRaiseGeminiWindow() -> Bool { inner.revealAndRaiseGeminiWindow() }
        }

        let physMain = DisplayInfo(
            id: 1,
            frame: StageRect(x: 0, y: 0, width: 1920, height: 1080),
            isMain: true,
            isBuiltin: true,
            vendorNumber: 0x0610,
            name: "Built-in Retina Display"
        )
        let harness = SelfCallbackAndSlowStageHarness(
            displays: [physMain],
            mainID: 1,
            windowFrame: StageRect(x: 100, y: 90, width: 1200, height: 760)
        )
        let manager = VirtualStageManager(
            displayController: harness,
            windowPositioner: harness,
            moveVerifyDelayNanoseconds: 5_000_000,
            topologySettleDelayNanoseconds: 5_000_000,
            reconfigFreezeTimeoutNanoseconds: 5_000_000_000,
            daemonPID: 5811
        )
        let monitor = StageEventMonitor(
            manager: manager,
            displayController: harness,
            windowPositioner: harness,
            allowLiveSessionEventTap: false
        )
        monitor.start()
        defer { monitor.stop() }

        // Simulate CoreGraphics firing `.beginConfigurationFlag` synchronously on EVERY internal topology call:
        harness.onTopologyMutation = { [weak monitor] in
            monitor?.handleDisplayReconfiguration(flags: [.beginConfigurationFlag])
        }

        // 1. Self-triggered `.beginConfigurationFlag` during park/ensure never leaves air-wall frozen:
        let parked = await manager.parkGeminiWindow()
        #expect(parked.ok == true)
        #expect(manager.isTopologyReconfigurationFrozen == false)
        #expect(manager.currentFastSnapshot.isEnabled == true)

        // 2. External `.beginConfigurationFlag` freezes wall, then `reconcileTopologyAfterSystemEvent` triggers
        //    an internal `configureDisplayTopology` (which fires self `.beginConfigurationFlag` again) and MUST
        //    still unfreeze immediately upon reconcile exit without waiting 5s!
        let rightMonitor = DisplayInfo(
            id: 77,
            frame: StageRect(x: 1920, y: 0, width: 2560, height: 1440),
            isMain: false,
            isBuiltin: false,
            vendorNumber: 0x10AC,
            name: "DELL U2723QE"
        )
        harness.inner.state.withLock { $0.displays.append(rightMonitor) }
        monitor.handleDisplayReconfiguration(flags: [.beginConfigurationFlag])
        #expect(manager.isTopologyReconfigurationFrozen == true)
        #expect(manager.currentFastSnapshot.isEnabled == false)

        let rec = await manager.reconcileTopologyAfterSystemEvent(reason: "cg_display_reconfigured")
        #expect(rec.ok == true)
        #expect(manager.isTopologyReconfigurationFrozen == false)
        #expect(manager.currentFastSnapshot.isEnabled == true)
        #expect(manager.currentFenceGeometry?.otherPhysicalFrames == [rightMonitor.frame])

        // 3. Concurrent stage transactions across `await` suspension points execute strictly serially in FIFO order
        //    and NEVER allocate >1 virtual display token!
        await withTaskGroup(of: Void.self) { group in
            group.addTask { _ = await manager.ensureStage(requestedWindowSize: StageSize(width: 1400, height: 820)) }
            group.addTask { _ = await manager.reconcileTopologyAfterSystemEvent(reason: "concurrent_1") }
            group.addTask { _ = await manager.parkGeminiWindow() }
            group.addTask { _ = await manager.reclaimHeadlessCanvasIfIdle() }
            group.addTask { _ = await manager.reconcileTopologyAfterSystemEvent(reason: "concurrent_2") }
            await group.waitForAll()
        }
        #expect(harness.observedMaxOverlap == 1)
        #expect(harness.maxConcurrentTokens == 1)
        #expect(harness.inner.state.withLock { $0.activeTokens.count } == 1)
        #expect(await manager.statusSnapshot().isGeminiParked == true)
    }
}
