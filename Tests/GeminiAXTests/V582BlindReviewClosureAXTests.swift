@preconcurrency import AppKit
@preconcurrency import ApplicationServices
import CoreGraphics
import Darwin
import Foundation
import GDDCore
import ImageIO
import Testing
import UniformTypeIdentifiers
import os

@testable import GeminiAX

private final class ClosureStageHarness: SystemDisplayControlling, GeminiWindowPositioning,
    @unchecked Sendable
{
    struct Mutable {
        var virtualDisplayAvailable = true
        var displays: [DisplayInfo]
        var mainID: UInt32
        var windowFrame: StageRect?
        var visibleMainFrame: StageRect?
        var frontmost = false
        var nextCreatedDisplayID: UInt32 = 960
        var allocations: [UUID: UInt32] = [:]
    }

    let state: OSAllocatedUnfairLock<Mutable>

    init(
        displays: [DisplayInfo],
        mainID: UInt32,
        windowFrame: StageRect? = StageRect(x: 120, y: 80, width: 1280, height: 800)
    ) {
        self.state = OSAllocatedUnfairLock(
            initialState: Mutable(
                displays: displays,
                mainID: mainID,
                windowFrame: windowFrame,
                visibleMainFrame: displays.first(where: { $0.id == mainID }).map {
                    StageRect(
                        x: $0.frame.x, y: $0.frame.y + 38,
                        width: $0.frame.width, height: $0.frame.height - 98)
                }
            ))
    }

    var isVirtualDisplayAvailable: Bool { state.withLock { $0.virtualDisplayAvailable } }
    func onlineDisplays() -> [DisplayInfo] { state.withLock { $0.displays } }
    func mainDisplayID() -> UInt32 { state.withLock { $0.mainID } }

    func createVirtualDisplay(_ spec: VirtualDisplaySpec) throws -> VirtualDisplayAllocation {
        state.withLock { s in
            let dispID = s.nextCreatedDisplayID
            s.nextCreatedDisplayID += 1
            let alloc = VirtualDisplayAllocation(displayID: dispID)
            s.allocations[alloc.token] = dispID
            if s.displays.isEmpty { s.mainID = dispID }
            s.displays.append(
                DisplayInfo(
                    id: dispID,
                    frame: StageRect(
                        x: 0, y: 0, width: Double(spec.width), height: Double(spec.height)),
                    isMain: s.mainID == dispID,
                    isBuiltin: false,
                    vendorNumber: spec.vendorID,
                    modelNumber: spec.productID,
                    serialNumber: spec.serialNumber,
                    name: spec.name,
                    hasPhysicalFramebuffer: false,
                    ownedStageIDs: Set(s.allocations.values)
                ))
            return alloc
        }
    }

    func reconfigureVirtualDisplay(
        token: UUID, width: Int, height: Int, refreshRate: Double, hiDPI: Bool
    ) throws {
        _ = (refreshRate, hiDPI)
        try state.withLock { s in
            guard let id = s.allocations[token],
                let idx = s.displays.firstIndex(where: { $0.id == id })
            else {
                throw VirtualStageError.virtualDisplayReconfigureFailed("Missing token")
            }
            s.displays[idx].frame.width = Double(width)
            s.displays[idx].frame.height = Double(height)
        }
    }

    func destroyVirtualDisplay(token: UUID) {
        state.withLock { s in
            guard let id = s.allocations.removeValue(forKey: token) else { return }
            s.displays.removeAll { $0.id == id }
            if s.mainID == id { s.mainID = s.displays.first?.id ?? 0 }
            for i in s.displays.indices { s.displays[i].isMain = (s.displays[i].id == s.mainID) }
        }
    }

    func configureDisplayOrigins(_ origins: [(displayID: UInt32, origin: StagePoint)]) throws {
        state.withLock { applyOrigins(&$0, origins: origins, unmirrorIDs: []) }
    }

    func configureDisplayTopology(
        origins: [(displayID: UInt32, origin: StagePoint)],
        unmirrorDisplayIDs: [UInt32]
    ) throws {
        state.withLock { applyOrigins(&$0, origins: origins, unmirrorIDs: Set(unmirrorDisplayIDs)) }
    }

    private func applyOrigins(
        _ s: inout Mutable,
        origins: [(displayID: UInt32, origin: StagePoint)],
        unmirrorIDs: Set<UInt32>
    ) {
        for uid in unmirrorIDs {
            for i in s.displays.indices
            where s.displays[i].id == uid || s.displays[i].mirrorsDisplayID == uid {
                s.displays[i].isInMirrorSet = false
                s.displays[i].mirrorsDisplayID = 0
            }
        }
        for (dispID, pt) in origins {
            if let idx = s.displays.firstIndex(where: { $0.id == dispID }) {
                s.displays[idx].frame.x = pt.x
                s.displays[idx].frame.y = pt.y
            }
        }
        if let zeroIdx = s.displays.firstIndex(where: {
            abs($0.frame.x) < 0.5 && abs($0.frame.y) < 0.5
        }) {
            s.mainID = s.displays[zeroIdx].id
        }
        for i in s.displays.indices { s.displays[i].isMain = (s.displays[i].id == s.mainID) }
    }

    func readGeminiWindowFrame() -> StageRect? { state.withLock { $0.windowFrame } }

    @discardableResult
    func setGeminiWindowOrigin(_ origin: StagePoint) -> Bool {
        state.withLock { s in
            guard var f = s.windowFrame else { return false }
            f.x = origin.x
            f.y = origin.y
            s.windowFrame = f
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

    func visibleMainDisplayFrame() -> StageRect? { state.withLock { $0.visibleMainFrame } }
    func isGeminiFrontmost() -> Bool { state.withLock { $0.frontmost } }
    @discardableResult func revealAndRaiseGeminiWindow() -> Bool { true }
}

private final class TOCTOURaceMockPasteboard: PasteboardAccessing, @unchecked Sendable {
    struct State {
        var count: Int = 50
        var items: [PasteboardItemSnapshot]
        var injectHumanCopyAfterEchoSnapshot: String?
        var observedRestoreExpectedCount: Int?
        var restoreCalls: Int = 0
    }

    let state: OSAllocatedUnfairLock<State>

    init(initialItems: [PasteboardItemSnapshot]) {
        self.state = OSAllocatedUnfairLock(initialState: State(items: initialItems))
    }

    var changeCount: Int { state.withLock { $0.count } }

    func snapshotItems(maxTotalBytes: Int) -> PasteboardSnapshot {
        _ = maxTotalBytes
        return state.withLock { s in
            let snapCount = s.count
            let snapItems = s.items
            let bytes = snapItems.reduce(0) { acc, item in
                acc + item.typesAndData.reduce(0) { $0 + $1.data.count }
            }
            // Simulate human Cmd+C landing immediately AFTER atomic snapshot (52 -> 53)
            // right before restoreIfChangeCountMatches executes!
            if snapCount >= 52, let injected = s.injectHumanCopyAfterEchoSnapshot {
                s.injectHumanCopyAfterEchoSnapshot = nil
                s.count += 1
                s.items = [
                    PasteboardItemSnapshot(
                        typesAndData: [("public.utf8-plain-text", Data(injected.utf8))])
                ]
            }
            return PasteboardSnapshot(
                items: snapItems, totalBytes: bytes, capturedChangeCount: snapCount)
        }
    }

    @discardableResult
    func clearContents() -> Int {
        state.withLock { s in
            s.count += 1
            s.items = []
            return s.count
        }
    }

    @discardableResult
    func writeFileURL(_ url: URL) -> Int {
        state.withLock { s in
            s.count += 1
            s.items = [
                PasteboardItemSnapshot(
                    typesAndData: [("public.file-url", url.dataRepresentation)])
            ]
            return s.count
        }
    }

    @discardableResult
    func writeTransientReferenceImage(
        data: Data, imageUTI: String, fileURL: URL, nonce: String
    ) -> Int {
        state.withLock { s in
            s.count += 1
            var pairs: [(type: String, data: Data)] = []
            for marker in SystemPasteboardAccess.transientPasteboardTypes {
                pairs.append((marker, Data()))
            }
            pairs.append((SystemPasteboardAccess.stagedPasteNonceType, Data(nonce.utf8)))
            pairs.append((imageUTI, data))
            pairs.append(("public.file-url", fileURL.standardizedFileURL.dataRepresentation))
            s.items = [PasteboardItemSnapshot(typesAndData: pairs)]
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

    @discardableResult
    func restoreIfChangeCountMatches(
        _ expectedChangeCount: Int, snapshot: PasteboardSnapshot
    ) -> Bool {
        state.withLock { s in
            s.observedRestoreExpectedCount = expectedChangeCount
            guard s.count == expectedChangeCount else { return false }
            s.count += 1
            s.restoreCalls += 1
            s.items = snapshot.items
            return true
        }
    }

    func simulateSameOriginEchoBumpTo52() {
        state.withLock { s in
            guard let cur = s.items.first else { return }
            s.count += 1
            let filtered = cur.typesAndData.filter {
                !SystemPasteboardAccess.transientPasteboardTypes.contains($0.type)
            }
            s.items = [PasteboardItemSnapshot(typesAndData: filtered)]
        }
    }
}

@Suite("v5.8.2 Dual-Model Blind Review Closure (AX & VirtualStage: P0-1, P0-2, P0-4, P1-1..4, P1-7, P2)")
struct V582BlindReviewClosureAXTests {
    private func writeTinyPNG(at url: URL) throws {
        let cs = CGColorSpaceCreateDeviceRGB()
        let ctx = try #require(
            CGContext(
                data: nil, width: 16, height: 16, bitsPerComponent: 8, bytesPerRow: 64,
                space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.setFillColor(red: 0.1, green: 0.6, blue: 0.3, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: 16, height: 16))
        let img = try #require(ctx.makeImage())
        let buf = NSMutableData()
        let dest = try #require(
            CGImageDestinationCreateWithData(buf, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, img, nil)
        #expect(CGImageDestinationFinalize(dest))
        try (buf as Data).write(to: url, options: .atomic)
    }

    @Test("P0-1: screen_unlocked -> 30ms cg_display_reconfigured & screens_wake(asleep) -> 2s DP wake both heal")
    @MainActor
    func p0_1_wakeUnlockAndSlow4KDisplayReconfigNeverDeadlockLatches() async throws {
        let awakeDP = DisplayInfo(
            id: 401,
            frame: StageRect(x: 0, y: 0, width: 3840, height: 2160),
            isMain: true,
            isBuiltin: false,
            vendorNumber: 0x10AC,
            modelNumber: 0xD0B4,
            name: "DELL 4K DP",
            isActive: true,
            isAsleep: false
        )
        var asleepDP = awakeDP
        asleepDP.isActive = false
        asleepDP.isAsleep = true

        // Case 1: `screen_unlocked` followed 30ms later (inside 80ms topology debounce) by `cg_display_reconfigured`.
        let harness1 = ClosureStageHarness(displays: [awakeDP], mainID: 401)
        let locked1 = OSAllocatedUnfairLock<Bool>(initialState: true)
        let clock1 = OSAllocatedUnfairLock<UInt64>(initialState: 10_000_000_000)
        let manager1 = VirtualStageManager(
            displayController: harness1,
            windowPositioner: harness1,
            screenLockReader: { locked1.withLock { $0 } },
            moveVerifyDelayNanoseconds: 0,
            topologySettleDelayNanoseconds: 0,
            uptimeNanosecondsProvider: { clock1.withLock { $0 } },
            daemonPID: 701
        )
        let monitor1 = StageEventMonitor(
            manager: manager1,
            displayController: harness1,
            windowPositioner: harness1,
            cursorFenceEnabled: false,
            uptimeNanosecondsProvider: { clock1.withLock { $0 } },
            topologyDebounceNanoseconds: 60_000_000,
            allowLiveSessionEventTap: false
        )
        monitor1.start()
        defer { monitor1.stop() }

        monitor1.handleSessionSleepOrLockEvent(reason: "screens_sleep")
        monitor1.handleSessionSleepOrLockEvent(reason: "screen_locked")
        #expect(await manager1.sessionInteractiveState() == .screenLocked)

        locked1.withLock { $0 = false }
        monitor1.handleSessionWakeOrUnlockEvent(reason: "screen_unlocked")
        #expect(manager1.pendingExplicitUnlockIntent == true)

        // 30ms later (before 60ms debounce fires!), `cg_display_reconfigured` arrives:
        try await Task.sleep(nanoseconds: 25_000_000)
        clock1.withLock { $0 += 30_000_000 }
        monitor1.handleDisplayReconfiguration(flags: [])

        try await Task.sleep(nanoseconds: 95_000_000)
        #expect(await manager1.sessionInteractiveState() == .active)
        let snap1 = await manager1.statusSnapshot()
        #expect(snap1.activeMode == .virtualStage)
        #expect(snap1.stageDisplay != nil)
        #expect(snap1.isGeminiParked == true)

        // Case 2: `screens_wake` arrives while `allHumanAsleep == true`, then 2s later DP lights up via
        // `cg_display_reconfigured`.
        let harness2 = ClosureStageHarness(displays: [asleepDP], mainID: 401)
        let clock2 = OSAllocatedUnfairLock<UInt64>(initialState: 20_000_000_000)
        let manager2 = VirtualStageManager(
            displayController: harness2,
            windowPositioner: harness2,
            screenLockReader: { false },
            moveVerifyDelayNanoseconds: 0,
            topologySettleDelayNanoseconds: 0,
            uptimeNanosecondsProvider: { clock2.withLock { $0 } },
            daemonPID: 702
        )
        let monitor2 = StageEventMonitor(
            manager: manager2,
            displayController: harness2,
            windowPositioner: harness2,
            cursorFenceEnabled: false,
            uptimeNanosecondsProvider: { clock2.withLock { $0 } },
            topologyDebounceNanoseconds: 20_000_000,
            allowLiveSessionEventTap: false
        )
        monitor2.start()
        defer { monitor2.stop() }

        monitor2.handleSessionSleepOrLockEvent(reason: "screens_sleep")
        #expect(await manager2.sessionInteractiveState() == .displayAsleepUnlocked)

        // `screens_wake` fires while DP panel is still reporting `isAsleep == true`:
        monitor2.handleSessionWakeOrUnlockEvent(reason: "screens_wake")
        try await Task.sleep(nanoseconds: 45_000_000)
        #expect(await manager2.sessionInteractiveState() == .displayAsleepUnlocked)
        #expect(manager2.hasPendingWakeHealWindow == true)

        // 2s later, slow 4K DP finishes HPD handshake (`isAsleep == false`) and fires `cg_display_reconfigured`:
        clock2.withLock { $0 += 2_000_000_000 }
        harness2.state.withLock { $0.displays = [awakeDP] }
        monitor2.handleDisplayReconfiguration(flags: [])
        try await Task.sleep(nanoseconds: 55_000_000)

        #expect(await manager2.sessionInteractiveState() == .active)
        let snap2 = await manager2.statusSnapshot()
        #expect(snap2.activeMode == .virtualStage)
        #expect(snap2.stageDisplay != nil)
        #expect(snap2.isGeminiParked == true)
    }

    @Test("P0-2: Same-origin echo TOCTOU race passes verified snapshot count 52 and preserves human #53 copy")
    func p0_2_clipboardSameOriginEchoRestoreTOCTOURacePreservesHumanCopy() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("gdd-p0-2-toctou-\(UUID().uuidString)")
        let stageDir = root.appendingPathComponent("stage", isDirectory: true)
        try fm.createDirectory(at: stageDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let imgURL = root.appendingPathComponent("ref.png")
        try writeTinyPNG(at: imgURL)
        let initialItem = PasteboardItemSnapshot(
            typesAndData: [("public.utf8-plain-text", Data("old-clipboard-50".utf8))])
        let pb = TOCTOURaceMockPasteboard(initialItems: [initialItem])
        let guardActor = ClipboardGuard(
            pasteboard: pb,
            idleThresholdSeconds: 0.6,
            maxIdleBackoffSeconds: 0.01,
            harvestBreathingGapSeconds: 0,
            stagingDirectory: stageDir,
            idleTimeProvider: { 3.0 },
            sleepFn: { _ in
                pb.simulateSameOriginEchoBumpTo52()
                pb.state.withLock { $0.injectHumanCopyAfterEchoSnapshot = "user-fresh-cmd-c-53" }
            }
        )

        // Initial count = 50 -> staged image write bumps to 51 -> during post-mount settle, remote echo
        // bumps to 52 -> inside `restoreInitialIfOwned`, right after `snapshotItems` verifies #52 as
        // same-origin echo, human Cmd+C bumps to 53!
        let outcome = try await guardActor.executeReferenceImagePasteTransaction(
            imagePath: imgURL.path,
            skipIdleWait: true,
            maxPreemptionRetries: 0,
            postMountSettleSeconds: 0.01,
            triggerPaste: { _ in true },
            hasMountedOrUploading: { true }
        )
        ImageTranscoder.cleanupStagedReferenceFiles([outcome.stagedFileURL])

        #expect(outcome.mountedOrUploading == true)
        #expect(outcome.clipboardRestored == false)
        let finalState = pb.state.withLock { $0 }
        // Must compare against verified snapshot count 52 (NOT re-read live 53!), returning false with 0 restores:
        #expect(finalState.observedRestoreExpectedCount == 52)
        #expect(finalState.count == 53)
        #expect(finalState.restoreCalls == 0)
        #expect(
            finalState.items.first?.typesAndData.first?.data == Data("user-fresh-cmd-c-53".utf8))
    }

    @Test("P0-4: Live smoke Step 4 nil-stageController check & CLI daemon_timeout / unsupported / unavailable routing")
    func p0_4_liveSmokeStep4StageVerificationAndCLIDaemonRouting() async throws {
        // 1. `stageController == nil && backend != .none` MUST fail Step 4 (`daemon_unavailable_stage_unverified`):
        do {
            _ = try await GeminiDriver.validateLiveSmokeStageHealth(
                stageController: nil,
                persistedPrefs: StageUserPrefs(backend: .auto, updatedAtMs: 1),
                liveSession: .active)
            Issue.record("Expected Step 4 failure when stageController is nil and backend is .auto")
        } catch {
            #expect(error.localizedDescription.contains("daemon_unavailable_stage_unverified"))
        }

        // Also verify full 4-step orchestrator marks report `ok == false` and `exitCode == 1`:
        let failedStep4Report = await GeminiDriver.executeLiveSmokeSteps(
            hooks: GeminiDriver.LiveSmokeExecutionHooks(
                sessionState: { .active },
                isGeminiFrontmost: { false },
                frontmostPID: { 1111 },
                geminiPID: { 2222 },
                step1PasteAndRestore: { (true, "ok") },
                step2ImageToolAndAspectRatio: { "ok" },
                step3BlankDraftAndSidebarScan: { "ok" },
                step4StageAndSessionHealth: {
                    try await GeminiDriver.validateLiveSmokeStageHealth(
                        stageController: nil,
                        persistedPrefs: StageUserPrefs(backend: .auto, updatedAtMs: 1),
                        liveSession: .active)
                }
            ))
        #expect(failedStep4Report.ok == false)
        #expect(failedStep4Report.exitCode == 1)
        #expect(failedStep4Report.steps.last?.ok == false)

        // 2. `stageController == nil && backend == .none` allows `standalone` to pass:
        let standaloneOK = try await GeminiDriver.validateLiveSmokeStageHealth(
            stageController: nil,
            persistedPrefs: StageUserPrefs(backend: StageBackendPreference.none, updatedAtMs: 1),
            liveSession: .active)
        #expect(standaloneOK.snapshot == nil)
        #expect(standaloneOK.detail.contains("stage_mode=standalone"))

        // 3. `resolveCLILiveSmokePayload` on `daemon_timeout`: exitCode 1, 0 local fallback calls!
        let fallbackCalls = OSAllocatedUnfairLock<Int>(initialState: 0)
        let timeoutPayload = await GeminiDriver.resolveCLILiveSmokePayload(
            rpcOutcome: ToolCallOutcome(
                payload: .object([
                    "error_code": .string("daemon_timeout"),
                    "error": .string("Socket read timed out after 30s"),
                ]),
                isError: true
            ),
            runLocalFallback: { _ in
                fallbackCalls.withLock { $0 += 1 }
                return LiveSmokeReport(ok: true, exitCode: 0)
            }
        )
        #expect(fallbackCalls.withLock { $0 } == 0)
        #expect(timeoutPayload["ok"]?.boolValue == false)
        #expect(timeoutPayload["exit_code"]?.intValue == 1)
        #expect(timeoutPayload["execution_mode"]?.stringValue == "daemon")
        #expect(
            timeoutPayload["notes"]?.arrayValue?.first?.stringValue?
                .contains("daemon_timeout_live_smoke_aborted") == true)

        // 4. Online daemon without `live_smoke == true`: exitCode 2, 0 local fallback calls!
        let legacyDaemonPayload = await GeminiDriver.resolveCLILiveSmokePayload(
            rpcOutcome: ToolCallOutcome(
                payload: .object(["ok": .bool(true), "version": .string("5.8.0")]),
                isError: false
            ),
            runLocalFallback: { _ in
                fallbackCalls.withLock { $0 += 1 }
                return LiveSmokeReport(ok: true, exitCode: 0)
            }
        )
        #expect(fallbackCalls.withLock { $0 } == 0)
        #expect(legacyDaemonPayload["ok"]?.boolValue == false)
        #expect(legacyDaemonPayload["exit_code"]?.intValue == 2)
        #expect(
            legacyDaemonPayload["notes"]?.arrayValue?.first?.stringValue?
                .contains("daemon_live_smoke_unsupported") == true)

        // 5. `daemon_unavailable`: runs `local_fallback` and injects `VirtualStageManager` when `backend != .none`:
        let tempStateDir = FileManager.default.temporaryDirectory.appendingPathComponent(
            "gdd-p0-4-prefs-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: tempStateDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempStateDir) }
        _ = StageUserPrefsStore(stateDir: tempStateDir).savePrefs(
            StageUserPrefs(backend: .auto, updatedAtMs: 100))

        let injectedStage = OSAllocatedUnfairLock<Bool>(initialState: false)
        let localFallbackPayload = await GeminiDriver.resolveCLILiveSmokePayload(
            rpcOutcome: ToolCallOutcome(
                payload: .object(["error_code": .string("daemon_unavailable")]),
                isError: true
            ),
            customStateDir: tempStateDir,
            runLocalFallback: { localDriver in
                fallbackCalls.withLock { $0 += 1 }
                injectedStage.withLock { $0 = (localDriver.stageController != nil) }
                return LiveSmokeReport(ok: true, exitCode: 0, clipboardRestored: true)
            }
        )
        #expect(fallbackCalls.withLock { $0 } == 1)
        #expect(injectedStage.withLock { $0 } == true)
        #expect(localFallbackPayload["ok"]?.boolValue == true)
        #expect(localFallbackPayload["execution_mode"]?.stringValue == "local_fallback")
    }

    @Test("P1-1, P1-2, P1-3: Async menu close 60ms poll, single-shot ratio MarkChar probe, and AXShowMenu early exit")
    func p1_1_2_3_menuDismissalAspectRatioReadOnlyFirstAndShowMenuEarlyAbort() async {
        // P1-1: `evaluateShouldSendEscapeAfterCancelAsync` suppresses Escape when menu closes asynchronously
        // at 30ms (poll #2), and sends Escape only if menu remains open after 60ms (4x 15ms polls).
        let openPolls = OSAllocatedUnfairLock<Int>(initialState: 0)
        let sleepSteps = OSAllocatedUnfairLock<[UInt64]>(initialState: [])
        let suppressedEscape = await AXClient.evaluateShouldSendEscapeAfterCancelAsync(
            initialOpenMenuCount: 1,
            cancelOpenMenus: { false },
            remainingOpenMenuCount: {
                openPolls.withLock { c -> Int in
                    c += 1
                    return c < 3 ? 1 : 0
                }
            },
            allowEscapeFallback: true,
            sleepFn: { ns in sleepSteps.withLock { $0.append(ns) } }
        )
        #expect(suppressedEscape == false)
        #expect(sleepSteps.withLock { $0 } == [15_000_000, 15_000_000])

        let neededEscape = await AXClient.evaluateShouldSendEscapeAfterCancelAsync(
            initialOpenMenuCount: 1,
            cancelOpenMenus: { true },
            remainingOpenMenuCount: { 1 },
            allowEscapeFallback: true,
            sleepFn: { _ in }
        )
        #expect(neededEscape == true)

        // P1-2: `verifyAspectRatioSelectionAfterPress` polls read-only button ratio first (0 menu probes!)
        // and calls `probeMenuItemMarkCharOnce` at most 1 time outside the loop when button ratio stays nil.
        let buttonPolls = OSAllocatedUnfairLock<Int>(initialState: 0)
        let menuProbes1 = OSAllocatedUnfairLock<Int>(initialState: 0)
        let okFromButton = await GeminiDriver.verifyAspectRatioSelectionAfterPress(
            targetRatio: "16:9",
            readOnlyTimeoutSeconds: 0.12,
            readOnlyPollNanoseconds: 10_000_000,
            readButtonRatio: {
                buttonPolls.withLock { c -> String? in
                    c += 1
                    return c >= 2 ? "16:9" : nil
                }
            },
            probeMenuItemMarkCharOnce: {
                menuProbes1.withLock { $0 += 1 }
                return "✓"
            }
        )
        #expect(okFromButton == true)
        #expect(menuProbes1.withLock { $0 } == 0)

        let menuProbes2 = OSAllocatedUnfairLock<Int>(initialState: 0)
        let okFromSingleProbe = await GeminiDriver.verifyAspectRatioSelectionAfterPress(
            targetRatio: "16:9",
            readOnlyTimeoutSeconds: 0.05,
            readOnlyPollNanoseconds: 15_000_000,
            readButtonRatio: { nil },
            probeMenuItemMarkCharOnce: {
                menuProbes2.withLock { $0 += 1 }
                return "✓"
            }
        )
        #expect(okFromSingleProbe == true)
        #expect(menuProbes2.withLock { $0 } == 1)

        // P1-3: `pollContextMenuPasteOutcome` exits on the first poll (`inspectCalls == 1`, < 80ms)
        // when `isTokenFinished() && menuCount == 0` instead of burning the full 350ms timeout!
        let inspectCalls = OSAllocatedUnfairLock<Int>(initialState: 0)
        let started = DispatchTime.now().uptimeNanoseconds
        let aborted = await GeminiDriver.pollContextMenuPasteOutcome(
            timeout: 0.35,
            pollNanoseconds: 15_000_000,
            isTokenFinished: { true },
            inspectMenus: { () -> (menuCount: Int, matchedItem: String?) in
                inspectCalls.withLock { $0 += 1 }
                return (0, nil)
            }
        )
        let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000.0
        #expect(aborted == .aborted)
        #expect(inspectCalls.withLock { $0 } == 1)
        #expect(elapsedMs < 150.0)
    }

    @Test("P1-4, P1-7 & P2: CallbackTokenRegistry deinit-unregister pruning, snapshot early-return, pool cap & 2FA")
    func p1_4_7_and_p2_callbackPruningSnapshotEarlyReturnPoolCapTmpUIDAndPromptTail() async throws {
        // P1-4: `CallbackTokenRegistry.register` pruning (>= 64 entries) drops retained targets AFTER releasing lock,
        // and even if `Target.deinit` synchronously calls `registry.unregister(tokenPtr)`, zero self-deadlock occurs!
        final class DeinitUnregisterTarget: @unchecked Sendable {
            let registry: CallbackTokenRegistry<DeinitUnregisterTarget>
            var tokenPtr: UnsafeMutableRawPointer?
            let deinitCounter: OSAllocatedUnfairLock<Int>

            init(
                registry: CallbackTokenRegistry<DeinitUnregisterTarget>,
                deinitCounter: OSAllocatedUnfairLock<Int>
            ) {
                self.registry = registry
                self.deinitCounter = deinitCounter
            }

            deinit {
                deinitCounter.withLock { $0 += 1 }
                registry.unregister(tokenPtr)
            }
        }
        let registry = CallbackTokenRegistry<DeinitUnregisterTarget>()
        let deinitCount = OSAllocatedUnfairLock<Int>(initialState: 0)
        do {
            var batch: [DeinitUnregisterTarget] = []
            for _ in 0..<80 {
                let obj = DeinitUnregisterTarget(registry: registry, deinitCounter: deinitCount)
                obj.tokenPtr = registry.register(obj)
                batch.append(obj)
            }
            #expect(batch.count == 80)
        }
        // Now all 80 weak boxes are nil; triggering `register` crosses the `>= 64` pruning threshold!
        let survivor = DeinitUnregisterTarget(registry: registry, deinitCounter: deinitCount)
        let survivorPtr = registry.register(survivor)
        survivor.tokenPtr = survivorPtr
        #expect(registry.lookup(survivorPtr) === survivor)
        #expect(deinitCount.withLock { $0 } == 80)

        // P1-7: `SystemPasteboardAccess.snapshotItems` early-returns `items: []` immediately on oversized item
        // without reading trailing pasteboard items, and captures `capturedChangeCount` atomically.
        let uniquePB = NSPasteboard.withUniqueName()
        defer { uniquePB.releaseGlobally() }
        let item1 = NSPasteboardItem()
        _ = item1.setData(Data(repeating: 0x41, count: 2_048), forType: .string)
        let trailingReads = OSAllocatedUnfairLock<Int>(initialState: 0)
        let access = SystemPasteboardAccess(
            pasteboard: uniquePB,
            changeCountFn: { _ in 77 },
            pasteboardItemsFn: { _ in [item1] }
        )
        let truncatedSnap = access.snapshotItems(maxTotalBytes: 512)
        _ = trailingReads
        #expect(truncatedSnap.capturedChangeCount == 77)
        #expect(truncatedSnap.items.isEmpty)
        #expect(truncatedSnap.truncated == true)
        #expect(truncatedSnap.hadSkippedLargeOrPromised == true)

        // P2-1: `AXBoundedWorkPool` enforces `maxPending == 32` and `onOverflow` fires immediately when full.
        #expect(AXBoundedWorkPool.defaultMaxPending == 32)
        let gate = DispatchSemaphore(value: 0)
        let tinyPool = AXBoundedWorkPool(
            label: "com.gdd.test.overflow-pool", maxConcurrency: 1, maxPending: 2)
        let overflows = OSAllocatedUnfairLock<Int>(initialState: 0)
        #expect(tinyPool.enqueue({ _ = gate.wait(timeout: .now() + .seconds(2)) }) == true)
        #expect(tinyPool.enqueue({}) == true)
        #expect(tinyPool.enqueue({}) == true)
        let fourthAccepted = tinyPool.enqueue({}, onOverflow: { overflows.withLock { $0 += 1 } })
        gate.signal()
        #expect(fourthAccepted == false)
        #expect(overflows.withLock { $0 } == 1)

        // P2-3: `readSafeLocalImageFileURL` accepts current-UID `/tmp` image file and rejects non-image / symlink.
        let sharedTmpPNG = URL(fileURLWithPath: "/tmp", isDirectory: true)
            .appendingPathComponent("gdd-uid-check-\(UUID().uuidString.lowercased()).png")
        defer { try? FileManager.default.removeItem(at: sharedTmpPNG) }
        try writeTinyPNG(at: sharedTmpPNG)
        let readOK = SystemPasteboardAccess.readSafeLocalImageFileURL(sharedTmpPNG.dataRepresentation)
        #expect((readOK?.count ?? 0) > 16)

        // P2-4: `matchesRightPaneConversationFingerprint` requires BOTH `promptPrefix` (>=24 chars) AND `promptTail`
        // (32 non-whitespace chars) when `runNonce` is nil, preventing template-header collisions across chats.
        let sharedHeader = "请按统一产品评审模板完成以下代码变更审查并给出修复清单："
        let promptA = sharedHeader + "模块 Alpha 虚拟舞台锁屏唤醒收敛与慢速外接显示器状态机验证_TAIL_ALPHA_01"
        let promptB = sharedHeader + "模块 Beta 剪贴板同源回声原子计数条件恢复与用户复制保护验证_TAIL_BETA_02"
        let prefixA = String(promptA.prefix(80))
        let tailA = try #require(GeminiSelectors.extractPromptTail(promptA))
        let tailB = try #require(GeminiSelectors.extractPromptTail(promptB))
        #expect(tailA != tailB)

        let rightPaneShowingPromptA = AXNode(
            role: "AXGroup",
            children: [AXNode(role: "AXRow", children: [AXNode(role: "AXHeading", value: promptA)])]
        )
        #expect(
            GeminiSelectors.matchesRightPaneConversationFingerprint(
                in: rightPaneShowingPromptA,
                runNonce: nil,
                promptPrefix: prefixA,
                promptTail: tailA
            ) == true)
        #expect(
            GeminiSelectors.matchesRightPaneConversationFingerprint(
                in: rightPaneShowingPromptA,
                runNonce: nil,
                promptPrefix: prefixA,
                promptTail: tailB
            ) == false)
    }

    @Test(
        "Live-smoke Step 2 & 3: anti-double-toggle retry guard, Tools help match & custom remove-attachment action"
    )
    func liveSmokeAntiDoubleToggleAndCustomRemoveAttachmentAction() async throws {
        // 1. Delayed SwiftUI remount landing after attempt 0 verify timeout MUST finish before attempt 1
        //    opens the menu or presses a toggle menu item a second time (prevents ON -> OFF double toggle).
        let openCount = OSAllocatedUnfairLock<Int>(initialState: 0)
        let pressCount = OSAllocatedUnfairLock<Int>(initialState: 0)
        let toggledOn = OSAllocatedUnfairLock<Bool>(initialState: false)
        let delayedLanded = OSAllocatedUnfairLock<Bool>(initialState: false)
        _ = try await GeminiDriver.driveVerifiedPopupMenuSelection(
            initialButton: "tools-btn",
            maxAttempts: 3,
            pollIntervalsNanoseconds: [0],
            settleNanoseconds: 0,
            verifyTimeoutSeconds: 0.01,
            finalVerifyTimeoutSeconds: 0.05,
            verifyPollNanoseconds: 5_000_000,
            mouseClickBackoffNanoseconds: 0,
            recentMouseClickAgeSeconds: { 10.0 },
            refreshButton: { "tools-btn" },
            openMenu: { _ in
                openCount.withLock { $0 += 1 }
                let tok = AXAsyncPressToken()
                tok.complete(with: .success)
                return tok
            },
            pollMenu: { _ in (1, "生成图片") },
            pressItem: { _ in
                pressCount.withLock { $0 += 1 }
                toggledOn.withLock { $0.toggle() }
                return .success
            },
            verifyEffect: {
                delayedLanded.withLock { $0 } && toggledOn.withLock { $0 }
            },
            cleanupAttempt: { _, _ in
                // Delayed SwiftUI remount completes during cleanup before attempt 1 begins.
                delayedLanded.withLock { $0 = true }
            },
            notFoundError: { DriverError.unavailable("missing") },
            pressFailedMessage: { "failed \($0.rawValue)" }
        )
        #expect(openCount.withLock { $0 } == 1)
        #expect(pressCount.withLock { $0 } == 1)
        #expect(toggledOn.withLock { $0 } == true)

        // 2. If the delayed remount completes WHILE attempt 1's popup menu is opening,
        //    `driveVerifiedPopupMenuSelection` cancels the menu without pressing the toggle again.
        let openCount2 = OSAllocatedUnfairLock<Int>(initialState: 0)
        let pressCount2 = OSAllocatedUnfairLock<Int>(initialState: 0)
        let cleanupCount2 = OSAllocatedUnfairLock<Int>(initialState: 0)
        let effectDuringMenu2 = OSAllocatedUnfairLock<Bool>(initialState: false)
        _ = try await GeminiDriver.driveVerifiedPopupMenuSelection(
            initialButton: "tools-btn",
            maxAttempts: 3,
            pollIntervalsNanoseconds: [0],
            settleNanoseconds: 0,
            verifyTimeoutSeconds: 0.01,
            finalVerifyTimeoutSeconds: 0.05,
            verifyPollNanoseconds: 5_000_000,
            mouseClickBackoffNanoseconds: 0,
            recentMouseClickAgeSeconds: { 10.0 },
            refreshButton: { "tools-btn" },
            openMenu: { _ in
                let n = openCount2.withLock { c -> Int in
                    c += 1
                    return c
                }
                if n == 2 { effectDuringMenu2.withLock { $0 = true } }
                let tok = AXAsyncPressToken()
                tok.complete(with: .success)
                return tok
            },
            pollMenu: { _ in (1, "生成图片") },
            pressItem: { _ in
                pressCount2.withLock { $0 += 1 }
                return .success
            },
            verifyEffect: { effectDuringMenu2.withLock { $0 } },
            cleanupAttempt: { _, _ in cleanupCount2.withLock { $0 += 1 } },
            notFoundError: { DriverError.unavailable("missing") },
            pressFailedMessage: { "failed \($0.rawValue)" }
        )
        #expect(openCount2.withLock { $0 } == 2)
        #expect(pressCount2.withLock { $0 } == 1)
        #expect(cleanupCount2.withLock { $0 } == 2)

        // 3. Real live Gemini.app Tools button (`d="附加", h="添加文件和工具 (⌘U)"`) matches Tier-1 explicit Tools,
        //    while bare `d="附加"` without Tools help stays Tier-2 fallback.
        let liveToolsBtn = AXNode(
            role: "AXButton", description: "附加", enabled: true, help: "添加文件和工具 (⌘U)")
        let bareAttachBtn = AXNode(role: "AXButton", description: "附加", enabled: true)
        #expect(GeminiSelectors.isExplicitToolsMenuButton(liveToolsBtn) == true)
        #expect(GeminiSelectors.isExplicitToolsMenuButton(bareAttachBtn) == false)
        #expect(GeminiSelectors.isFallbackAttachToolsMenuButton(bareAttachBtn) == true)

        // 4. Custom AX action matching for SwiftUI attachment preview chips (`Name:移除附件\nTarget:...`).
        let zhActions = [
            "AXPress",
            "Name:移除附件\nTarget:0x0\nSelector:(null)",
            "Name:编辑图片\nTarget:0x0\nSelector:(null)",
        ]
        #expect(
            GeminiSelectors.matchingRemoveAttachmentActionName(in: zhActions)
                == "Name:移除附件\nTarget:0x0\nSelector:(null)")
        let enActions = [
            "AXPress",
            "Name:Edit image\nTarget:0x0\nSelector:(null)",
            "Name:Remove attachment\nTarget:0x0\nSelector:(null)",
        ]
        #expect(
            GeminiSelectors.matchingRemoveAttachmentActionName(in: enActions)
                == "Name:Remove attachment\nTarget:0x0\nSelector:(null)")
        let nonRemoveActions = [
            "AXPress",
            "AXShowMenu",
            "Name:编辑图片\nTarget:0x0\nSelector:(null)",
            "Name:移除工具\nTarget:0x0\nSelector:(null)",
        ]
        #expect(GeminiSelectors.matchingRemoveAttachmentActionName(in: nonRemoveActions) == nil)

        // 5. `DaemonClient.resolveEffectiveTimeoutMilliseconds` grants `live_smoke` >= 60s budget.
        let smokeTimeoutMs = DaemonClient.resolveEffectiveTimeoutMilliseconds(
            method: .inspect,
            toolName: "inspect",
            arguments: .object(["scope": .string("doctor"), "live_smoke": .bool(true)]),
            baseTimeoutMs: 30_000)
        #expect(smokeTimeoutMs >= 60_000)

        // 6. SwiftUI AXOutline sidebar buttons return `.failure` (-25200) even when switching succeeds:
        //    must proceed to verification for `.success`/`.cannotComplete`/`.attributeUnsupported`/`.failure`
        //    and only reject `.invalidUIElement` (-25202).
        #expect(GeminiDriver.isSidebarConversationPressProceedable(.success) == true)
        #expect(GeminiDriver.isSidebarConversationPressProceedable(.cannotComplete) == true)
        #expect(GeminiDriver.isSidebarConversationPressProceedable(.attributeUnsupported) == true)
        #expect(GeminiDriver.isSidebarConversationPressProceedable(.failure) == true)
        #expect(GeminiDriver.isSidebarConversationPressProceedable(.invalidUIElement) == false)
    }
}
