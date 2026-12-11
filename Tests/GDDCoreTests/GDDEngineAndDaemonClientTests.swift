import Darwin
import Foundation
import Testing
import os
@testable import GDDCore

private actor V5MockDriver: GeminiDriving {
    var submitted: [SubmitRequest] = []
    var turnByConvId: [String: TurnState] = [:]
    var authorizedFolders: [AuthorizedFolderEntry] = []
    var submitGateNanoseconds: UInt64 = 0
    var frontmost = false
    var sidebarDescriptions: [String: String] = [:]
    var markedReadConversations: [String] = []
    var deletedManagedConversations: [String] = []
    var listUnreadCalls = 0
    var shouldDeferCalls = 0
    var deferCleanup = false
    var failDeleteConvIds: Set<String> = []
    var pendingFollowupResolutionMap: [String: String] = [:]
    var onBeforeSubmit: (@Sendable (SubmitRequest) async -> Void)?
    /// Conversations where `markSidebarConversationAsRead` cannot clear unread suffix (tests 2-attempt cap)
    var stubbornUnreadConvIds: Set<String> = []
    private var nextConvSeq = 0

    func setAuthorizedFolders(_ folders: [AuthorizedFolderEntry]) { authorizedFolders = folders }
    func setTurnState(_ state: TurnState, for convId: String) { turnByConvId[convId] = state }
    func setSubmitDelay(nanoseconds: UInt64) { submitGateNanoseconds = nanoseconds }
    func setFrontmost(_ value: Bool) { frontmost = value }
    func setDeferCleanup(_ value: Bool) { deferCleanup = value }
    func setFailDeleteConvIds(_ ids: Set<String>) { failDeleteConvIds = ids }
    func setPendingFollowupResolution(from pendingId: String, to resolvedId: String) {
        pendingFollowupResolutionMap[pendingId] = resolvedId
    }
    func setOnBeforeSubmit(_ hook: (@Sendable (SubmitRequest) async -> Void)?) {
        onBeforeSubmit = hook
    }

    func configureSidebar(
        descriptions: [String: String],
        stubbornUnread: Set<String> = []
    ) {
        sidebarDescriptions = descriptions
        stubbornUnreadConvIds = stubbornUnread
        markedReadConversations.removeAll()
        deletedManagedConversations.removeAll()
        listUnreadCalls = 0
        shouldDeferCalls = 0
    }

    func setSidebarDescription(_ desc: String, for convId: String) {
        sidebarDescriptions[convId] = desc
    }

    func sidebarInteractionSnapshot() -> (
        descriptions: [String: String],
        markedRead: [String],
        deleted: [String],
        listUnreadCalls: Int,
        shouldDeferCalls: Int
    ) {
        (sidebarDescriptions, markedReadConversations, deletedManagedConversations, listUnreadCalls, shouldDeferCalls)
    }

    func doctor(includeModels: Bool, includeFolders: Bool) async -> DoctorReport {
        DoctorReport(
            ok: true,
            appInstalled: true,
            appRunning: true,
            axTrusted: true,
            focusPreserved: true,
            availableModels: includeModels ? ["auto", "hydrogen", "neon", "carbon"] : [],
            availableLevelsByModel: includeModels ? [
                "auto": [],
                "hydrogen": ["low", "medium", "high"],
                "neon": ["low", "medium", "high"],
                "carbon": ["low", "medium", "high"],
            ] : [:],
            authorizedFolders: includeFolders ? authorizedFolders : [],
            notes: []
        )
    }

    func submit(_ request: SubmitRequest) async throws -> SubmitResult {
        if let hook = onBeforeSubmit {
            await hook(request)
        }
        if submitGateNanoseconds > 0 {
            try? await Task.sleep(nanoseconds: submitGateNanoseconds)
        }
        submitted.append(request)
        nextConvSeq += 1
        let requestedId = request.conversation?.id
        let convId = requestedId.flatMap { pendingFollowupResolutionMap[$0] ?? $0 } ?? "c_v5_\(nextConvSeq)"
        return SubmitResult(
            conversation: ConversationRef(id: convId, title: "Mock \(nextConvSeq)"),
            appliedModel: request.model,
            appliedLevel: request.mode == .task ? nil : request.level,
            appliedMode: request.mode,
            appliedFolder: request.folder
        )
    }

    func read(_ conversation: ConversationRef) async throws -> TurnState {
        turnByConvId[conversation.id] ?? .running(elapsed: 0.2)
    }

    func waitForTurnSignal(_ conversation: ConversationRef, maxWait: TimeInterval) async {
        try? await Task.sleep(nanoseconds: UInt64(min(maxWait, 0.01) * 1_000_000_000))
    }

    func isGeminiWindowFrontmost() async -> Bool { frontmost }
    func isUserActivelyUsingGeminiForeground() async -> Bool { frontmost }
    func systemHIDIdleSeconds() async -> Double? { 600.0 }
    func shouldDeferBackgroundSidebarCleanup() async -> Bool {
        shouldDeferCalls += 1
        return deferCleanup
    }

    func readSidebarConversationDescription(_ convId: String) async -> String? {
        sidebarDescriptions[convId]
    }

    func listUnreadSidebarConversationIds() async -> [String] {
        listUnreadCalls += 1
        guard !frontmost, !deferCleanup else { return [] }
        return sidebarDescriptions
            .filter { UnreadSidebarInspector.hasUnreadReadySuffix($0.value) }
            .map(\.key)
            .sorted()
    }

    func markSidebarConversationAsRead(_ convId: String) async -> Bool {
        guard !frontmost, !deferCleanup else { return false }
        markedReadConversations.append(convId)
        if stubbornUnreadConvIds.contains(convId) { return true }
        if let desc = sidebarDescriptions[convId] {
            sidebarDescriptions[convId] = desc
                .replacingOccurrences(of: "，准备就绪", with: "")
                .replacingOccurrences(of: ", 准备就绪", with: "")
                .replacingOccurrences(of: ", ready", with: "")
                .replacingOccurrences(of: ", Ready", with: "")
        }
        return true
    }

    func deleteManagedConversation(_ convId: String) async -> Bool {
        guard !frontmost, !deferCleanup, !failDeleteConvIds.contains(convId) else { return false }
        deletedManagedConversations.append(convId)
        sidebarDescriptions.removeValue(forKey: convId)
        return true
    }
}

private actor MockStageController: StageControlling {
    var activeMode: StageMode = .virtualStage
    var isParked = false
    var holdReason: String? = nil
    var receivedActions: [StageAction] = []

    func handle(_ directive: StageDirective) async -> StageOutcome {
        receivedActions.append(directive.action)
        switch directive.action {
        case .status:
            return StageOutcome(ok: true, status: snapshot(running: true), message: "status ok")
        case .ensure:
            activeMode = .virtualStage
            return StageOutcome(ok: true, status: snapshot(running: true), message: "ensured")
        case .park:
            if (directive.respectRecallHold ?? false), holdReason != nil {
                return StageOutcome(ok: true, status: snapshot(running: true), message: "held")
            }
            isParked = true
            return StageOutcome(ok: true, status: snapshot(running: true), message: "parked")
        case .recall:
            isParked = false
            holdReason = directive.reason ?? "manual"
            return StageOutcome(ok: true, status: snapshot(running: true), message: "recalled")
        case .releaseHold:
            holdReason = nil
            return StageOutcome(ok: true, status: snapshot(running: true), message: "released")
        case .summon:
            isParked = false
            holdReason = nil
            return StageOutcome(ok: true, status: snapshot(running: true), message: "summoned")
        case .stop:
            activeMode = .keepBehind
            isParked = false
            return StageOutcome(ok: true, status: snapshot(running: false), message: "stopped")
        case .configure:
            if directive.backendPreference == StageBackendPreference.none {
                activeMode = .keepBehind
                isParked = false
            } else if directive.backendPreference == StageBackendPreference.auto {
                activeMode = .virtualStage
            }
            return StageOutcome(ok: true, status: snapshot(running: true), message: "configured")
        }
    }

    func statusSnapshot(daemonRunning: Bool) async -> StageStatusSnapshot {
        snapshot(running: daemonRunning)
    }

    private func snapshot(running: Bool) -> StageStatusSnapshot {
        StageStatusSnapshot(
            daemonRunning: running,
            daemonPID: running ? 4242 : nil,
            virtualDisplayAvailable: true,
            activeMode: activeMode,
            isHeadless: false,
            reusedExternalDisplay: false,
            mainDisplay: DisplayInfo(id: 1, frame: StageRect(x: 0, y: 0, width: 1920, height: 1080), isMain: true, isBuiltin: true, name: "Main"),
            stageDisplay: DisplayInfo(id: 99, frame: StageRect(x: 1920, y: 1080, width: 1440, height: 900), isMain: false, isBuiltin: false, name: "GDD Virtual Stage"),
            geminiWindowFrame: isParked ? StageRect(x: 1997, y: 1154, width: 1286, height: 752) : StageRect(x: 120, y: 120, width: 1286, height: 752),
            isGeminiParked: isParked,
            recallHoldReason: holdReason,
            degradedReason: nil,
            onlineDisplayCount: 2,
            windowState: isParked ? .cloakedOnStage : .backgroundMain,
            lastMainScreenFrame: StageRect(x: 120, y: 120, width: 1286, height: 752)
        )
    }
}

@Suite("V5.0 M2: Single-Engine Kernel, Thin-Shell Reconnect, DeliveryState, Unread-Dot 5 Guardrails, Anti-Cross-Talk & ReadOnly WAL")
struct GDDEngineAndDaemonClientTests {
    private func makeTempDir(_ prefix: String) throws -> URL {
        let dir = URL(fileURLWithPath: "/tmp", isDirectory: true)
            .appendingPathComponent("\(prefix)-\(UUID().uuidString.prefix(10).lowercased())", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func initSampleGitRepo(at dir: URL) async throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        _ = try await SubprocessRunner.run(executable: "/usr/bin/git", arguments: ["init", "-b", "main"], currentDirectory: dir)
        _ = try await SubprocessRunner.run(executable: "/usr/bin/git", arguments: ["config", "user.email", "test@example.com"], currentDirectory: dir)
        _ = try await SubprocessRunner.run(executable: "/usr/bin/git", arguments: ["config", "user.name", "Test"], currentDirectory: dir)
        try "v5 baseline\n".write(to: dir.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
        _ = try await SubprocessRunner.run(executable: "/usr/bin/git", arguments: ["add", "."], currentDirectory: dir)
        _ = try await SubprocessRunner.run(executable: "/usr/bin/git", arguments: ["commit", "-m", "init"], currentDirectory: dir)
    }

    @Test("GDDEngine enforces strict multi-client session_id namespace isolation across Antigravity & Codex RPCs and serves single-protocol DaemonRPC wire frames")
    func multiClientSessionNamespaceIsolationAndSingleWireProtocol() async throws {
        let root = try makeTempDir("gdd-v5-iso")
        defer { try? FileManager.default.removeItem(at: root) }
        let stateDir = root.appendingPathComponent("state", isDirectory: true)
        let slotsRoot = root.appendingPathComponent("slots", isDirectory: true)

        let driver = V5MockDriver()
        let ledger = try LedgerStore.persistent(stateDir: stateDir)
        let ws = WorkspaceEngine(ledger: ledger, slotsRoot: slotsRoot, runsRoot: stateDir.appendingPathComponent("runs", isDirectory: true))
        let slots = try ws.initSlots(count: 4)
        await driver.setAuthorizedFolders(slots.map { AuthorizedFolderEntry(path: $0.path, name: $0.slotId) })

        let stageCtrl = MockStageController()
        let engine = try GDDEngine(
            driver: driver,
            ledger: ledger,
            workspace: ws,
            stageController: stageCtrl,
            pollIntervalNanoseconds: 5_000_000,
            deadlineOverrideSeconds: 0.5,
            profileStateDir: stateDir,
            slotsRoot: slotsRoot,
            daemonPID: 7777
        )

        let antigravityClient = DaemonClientIdentity(clientKind: .antigravity, sessionId: "sess-antigravity-A", clientPID: 1001)
        let codexClient = DaemonClientIdentity(clientKind: .codex, sessionId: "sess-codex-B", clientPID: 2002)

        async let agDispatch = engine.handleRPC(DaemonRPCRequest(
            method: .dispatch,
            identity: antigravityClient,
            toolName: "dispatch",
            arguments: .object([
                "prompt": .string("Antigravity slot task"),
                "intent": .string("build"),
                "slot_mode": .string("pack"),
                "detach": .bool(true),
            ])
        ))
        async let cxDispatch = engine.handleRPC(DaemonRPCRequest(
            method: .dispatch,
            identity: codexClient,
            toolName: "dispatch",
            arguments: .object([
                "prompt": .string("Codex slot task"),
                "intent": .string("build"),
                "slot_mode": .string("pack"),
                "detach": .bool(true),
            ])
        ))
        let (agResp, cxResp) = await (agDispatch, cxDispatch)
        #expect(agResp.ok == true)
        #expect(cxResp.ok == true)
        let agJobId = try #require(agResp.toolPayload?["job_id"]?.stringValue)
        let cxJobId = try #require(cxResp.toolPayload?["job_id"]?.stringValue)
        #expect(agJobId != cxJobId)
        #expect(ledger.getRun(agJobId)?.sessionId == "sess-antigravity-A")
        #expect(ledger.getRun(cxJobId)?.sessionId == "sess-codex-B")

        _ = try ledger.mutateRun(agJobId) {
            $0.status = .needsApproval
            $0.approvalPrompt = "Antigravity confidential approval?"
            $0.approvalButtons = ["Allow", "Deny"]
        }
        try ledger.upsertRun(RunRecord(
            runId: "job-ag-bgdone",
            conversationId: "c_ag_bg",
            sessionId: "sess-antigravity-A",
            mode: .task,
            strategy: .slotPack,
            status: .done,
            deliveryState: .pendingDelivery,
            markdown: "AG private harvest"
        ))

        let cxSummaryResp = await engine.handleRPC(DaemonRPCRequest(
            method: .inspect,
            identity: codexClient,
            toolName: "inspect",
            arguments: .object(["scope": .string("summary")])
        ))
        let cxPayload = try #require(cxSummaryResp.toolPayload)
        #expect(cxPayload["execution_mode"]?.stringValue == "daemon")
        #expect(cxPayload["client_session"]?["client_kind"]?.stringValue == "codex")
        #expect(cxPayload["client_session"]?["session_id"]?.stringValue == "sess-codex-B")
        #expect(cxPayload["counts"]?["total"]?.intValue == 1)
        #expect(cxPayload["counts"]?["needs_approval"]?.intValue == 0)
        #expect(cxPayload["counts"]?["pending_delivery"]?.intValue == 0)
        #expect((cxPayload["needs_approval_tasks"]?.arrayValue ?? []).isEmpty == true)
        let cxRecentIds = (cxPayload["recent_runs"]?.arrayValue ?? []).compactMap { $0["job_id"]?.stringValue }
        #expect(cxRecentIds == [cxJobId])
        let agSlotId = try #require(ledger.getRun(agJobId)?.slotId)
        let cxSlotEntries = cxPayload["slots"]?["slots"]?.arrayValue ?? []
        let agSlotInCxView = try #require(cxSlotEntries.first(where: { $0["slot_id"]?.stringValue == agSlotId }))
        #expect(agSlotInCxView["run_id"] == .null)
        #expect(agSlotInCxView["lease_id"] == .null)

        let agSummaryResp = await engine.handleRPC(DaemonRPCRequest(
            method: .inspect,
            identity: antigravityClient,
            toolName: "inspect",
            arguments: .object(["scope": .string("summary")])
        ))
        let agPayload = try #require(agSummaryResp.toolPayload)
        #expect(agPayload["counts"]?["total"]?.intValue == 2)
        #expect(agPayload["counts"]?["needs_approval"]?.intValue == 1)
        #expect(agPayload["counts"]?["pending_delivery"]?.intValue == 1)

        let spoofDispatch = await engine.handleRPC(DaemonRPCRequest(
            method: .dispatch,
            identity: codexClient,
            toolName: "dispatch",
            arguments: .object([
                "prompt": .string("Spoof session"),
                "session_id": .string("sess-antigravity-A"),
            ])
        ))
        #expect(spoofDispatch.ok == false)
        #expect(spoofDispatch.errorCode == GDDEngine.sessionMismatchErrorCode)

        let crossCancel = await engine.handleRPC(DaemonRPCRequest(
            method: .continueTool,
            identity: codexClient,
            toolName: "continue",
            arguments: .object([
                "action": .string("cancel"),
                "job_id": .string(agJobId),
            ])
        ))
        #expect(crossCancel.ok == false)
        #expect(crossCancel.errorCode == GDDEngine.sessionMismatchErrorCode)
        #expect(ledger.getRun(agJobId)?.status == .needsApproval)

        let crossSlotRelease = await engine.handleRPC(DaemonRPCRequest(
            method: .inspect,
            identity: codexClient,
            toolName: "inspect",
            arguments: .object([
                "scope": .string("slots"),
                "slot_action": .string("release"),
                "slot": .string(agSlotId),
            ])
        ))
        #expect(crossSlotRelease.ok == false)
        #expect(crossSlotRelease.errorCode == GDDEngine.sessionMismatchErrorCode)

        // Codex `continue(harvest)` without `job_id` MUST NOT consume Antigravity's `job-ag-bgdone`!
        let cxHarvest = await engine.handleRPC(DaemonRPCRequest(
            method: .continueTool,
            identity: codexClient,
            toolName: "continue",
            arguments: .object(["action": .string("harvest")])
        ))
        #expect(cxHarvest.ok == true)
        #expect(ledger.getRun("job-ag-bgdone")?.deliveryState == .pendingDelivery)

        // Single-protocol `handleWireFrame`: serves `DaemonRPCRequest` (.ping & .stage) cleanly on `gdd.sock`.
        let pingFrame = try JSONEncoder().encode(DaemonRPCRequest(method: .ping, identity: antigravityClient))
        let (pingWireOut, pingStop) = await engine.handleWireFrame(pingFrame)
        #expect(pingStop == false)
        let decodedPing = try JSONDecoder().decode(DaemonRPCResponse.self, from: pingWireOut)
        #expect(decodedPing.ok == true)
        #expect(decodedPing.health?.activeSessionCount == 2)
        #expect(decodedPing.health?.stageStatus?.activeMode == .virtualStage)

        let stageFrame = try JSONEncoder().encode(DaemonRPCRequest(
            method: .stage,
            identity: antigravityClient,
            stageDirective: .park(respectRecallHold: false)
        ))
        let (stageWireOut, stageStop) = await engine.handleWireFrame(stageFrame)
        #expect(stageStop == false)
        let decodedStage = try JSONDecoder().decode(DaemonRPCResponse.self, from: stageWireOut)
        #expect(decodedStage.ok == true)
        #expect(decodedStage.stageOutcome?.status?.isGeminiParked == true)
    }

    @Test("DaemonClient validates 0600 socket security, auto-bootstraps on ENOENT/ECONNREFUSED <150ms, exchanges over AF_UNIX socketpair, and reconnects <1s across drainingForUpgrade")
    func daemonClientSecurityBootstrapSocketpairAndUpgradeReconnect() async throws {
        let root = try makeTempDir("gdd-v5-client")
        defer { try? FileManager.default.removeItem(at: root) }

        let missingPath = root.appendingPathComponent("missing.sock").path
        let probeReq = DaemonRPCRequest(
            method: .ping,
            identity: DaemonClientIdentity(clientKind: .cli, sessionId: "cli-sec")
        )
        let missingRes = DaemonClient.sendOverFilesystemSocket(probeReq, socketPath: missingPath, timeoutMilliseconds: 100)
        if case .failure(.socketAbsent) = missingRes {} else {
            Issue.record("Expected .socketAbsent for missing socket path, got \(missingRes)")
        }

        let fakeRegularFile = root.appendingPathComponent("not-a-socket.sock")
        try Data("x".utf8).write(to: fakeRegularFile)
        _ = Darwin.chmod(fakeRegularFile.path, 0o600)
        let nonSockRes = DaemonClient.sendOverFilesystemSocket(probeReq, socketPath: fakeRegularFile.path, timeoutMilliseconds: 100)
        if case .failure(.securityViolation) = nonSockRes {} else {
            Issue.record("Expected .securityViolation for regular file masquerading as socket, got \(nonSockRes)")
        }

        let realSockPath = root.appendingPathComponent("gdd.sock").path
        let listenFD = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        if listenFD >= 0 {
            defer {
                _ = Darwin.close(listenFD)
                _ = Darwin.unlink(realSockPath)
            }
            if var addr = UnixSocketIO.makeSockAddr(path: realSockPath) {
                let bindRC = withUnsafePointer(to: &addr) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        Darwin.bind(listenFD, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                    }
                }
                if bindRC == 0 && Darwin.listen(listenFD, 4) == 0 {
                    _ = Darwin.chmod(realSockPath, 0o644)
                    let insecureRes = DaemonClient.sendOverFilesystemSocket(probeReq, socketPath: realSockPath, timeoutMilliseconds: 100)
                    if case .failure(.securityViolation(let msg)) = insecureRes {
                        #expect(msg.contains("0600"))
                    } else {
                        Issue.record("Expected 0600 securityViolation on 0644 socket, got \(insecureRes)")
                    }
                }
            }
        }

        let driver = V5MockDriver()
        let stateDir = root.appendingPathComponent("state", isDirectory: true)
        let engine = try GDDEngine(
            driver: driver,
            ledger: try LedgerStore.persistent(stateDir: stateDir),
            stageController: MockStageController(),
            pollIntervalNanoseconds: 5_000_000,
            profileStateDir: stateDir,
            slotsRoot: root.appendingPathComponent("slots", isDirectory: true),
            daemonPID: 8888
        )

        var fds: [Int32] = [-1, -1]
        #expect(Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
        let clientFD = fds[0]
        let serverFD = fds[1]
        let serverTask = Task.detached {
            defer { _ = Darwin.close(serverFD) }
            UnixSocketIO.setNonBlocking(serverFD)
            let deadline = DispatchTime.now().uptimeNanoseconds + 2_000_000_000
            let reqSlice = DaemonClient.readLargeLineFrame(from: serverFD, deadlineNs: deadline) ?? Data()
            let (respData, _) = await engine.handleWireFrame(reqSlice)
            _ = UnixSocketIO.writeLineFrame(respData, to: serverFD, deadlineNs: deadline)
        }
        let pairExchange = DaemonClient.exchange(probeReq, overConnectedFD: clientFD, timeoutMilliseconds: 2_000)
        _ = Darwin.close(clientFD)
        await serverTask.value
        let pairResp = try pairExchange.get()
        #expect(pairResp.ok == true)
        #expect(pairResp.health?.pid == 8888)

        // Cold-start silent bootstrap (<150ms!)
        struct BootSimState {
            var bootstrapCalls = 0
            var daemonOnline = false
            var attempts = 0
        }
        let bootSim = OSAllocatedUnfairLock(initialState: BootSimState())
        let bootClient = DaemonClient(
            socketPath: missingPath,
            identity: DaemonClientIdentity(clientKind: .antigravity, sessionId: "sess-boot"),
            bootstrapIntervalNanoseconds: 10_000_000,
            bootstrapBudgetNanoseconds: 150_000_000,
            bootstrapLauncher: {
                bootSim.withLock { $0.bootstrapCalls += 1 }
                Task.detached {
                    try? await Task.sleep(nanoseconds: 20_000_000)
                    bootSim.withLock { $0.daemonOnline = true }
                }
            },
            transportOverride: { req, _ in
                let isOnline = bootSim.withLock { s -> Bool in
                    s.attempts += 1
                    return s.daemonOnline
                }
                guard isOnline else {
                    return .failure(.socketAbsent("gdd.sock not yet created"))
                }
                return .success(await engine.handleRPC(req))
            }
        )
        let bootStart = Date()
        let bootedHealth = try await bootClient.ping()
        #expect(bootedHealth.ok == true)
        #expect(Date().timeIntervalSince(bootStart) < 0.15)
        let finalBootSim = bootSim.withLock { $0 }
        #expect(finalBootSim.bootstrapCalls == 1)
        #expect(finalBootSim.attempts >= 2)

        // Upgrade drain & flash-disconnect auto-reconnect (<1.0s!)
        let reconnectAttempts = OSAllocatedUnfairLock(initialState: 0)
        let reconnectClient = DaemonClient(
            socketPath: missingPath,
            identity: DaemonClientIdentity(clientKind: .codex, sessionId: "sess-upgrade-retry"),
            bootstrapIntervalNanoseconds: 10_000_000,
            reconnectBudgetNanoseconds: 600_000_000,
            enableAutoBootstrap: false,
            transportOverride: { req, _ in
                let n = reconnectAttempts.withLock { count -> Int in
                    count += 1
                    return count
                }
                if n == 1 {
                    return .success(DaemonRPCResponse(
                        requestId: req.requestId,
                        ok: false,
                        lifecycleState: .drainingForUpgrade,
                        errorCode: GDDEngine.drainingErrorCode,
                        errorMessage: "draining"
                    ))
                }
                if n == 2 {
                    return .failure(.connectionRefused(ECONNREFUSED))
                }
                return .success(await engine.handleRPC(req))
            }
        )
        let reconnStart = Date()
        let retriedDispatch = await reconnectClient.executeTool(
            name: "dispatch",
            arguments: .object([
                "prompt": .string("Dispatch seamlessly across daemon upgrade"),
                "intent": .string("quick"),
                "detach": .bool(true),
            ])
        )
        #expect(retriedDispatch.isError == false)
        #expect(Date().timeIntervalSince(reconnStart) < 1.0)
        #expect(retriedDispatch.payload["job_id"]?.stringValue != nil)
        #expect(reconnectAttempts.withLock { $0 } == 3)
    }

    @Test("DaemonUpgradeWatcher 5s check interval detects settled inode/mtime binary changes, GDDEngine drains in-flight operations, and recovers SQLite WAL runs on startup")
    func drainingForUpgradeInFlightCompletionAndStartupWALRecovery() async throws {
        let root = try makeTempDir("gdd-v5-drain")
        defer { try? FileManager.default.removeItem(at: root) }
        let stateDir = root.appendingPathComponent("state", isDirectory: true)
        let slotsRoot = root.appendingPathComponent("slots", isDirectory: true)

        #expect(DaemonUpgradeWatcher.defaultCheckIntervalNanoseconds == 5_000_000_000)

        @Sendable func makeStat(ino: UInt64, mtimeSec: Int, size: off_t, mode: mode_t = mode_t(S_IFREG | 0o755)) -> Darwin.stat {
            var st = Darwin.stat()
            st.st_ino = ino
            st.st_mtimespec = timespec(tv_sec: mtimeSec, tv_nsec: 0)
            st.st_size = size
            st.st_mode = mode
            st.st_uid = Darwin.geteuid()
            return st
        }

        let bootStat = makeStat(ino: 101, mtimeSec: 1_000, size: 8192)
        let liveStatBox = OSAllocatedUnfairLock(initialState: bootStat)
        let clockNsBox = OSAllocatedUnfairLock<Int64>(initialState: 1_005_000_000_000)

        let watcher = DaemonUpgradeWatcher(
            execPath: "/tmp/mock-gdd-daemon-bin",
            bootFingerprint: BinaryFingerprint(stat: bootStat),
            nowEpochNs: { clockNsBox.withLock { $0 } },
            statProvider: { _ in .stat(liveStatBox.withLock { $0 }) }
        )
        #expect(watcher.probeUpgradedBinary() == nil)

        liveStatBox.withLock { $0 = makeStat(ino: 202, mtimeSec: 1_002, size: 9000, mode: mode_t(S_IFREG | 0o775)) }
        #expect(watcher.probeUpgradedBinary() == nil)

        liveStatBox.withLock { $0 = makeStat(ino: 202, mtimeSec: 1_005, size: 9000) }
        clockNsBox.withLock { $0 = 1_005_100_000_000 }
        #expect(watcher.probeUpgradedBinary() == nil)

        clockNsBox.withLock { $0 = 1_005_400_000_000 }
        #expect(watcher.probeUpgradedBinary()?.ino == 202)

        liveStatBox.withLock { $0 = bootStat }
        let driver = V5MockDriver()
        await driver.setSubmitDelay(nanoseconds: 120_000_000)
        let ledger = try LedgerStore.persistent(stateDir: stateDir)
        let ws = WorkspaceEngine(ledger: ledger, slotsRoot: slotsRoot, runsRoot: stateDir.appendingPathComponent("runs", isDirectory: true))
        let slots = try ws.initSlots(count: 2)
        await driver.setAuthorizedFolders(slots.map { AuthorizedFolderEntry(path: $0.path, name: $0.slotId) })

        let engine = try GDDEngine(
            driver: driver,
            ledger: ledger,
            workspace: ws,
            stageController: MockStageController(),
            upgradeWatcher: watcher,
            pollIntervalNanoseconds: 5_000_000,
            profileStateDir: stateDir,
            slotsRoot: slotsRoot
        )

        let idA = DaemonClientIdentity(clientKind: .antigravity, sessionId: "sess-drain-1")
        let inFlightDispatch = Task {
            await engine.handleRPC(DaemonRPCRequest(
                method: .dispatch,
                identity: idA,
                toolName: "dispatch",
                arguments: .object([
                    "prompt": .string("In-flight atomic UI submit"),
                    "intent": .string("quick"),
                    "detach": .bool(true),
                ])
            ))
        }

        for _ in 0..<40 {
            if engine.inFlightOperationCount > 0 { break }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        #expect(engine.inFlightOperationCount == 1)

        liveStatBox.withLock { $0 = makeStat(ino: 303, mtimeSec: 1_004, size: 9500) }
        let detected = engine.evaluateBinaryUpgrade()
        #expect(detected?.ino == 303)
        #expect(engine.lifecycleState == .drainingForUpgrade)

        let keeperDuringDrain = await engine.tickBackgroundKeeper()
        #expect(keeperDuringDrain.shortCircuited == true)

        let rejectedNewDispatch = await engine.handleRPC(DaemonRPCRequest(
            method: .dispatch,
            identity: idA,
            toolName: "dispatch",
            arguments: .object(["prompt": .string("New task during drain"), "detach": .bool(true)])
        ))
        #expect(rejectedNewDispatch.ok == false)
        #expect(rejectedNewDispatch.errorCode == GDDEngine.drainingErrorCode)

        let drainedCleanly = await engine.waitForInFlightDrain(timeoutNanoseconds: 2_000_000_000)
        #expect(drainedCleanly == true)
        #expect(engine.inFlightOperationCount == 0)
        let completedInFlight = await inFlightDispatch.value
        #expect(completedInFlight.ok == true)
        await driver.setSubmitDelay(nanoseconds: 0)

        // Startup SQLite WAL self-healing & continuation in a fresh `GDDEngine` generation:
        let acq = try await ws.acquireSlot(
            mode: "pack",
            runId: "job-wal-run",
            runNonce: "nonce-wal-1",
            brief: "Interrupted right before harvest",
            authorizedFolders: slots.map { AuthorizedFolderEntry(path: $0.path, name: $0.slotId) }
        )
        try "Recovered report\n".write(
            to: URL(fileURLWithPath: acq.slotPath).appendingPathComponent("outputs/REPORT.md"),
            atomically: true,
            encoding: .utf8
        )
        try #"{"schema":"gdd-slot-pack/v1","run_nonce":"nonce-wal-1","status":"done","summary":"Finished before restart","outputs":["outputs/REPORT.md"]}"#.write(
            to: URL(fileURLWithPath: acq.slotPath).appendingPathComponent("STATUS.json"),
            atomically: true,
            encoding: .utf8
        )
        try ledger.upsertRun(RunRecord(
            runId: "job-wal-run",
            conversationId: "c_wal_fin",
            sessionId: "sess-wal",
            mode: .task,
            strategy: .slotPack,
            status: .running,
            slotId: acq.slotId,
            leaseId: acq.leaseId,
            folder: acq.slotPath,
            runNonce: "nonce-wal-1"
        ))
        let qSpecJSON = String(decoding: try JSONEncoder().encode(QueuedTaskSpec(prompt: "Queued across restart", slotMode: "pack", strategy: .slotPack)), as: UTF8.self)
        try ledger.upsertRun(RunRecord(
            runId: "job-wal-queued",
            sessionId: "sess-wal",
            mode: .task,
            strategy: .slotPack,
            status: .queued,
            slotId: "claiming",
            queuedSpecJSON: qSpecJSON
        ))

        let respawnedEngine = try GDDEngine(
            driver: driver,
            ledger: ledger,
            workspace: ws,
            stageController: MockStageController(),
            pollIntervalNanoseconds: 5_000_000,
            profileStateDir: stateDir,
            slotsRoot: slotsRoot
        )
        let recoveredCount = await respawnedEngine.recoverInFlightRunsOnStartup(triggerContinuation: true)
        #expect(recoveredCount >= 2)
        #expect(ledger.getRun("job-wal-run")?.status == .done)
        #expect(ledger.getRun("job-wal-run")?.deliveryState == .pendingDelivery)
        #expect(ledger.getRun("job-wal-queued")?.status == .running)
    }

    @Test("MCPServer forwards 100% of tool calls unconditionally through DaemonClient -> GDDEngine, while HookEngine stays strictly SQLITE_OPEN_READONLY with missing -shm self-heal & zero SQLite writes")
    func unconditionalThinMCPClientAndZeroWriteReadOnlyHookWithShmHeal() async throws {
        let root = try makeTempDir("gdd-v5-thin-mcp")
        defer { try? FileManager.default.removeItem(at: root) }
        let stateDir = root.appendingPathComponent("state", isDirectory: true)
        let slotsRoot = root.appendingPathComponent("slots", isDirectory: true)

        let daemonDriver = V5MockDriver()
        let sharedLedger = try LedgerStore.persistent(stateDir: stateDir)
        let sharedWS = WorkspaceEngine(ledger: sharedLedger, slotsRoot: slotsRoot, runsRoot: stateDir.appendingPathComponent("runs", isDirectory: true))

        let daemonEngine = try GDDEngine(
            driver: daemonDriver,
            ledger: sharedLedger,
            workspace: sharedWS,
            stageController: MockStageController(),
            pollIntervalNanoseconds: 5_000_000,
            profileStateDir: stateDir,
            slotsRoot: slotsRoot
        )

        let rpcCallCount = OSAllocatedUnfairLock(initialState: 0)
        let injectedClient = DaemonClient(
            stateDir: stateDir,
            enableAutoBootstrap: false,
            transportOverride: { req, _ in
                rpcCallCount.withLock { $0 += 1 }
                return .success(await daemonEngine.handleRPC(req))
            }
        )
        let mcp = MCPServer(
            client: injectedClient,
            environmentProvider: { ["CODEX_SESSION_ID": "codex-mcp-sess-9"] }
        )

        _ = await mcp.handleLine(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"clientInfo":{"name":"codex-cli"}}}"#)
        #expect(mcp.currentClientIdentity.clientKind == .codex)
        #expect(mcp.currentClientIdentity.sessionId == "codex-mcp-sess-9")

        let dispatchLine = try #require(await mcp.handleLine(
            #"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"dispatch","arguments":{"prompt":"Thin shell ping","intent":"quick","detach":true}}}"#
        ))
        #expect(rpcCallCount.withLock { $0 } == 1)
        #expect(await daemonDriver.submitted.count == 1)
        #expect(dispatchLine.contains(#"\"delivery_state\" : \"running\""#))

        let inspectLine = try #require(await mcp.handleLine(
            #"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"inspect","arguments":{"scope":"summary"}}}"#
        ))
        #expect(rpcCallCount.withLock { $0 } == 2)
        #expect(inspectLine.contains(#"\"execution_mode\" : \"daemon\""#))

        // `gdd hook` read-only WAL verification:
        // 1. Missing DB directory -> returns nil, creates ZERO files.
        let emptyHookDir = root.appendingPathComponent("empty-hook-state", isDirectory: true)
        #expect(LedgerStore.openReadOnlyIfPresent(stateDir: emptyHookDir) == nil)
        #expect(!FileManager.default.fileExists(atPath: emptyHookDir.path))

        // 2. Existing WAL DB -> record `gdd.sqlite3` and `gdd.sqlite3-wal` size/mtime, run PreInvocation + Stop + codex-prompt hooks,
        //    and prove ZERO writes occurred on SQLite files (dedup & intents stored strictly in `hook_state.json`)!
        let dbPath = stateDir.appendingPathComponent("gdd.sqlite3").path
        let walPath = dbPath + "-wal"
        var beforeDBStat = Darwin.stat(), beforeWALStat = Darwin.stat()
        #expect(Darwin.lstat(dbPath, &beforeDBStat) == 0)
        let hadWAL = (Darwin.lstat(walPath, &beforeWALStat) == 0)

        let preIn = Data(#"{"hookEventName":"PreInvocation","conversationId":"codex-mcp-sess-9","invocationNum":0,"lastUserInput":"@g[hydrogen low] 快速测试"}"#.utf8)
        _ = HookEngine.handleEvent(eventName: "PreInvocation", stdinData: preIn, stateDir: stateDir, slotsRoot: slotsRoot)
        let stopIn = Data(#"{"hookEventName":"Stop","conversationId":"codex-mcp-sess-9","continuationActive":false}"#.utf8)
        let stopOut = HookEngine.handleEvent(eventName: "Stop", stdinData: stopIn, stateDir: stateDir, slotsRoot: slotsRoot)
        #expect(String(decoding: stopOut, as: UTF8.self).contains(#""stop""#))

        var afterDBStat = Darwin.stat(), afterWALStat = Darwin.stat()
        #expect(Darwin.lstat(dbPath, &afterDBStat) == 0)
        #expect(afterDBStat.st_mtimespec.tv_sec == beforeDBStat.st_mtimespec.tv_sec)
        #expect(afterDBStat.st_mtimespec.tv_nsec == beforeDBStat.st_mtimespec.tv_nsec)
        if hadWAL && Darwin.lstat(walPath, &afterWALStat) == 0 {
            #expect(afterWALStat.st_size == beforeWALStat.st_size)
        }
        #expect(FileManager.default.fileExists(atPath: stateDir.appendingPathComponent("hook_state.json").path))
        #expect(sharedLedger.latestActiveTurnIntent(conversationId: "codex-mcp-sess-9")?.allowDowngrade == true)

        // 3. Missing `-shm` sidecar self-heal while `-wal` exists (simulating fresh `gdd hook` process opening WAL DB missing `-shm`):
        let healDir = root.appendingPathComponent("hook-shm-heal", isDirectory: true)
        try GDDPaths.ensurePrivateDirectory(healDir)
        try FileManager.default.copyItem(atPath: dbPath, toPath: healDir.appendingPathComponent("gdd.sqlite3").path)
        if FileManager.default.fileExists(atPath: walPath) {
            try FileManager.default.copyItem(atPath: walPath, toPath: healDir.appendingPathComponent("gdd.sqlite3-wal").path)
        }
        #expect(!FileManager.default.fileExists(atPath: healDir.appendingPathComponent("gdd.sqlite3-shm").path))
        let healedRO = try #require(LedgerStore.openReadOnlyIfPresent(stateDir: healDir))
        #expect(healedRO.isReadOnly == true)
        #expect((try? healedRO.upsertRun(RunRecord(runId: "job-illegal-write"))) == nil)
        #expect(healedRO.summary(sessionId: "codex-mcp-sess-9").totalRuns == 1)
    }

    @Test("M2 Auto-Clear Sidebar Unread Blue Dot: covers all 5 hard guardrails (managed+terminal only, frontmost/approval defer & idle flush, context-menu mark-as-read & batch coalesce, 2-attempt bounded retry, and GDD_KEEP_UNREAD_DOT=1)")
    func autoClearUnreadDotAllFiveHardGuardrails() async throws {
        let root = try makeTempDir("gdd-v5-unread")
        defer { try? FileManager.default.removeItem(at: root) }
        let stateDir = root.appendingPathComponent("state", isDirectory: true)
        let slotsRoot = root.appendingPathComponent("slots", isDirectory: true)

        let driver = V5MockDriver()
        let ledger = try LedgerStore.persistent(stateDir: stateDir)
        let ws = WorkspaceEngine(ledger: ledger, slotsRoot: slotsRoot, runsRoot: stateDir.appendingPathComponent("runs", isDirectory: true))
        let envBox = OSAllocatedUnfairLock<[String: String]>(initialState: [:])
        let clockBox = OSAllocatedUnfairLock<Double>(initialState: 1_000.0)
        let uiActor = UIActor()
        let pipeline = ExecutionPipeline(
            driver: driver,
            uiActor: uiActor,
            ledger: ledger,
            workspace: ws,
            pollIntervalNanoseconds: 5_000_000,
            unreadVerifyDelayNanoseconds: 0,
            unreadReconcileIntervalSeconds: 10.0,
            environmentProvider: { envBox.withLock { $0 } },
            nowProvider: { clockBox.withLock { $0 } }
        )

        try ledger.upsertRun(RunRecord(runId: "job-u1", conversationId: "c_done_1", mode: .task, strategy: .slotPack, status: .done, deliveryState: .pendingDelivery, keepHistory: true, isTemporary: false))
        try ledger.upsertRun(RunRecord(runId: "job-u2", conversationId: "c_done_2", mode: .ask, strategy: .ask, status: .done, deliveryState: .pendingDelivery, keepHistory: true, isTemporary: false))
        try ledger.upsertRun(RunRecord(runId: "job-read", conversationId: "c_already_read", mode: .task, strategy: .slotPack, status: .done, deliveryState: .pendingDelivery, keepHistory: true, isTemporary: false))
        try ledger.upsertRun(RunRecord(runId: "job-run", conversationId: "c_running", mode: .task, strategy: .slotPack, status: .running, keepHistory: true, isTemporary: false))
        try ledger.upsertRun(RunRecord(runId: "job-tmp", conversationId: "c_temp", mode: .ask, strategy: .ask, status: .done, keepHistory: false, isTemporary: true))

        await driver.configureSidebar(descriptions: [
            "c_done_1": "“任务一报告”，准备就绪",
            "c_done_2": "\"Blind Review 2\", ready",
            "c_already_read": "“已读历史任务”",
            "c_running": "“运行中任务”，准备就绪",
            "c_temp": "“临时会话”，准备就绪",
            "c_personal": "“我的私人笔记”，准备就绪",
        ])

        // Guardrail 5: `GDD_KEEP_UNREAD_DOT=1` completely disables unread clearing!
        envBox.withLock { $0["GDD_KEEP_UNREAD_DOT"] = "1" }
        await pipeline.clearUnreadDot("c_done_1")
        #expect(await uiActor.pendingUnreadConversationIds().isEmpty)
        #expect(await driver.sidebarInteractionSnapshot().markedRead.isEmpty)
        envBox.withLock { $0.removeAll() }

        // Guardrail 1: Personal chat, running chat, and temporary chat are all strictly rejected!
        await pipeline.clearUnreadDot("c_personal")
        await pipeline.clearUnreadDot("c_running")
        await pipeline.clearUnreadDot("c_temp")
        #expect(await uiActor.pendingUnreadConversationIds().isEmpty)
        #expect(await driver.sidebarInteractionSnapshot().markedRead.isEmpty)

        // Guardrail 2 (Part A - Frontmost yield): While user has Gemini.app frontmost, `clearUnreadDot` defers into pending queue with ZERO clicks!
        await driver.setFrontmost(true)
        await pipeline.clearUnreadDot("c_done_1")
        await pipeline.clearUnreadDot("c_done_2")
        await pipeline.clearUnreadDot("c_already_read")
        #expect(await uiActor.pendingUnreadConversationIds() == ["c_done_1", "c_done_2", "c_already_read"])
        #expect(await driver.sidebarInteractionSnapshot().markedRead.isEmpty)

        // Guardrail 2 (Part B - `needs_approval` recall hold yield): Even after user leaves frontmost, an active `.needsApproval` run blocks clearing!
        await driver.setFrontmost(false)
        try ledger.upsertRun(RunRecord(runId: "job-hold-appr", conversationId: "c_appr", mode: .task, strategy: .slotPack, status: .needsApproval, keepHistory: true, isTemporary: false))
        await pipeline.flushPendingUnreadDotsIfIdle()
        #expect(await uiActor.pendingUnreadConversationIds() == ["c_done_1", "c_done_2", "c_already_read"])
        #expect(await driver.sidebarInteractionSnapshot().markedRead.isEmpty)

        // Clear approval -> Guardrail 3 coalesced batch flush marks ONLY `c_done_1` & `c_done_2` as read, skipping `c_already_read`, `c_running`, `c_temp`, `c_personal`!
        _ = try ledger.mutateRun("job-hold-appr") { $0.status = .cancelled }
        await pipeline.flushPendingUnreadDotsIfIdle()
        let snapAfterBatch = await driver.sidebarInteractionSnapshot()
        #expect(await uiActor.pendingUnreadConversationIds().isEmpty)
        #expect(snapAfterBatch.markedRead == ["c_done_1", "c_done_2"])
        #expect(snapAfterBatch.descriptions["c_done_1"] == "“任务一报告”")
        #expect(snapAfterBatch.descriptions["c_done_2"] == "\"Blind Review 2\"")
        #expect(snapAfterBatch.descriptions["c_personal"] == "“我的私人笔记”，准备就绪")

        // Guardrail 4: Context-menu mark-as-read clears active selected row in 1 call and caps stubborn unread at 2 attempts (zero infinite loop)!
        try ledger.upsertRun(RunRecord(runId: "job-sticky", conversationId: "c_sticky_sel", mode: .task, strategy: .slotPack, status: .done, deliveryState: .pendingDelivery, keepHistory: true, isTemporary: false))
        try ledger.upsertRun(RunRecord(runId: "job-stubborn", conversationId: "c_stubborn", mode: .task, strategy: .slotPack, status: .done, deliveryState: .pendingDelivery, keepHistory: true, isTemporary: false))
        await driver.configureSidebar(
            descriptions: [
                "c_sticky_sel": "“当前已选中会话”，准备就绪",
                "c_stubborn": "“异常固执蓝点”，准备就绪",
            ],
            stubbornUnread: ["c_stubborn"]
        )
        await pipeline.clearUnreadDot("c_sticky_sel")
        await pipeline.clearUnreadDot("c_stubborn")
        clockBox.withLock { $0 += 15.0 }
        await pipeline.flushPendingUnreadDotsIfIdle()
        clockBox.withLock { $0 += 15.0 }
        await pipeline.flushPendingUnreadDotsIfIdle()
        let snapFallback = await driver.sidebarInteractionSnapshot()
        #expect(snapFallback.markedRead == ["c_sticky_sel", "c_stubborn", "c_stubborn"])
        #expect(snapFallback.descriptions["c_sticky_sel"] == "“当前已选中会话”")
    }

    @Test("Periodic Unread Reconcile: catches delayed streaming blue dots, self-heals after restart, clears cancelled/failed without deleting Ask, resets 2-attempt cap on new turn, and skips idle AX under KEEP_UNREAD+AUTO_DELETE")
    func periodicUnreadReconcileDelayedDotRestartCancelledAndIdleZeroAX() async throws {
        let root = try makeTempDir("gdd-v5-reconcile")
        defer { try? FileManager.default.removeItem(at: root) }
        let stateDir = root.appendingPathComponent("state", isDirectory: true)
        let slotsRoot = root.appendingPathComponent("slots", isDirectory: true)

        let driver = V5MockDriver()
        let ledger = try LedgerStore.persistent(stateDir: stateDir)
        let ws = WorkspaceEngine(ledger: ledger, slotsRoot: slotsRoot, runsRoot: stateDir.appendingPathComponent("runs", isDirectory: true))
        let envBox = OSAllocatedUnfairLock<[String: String]>(initialState: [:])
        let clockBox = OSAllocatedUnfairLock<Double>(initialState: 2_000.0)
        let pipeline = ExecutionPipeline(
            driver: driver,
            ledger: ledger,
            workspace: ws,
            pollIntervalNanoseconds: 5_000_000,
            unreadVerifyDelayNanoseconds: 0,
            unreadReconcileIntervalSeconds: 10.0,
            environmentProvider: { envBox.withLock { $0 } },
            nowProvider: { clockBox.withLock { $0 } }
        )

        // 1. Delayed blue dot (STATUS.json wrote before Gemini finished streaming): initial flush sees NO suffix,
        //    throttled tick (+5s) skips AX, and 10s reconcile tick catches & clears it!
        try ledger.upsertRun(RunRecord(runId: "job-delayed", conversationId: "c_delayed", mode: .task, strategy: .slotPack, status: .done, deliveryState: .pendingDelivery, keepHistory: true, isTemporary: false))
        await driver.configureSidebar(descriptions: ["c_delayed": "“仍在收尾的槽位任务”"])
        await pipeline.schedulePostCompletionSidebarCleanup(for: ledger.getRun("job-delayed")!, synchronousForTesting: true)
        #expect(await driver.sidebarInteractionSnapshot().markedRead.isEmpty)

        // Gemini finishes streaming 3s later and paints the blue dot; tick at +5s is throttled (zero extra listUnread).
        await driver.setSidebarDescription("“仍在收尾的槽位任务”，准备就绪", for: "c_delayed")
        clockBox.withLock { $0 += 5.0 }
        await pipeline.flushPendingUnreadDotsIfIdle()
        #expect(await driver.sidebarInteractionSnapshot().markedRead.isEmpty)

        // Tick at +10s reconciles and clears the delayed blue dot cleanly!
        clockBox.withLock { $0 += 5.0 }
        await pipeline.flushPendingUnreadDotsIfIdle()
        let afterDelaySnap = await driver.sidebarInteractionSnapshot()
        #expect(afterDelaySnap.markedRead == ["c_delayed"])
        #expect(afterDelaySnap.descriptions["c_delayed"] == "“仍在收尾的槽位任务”")

        // 2. Daemon restart (brand new UIActor with empty RAM queue) + cancelled Ask conversation:
        //    even with GDD_AUTO_DELETE_MANAGED_ASK=1, cancelled Ask clears blue dot ONLY and is NEVER deleted!
        envBox.withLock { $0["GDD_AUTO_DELETE_MANAGED_ASK"] = "1" }
        try ledger.upsertRun(RunRecord(runId: "job-cancel-ask", conversationId: "c_cancel_ask", mode: .ask, strategy: .ask, status: .cancelled, keepHistory: true, isTemporary: false))
        await driver.configureSidebar(descriptions: [
            "c_cancel_ask": "“中途取消的问答”，准备就绪",
            "c_personal_untouched": "“个人聊天”，准备就绪",
        ])
        let restartedPipeline = ExecutionPipeline(
            driver: driver,
            uiActor: UIActor(),
            ledger: ledger,
            workspace: ws,
            pollIntervalNanoseconds: 5_000_000,
            unreadVerifyDelayNanoseconds: 0,
            unreadReconcileIntervalSeconds: 10.0,
            environmentProvider: { envBox.withLock { $0 } },
            nowProvider: { clockBox.withLock { $0 } }
        )
        await restartedPipeline.flushPendingUnreadDotsIfIdle()
        let restartSnap = await driver.sidebarInteractionSnapshot()
        #expect(restartSnap.deleted.isEmpty)
        #expect(restartSnap.markedRead == ["c_cancel_ask"])
        #expect(restartSnap.descriptions["c_cancel_ask"] == "“中途取消的问答”")
        #expect(restartSnap.descriptions["c_personal_untouched"] == "“个人聊天”，准备就绪")

        // 3. Stubborn 2-attempt cap resets automatically when a new turn updates `updatedAt`:
        envBox.withLock { $0.removeAll() }
        try ledger.upsertRun(RunRecord(runId: "job-reset", conversationId: "c_reset_cap", mode: .ask, strategy: .ask, status: .done, deliveryState: .delivered, keepHistory: true, isTemporary: false, updatedAt: 2_010.0))
        await driver.configureSidebar(descriptions: ["c_reset_cap": "“可恢复对话”，准备就绪"], stubbornUnread: ["c_reset_cap"])
        clockBox.withLock { $0 += 15.0 }
        await restartedPipeline.flushPendingUnreadDotsIfIdle()
        clockBox.withLock { $0 += 15.0 }
        await restartedPipeline.flushPendingUnreadDotsIfIdle()
        clockBox.withLock { $0 += 15.0 }
        await restartedPipeline.flushPendingUnreadDotsIfIdle()
        #expect(await driver.sidebarInteractionSnapshot().markedRead == ["c_reset_cap", "c_reset_cap"])

        // New turn completes (updatedAt advances) and menu now succeeds -> cap resets and dot clears!
        _ = try ledger.mutateRun("job-reset") { $0.markdown = "Turn 2" }
        await driver.configureSidebar(descriptions: ["c_reset_cap": "“可恢复对话”，准备就绪"], stubbornUnread: [])
        clockBox.withLock { $0 += 15.0 }
        await restartedPipeline.flushPendingUnreadDotsIfIdle()
        #expect(await driver.sidebarInteractionSnapshot().markedRead == ["c_reset_cap"])
        #expect(await driver.sidebarInteractionSnapshot().descriptions["c_reset_cap"] == "“可恢复对话”")

        // 3B. [Blind-Review P2-1] User manually resumes that historical gdd conversation in Gemini.app
        //     (ledger updatedAt unchanged) -> periodic 10s reconcile MUST NOT clear their manual blue dot!
        await driver.configureSidebar(descriptions: ["c_reset_cap": "“用户手动续聊”，准备就绪"])
        clockBox.withLock { $0 += 15.0 }
        await restartedPipeline.flushPendingUnreadDotsIfIdle()
        #expect(await driver.sidebarInteractionSnapshot().markedRead.isEmpty)
        #expect(await driver.sidebarInteractionSnapshot().descriptions["c_reset_cap"] == "“用户手动续聊”，准备就绪")

        // 4. Combo (GDD_KEEP_UNREAD_DOT=1, GDD_AUTO_DELETE_MANAGED_ASK=1) with empty queue performs ZERO idle AX probes!
        envBox.withLock {
            $0["GDD_KEEP_UNREAD_DOT"] = "1"
            $0["GDD_AUTO_DELETE_MANAGED_ASK"] = "1"
        }
        await driver.configureSidebar(descriptions: ["c_reset_cap": "“保留蓝点”，准备就绪"])
        clockBox.withLock { $0 += 30.0 }
        await restartedPipeline.flushPendingUnreadDotsIfIdle()
        let zeroAXSnap = await driver.sidebarInteractionSnapshot()
        #expect(zeroAXSnap.shouldDeferCalls == 0)
        #expect(zeroAXSnap.listUnreadCalls == 0)
        #expect(zeroAXSnap.markedRead.isEmpty)
    }

    @Test("V5.1 Unified Persistent Ask/Task & Optional GDD_AUTO_DELETE_MANAGED_ASK=1: all Ask/Task runs generate persistent sidebar conversations, unread-dot clears cleanly, and optional managed Ask auto-deletion works")
    func antiCrossTalkPersistentAskEnforcementAndOptionalManagedAskAutoDelete() async throws {
        let root = try makeTempDir("gdd-v5-antixtalk-ask")
        defer { try? FileManager.default.removeItem(at: root) }
        let stateDir = root.appendingPathComponent("state", isDirectory: true)
        let slotsRoot = root.appendingPathComponent("slots", isDirectory: true)

        // 1. V5.1 RouteCompiler deterministic rules: solo Ask, Task, and footer formatting are all persistent (no temporary chat).
        let soloPlan = try RouteCompiler.compile(prompt: "Quick solo question", requestedIntent: .quick)
        #expect(soloPlan.tracks.count == 1)
        #expect(soloPlan.tracks[0].strategy == .ask)
        #expect(soloPlan.tracks[0].mode == .ask)
        #expect(Presets.formatFooter(model: "carbon", level: "medium", elapsedSeconds: 2.3, mode: .ask).hasSuffix("· ask"))
        #expect(Presets.formatFooter(model: "carbon", level: nil, elapsedSeconds: 5.0, mode: .task).hasSuffix("· task"))

        // 2. End-to-end ExecutionPipeline enforcement + `GDD_AUTO_DELETE_MANAGED_ASK=1` optional cleanup hook:
        let driver = V5MockDriver()
        let ledger = try LedgerStore.persistent(stateDir: stateDir)
        let ws = WorkspaceEngine(ledger: ledger, slotsRoot: slotsRoot, runsRoot: stateDir.appendingPathComponent("runs", isDirectory: true))
        let slots = try ws.initSlots(count: 1)
        await driver.setAuthorizedFolders(slots.map { AuthorizedFolderEntry(path: $0.path, name: $0.slotId) })

        let envBox = OSAllocatedUnfairLock<[String: String]>(initialState: [:])
        let pipeline = ExecutionPipeline(
            driver: driver,
            ledger: ledger,
            workspace: ws,
            pollIntervalNanoseconds: 5_000_000,
            unreadVerifyDelayNanoseconds: 0,
            environmentProvider: { envBox.withLock { $0 } }
        )

        // Even a solo Ask with ZERO active runs launches as a persistent non-temporary sidebar conversation!
        let (launchedSolo, _) = try await pipeline.launchPlan(
            tracks: [CompiledTrack(roleLabel: nil, prompt: "Solo Persistent Ask", strategy: .ask, mode: .ask, model: "carbon", level: "medium", attachDiff: false, downgradeBlocked: false)],
            detach: true
        )
        let persistentAskRun = try #require(launchedSolo.first)
        #expect(persistentAskRun.keepHistory == true)
        #expect(persistentAskRun.isTemporary == false)
        #expect(persistentAskRun.conversationId.hasPrefix("c_"))

        // Also verify ToolExecutor ignores any legacy `keep_history: false` argument and emits no `temporary_chat` field!
        let executor = try ToolExecutor(
            driver: driver,
            ledger: ledger,
            workspace: ws,
            pollIntervalNanoseconds: 5_000_000,
            unreadVerifyDelayNanoseconds: 0,
            profileStateDir: stateDir,
            slotsRoot: slotsRoot,
            environmentProvider: { envBox.withLock { $0 } }
        )
        let toolRes = await executor.execute(
            name: "dispatch",
            arguments: .object([
                "prompt": .string("Legacy keep_history=false caller"),
                "intent": .string("quick"),
                "keep_history": .bool(false),
                "detach": .bool(true),
            ])
        )
        #expect(toolRes.isError == false)
        #expect(toolRes.payload["temporary_chat"] == nil)
        let toolConvId = try #require(toolRes.payload["conversation_id"]?.stringValue)
        #expect(toolConvId.hasPrefix("c_"))
        let toolRunId = try #require(toolRes.payload["job_id"]?.stringValue)
        let toolRun = try #require(ledger.getRun(toolRunId))
        #expect(toolRun.isTemporary == false)
        #expect(toolRun.keepHistory == true)

        // Default (`GDD_AUTO_DELETE_MANAGED_ASK` unset): completing managed Ask clears unread dot and NEVER deletes history!
        await driver.configureSidebar(descriptions: [persistentAskRun.conversationId: "“持久化问答”，准备就绪"])
        await driver.setTurnState(.done(markdown: "Safe persistent answer", steps: []), for: persistentAskRun.conversationId)
        _ = try await pipeline.awaitRuns(runIds: [persistentAskRun.runId], waitMode: "all", waitSeconds: 15)
        try await Task.sleep(nanoseconds: 25_000_000)
        await pipeline.flushPendingUnreadDotsIfIdle()
        let snapDefault = await driver.sidebarInteractionSnapshot()
        #expect(snapDefault.deleted.isEmpty)
        #expect(snapDefault.descriptions[persistentAskRun.conversationId] == "“持久化问答”")

        // Optional `GDD_AUTO_DELETE_MANAGED_ASK=1`: completing managed Ask deletes the managed Ask row (while NEVER deleting slot Task conversations!).
        envBox.withLock { $0["GDD_AUTO_DELETE_MANAGED_ASK"] = "1" }
        let (launchedAutoDel, _) = try await pipeline.launchPlan(
            tracks: [CompiledTrack(roleLabel: nil, prompt: "Auto-clean Ask", strategy: .ask, mode: .ask, model: "carbon", level: "medium", attachDiff: false, downgradeBlocked: false)],
            detach: true
        )
        let autoDelAsk = try #require(launchedAutoDel.first)
        await driver.configureSidebar(descriptions: [autoDelAsk.conversationId: "“待自动清理问答”，准备就绪"])
        let completedAutoDel = try #require(try ledger.mutateRun(autoDelAsk.runId) {
            $0.status = .done
            $0.deliveryState = .pendingDelivery
            $0.markdown = "Done"
        })
        await pipeline.schedulePostCompletionSidebarCleanup(for: completedAutoDel, synchronousForTesting: true)
        #expect(await driver.sidebarInteractionSnapshot().deleted == [autoDelAsk.conversationId])

        // Legacy temporary records decoded from older SQLite ledgers fail closed on followup (refusing blind write).
        try ledger.upsertRun(RunRecord(runId: "job-legacy-temp", conversationId: "ephemeral-old-uuid", mode: .ask, strategy: .ask, status: .done, keepHistory: false, isTemporary: true))
        var blockedLegacyFollowup = false
        do {
            _ = try await pipeline.followup(runId: "job-legacy-temp", conversationId: nil, prompt: "hi", approveButton: nil)
        } catch DriverError.conversationNotFound {
            blockedLegacyFollowup = true
        }
        #expect(blockedLegacyFollowup == true)

        // [V5.1 Blind-Review P1-4] Background sidebar cleanup MUST defer and requeue when user manually opened
        // a Temporary Chat or left an unsent draft (`shouldDeferBackgroundSidebarCleanup() == true`), then flush cleanly once cleared.
        envBox.withLock { $0.removeAll() }
        try ledger.upsertRun(RunRecord(runId: "job-defer-1", conversationId: "c_defer_1", mode: .ask, strategy: .ask, status: .done, deliveryState: .pendingDelivery, keepHistory: true, isTemporary: false))
        await driver.configureSidebar(descriptions: ["c_defer_1": "“延迟清理”，准备就绪"])
        await driver.setDeferCleanup(true)
        await pipeline.clearUnreadDot("c_defer_1")
        #expect(await driver.sidebarInteractionSnapshot().markedRead.isEmpty)
        #expect(await driver.sidebarInteractionSnapshot().descriptions["c_defer_1"] == "“延迟清理”，准备就绪")
        await driver.setDeferCleanup(false)
        await pipeline.flushPendingUnreadDotsIfIdle()
        #expect(await driver.sidebarInteractionSnapshot().markedRead == ["c_defer_1"])
        #expect(await driver.sidebarInteractionSnapshot().descriptions["c_defer_1"] == "“延迟清理”")

        // [V5.1 Blind-Review P2-3] When `GDD_AUTO_DELETE_MANAGED_ASK=1` and menu delete fails (without yielding),
        // fallback clears unread dot cleanly when `GDD_KEEP_UNREAD_DOT` is unset!
        envBox.withLock { $0["GDD_AUTO_DELETE_MANAGED_ASK"] = "1" }
        try ledger.upsertRun(RunRecord(runId: "job-del-fb", conversationId: "c_del_fb", mode: .ask, strategy: .ask, status: .done, deliveryState: .pendingDelivery, keepHistory: true, isTemporary: false))
        await driver.configureSidebar(descriptions: ["c_del_fb": "“删菜单失败降级”，准备就绪"])
        await driver.setFailDeleteConvIds(["c_del_fb"])
        await pipeline.schedulePostCompletionSidebarCleanup(for: ledger.getRun("job-del-fb")!, synchronousForTesting: true)
        #expect(await driver.sidebarInteractionSnapshot().deleted.isEmpty)
        #expect(await driver.sidebarInteractionSnapshot().markedRead == ["c_del_fb"])
        #expect(await driver.sidebarInteractionSnapshot().descriptions["c_del_fb"] == "“删菜单失败降级”")
        await driver.setFailDeleteConvIds([])
        envBox.withLock { $0.removeAll() }

        // [V5.1 Blind-Review P1-5] Followup resolving `pending-*` -> `c_real` MUST persist `conversationId` back
        // to SQLite ledger and bind it onto the active slot lease so subsequent polling never hits bind timeout!
        let (pendSlotLaunched, _) = try await pipeline.launchPlan(
            tracks: [CompiledTrack(roleLabel: "Slot Pending Followup", prompt: "Slot task", strategy: .slotPack, mode: .task, model: "carbon", level: nil, attachDiff: false, downgradeBlocked: false)],
            detach: true
        )
        let pendSlotRun = try #require(pendSlotLaunched.first)
        _ = try ledger.mutateRun(pendSlotRun.runId) {
            $0.conversationId = "pending-followup-slow"
            $0.status = .needsApproval
        }
        await driver.setPendingFollowupResolution(from: "pending-followup-slow", to: "c_migrated_slot_99")
        let resumedPending = try await pipeline.followup(
            runId: pendSlotRun.runId,
            conversationId: nil,
            prompt: nil,
            approveButton: "Allow",
            noWait: true
        )
        #expect(resumedPending.conversationId == "c_migrated_slot_99")
        #expect(ledger.getRun(pendSlotRun.runId)?.conversationId == "c_migrated_slot_99")
        #expect(ws.slotStatus().first(where: { $0.slotId == pendSlotRun.slotId })?.convId == "c_migrated_slot_99")
        _ = try await pipeline.cancelRunAndDrain(pendSlotRun.runId)

        // [V5.1 Blind-Review P2-2 & R2 Carbon P1-1] Scoped `continue(action: "reply")` without explicit `job_id`
        // skips legacy temporary rows, reopens completed persistent Ask into `.running` (clearing stale markdown/steps/savedTo),
        // blocks premature unread-dot/auto-delete while Turn 2 runs, and synchronous reply returns Turn 2's fresh answer & rewrites outputFile!
        let turnOutPath = root.appendingPathComponent("turn-reply.md").path
        let nowSec = Date().timeIntervalSince1970
        try ledger.upsertRun(RunRecord(runId: "job-sess-persist", conversationId: "c_sess_persist", sessionId: "sess-implicit-reply", mode: .ask, strategy: .ask, status: .done, deliveryState: .delivered, keepHistory: true, isTemporary: false, outputFile: turnOutPath, savedTo: turnOutPath, markdown: "Turn 1 stale answer", steps: ["Step 1"], createdAt: nowSec - 20, updatedAt: nowSec - 20))
        try ledger.upsertRun(RunRecord(runId: "job-sess-legacy-tmp", conversationId: "ephemeral-stale-top", sessionId: "sess-implicit-reply", mode: .ask, strategy: .ask, status: .done, deliveryState: .delivered, keepHistory: false, isTemporary: true, createdAt: nowSec - 5, updatedAt: nowSec - 5))
        let implicitReply = await executor.execute(
            name: "continue",
            arguments: .object(["action": .string("reply"), "prompt": .string("follow up"), "detach": .bool(true)]),
            boundIdentity: DaemonClientIdentity(clientKind: .codex, sessionId: "sess-implicit-reply")
        )
        #expect(implicitReply.isError == false)
        #expect(implicitReply.payload["conversation_id"]?.stringValue == "c_sess_persist")
        #expect(implicitReply.payload["status"]?.stringValue == "running")
        #expect(implicitReply.payload["delivery_state"]?.stringValue == "running")
        let midTurnRec = try #require(ledger.getRun("job-sess-persist"))
        #expect(midTurnRec.status == .running)
        #expect(midTurnRec.markdown == nil)
        #expect(midTurnRec.steps.isEmpty)
        #expect(midTurnRec.savedTo == nil)
        #expect(ledger.isManagedCompletedConversation("c_sess_persist") == false)
        #expect(ledger.isManagedAutoDeletableAskConversation("c_sess_persist") == false)

        // Complete Turn 2 via wait, then run a synchronous Turn 3 follow-up on the `.done` Ask and verify fresh answer & rewritten outputFile!
        await driver.setTurnState(.done(markdown: "Turn 2 fresh answer", steps: ["Step 2"]), for: "c_sess_persist")
        let waitedTurn2 = try #require(try await pipeline.awaitRuns(runIds: ["job-sess-persist"], waitSeconds: 15).runs.first)
        #expect(waitedTurn2.status == .done)
        #expect(waitedTurn2.markdown == "Turn 2 fresh answer")
        let expectedSavedPath = try Security.validateOutputPath(turnOutPath)
        #expect(waitedTurn2.savedTo == expectedSavedPath)
        #expect((try? String(contentsOfFile: turnOutPath, encoding: .utf8)) == "Turn 2 fresh answer")

        await driver.setTurnState(.done(markdown: "Turn 3 fresh answer", steps: ["Step 3"]), for: "c_sess_persist")
        let syncTurn3 = try await pipeline.followup(runId: "job-sess-persist", conversationId: nil, prompt: "Turn 3 question", approveButton: nil, noWait: false)
        #expect(syncTurn3.status == .done)
        #expect(syncTurn3.markdown == "Turn 3 fresh answer")
        #expect((try? String(contentsOfFile: turnOutPath, encoding: .utf8)) == "Turn 3 fresh answer")

        // Calling UI `approve` on a `.done` run fails fast instead of searching UI!
        var rejectedInvalidApprove = false
        do {
            _ = try await pipeline.followup(runId: "job-sess-persist", conversationId: nil, prompt: nil, approveButton: "Allow", noWait: true)
        } catch SecurityError.invalidPath {
            rejectedInvalidApprove = true
        }
        #expect(rejectedInvalidApprove == true)

        // [V5.1 R3 Carbon P2-1] If Turn 1 naturally hits `.done` while Turn 2 `reply` is submitting, Turn 2
        // MUST still reopen the ledger row to `.running` instead of stranding stale Turn-1 `.done`!
        try ledger.upsertRun(RunRecord(runId: "job-r3-natural-done", conversationId: "c_r3_nat", mode: .ask, strategy: .ask, status: .running, deliveryState: .running, keepHistory: true, isTemporary: false))
        await driver.setOnBeforeSubmit { _ in
            _ = try? ledger.mutateRun("job-r3-natural-done") {
                $0.status = .done
                $0.deliveryState = .pendingDelivery
                $0.markdown = "Turn 1 finished right before submit"
            }
        }
        let reopenedNatural = try await pipeline.followup(runId: "job-r3-natural-done", conversationId: nil, prompt: "Turn 2 follow-up", approveButton: nil, noWait: true)
        await driver.setOnBeforeSubmit(nil)
        #expect(reopenedNatural.status == .running)
        #expect(reopenedNatural.markdown == nil)
        #expect(ledger.getRun("job-r3-natural-done")?.status == .running)

        // [V5.1 R3 Carbon P2-1] If a run is concurrently cancelled while `followup` waits on `uiActor.withSerialUI`,
        // `followup` aborts with `CancellationError` BEFORE calling `driver.submit`!
        try ledger.upsertRun(RunRecord(runId: "job-r3-cancel-wait", conversationId: "c_r3_cancel", mode: .ask, strategy: .ask, status: .running, deliveryState: .running, keepHistory: true, isTemporary: false))
        await driver.setSubmitDelay(nanoseconds: 180_000_000)
        let blockerTask = Task {
            try await pipeline.launchPlan(
                tracks: [CompiledTrack(roleLabel: "UI Blocker", prompt: "Hold serial UI", strategy: .ask, mode: .ask, model: "carbon", level: "medium", attachDiff: false, downgradeBlocked: false)],
                detach: true
            )
        }
        try await Task.sleep(nanoseconds: 30_000_000)
        let submitCountBeforeCancel = await driver.submitted.count
        let followupCancelTask = Task {
            try await pipeline.followup(runId: "job-r3-cancel-wait", conversationId: nil, prompt: "Should abort", approveButton: nil, noWait: true)
        }
        try await Task.sleep(nanoseconds: 25_000_000)
        _ = try pipeline.cancelRun("job-r3-cancel-wait")
        _ = try await blockerTask.value
        await driver.setSubmitDelay(nanoseconds: 0)
        var followupAbortedByCancel = false
        do {
            _ = try await followupCancelTask.value
        } catch is CancellationError {
            followupAbortedByCancel = true
        }
        #expect(followupAbortedByCancel == true)
        #expect(ledger.getRun("job-r3-cancel-wait")?.status == .cancelled)
        let submittedAfterCancel = await driver.submitted
        #expect(submittedAfterCancel.dropFirst(submitCountBeforeCancel).contains(where: { $0.conversation?.id == "c_r3_cancel" }) == false)

        // [V5.1 R3 Neon P2-1] `resumeRun` queued branch resets stale `ignoredDomDoneCount` back to 0!
        let snapDir = root.appendingPathComponent("resume-snap", isDirectory: true)
        try FileManager.default.createDirectory(at: snapDir, withIntermediateDirectories: true)
        try "# Partial".write(to: snapDir.appendingPathComponent("BRIEF.md"), atomically: true, encoding: .utf8)
        let (busySlotRuns, _) = try await pipeline.launchPlan(
            tracks: [
                CompiledTrack(roleLabel: "Busy 1", prompt: "Hold slot 1", strategy: .slotPack, mode: .task, model: "carbon", level: nil, attachDiff: false, downgradeBlocked: false),
                CompiledTrack(roleLabel: "Busy 2", prompt: "Hold slot 2", strategy: .slotPack, mode: .task, model: "carbon", level: nil, attachDiff: false, downgradeBlocked: false),
            ],
            detach: true
        )
        try ledger.upsertRun(RunRecord(runId: "job-r3-resume-q", conversationId: "c_old_fail", mode: .task, strategy: .slotPack, status: .failed, deliveryState: .delivered, keepHistory: true, isTemporary: false, partialSnapshotPath: snapDir.path, ignoredDomDoneCount: 4))
        let queuedResume = try await pipeline.resumeRun(runId: "job-r3-resume-q", noWait: true)
        #expect(queuedResume.status == .queued)
        #expect(queuedResume.ignoredDomDoneCount == 0)
        for busy in busySlotRuns { _ = try? await pipeline.cancelRunAndDrain(busy.runId) }
        _ = try? pipeline.cancelRun("job-r3-resume-q")
    }

    @Test("Anti-cross-conversation false completion: interleaved Ask / mismatched run_nonce / pending conv_id / 0-change slot_git NEVER falsely completes or releases slot")
    func antiCrossConversationFalseCompletionStateMachine() async throws {
        let root = try makeTempDir("gdd-v5-antixtalk")
        defer { try? FileManager.default.removeItem(at: root) }
        let stateDir = root.appendingPathComponent("state", isDirectory: true)
        let slotsRoot = root.appendingPathComponent("slots", isDirectory: true)
        let sourceRepo = root.appendingPathComponent("repo", isDirectory: true)
        try await initSampleGitRepo(at: sourceRepo)

        let expectedNonce = "714364b7-7440-4dc3-9522-3b17300905a5"
        let oldConversationMarkdown = """
        已完成历史任务，写入了校验令牌 `run_nonce`: `0f08d3e7-1723-4ecb-94ab-a28d7a90fdfe` 的 `STATUS.json`。
        """
        #expect(ExecutionPipeline.containsMismatchedRunNonce(in: oldConversationMarkdown, expectedNonce: expectedNonce) == true)
        #expect(ExecutionPipeline.containsMismatchedRunNonce(in: "已完成当前任务 `run_nonce`: `\(expectedNonce)`", expectedNonce: expectedNonce) == false)
        #expect(ExecutionPipeline.containsMismatchedRunNonce(in: "普通临时问答回复，不含任何令牌字样", expectedNonce: expectedNonce) == false)

        let driver = V5MockDriver()
        let ledger = try LedgerStore.persistent(stateDir: stateDir)
        let ws = WorkspaceEngine(ledger: ledger, slotsRoot: slotsRoot, runsRoot: stateDir.appendingPathComponent("runs", isDirectory: true))
        let slots = try ws.initSlots(count: 2)
        let authSlots = slots.map { AuthorizedFolderEntry(path: $0.path, name: $0.slotId) }
        await driver.setAuthorizedFolders(authSlots)

        let pipeline = ExecutionPipeline(
            driver: driver,
            ledger: ledger,
            workspace: ws,
            pollIntervalNanoseconds: 5_000_000,
            deadlineOverrideSeconds: 0.45
        )

        let (launched, _) = try await pipeline.launchPlan(
            tracks: [
                CompiledTrack(
                    roleLabel: "Slot Git Build",
                    prompt: "Implement V5 M2 engine",
                    strategy: .slotGit,
                    mode: .task,
                    model: "carbon",
                    level: nil,
                    attachDiff: false,
                    sourceRepo: sourceRepo.path,
                    downgradeBlocked: false
                )
            ],
            detach: true,
            authorizedFolders: authSlots
        )
        let slotRun = try #require(launched.first)
        let slotFolder = try #require(slotRun.folder)
        let confirmedConvId = slotRun.conversationId

        await driver.setTurnState(.done(markdown: "Here is the quick Ask answer you requested!", steps: []), for: confirmedConvId)
        let pollAsk = try await pipeline.awaitRuns(runIds: [slotRun.runId], waitMode: "all", waitSeconds: 15)
        let afterAskPoll = try #require(pollAsk.runs.first)
        #expect(afterAskPoll.status == .running)
        #expect(afterAskPoll.deliveryState == .running)
        #expect(afterAskPoll.note == "ignored_dom_done_without_status_beacon")
        #expect(ws.slotStatus().first(where: { $0.slotId == slotRun.slotId })?.status == "leased")

        try "Stage 1 partial checkpoint\n".write(
            to: URL(fileURLWithPath: slotFolder).appendingPathComponent("outputs/PARTIAL.md"),
            atomically: true,
            encoding: .utf8
        )
        await driver.setTurnState(.done(markdown: oldConversationMarkdown, steps: []), for: confirmedConvId)
        let pollMismatchedNonce = try await pipeline.awaitRuns(runIds: [slotRun.runId], waitMode: "all", waitSeconds: 15)
        let afterMismatchPoll = try #require(pollMismatchedNonce.runs.first)
        #expect(afterMismatchPoll.status == .running)
        #expect(afterMismatchPoll.deliveryState == .running)
        #expect(afterMismatchPoll.note == "ignored_cross_conversation_mismatched_run_nonce")
        #expect(ws.slotStatus().first(where: { $0.slotId == slotRun.slotId })?.status == "leased")

        _ = try ledger.mutateRun(slotRun.runId) { $0.conversationId = "pending-unconfirmed-sidebar" }
        await driver.setTurnState(.done(markdown: "Unrelated Ask reply with no nonce", steps: []), for: "pending-unconfirmed-sidebar")
        let pollPending = try await pipeline.awaitRuns(runIds: [slotRun.runId], waitMode: "all", waitSeconds: 15)
        #expect(pollPending.runs.first?.status == .running)
        #expect(ws.slotStatus().first(where: { $0.slotId == slotRun.slotId })?.status == "leased")
        _ = try ledger.mutateRun(slotRun.runId) { $0.conversationId = confirmedConvId }

        let validBeacon = """
        {
          "schema": "gdd-slot-pack/v1",
          "run_nonce": "\(slotRun.runNonce)",
          "status": "done",
          "summary": "Completed M2 cleanly",
          "outputs": ["outputs/PARTIAL.md"]
        }
        """
        try validBeacon.write(
            to: URL(fileURLWithPath: slotFolder).appendingPathComponent("STATUS.json"),
            atomically: true,
            encoding: .utf8
        )
        let pollValid = try await pipeline.awaitRuns(runIds: [slotRun.runId], waitMode: "all", waitSeconds: 15)
        let finished = try #require(pollValid.runs.first)
        #expect(finished.status == .done)
        #expect(finished.deliveryState == .delivered)
        #expect(ws.slotStatus().first(where: { $0.slotId == slotRun.slotId })?.status == "idle")
    }

    @Test("M2 Dual-Model Blind-Review P0/P1 Regressions: HookStateStore flock, V4->V5 delivery_state migration backfill, active-run delete guard, wait_seconds overflow clamp, drainingForUpgrade reject, strict unread suffix & cancellable UIActor")
    func m2BlindReviewCoreP0P1Regressions() async throws {
        let root = try makeTempDir("gdd-m2-p0p1")
        defer { try? FileManager.default.removeItem(at: root) }
        let stateDir = root.appendingPathComponent("state", isDirectory: true)
        let slotsRoot = root.appendingPathComponent("slots", isDirectory: true)
        try GDDPaths.ensurePrivateDirectory(stateDir)

        // 1. [Neon P0-1] Concurrent `HookStateStore.mutate` protected by cross-process `flock` preserves all updates:
        await withTaskGroup(of: Void.self) { group in
            for i in 0..<12 {
                group.addTask {
                    HookStateStore.mutate(stateDir: stateDir) { st in
                        st.stickySessions["sess-\(i)"] = SessionStickyRecord(
                            conversationId: "sess-\(i)",
                            stickyActive: true,
                            lastStopDigest: "stop-\(i)",
                            updatedAt: Date().timeIntervalSince1970
                        )
                    }
                }
            }
        }
        let mergedHook = HookStateStore.load(stateDir: stateDir)
        #expect(mergedHook.stickySessions.count == 12)
        #expect(FileManager.default.fileExists(atPath: GDDPaths.hookStateLockFileURL(stateDir: stateDir).path))

        // 2. [Neon P0-2] Legacy V4 JSON decoding maps `backgroundCompleted` / `notifiedStop` / `harvested` accurately:
        let bgPendingJSON = Data(#"{"runId":"job-v4-bg","conversationId":"c_v4_bg","mode":"task","strategy":"slot_pack","status":"done","harvestJSON":"{\"ok\":true}","backgroundCompleted":true,"notifiedStop":false,"harvested":true}"#.utf8)
        let bgRec = try JSONDecoder().decode(RunRecord.self, from: bgPendingJSON)
        #expect(bgRec.deliveryState == .pendingDelivery)
        let notifiedJSON = Data(#"{"runId":"job-v4-done","conversationId":"c_v4_done","mode":"task","strategy":"slot_pack","status":"done","harvestJSON":"{\"ok\":true}","backgroundCompleted":true,"notifiedStop":true,"harvested":true}"#.utf8)
        let notifiedRec = try JSONDecoder().decode(RunRecord.self, from: notifiedJSON)
        #expect(notifiedRec.deliveryState == .delivered)

        // 3. [Neon P0-3] `isManagedCompletedConversation` rejects conversations with ANY active follow-up run:
        let ledger = try LedgerStore.persistent(stateDir: stateDir)
        try ledger.upsertRun(RunRecord(runId: "job-c1-r1", conversationId: "c_active_followup", mode: .ask, strategy: .ask, status: .done, deliveryState: .pendingDelivery, keepHistory: true, isTemporary: false))
        #expect(ledger.isManagedCompletedConversation("c_active_followup") == true)
        #expect(ledger.isManagedAutoDeletableAskConversation("c_active_followup") == true)
        try ledger.upsertRun(RunRecord(runId: "job-c1-r2", conversationId: "c_active_followup", mode: .ask, strategy: .ask, status: .running, deliveryState: .running, keepHistory: true, isTemporary: false))
        #expect(ledger.isManagedCompletedConversation("c_active_followup") == false)
        #expect(ledger.isManagedAutoDeletableAskConversation("c_active_followup") == false)
        try ledger.upsertRun(RunRecord(runId: "job-c2-slot", conversationId: "c_slot_conv", mode: .task, strategy: .slotPack, status: .done, deliveryState: .pendingDelivery, keepHistory: true, isTemporary: false))
        #expect(ledger.isManagedAutoDeletableAskConversation("c_slot_conv") == false)
        #expect(ledger.hasPendingApprovalRuns() == false)
        try ledger.upsertRun(RunRecord(runId: "job-appr", conversationId: "c_appr_only", mode: .task, strategy: .slotPack, status: .needsApproval, deliveryState: .running, keepHistory: true, isTemporary: false))
        #expect(ledger.hasPendingApprovalRuns() == true)

        // 4. [Neon P1-2] `parseRequestedWaitSeconds` clamps extreme finite floats without Int overflow trap:
        #expect(DaemonClient.parseRequestedWaitSeconds(from: .object(["wait_seconds": .double(1e30)])) == 86_400)
        #expect(DaemonClient.parseRequestedWaitSeconds(from: .object(["timeout": .string("1e300")])) == 86_400)
        #expect(DaemonClient.parseRequestedWaitSeconds(from: .object(["wait_seconds": .double(-42.5)])) == 1)

        // 5. [Neon P1-3] `drainingForUpgrade` rejects `harvest`, `tick`, and `inspect` with `DAEMON_DRAINING_FOR_UPGRADE`:
        let driver = V5MockDriver()
        let ws = WorkspaceEngine(ledger: ledger, slotsRoot: slotsRoot, runsRoot: stateDir.appendingPathComponent("runs", isDirectory: true))
        let engine = try GDDEngine(driver: driver, ledger: ledger, workspace: ws, profileStateDir: stateDir, slotsRoot: slotsRoot)
        engine.beginDraining(forUpgrade: true)
        let id = DaemonClientIdentity(clientKind: .cli, sessionId: "sess-drain")
        for req in [
            DaemonRPCRequest(method: .continueTool, identity: id, toolName: "continue", arguments: .object(["action": .string("harvest")])),
            DaemonRPCRequest(method: .continueTool, identity: id, toolName: "continue", arguments: .object(["action": .string("tick")])),
            DaemonRPCRequest(method: .inspect, identity: id, toolName: "inspect", arguments: .object(["scope": .string("summary")])),
        ] {
            let resp = await engine.handleRPC(req)
            #expect(resp.ok == false)
            #expect(resp.errorCode == GDDEngine.drainingErrorCode)
        }
        let pingResp = await engine.handleRPC(DaemonRPCRequest(method: .ping, identity: id))
        #expect(pingResp.ok == true)

        // 6. [Neon P1-5] `UnreadSidebarInspector.hasUnreadReadySuffix` strictly matches trailing suffixes only:
        #expect(UnreadSidebarInspector.hasUnreadReadySuffix("“任务报告”，准备就绪") == true)
        #expect(UnreadSidebarInspector.hasUnreadReadySuffix("\"Blind Review\", ready") == true)
        #expect(UnreadSidebarInspector.hasUnreadReadySuffix("\"Blind Review\",ready, keyboard shortcut ⌘1") == true)
        #expect(UnreadSidebarInspector.hasUnreadReadySuffix("“任务报告”，准备就绪，键盘快捷键为 ⌘2") == true)
        #expect(UnreadSidebarInspector.hasUnreadReadySuffix("PR #42, ready for deploy") == false)
        #expect(UnreadSidebarInspector.hasUnreadReadySuffix("方案整理，准备就绪待发") == false)

        // 7. [Neon P1-6] `UIActor.withSerialUI` wakes and exits cleanly when a queued waiter Task is cancelled:
        let actor = UIActor()
        let holderStarted = OSAllocatedUnfairLock(initialState: false)
        let cancelledBodyRan = OSAllocatedUnfairLock(initialState: false)
        let holder = Task {
            try await actor.withSerialUI {
                holderStarted.withLock { $0 = true }
                try await Task.sleep(nanoseconds: 120_000_000)
            }
        }
        for _ in 0..<40 where !holderStarted.withLock({ $0 }) {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        let waiter = Task {
            try await actor.withSerialUI {
                cancelledBodyRan.withLock { $0 = true }
            }
        }
        try await Task.sleep(nanoseconds: 15_000_000)
        waiter.cancel()
        let waiterOutcome = await waiter.result
        if case .success = waiterOutcome { Issue.record("Expected cancelled waiter to throw CancellationError") }
        #expect(cancelledBodyRan.withLock { $0 } == false)
        _ = try await holder.value
    }

    @Test("M3 P2-2 & P2-4: UnixSocketIO.writeLineFrameAsync uses DispatchSourceWrite under EAGAIN backpressure and GDDEngine wires draining autoDrain gate")
    func testM3AsyncWriteDispatchSourceAndEngineDrainingAutoDrainGate() async throws {
        // 1. [P2-2] Fill a non-blocking AF_UNIX socketpair send buffer to force EAGAIN, then verify writeLineFrameAsync
        //    resumes asynchronously via DispatchSourceWrite once the peer drains, and times out cleanly when peer stalls.
        var fds: [Int32] = [-1, -1]
        #expect(Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
        let writeFD = fds[0]
        let readFD = fds[1]
        defer {
            _ = Darwin.close(writeFD)
            _ = Darwin.close(readFD)
        }
        UnixSocketIO.setNonBlocking(writeFD)
        UnixSocketIO.setNonBlocking(readFD)
        var smallBuf: Int32 = 4_096
        _ = Darwin.setsockopt(writeFD, SOL_SOCKET, SO_SNDBUF, &smallBuf, socklen_t(MemoryLayout<Int32>.size))
        _ = Darwin.setsockopt(readFD, SOL_SOCKET, SO_RCVBUF, &smallBuf, socklen_t(MemoryLayout<Int32>.size))
        let q = DispatchQueue(label: "test.m3.async-write")
        let bigPayload = Data(repeating: 0x41, count: 65_536) // exceeds small SNDBUF/RCVBUF -> forces EAGAIN + DispatchSourceWrite
        let writerTask = Task {
            await UnixSocketIO.writeLineFrameAsync(
                bigPayload,
                to: writeFD,
                deadlineNs: DispatchTime.now().uptimeNanoseconds + 3_000_000_000,
                queue: q
            )
        }
        try await Task.sleep(nanoseconds: 30_000_000)
        let readOutcome = await UnixSocketIO.readLineFrameAsync(from: readFD, maxBytes: 128_000, timeoutMilliseconds: 3_000, queue: q)
        let writeOK = await writerTask.value
        #expect(writeOK == true)
        if case .frame(let received) = readOutcome {
            #expect(received.count == bigPayload.count)
        } else {
            Issue.record("Expected full async-written frame, got \(readOutcome)")
        }

        // Stall peer so send buffer stays full and confirm writeLineFrameAsync times out cleanly without blocking forever:
        var fillChunk = [UInt8](repeating: 0x42, count: 8_192)
        for _ in 0..<64 {
            let n = Darwin.write(writeFD, &fillChunk, fillChunk.count)
            if n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) { break }
        }
        let timedOutWrite = await UnixSocketIO.writeLineFrameAsync(
            Data(repeating: 0x43, count: 32_768),
            to: writeFD,
            deadlineNs: DispatchTime.now().uptimeNanoseconds + 80_000_000,
            queue: q
        )
        #expect(timedOutWrite == false)

        // 2. [P2-4] GDDEngine.init wires ExecutionPipeline.shouldAutoDrainProvider to `lifecycleState == .running`:
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("gdd-m3-p2-4-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let driver = V5MockDriver()
        let ledger = try LedgerStore.persistent(stateDir: tmpDir)
        let engine = try GDDEngine(driver: driver, ledger: ledger, profileStateDir: tmpDir)
        #expect(engine.executor.pipeline.shouldAutoDrainProvider() == true)
        engine.beginDraining(forUpgrade: false)
        #expect(engine.executor.pipeline.shouldAutoDrainProvider() == false)
        engine.beginDraining(forUpgrade: true)
        #expect(engine.executor.pipeline.shouldAutoDrainProvider() == false)
        engine.markStopped()
        #expect(engine.executor.pipeline.shouldAutoDrainProvider() == false)
    }

    @Test("M3 Round-1 Pack 2: Codex synthetic session isolation, live-PID custom session_id preservation, ECONNREFUSED fast-fail when auto-bootstrap disabled, MCPServer >32MB line discard & synchronous initialize ordering, bracket priority & P2 guards")
    func testM3Pack2SessionIsolationFastFailMCPOversizedAndInitOrdering() async throws {
        let root = try makeTempDir("gdd-m3-pack2")
        defer { try? FileManager.default.removeItem(at: root) }
        let stateDir = root.appendingPathComponent("state", isDirectory: true)
        let slotsRoot = root.appendingPathComponent("slots", isDirectory: true)

        // 1. [Pack2 P2] `DaemonCLIParser.parse` expands `~` on `--socket` and `--lock`:
        if case .options(let tildeOpts) = DaemonCLIParser.parse(args: ["--socket", "~/gdd-test.sock", "--lock=~/gdd-test.lock"]) {
            #expect(tildeOpts.socketPath?.hasPrefix("/") == true)
            #expect(tildeOpts.socketPath?.contains("~") == false)
            #expect(tildeOpts.lockPath?.hasPrefix("/") == true)
            #expect(tildeOpts.lockPath?.contains("~") == false)
        } else {
            Issue.record("Expected DaemonCLIParser to parse tilde paths cleanly")
        }

        // 2. [Carbon P1-1 + Neon P1-1] Cross-client synthetic session isolation & live-PID custom `session_id` preservation:
        let driver = V5MockDriver()
        let ledger = try LedgerStore.persistent(stateDir: stateDir)
        let ws = WorkspaceEngine(ledger: ledger, slotsRoot: slotsRoot, runsRoot: stateDir.appendingPathComponent("runs", isDirectory: true))
        let slots = try ws.initSlots(count: 2)
        await driver.setAuthorizedFolders(slots.map { AuthorizedFolderEntry(path: $0.path, name: $0.slotId) })

        // Seed active Antigravity human conversation turn intent in `hook_state.json`:
        let preHook = Data(#"{"hookEventName":"PreInvocation","conversationId":"ag-human-conv-777","invocationNum":0,"lastUserInput":"@g check status"}"#.utf8)
        _ = HookEngine.handleEvent(eventName: "PreInvocation", stdinData: preHook, stateDir: stateDir, slotsRoot: slotsRoot)

        let livePID: Int32 = 42_001
        let deadPID: Int32 = 99_999
        let exec = try ToolExecutor(
            driver: driver,
            ledger: ledger,
            workspace: ws,
            pollIntervalNanoseconds: 5_000_000,
            deadlineOverrideSeconds: 0.3,
            profileStateDir: stateDir,
            slotsRoot: slotsRoot,
            isProcessAlive: { $0 == livePID }
        )
        let engine = GDDEngine(executor: exec, stageController: MockStageController(), daemonPID: 9191)

        // 2A. Antigravity synthetic session inherits `"ag-human-conv-777"`, while Codex synthetic session stays strictly on `"mcp-42001-codexsyn"`
        //     and `.cli` global admin without explicit session stays global `nil`:
        let agSynth = DaemonClientIdentity(clientKind: .antigravity, sessionId: "mcp-42001-agsyn123", clientPID: livePID, isSyntheticSession: true)
        let cxSynth = DaemonClientIdentity(clientKind: .codex, sessionId: "mcp-42001-codexsyn", clientPID: livePID, isSyntheticSession: true)
        let cliGlobal = DaemonClientIdentity(clientKind: .cli, sessionId: "global", clientPID: livePID, isSyntheticSession: false)

        let agDisp = await engine.handleRPC(DaemonRPCRequest(
            method: .dispatch,
            identity: agSynth,
            toolName: "dispatch",
            arguments: .object(["prompt": .string("AG task"), "intent": .string("quick"), "detach": .bool(true)])
        ))
        let agRunId = try #require(agDisp.toolPayload?["job_id"]?.stringValue)
        #expect(ledger.getRun(agRunId)?.sessionId == "ag-human-conv-777")

        let cxDisp = await engine.handleRPC(DaemonRPCRequest(
            method: .dispatch,
            identity: cxSynth,
            toolName: "dispatch",
            arguments: .object(["prompt": .string("Codex synthetic task"), "intent": .string("quick"), "detach": .bool(true)])
        ))
        let cxRunId = try #require(cxDisp.toolPayload?["job_id"]?.stringValue)
        #expect(ledger.getRun(cxRunId)?.sessionId == "mcp-42001-codexsyn")

        // Codex synthetic `inspect(summary)` MUST NOT see Antigravity's `"ag-human-conv-777"` run!
        let cxSum = await engine.handleRPC(DaemonRPCRequest(
            method: .inspect,
            identity: cxSynth,
            toolName: "inspect",
            arguments: .object(["scope": .string("summary")])
        ))
        #expect(cxSum.toolPayload?["counts"]?["total"]?.intValue == 1)

        let cliDisp = await engine.handleRPC(DaemonRPCRequest(
            method: .dispatch,
            identity: cliGlobal,
            toolName: "dispatch",
            arguments: .object(["prompt": .string("CLI unscoped task"), "intent": .string("quick"), "detach": .bool(true)])
        ))
        let cliRunId = try #require(cliDisp.toolPayload?["job_id"]?.stringValue)
        #expect(ledger.getRun(cliRunId)?.sessionId == nil)

        // 2B. Live-PID synthetic caller passing explicit custom `session_id` on `dispatch` keeps that custom `session_id` across `continue`,
        //     whereas dead-PID takeover rebinds `sessionId` to the new owner's `scopedSid`:
        let customDisp = await engine.handleRPC(DaemonRPCRequest(
            method: .dispatch,
            identity: cxSynth,
            toolName: "dispatch",
            arguments: .object([
                "prompt": .string("Custom room job"),
                "intent": .string("quick"),
                "session_id": .string("codex-custom-room-1"),
                "detach": .bool(true),
            ])
        ))
        let customJobId = try #require(customDisp.toolPayload?["job_id"]?.stringValue)
        let customConvId = try #require(ledger.getRun(customJobId)?.conversationId)
        await driver.setTurnState(.done(markdown: "Custom room done", steps: []), for: customConvId)

        let liveWait = await engine.handleRPC(DaemonRPCRequest(
            method: .continueTool,
            identity: cxSynth,
            toolName: "continue",
            arguments: .object(["action": .string("wait"), "conv_id": .string(customConvId), "wait_seconds": .int(15)])
        ))
        #expect(liveWait.ok == true)
        #expect(ledger.getRun(customJobId)?.sessionId == "codex-custom-room-1")

        try ledger.upsertRun(RunRecord(
            runId: "job-dead-codex",
            conversationId: "c_dead_cx",
            sessionId: "old-codex-room",
            mode: .ask,
            strategy: .ask,
            status: .done,
            deliveryState: .pendingDelivery,
            markdown: "Takeover harvest",
            ownerClientKind: "codex",
            ownerClientPID: deadPID
        ))
        let takeoverWait = await engine.handleRPC(DaemonRPCRequest(
            method: .continueTool,
            identity: cxSynth,
            toolName: "continue",
            arguments: .object(["action": .string("wait"), "job_id": .string("job-dead-codex")])
        ))
        #expect(takeoverWait.ok == true)
        #expect(ledger.getRun("job-dead-codex")?.sessionId == "mcp-42001-codexsyn")

        // 2C. Bracket override in `ToolSurface` beats outer tool `model`/`level` AND `@g[high]` blocks outer `hydrogen` downgrade,
        //     plus unknown `slot_action` is rejected:
        try ProfileStore.save(.power, stateDir: stateDir)
        let bracketPriorityDisp = await engine.handleRPC(DaemonRPCRequest(
            method: .dispatch,
            identity: cxSynth,
            toolName: "dispatch",
            arguments: .object([
                "prompt": .string("@g[high] 深度分析分布式一致性"),
                "model": .string("hydrogen"),
                "level": .string("low"),
                "detach": .bool(true),
            ])
        ))
        #expect(bracketPriorityDisp.ok == true)
        #expect(bracketPriorityDisp.toolPayload?["routing"]?["downgrade_blocked"]?.boolValue == true)
        #expect(bracketPriorityDisp.toolPayload?["model"]?.stringValue == "neon")
        #expect(bracketPriorityDisp.toolPayload?["level"]?.stringValue == "high")

        let badSlotAct = await engine.handleRPC(DaemonRPCRequest(
            method: .inspect,
            identity: cliGlobal,
            toolName: "inspect",
            arguments: .object(["scope": .string("slots"), "slot_action": .string("bogus_action")])
        ))
        #expect(badSlotAct.ok == false)
        #expect(badSlotAct.toolIsError == true)

        // 2D. `recoverInFlightRunsOnStartup` resets `slotId = nil` for `.queued` run stuck in `"claiming"` when slot is expired or non-running:
        var expiredLease = try #require(ledger.loadAllSlots().first)
        expiredLease.status = "leased"
        expiredLease.runId = "job-stuck-claiming"
        expiredLease.expiresAt = Date().timeIntervalSince1970 - 60
        try ledger.saveSlot(expiredLease)
        try ledger.upsertRun(RunRecord(
            runId: "job-stuck-claiming",
            mode: .task,
            strategy: .slotPack,
            status: .queued,
            slotId: "claiming"
        ))
        _ = await engine.recoverInFlightRunsOnStartup(triggerContinuation: false)
        #expect(ledger.getRun("job-stuck-claiming")?.slotId == nil)

        // 3. [Carbon P1-5 + Neon P1-6] `DaemonClient` fast-fails on `ECONNREFUSED` when `enableAutoBootstrap: false` (<100ms, 1 attempt):
        let refusedAttempts = OSAllocatedUnfairLock(initialState: 0)
        let noBootClient = DaemonClient(
            socketPath: root.appendingPathComponent("stale.sock").path,
            enableAutoBootstrap: false,
            transportOverride: { _, _ in
                refusedAttempts.withLock { $0 += 1 }
                return .failure(.connectionRefused(ECONNREFUSED))
            }
        )
        let fastFailStart = Date()
        do {
            _ = try await noBootClient.ping()
            Issue.record("Expected fast-fail .connectionRefused when enableAutoBootstrap is false")
        } catch let err as DaemonTransportError {
            #expect(err == .connectionRefused(ECONNREFUSED))
        }
        #expect(refusedAttempts.withLock { $0 } == 1)
        #expect(Date().timeIntervalSince(fastFailStart) < 0.2)

        // 4. [Neon P1-3, P1-4, P1-5] `MCPServer.run` discards >32MB oversized lines cleanly until next `0x0A` without framing desync,
        //    and handles pipelined `initialize` synchronously BEFORE dispatching `tools/call`:
        let recordedIdentities = OSAllocatedUnfairLock<[DaemonClientIdentity]>(initialState: [])
        let pipeClient = DaemonClient(
            stateDir: stateDir,
            enableAutoBootstrap: false,
            transportOverride: { req, _ in
                recordedIdentities.withLock { $0.append(req.identity) }
                return .success(await engine.handleRPC(req))
            }
        )
        let mcp = MCPServer(
            client: pipeClient,
            environmentProvider: { [:] },
            pollTimeoutMs: 20
        )
        let inPipe = Pipe(), outPipe = Pipe()
        let outCollector = Task.detached { () -> Data in
            outPipe.fileHandleForReading.readDataToEndOfFile()
        }
        let runTask = Task {
            await mcp.run(input: inPipe.fileHandleForReading, output: outPipe.fileHandleForWriting)
            try? outPipe.fileHandleForWriting.close()
        }

        DispatchQueue(label: "test.mcp.pipe.writer").async {
            // 4A. Write pipelined `initialize` (identifying as `codex-cli` with explicit `sessionId`) + `tools/call` in ONE single write:
            let pipelinedBatch = Data((
                #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"clientInfo":{"name":"codex-cli","sessionId":"codex-pipelined-77"}}}"# + "\n" +
                #"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"inspect","arguments":{"scope":"summary"}}}"# + "\n"
            ).utf8)
            try? inPipe.fileHandleForWriting.write(contentsOf: pipelinedBatch)

            // 4B. Stream a 33MB oversized line (33 x 1MB chunks + trailing tail + `\n`), immediately followed by a valid `ping` (`id: 3`):
            let oneMB = Data(repeating: 0x41, count: 1024 * 1024)
            for _ in 0..<33 {
                try? inPipe.fileHandleForWriting.write(contentsOf: oneMB)
            }
            try? inPipe.fileHandleForWriting.write(contentsOf: Data(("TAIL_AFTER_33MB\n" + #"{"jsonrpc":"2.0","id":3,"method":"ping"}"# + "\n").utf8))
            try? inPipe.fileHandleForWriting.close()
        }

        await runTask.value
        try? inPipe.fileHandleForReading.close()
        let rawOut = String(decoding: await outCollector.value, as: UTF8.self)
        let outLines = rawOut.split(separator: "\n").map(String.init)

        // Verify `tools/call` received the negotiated `.codex` + `"codex-pipelined-77"` identity (zero race with `initialize`!):
        let seenIds = recordedIdentities.withLock { $0 }
        #expect(seenIds.count == 1)
        #expect(seenIds.first?.clientKind == .codex)
        #expect(seenIds.first?.sessionId == "codex-pipelined-77")

        // Verify exactly 4 JSON-RPC responses: id=1 (initialize), id=2 (tools/call), 1x oversized error (-32600), and id=3 (ping) — zero -32700 desync!
        #expect(outLines.count == 4)
        #expect(outLines.filter { $0.contains("exceeds 32MB limit") }.count == 1)
        #expect(outLines.contains { $0.contains("-32700") } == false)
        #expect(outLines.contains { $0.contains(#""id":3"#) && $0.contains(#""result":{}"#) } == true)
    }

    @Test("v5.3.0 SIGBUS crash regression: 50,000 reads of shouldAutoDrainProvider & UIActor atomic write hooks keep constant O(1) stack depth (no Swift inout re-abstraction thunk chain)")
    func autoDrainProviderConstantStackDepthRegression() async throws {
        let root = try makeTempDir("gdd-thunk-stack")
        defer { try? FileManager.default.removeItem(at: root) }
        let ledger = try LedgerStore.persistent(stateDir: root.appendingPathComponent("state", isDirectory: true))
        let engine = try GDDEngine(
            driver: V5MockDriver(),
            ledger: ledger,
            profileStateDir: root.appendingPathComponent("state", isDirectory: true),
            slotsRoot: root.appendingPathComponent("slots", isDirectory: true)
        )
        let pipeline = engine.executor.pipeline
        var allowedCount = 0
        for _ in 0..<50_000 {
            if pipeline.shouldAutoDrainProvider() {
                allowedCount += 1
            }
        }
        #expect(allowedCount == 50_000)

        let counter = OSAllocatedUnfairLock(initialState: 0)
        pipeline.uiActor.installAtomicWriteHooks(
            begin: { counter.withLock { $0 += 1 } },
            end: { counter.withLock { $0 += 1 } }
        )
        for _ in 0..<500 {
            let v = try await pipeline.uiActor.runNonCancellableAtomicWrite { 1 }
            #expect(v == 1)
        }
        #expect(counter.withLock { $0 } == 1_000)
    }
}
