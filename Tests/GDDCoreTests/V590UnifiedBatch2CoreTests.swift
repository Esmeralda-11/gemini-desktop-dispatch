import Darwin
import Foundation
import Testing

@testable import GDDCore

@Suite("v5.9.0 Unified Batch 2 Core Regressions: GDDPaths Owner/FD Guard & Workspace Lease Fence")
struct V590UnifiedBatch2CoreTests {
    private func makeTempDir(_ prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(
            "\(prefix)-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test("S2-Owner: GDDPaths.ensurePrivateDirectory enforces O_DIRECTORY|O_NOFOLLOW, UID ownership & 0700")
    func s2OwnerEnsurePrivateDirectoryFDHardening() throws {
        let tmp = try makeTempDir("gdd-b2-owner")
        defer { try? FileManager.default.removeItem(at: tmp) }

        let target = tmp.appendingPathComponent("priv", isDirectory: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        _ = Darwin.chmod(target.path, 0o755)
        try GDDPaths.ensurePrivateDirectory(target)
        var st = Darwin.stat()
        #expect(Darwin.lstat(target.path, &st) == 0)
        #expect((st.st_mode & 0o777) == 0o700)
        #expect(st.st_uid == Darwin.geteuid())

        // Symlink to directory must be rejected
        let link = tmp.appendingPathComponent("priv-link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        #expect(throws: SecurityError.self) {
            try GDDPaths.ensurePrivateDirectory(link)
        }

        // Regular file must be rejected
        let reg = tmp.appendingPathComponent("not-a-dir")
        try Data("x".utf8).write(to: reg)
        #expect(throws: SecurityError.self) {
            try GDDPaths.ensurePrivateDirectory(reg)
        }
    }

    @Test("S2-LeaseFence: bindConversation respects expectedLeaseId & cancelRunCore fences acquiring slots safely")
    func s2LeaseFenceBindConversationAndAcquiringCancel() async throws {
        let tmp = try makeTempDir("gdd-b2-lease")
        defer { try? FileManager.default.removeItem(at: tmp) }
        let ledger = try LedgerStore.persistent(stateDir: tmp)
        let ws = WorkspaceEngine(
            ledger: ledger, slotsRoot: tmp.appendingPathComponent("slots"),
            runsRoot: tmp.appendingPathComponent("runs"))

        let acq = try await ws.acquireSlot(mode: "pack", runId: "r-lease-1", runNonce: "n1", brief: "b")
        // Mismatched expectedLeaseId MUST NOT mutate convId
        ws.bindConversation(slotId: acq.slotId, convId: "c_wrong", expectedLeaseId: "lease-stale")
        #expect(ledger.loadAllSlots().first(where: { $0.slotId == acq.slotId })?.convId == nil)
        // Matching expectedLeaseId binds convId
        ws.bindConversation(slotId: acq.slotId, convId: "c_right", expectedLeaseId: acq.leaseId)
        #expect(ledger.loadAllSlots().first(where: { $0.slotId == acq.slotId })?.convId == "c_right")

        // cancelRunCore on an "acquiring" slot MUST NOT wipe disk concurrently; marks slot "cancelling"
        _ = try ws.releaseSlot(acq.leaseId, force: true)
        let slot1Dir = tmp.appendingPathComponent("slots/slot-1", isDirectory: true)
        let marker = slot1Dir.appendingPathComponent("in-flight-clone.tmp")
        try Data("cloning".utf8).write(to: marker)
        try ledger.withSlotTransaction { map in
            map["slot-1"] = SlotLeaseRecord(
                slotId: "slot-1", path: slot1Dir.path, inode: WorkspaceEngine.inode(of: slot1Dir.path),
                status: "acquiring", leaseId: "lease-acq-99", mode: "git", owner: "gdd-v5",
                runId: "r-acq-cancel", acquiredAt: Date.nowUnix, expiresAt: Date.nowUnix + 600)
        }
        let run = RunRecord(
            runId: "r-acq-cancel", conversationId: "", mode: .task, strategy: .slotGit,
            model: "carbon", status: .running, slotId: "slot-1", leaseId: "lease-acq-99",
            folder: slot1Dir.path, runNonce: "n-acq")
        try ledger.upsertRun(run)
        let driver = SharedMockGeminiDriver()
        let pipeline = ExecutionPipeline(driver: driver, ledger: ledger, workspace: ws)
        let cancelled = try pipeline.cancelRun("r-acq-cancel")
        #expect(cancelled.status == .cancelled)
        let slotAfter = try #require(ledger.loadAllSlots().first(where: { $0.slotId == "slot-1" }))
        #expect(slotAfter.status == "cancelling")
        #expect(slotAfter.leaseId == "lease-acq-99")
        // In-flight clone artifact untouched by cancelRunCore so materializeSlot cleans up safely
        #expect(FileManager.default.fileExists(atPath: marker.path) == true)
    }
}
