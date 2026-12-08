import Darwin
import Foundation
import Testing
import os
@testable import GDDCore

@Suite("Zero-Downtime BinaryHotReloader & MCPServer Poll/InFlight Guards")
struct BinaryHotReloaderTests {
    private func makeStat(
        dev: dev_t = 1,
        ino: ino_t = 100,
        mode: mode_t = mode_t(S_IFREG) | 0o755,
        uid: uid_t = 501,
        mtimeSec: Int = 1_700_000_000,
        mtimeNsec: Int = 0,
        size: off_t = 4096
    ) -> Darwin.stat {
        var st = Darwin.stat()
        st.st_dev = dev
        st.st_ino = ino
        st.st_mode = mode
        st.st_uid = uid
        st.st_size = size
        st.st_mtimespec = timespec(tv_sec: mtimeSec, tv_nsec: mtimeNsec)
        return st
    }

    @Test("Covers all 8 deterministic hot-reload state machine scenarios + lexical symlink path preservation")
    func allEightHotReloadScenarios() throws {
        let bootStat = makeStat(dev: 1, ino: 100, mtimeSec: 1_000, mtimeNsec: 0, size: 8192)
        let bootFP = BinaryFingerprint(stat: bootStat)

        final class Harness: @unchecked Sendable {
            var uptimeNs: UInt64 = 10_000_000_000 // boot at 10s
            var epochNs: Int64 = 1_005_000_000_000 // 1005.0s
            var probeResult: StatProbeResult
            var execCalls: [(path: String, args: [String])] = []
            var nextExecErrno: Int32 = EACCES
            init(initial: StatProbeResult) { self.probeResult = initial }
        }

        let h = Harness(initial: .stat(bootStat))
        let startUptime: UInt64 = 10_000_000_000
        let reloader = BinaryHotReloader(
            execPath: "/Users/test/.gemini/plugins/../plugins/gdd/bin/gdd",
            bootFingerprint: bootFP,
            startUptimeNs: startUptime,
            expectedUID: 501,
            nowUptimeNs: { h.uptimeNs },
            nowEpochNs: { h.epochNs },
            statProvider: { _ in h.probeResult },
            execHandler: { path, args in
                h.execCalls.append((path, args))
                return h.nextExecErrno
            }
        )

        // Lexical normalization strips `..` without touching realpath.
        #expect(reloader.execPath == "/Users/test/.gemini/plugins/gdd/bin/gdd")

        // Verify symlink lexical preservation on real filesystem (`resolveExecutablePath` must NOT dereference symlinks!).
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("gdd-hotreload-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let targetV1 = tmpDir.appendingPathComponent("gdd-v1")
        let symlinkBin = tmpDir.appendingPathComponent("gdd-link")
        try Data("binary-v1".utf8).write(to: targetV1)
        try FileManager.default.createSymbolicLink(at: symlinkBin, withDestinationURL: targetV1)
        let resolvedLexical = BinaryHotReloader.resolveExecutablePath(
            nsExecPathProvider: { symlinkBin.appendingPathComponent("../gdd-link").path },
            fallbackArg0: nil
        )
        #expect(resolvedLexical == symlinkBin.standardizedFileURL.path)
        #expect(resolvedLexical?.hasSuffix("/gdd-link") == true)

        // Scenario 5: 2s startup cooldown (< 2.0s uptime blocks reload even if binary already changed).
        let upgradedStat = makeStat(dev: 1, ino: 202, mtimeSec: 1_002, mtimeNsec: 0, size: 9216)
        let upgradedFP = BinaryFingerprint(stat: upgradedStat)
        h.probeResult = .stat(upgradedStat)
        h.uptimeNs = startUptime + 1_999_000_000 // 1.999s < 2.0s
        #expect(reloader.evaluate(inFlightCount: 0, bufferIsEmpty: true) == .deferredCooldown)

        // Advance past 2.0s cooldown.
        h.uptimeNs = startUptime + 2_500_000_000

        // Scenario 1: Identical fingerprint -> .noChange.
        h.probeResult = .stat(bootStat)
        #expect(reloader.evaluate(inFlightCount: 0, bufferIsEmpty: true) == .noChange)

        // Scenario 4: In-flight request (`inFlight > 0`) or half-line buffer (`!bufferIsEmpty`) -> .deferredBusy.
        h.probeResult = .stat(upgradedStat)
        #expect(reloader.evaluate(inFlightCount: 1, bufferIsEmpty: true) == .deferredBusy)
        #expect(reloader.evaluate(inFlightCount: 0, bufferIsEmpty: false) == .deferredBusy)

        // Scenario 3: Transient `ENOENT` during `install.sh` ~2ms atomic swap -> .deferredSettling (never disables or fails!).
        h.probeResult = .errno(ENOENT)
        #expect(reloader.evaluate(inFlightCount: 0, bufferIsEmpty: true) == .deferredSettling)

        // Scenario 6: 250ms write settling window (`now - mtime < 250ms`) -> .deferredSettling.
        let freshWriteStat = makeStat(dev: 1, ino: 202, mtimeSec: 1_004, mtimeNsec: 850_000_000, size: 9216) // age = 150ms
        h.probeResult = .stat(freshWriteStat)
        #expect(reloader.evaluate(inFlightCount: 0, bufferIsEmpty: true) == .deferredSettling)

        // Scenario 7: Security rejections (wrong UID, non-executable, directory/FIFO non-regular file, zero-byte file, non-ENOENT stat error).
        h.probeResult = .stat(makeStat(ino: 301, uid: 999, mtimeSec: 1_001))
        #expect(reloader.evaluate(inFlightCount: 0, bufferIsEmpty: true) == .rejectedSecurity)
        h.probeResult = .stat(makeStat(ino: 302, mode: mode_t(S_IFREG) | 0o644, mtimeSec: 1_001))
        #expect(reloader.evaluate(inFlightCount: 0, bufferIsEmpty: true) == .rejectedSecurity)
        h.probeResult = .stat(makeStat(ino: 303, mode: mode_t(S_IFDIR) | 0o755, mtimeSec: 1_001))
        #expect(reloader.evaluate(inFlightCount: 0, bufferIsEmpty: true) == .rejectedSecurity)
        h.probeResult = .stat(makeStat(ino: 304, mode: mode_t(S_IFIFO) | 0o755, mtimeSec: 1_001))
        #expect(reloader.evaluate(inFlightCount: 0, bufferIsEmpty: true) == .rejectedSecurity)
        h.probeResult = .stat(makeStat(ino: 305, mtimeSec: 1_001, size: 0))
        #expect(reloader.evaluate(inFlightCount: 0, bufferIsEmpty: true) == .rejectedSecurity)
        h.probeResult = .errno(EACCES)
        #expect(reloader.evaluate(inFlightCount: 0, bufferIsEmpty: true) == .rejectedSecurity)

        // Scenario 2: Atomic `mv` settled (>250ms, valid perms/owner, idle, cooled down) -> .readyToReload(upgradedFP).
        h.probeResult = .stat(upgradedStat)
        #expect(reloader.evaluate(inFlightCount: 0, bufferIsEmpty: true) == .readyToReload(upgradedFP))

        // Scenario 8: Failed `execv` blacklists that exact fingerprint to prevent infinite crash-loops,
        // while keeping the server alive and allowing a subsequent fixed binary generation to reload!
        let ok = reloader.performExecReload(target: upgradedFP, arguments: ["gdd", "mcp"])
        #expect(ok == false)
        #expect(h.execCalls.count == 1)
        #expect(h.execCalls[0].args == ["gdd", "mcp"])
        #expect(reloader.evaluate(inFlightCount: 0, bufferIsEmpty: true) == .skippedFailedGeneration)

        let fixedGenerationStat = makeStat(dev: 1, ino: 203, mtimeSec: 1_003, mtimeNsec: 0, size: 9600)
        let fixedFP = BinaryFingerprint(stat: fixedGenerationStat)
        h.probeResult = .stat(fixedGenerationStat)
        #expect(reloader.evaluate(inFlightCount: 0, bufferIsEmpty: true) == .readyToReload(fixedFP))
    }

    @Test("MCPServer.run polls every timeout slice, defers hot-reload while tool call is in-flight or input pipe has unread bytes, and triggers reload once idle")
    func mcpServerIdlePollAndZeroPacketLossHotReload() async throws {
        actor SlowDriver: GeminiDriving {
            func doctor(includeModels: Bool, includeFolders: Bool) async -> DoctorReport {
                try? await Task.sleep(nanoseconds: 120_000_000)
                return DoctorReport(ok: true, appInstalled: true, appRunning: true, axTrusted: true)
            }
            func submit(_ req: SubmitRequest) async throws -> SubmitResult {
                throw DriverError.notImplemented("unused")
            }
            func read(_ conv: ConversationRef) async throws -> TurnState {
                .done(markdown: "ok", steps: [])
            }
        }

        let root = FileManager.default.temporaryDirectory.appendingPathComponent("gdd-mcp-reload-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let executor = try ToolExecutor(
            driver: SlowDriver(),
            uiLock: UILock(lockFilePath: root.appendingPathComponent("ui.lock").path),
            profileStateDir: root.appendingPathComponent("state", isDirectory: true),
            slotsRoot: root.appendingPathComponent("slots", isDirectory: true)
        )

        let bootStat = makeStat(ino: 10, mtimeSec: 1_000)
        let newStat = makeStat(ino: 20, mtimeSec: 1_001)
        let stateLock = OSAllocatedUnfairLock<(upgraded: Bool, execCount: Int)>(initialState: (false, 0))

        let reloader = BinaryHotReloader(
            execPath: "/tmp/mock-gdd",
            bootFingerprint: BinaryFingerprint(stat: bootStat),
            startUptimeNs: 1_000_000_000,
            expectedUID: 501,
            nowUptimeNs: { 5_000_000_000 },
            nowEpochNs: { 1_010_000_000_000 },
            statProvider: { _ in
                let up = stateLock.withLock { $0.upgraded }
                return .stat(up ? newStat : bootStat)
            },
            execHandler: { _, _ in
                stateLock.withLock { $0.execCount += 1 }
                return ENOEXEC // Return error so test process continues cleanly and blacklists generation 20
            }
        )

        let inPipe = Pipe()
        let outPipe = Pipe()
        let server = MCPServer(executor: executor, hotReloader: reloader, pollTimeoutMs: 30)
        let serverTask = Task {
            await server.run(input: inPipe.fileHandleForReading, output: outPipe.fileHandleForWriting)
            try? outPipe.fileHandleForWriting.close()
        }

        // Send a slow tools/call request AND immediately mark binary upgraded while it is in-flight!
        let callLine = #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"inspect","arguments":{"scope":"doctor"}}}"# + "\n"
        try inPipe.fileHandleForWriting.write(contentsOf: Data(callLine.utf8))
        try await Task.sleep(nanoseconds: 15_000_000)
        stateLock.withLock { $0.upgraded = true }

        // While the 120ms doctor call is in-flight, poll timeouts fire every 30ms — reload MUST be deferred (`execCount == 0`)!
        try await Task.sleep(nanoseconds: 45_000_000)
        #expect(stateLock.withLock { $0.execCount } == 0)

        // Wait for doctor response to finish + one idle poll slice (30ms) -> hot-reload fires exactly ONCE!
        try await Task.sleep(nanoseconds: 160_000_000)
        #expect(stateLock.withLock { $0.execCount } == 1)

        // Server remains alive after simulated exec failure and answers subsequent `ping` with zero packet loss!
        try inPipe.fileHandleForWriting.write(contentsOf: Data(#"{"jsonrpc":"2.0","id":2,"method":"ping"}"# .utf8 + Data([0x0A])))
        try await Task.sleep(nanoseconds: 40_000_000)
        try inPipe.fileHandleForWriting.close()
        await serverTask.value

        let allOutput = String(decoding: outPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        let lines = allOutput.split(whereSeparator: \.isNewline)
        #expect(lines.count == 2)
        #expect(lines.contains { $0.contains(#""id":1"#) })
        #expect(lines.contains { $0.contains(#""id":2"#) })
    }
}
