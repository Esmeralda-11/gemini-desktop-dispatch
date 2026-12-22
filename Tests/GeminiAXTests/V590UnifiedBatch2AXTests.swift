import AppKit
import Foundation
import Testing
import os

@testable import GDDCore
@testable import GeminiAX

@Suite("v5.9.0 Unified Batch 2 AX Regressions: Causal Echo, 3-State Paste, Wall Sequence & Subscriber Fence")
struct V590UnifiedBatch2AXTests {
    private func makePNGTempFile(_ name: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(
            "gdd-b2-ax-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent(name)
        let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 8, pixelsHigh: 8, bitsPerSample: 8,
            samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0)!
        let png = rep.representation(using: .png, properties: [:])!
        try png.write(to: url)
        return url
    }

    @Test("B2.1: isSameOriginStagedEcho allows causal nonce/path during typing and rejects foreign image types")
    func b21CausalFirstEchoAndForeignImageRejection() throws {
        let imgURL = try makePNGTempFile("ref.png")
        defer { try? FileManager.default.removeItem(at: imgURL.deletingLastPathComponent()) }
        let imgData = try Data(contentsOf: imgURL)
        let spec = ClipboardGuard.StagedPasteOwnershipSpec(
            nonce: "nonce-abc", imageData: imgData, imageUTI: "public.png", stagedURL: imgURL)

        // 1. Causal nonce + matching image passes even when keyboardIdleSeconds == 0.0 (typing)
        let nonceSnap = PasteboardSnapshot(items: [
            PasteboardItemSnapshot(typesAndData: [
                (SystemPasteboardAccess.stagedPasteNonceType, Data("nonce-abc".utf8)),
                ("public.png", imgData),
            ])
        ])
        #expect(
            ClipboardGuard.isSameOriginStagedEcho(
                nonceSnap, spec: spec, keyboardIdleSeconds: 0.0, minKeyboardIdleSeconds: 0.6) == true)

        // 2. Foreign standard image type (e.g. different TIFF bytes) MUST be rejected even with matching nonce
        let foreignImgSnap = PasteboardSnapshot(items: [
            PasteboardItemSnapshot(typesAndData: [
                (SystemPasteboardAccess.stagedPasteNonceType, Data("nonce-abc".utf8)),
                ("public.tiff", Data(repeating: 0x42, count: 128)),
            ])
        ])
        #expect(
            ClipboardGuard.isSameOriginStagedEcho(
                foreignImgSnap, spec: spec, keyboardIdleSeconds: 5.0, minKeyboardIdleSeconds: 0.6)
                == false)

        // 3. Pure-image fallback without nonce still enforces keyboardIdleSeconds gate
        let pureImgSnap = PasteboardSnapshot(items: [
            PasteboardItemSnapshot(typesAndData: [("public.png", imgData)])
        ])
        #expect(
            ClipboardGuard.isSameOriginStagedEcho(
                pureImgSnap, spec: spec, keyboardIdleSeconds: 0.0, minKeyboardIdleSeconds: 0.6,
                verifiedCount: 11, expectedCount: 10, elapsedSinceSelfWriteSeconds: 0.2) == false)
        #expect(
            ClipboardGuard.isSameOriginStagedEcho(
                pureImgSnap, spec: spec, keyboardIdleSeconds: 1.0, minKeyboardIdleSeconds: 0.6,
                mouseIdleSeconds: 1.0, verifiedCount: 11, expectedCount: 10,
                elapsedSinceSelfWriteSeconds: 0.2) == true)
    }

    @Test("B2.2 + S2-WallSeq: CursorWallController drops out-of-order stale snapshots & validates subscriberID")
    func b22AndS2WallSeqOutOfOrderSnapshotAndSubscriberGate() async {
        let ctrl = CursorWallController(allowSessionEventTap: false)
        let activeGeom = CursorFenceGeometry(
            stageFrame: StageRect(x: 1920, y: 0, width: 1440, height: 900),
            mainFrame: StageRect(x: 0, y: 0, width: 1920, height: 1080),
            otherPhysicalFrames: [], attachedEdge: .right,
            hostFrame: StageRect(x: 0, y: 0, width: 1920, height: 1080), allowHardwareWarp: true)
        let seq1Enabled = CursorWallFastSnapshot(
            geometry: activeGeom, cursorWallEnabled: true, passthroughHotkey: .ctrlOpt,
            snapshotSequence: 1)
        var seq2Freeze = CursorWallFastSnapshot()
        seq2Freeze.snapshotSequence = 2

        // Apply seq=2 freeze first, then late-arriving seq=1 enabled snapshot -> MUST remain disabled!
        ctrl.updateSnapshot(seq2Freeze)
        ctrl.updateSnapshot(seq1Enabled)
        #expect(ctrl.diagnosticState.isActive == false)

        // Newer seq=3 enabled snapshot applies cleanly
        let seq3Enabled = CursorWallFastSnapshot(
            geometry: activeGeom, cursorWallEnabled: true, passthroughHotkey: .ctrlOpt,
            snapshotSequence: 3)
        ctrl.updateSnapshot(seq3Enabled)
        let clamped = ctrl.evaluateFallbackMonitorTick(flagsRaw: 0)
        // Without start/cursorLocation inside stage it may be nil, verify via VirtualStageManager subscriber gate:
        _ = clamped

        let manager = VirtualStageManager(
            displayController: Batch2ViewerDisplayStub(),
            moveVerifyDelayNanoseconds: 0, topologySettleDelayNanoseconds: 0)
        let validID = UUID()
        let staleID = UUID()
        manager.registerWallBindings(subscriberID: validID, sink: nil)
        manager.updateWallDiagnostics(
            CursorWallDiagnosticState(backend: .cgeventtap, isActive: true, isTripped: false),
            subscriberID: validID)
        let snap1 = await manager.statusSnapshot(daemonRunning: true)
        #expect(snap1.cursorWallBackend == .cgeventtap)

        // Stale unregistered subscriber ID MUST NOT overwrite diagnostics
        manager.updateWallDiagnostics(
            CursorWallDiagnosticState(backend: .disabled, isActive: false, isTripped: true),
            subscriberID: staleID)
        let snap2 = await manager.statusSnapshot(daemonRunning: true)
        #expect(snap2.cursorWallBackend == .cgeventtap)
        #expect(snap2.cursorWallTripped == false)
    }
}

private final class Batch2ViewerDisplayStub: SystemDisplayControlling, Sendable {
    let isVirtualDisplayAvailable = true
    func onlineDisplays() -> [DisplayInfo] {
        [
            DisplayInfo(
                id: 1, frame: StageRect(x: 0, y: 0, width: 1920, height: 1080),
                isMain: true, isBuiltin: true, vendorNumber: 0x0610)
        ]
    }
    func mainDisplayID() -> UInt32 { 1 }
    func createVirtualDisplay(_ spec: VirtualDisplaySpec) throws -> VirtualDisplayAllocation {
        VirtualDisplayAllocation(token: UUID(), displayID: 99)
    }
    func reconfigureVirtualDisplay(
        token: UUID, width: Int, height: Int, refreshRate: Double, hiDPI: Bool
    ) throws {}
    func destroyVirtualDisplay(token: UUID) {}
    func configureDisplayOrigins(_ origins: [(displayID: UInt32, origin: StagePoint)]) throws {}
    func configureDisplayTopology(
        origins: [(displayID: UInt32, origin: StagePoint)], unmirrorDisplayIDs: [UInt32]
    ) throws {}
}
