import Foundation
import Testing

@testable import GDDCore

@Suite("Connected Apps Orthogonal Routing, FIFO Ask Queueing, Cross-Species Guards & Image Card Harvesting")
struct ConnectedAppsPipelineTests {
    private func makeTempDir(_ prefix: String) throws -> URL {
        let dir = URL(fileURLWithPath: "/tmp", isDirectory: true)
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeDriver() -> SharedMockGeminiDriver {
        SharedMockGeminiDriver(
            conversationPrefix: "conv-ca",
            defaultTurnState: .done(markdown: "Default connected app reply", steps: [], imageCardCount: 0),
            authorizedFolders: [AuthorizedFolderEntry(path: "/tmp/slot-1", name: "slot-1")])
    }

    @Test(
        "RouteCompiler enforces connected_app normalization, mutual exclusions, no slot escalation, and no fan-out"
    )
    func routeCompilerConnectedAppValidationAndMutualExclusions() throws {
        #expect(try Security.validateConnectedAppName("  @@Gemini Notebook  ") == "Gemini Notebook")
        #expect(try Security.validateConnectedAppName("@Google Workspace") == "Google Workspace")
        for invalid in ["", "   ", "@@@", "App\nName", "App\tName", "App\0Name", String(repeating: "a", count: 81)] {
            #expect(throws: SecurityError.self) {
                _ = try Security.validateConnectedAppName(invalid)
            }
        }

        #expect(throws: CommandParseError.self) {
            _ = try RouteCompiler.compile(RouteCompileRequest(
                prompt: "Create brand poster", command: "image", connectedApp: "Google Pomelli"))
        }
        #expect(throws: CommandParseError.self) {
            _ = try RouteCompiler.compile(RouteCompileRequest(
                prompt: "", command: "image",
                explicitTrackInputs: [ExplicitTrackInput(prompt: "Poster 1", connectedApp: "Google Pomelli")]))
        }
        #expect(throws: CommandParseError.self) {
            _ = try RouteCompiler.compile(RouteCompileRequest(
                prompt: "Style image", profile: .power, aspectRatio: "16:9", connectedApp: "Google Pomelli"))
        }

        #expect(throws: CommandParseError.self) {
            _ = try RouteCompiler.compile(RouteCompileRequest(
                prompt: "Summarize notebook", explicitMode: .task, connectedApp: "Gemini Notebook"))
        }
        #expect(throws: CommandParseError.self) {
            _ = try RouteCompiler.compile(RouteCompileRequest(
                prompt: "Summarize notebook", explicitFolder: "/tmp/slot-1", connectedApp: "Gemini Notebook"))
        }
        #expect(throws: CommandParseError.self) {
            _ = try RouteCompiler.compile(RouteCompileRequest(
                prompt: "Summarize notebook", slotMode: "pack", connectedApp: "Gemini Notebook"))
        }
        #expect(throws: CommandParseError.self) {
            _ = try RouteCompiler.compile(RouteCompileRequest(
                prompt: "Summarize notebook", slotMode: "git", connectedApp: "Gemini Notebook"))
        }
        #expect(throws: CommandParseError.self) {
            _ = try RouteCompiler.compile(RouteCompileRequest(
                prompt: "Summarize notebook", sourceRepo: "/tmp/repo", connectedApp: "Gemini Notebook"))
        }
        #expect(throws: CommandParseError.self) {
            _ = try RouteCompiler.compile(RouteCompileRequest(
                prompt: "Summarize notebook", hasBinaryFiles: true, connectedApp: "Gemini Notebook"))
        }

        let buildPlan = try RouteCompiler.compile(RouteCompileRequest(
            prompt: "帮我重构并实现一个完整网页原型", requestedIntent: .build, profile: .power,
            repoDir: "/tmp/repo", hasFiles: true, estimatedContextBytes: 32_768,
            hasIdleSlot: true, idleSlotCount: 4, isGitRepoDir: true, connectedApp: " @Gemini Notebook "))
        #expect(buildPlan.escalatedToSlot == false)
        #expect(buildPlan.tracks.count == 1)
        #expect(buildPlan.tracks[0].strategy == .ask)
        #expect(buildPlan.tracks[0].mode == .ask)
        #expect(buildPlan.tracks[0].connectedApp == "Gemini Notebook")

        for intent in [DispatchIntent.brainstorm, DispatchIntent.review] {
            let plan = try RouteCompiler.compile(RouteCompileRequest(
                prompt: "对比三种技术架构方案并做全面安全审查", requestedIntent: intent,
                profile: .power, parallel: true, connectedApp: "Gemini Notebook"))
            #expect(plan.tracks.count == 1)
            #expect(plan.tracks[0].strategy == .ask)
            #expect(plan.tracks[0].connectedApp == "Gemini Notebook")
        }

        let multiPlan = try RouteCompiler.compile(RouteCompileRequest(
            prompt: "", profile: .power,
            explicitTrackInputs: [
                ExplicitTrackInput(prompt: "Check notebook A", roleLabel: "nb"),
                ExplicitTrackInput(prompt: "Find playlist B", roleLabel: "ytm", connectedApp: "@YouTube Music"),
            ],
            connectedApp: "@Gemini Notebook"))
        #expect(multiPlan.tracks.count == 2)
        #expect(multiPlan.tracks[0].connectedApp == "Gemini Notebook")
        #expect(multiPlan.tracks[1].connectedApp == "YouTube Music")
    }

    @Test("dispatch connected_app rejects output_dir and queues >6 Ask tracks FIFO without pseudo-batch manifest.json")
    func dispatchConnectedApp8TrackFIFOWithoutPseudoImageBatchManifest() async throws {
        let root = try makeTempDir("gdd-ca-batch8")
        defer { try? FileManager.default.removeItem(at: root) }
        let outDir = root.appendingPathComponent("pomelli-out", isDirectory: true)
        let refImg = root.appendingPathComponent("brand-logo.png")
        try writeSharedTestPNG(at: refImg, marker: 0x3A)
        let canonRef = try Security.validateReferenceImageFiles([refImg.path])[0]

        let driver = makeDriver()
        let exec = try ToolExecutor(
            driver: driver, pollIntervalNanoseconds: 5_000_000,
            profileStateDir: root.appendingPathComponent("state", isDirectory: true),
            slotsRoot: root.appendingPathComponent("slots", isDirectory: true))

        // 1. connected_app rejects image-batch `output_dir` upfront with validation_error.
        let rejectedOutDir = await exec.execute(
            name: "dispatch",
            arguments: .object([
                "connected_app": .string("@Google Pomelli"),
                "prompt": .string("Create banner"),
                "output_dir": .string(outDir.path),
            ]))
        #expect(rejectedOutDir.isError == true)
        #expect(rejectedOutDir.payload["error_code"]?.stringValue == "validation_error")

        // 2. 8-track connected_app Ask batch queues tracks 7..8 FIFO, harvests single-turn image cards,
        //    degrades text-only tracks cleanly, and never emits pseudo-batch manifest.json.
        for idx in 1...7 {
            await driver.setResponses(
                for: "conv-ca-\(idx)",
                states: [.done(markdown: "Brand asset \(idx)", steps: [], imageCardCount: 1)])
        }
        await driver.setResponses(
            for: "conv-ca-8",
            states: [.done(markdown: "Text summary only for variant 8.", steps: [], imageCardCount: 0)])

        let tasksPayload: [JSONValue] = (1...8).map { idx in
            .object([
                "prompt": .string("@Google Pomelli Create campaign banner \(idx)"),
                "role": .string("banner-\(idx)"),
            ])
        }
        let detached = await exec.execute(
            name: "dispatch",
            arguments: .object([
                "connected_app": .string("@Google Pomelli"),
                "input_files": .array([.string(refImg.path)]),
                "detach": .bool(true),
                "tasks": .array(tasksPayload),
            ]))
        #expect(detached.isError == false)
        let jobIds = try #require(detached.payload["job_ids"]?.arrayValue).compactMap(\.stringValue)
        #expect(jobIds.count == 8)
        #expect(jobIds.allSatisfy { exec.pipeline.ledger.getRun($0)?.status == .queued })

        let wave1 = await exec.pipeline.drainQueueIfPossible()
        #expect(wave1.map(\.runId) == Array(jobIds.prefix(6)))
        #expect(exec.pipeline.ledger.listActiveRuns(strategy: .ask).count == 6)
        #expect(exec.pipeline.ledger.getRun(jobIds[6])?.status == .queued)
        #expect(exec.pipeline.ledger.getRun(jobIds[7])?.status == .queued)

        let wave1Reqs = await driver.getSubmittedRequests()
        #expect(wave1Reqs.count == 6)
        #expect(
            wave1Reqs.allSatisfy {
                $0.connectedApp == "Google Pomelli" && $0.imageGen == nil && $0.referenceImages == [canonRef]
            })

        await driver.setReadySidebarIds(Set((1...8).map { "conv-ca-\($0)" }))
        let waited = await exec.execute(
            name: "continue",
            arguments: .object([
                "action": .string("wait"),
                "job_ids": .array(jobIds.map(JSONValue.string)),
            ]))
        #expect(waited.isError == false)
        #expect(waited.payload["all_terminal"]?.boolValue == true)
        #expect(waited.payload["manifest_path"] == nil)
        #expect(waited.payload["artifacts"] == nil)

        let results = try #require(waited.payload["results"]?.arrayValue)
        #expect(results.count == 8)
        for i in 0..<7 {
            #expect(results[i]["image_generated"]?.boolValue == true)
            let savedPath = try #require(results[i]["saved_to"]?.stringValue)
            #expect(FileManager.default.fileExists(atPath: savedPath))
        }
        #expect(results[7]["status"]?.stringValue == "done")
        #expect(results[7]["image_generated"] == nil)
        #expect(results[7]["markdown"]?.stringValue == "Text summary only for variant 8.")
    }

    @Test("Cross-species followup morphing (askImage <-> connected_app) is blocked while same-species reply works")
    func crossSpeciesFollowupBlockedAndSameSpeciesConnectedAppReplyWorks() async throws {
        let root = try makeTempDir("gdd-ca-orthogonal-reply")
        defer { try? FileManager.default.removeItem(at: root) }
        let driver = makeDriver()
        let exec = try ToolExecutor(
            driver: driver, pollIntervalNanoseconds: 5_000_000,
            profileStateDir: root.appendingPathComponent("state", isDirectory: true),
            slotsRoot: root.appendingPathComponent("slots", isDirectory: true))

        // 1. Native .askImage conversation rejects switching to connected_app on follow-up.
        let r1Png = root.appendingPathComponent("round1.png")
        await driver.setResponses(
            for: "conv-ca-1", states: [.done(markdown: "", steps: [], imageCardCount: 1)])
        let imgRun = await exec.execute(
            name: "dispatch",
            arguments: .object([
                "command": .string("image"),
                "prompt": .string("Generate minimal tea bottle"),
                "aspect_ratio": .string("4:5"),
                "output_file": .string(r1Png.path),
            ]))
        #expect(imgRun.isError == false)
        let imgJobId = try #require(imgRun.payload["job_id"]?.stringValue)

        let blockedToApp = await exec.execute(
            name: "continue",
            arguments: .object([
                "action": .string("reply"),
                "job_id": .string(imgJobId),
                "prompt": .string("Apply brand kit typography"),
                "connected_app": .string("@Google Pomelli"),
            ]))
        #expect(blockedToApp.isError == true)
        #expect(blockedToApp.payload["error_code"]?.stringValue == "validation_error")
        #expect(
            blockedToApp.payload["error"]?.stringValue
                == "Cannot switch an image-generation conversation to connected_app; start a new Ask run instead.")
        #expect(exec.pipeline.ledger.getRun(imgJobId)?.strategy == .askImage)

        // 2. Native connected_app rejects aspect_ratio morphing, while switching connected_app works!
        await driver.setResponses(
            for: "conv-ca-2", states: [.done(markdown: "Notebook draft", steps: [], imageCardCount: 0)])
        let caRun = await exec.execute(
            name: "dispatch",
            arguments: .object([
                "prompt": .string("Read design spec"),
                "connected_app": .string("@Gemini Notebook"),
            ]))
        #expect(caRun.isError == false)
        let caJobId = try #require(caRun.payload["job_id"]?.stringValue)

        let blockedToImg = await exec.execute(
            name: "continue",
            arguments: .object([
                "action": .string("reply"),
                "job_id": .string(caJobId),
                "prompt": .string("Generate hero image"),
                "aspect_ratio": .string("16:9"),
            ]))
        #expect(blockedToImg.isError == true)
        #expect(blockedToImg.payload["error_code"]?.stringValue == "validation_error")

        await driver.setBeforeCardCountForFollowup(0)
        await driver.setResponses(
            for: "conv-ca-2", states: [.done(markdown: "Styled mockup", steps: [], imageCardCount: 1)])
        let switchAppReply = await exec.execute(
            name: "continue",
            arguments: .object([
                "action": .string("reply"),
                "job_id": .string(caJobId),
                "prompt": .string("Create mockup from spec"),
                "connected_app": .string("@Google Pomelli"),
            ]))
        #expect(switchAppReply.isError == false)
        #expect(switchAppReply.payload["strategy"]?.stringValue == "ask")
        #expect(switchAppReply.payload["connected_app"]?.stringValue == "Google Pomelli")
        #expect(switchAppReply.payload["image_generated"]?.boolValue == true)
    }

    @Test(
        "RunPollingCoordinator harvests imageCardCount > 0 on .ask/connected_app and handles text refusal cleanly"
    )
    func pollingHarvestsPlainAskAndConnectedAppImagesAndHandlesTextRefusal() async throws {
        let root = try makeTempDir("gdd-ca-harvest")
        defer { try? FileManager.default.removeItem(at: root) }
        let driver = makeDriver()
        let exec = try ToolExecutor(
            driver: driver, pollIntervalNanoseconds: 5_000_000,
            profileStateDir: root.appendingPathComponent("state", isDirectory: true),
            slotsRoot: root.appendingPathComponent("slots", isDirectory: true))

        await driver.setResponses(
            for: "conv-ca-1", states: [.done(markdown: "", steps: [], imageCardCount: 1)])
        let plainImageOnly = await exec.execute(
            name: "dispatch",
            arguments: .object([
                "prompt": .string("Draw a simple diagram"),
                "mode": .string("ask"),
                "slot_mode": .string("none"),
            ]))
        #expect(plainImageOnly.isError == false)
        #expect(plainImageOnly.payload["status"]?.stringValue == "done")
        #expect(plainImageOnly.payload["image_generated"]?.boolValue == true)
        #expect(plainImageOnly.payload["manifest_path"] == nil)
        let saved1 = try #require(plainImageOnly.payload["saved_to"]?.stringValue)
        #expect(FileManager.default.fileExists(atPath: saved1))

        let textSideMd = root.appendingPathComponent("companion.md")
        await driver.setResponses(
            for: "conv-ca-2",
            states: [.done(markdown: "Here is the chart and breakdown.", steps: ["Rendered plot"], imageCardCount: 1)])
        let plainTextAndImage = await exec.execute(
            name: "dispatch",
            arguments: .object([
                "prompt": .string("Plot sales and explain"),
                "mode": .string("ask"),
                "slot_mode": .string("none"),
                "output_file": .string(textSideMd.path),
            ]))
        #expect(plainTextAndImage.isError == false)
        #expect(plainTextAndImage.payload["image_generated"]?.boolValue == true)
        #expect(plainTextAndImage.payload["markdown"]?.stringValue == "Here is the chart and breakdown.")
        let saved2 = try #require(plainTextAndImage.payload["saved_to"]?.stringValue)
        #expect(saved2 != textSideMd.path)
        #expect(FileManager.default.fileExists(atPath: saved2))
        #expect(try String(contentsOf: textSideMd, encoding: .utf8) == "Here is the chart and breakdown.")

        let refusedPng = root.appendingPathComponent("refused.png")
        await driver.setResponses(
            for: "conv-ca-3",
            states: [.done(markdown: "I can only summarize text from this notebook.", steps: [], imageCardCount: 0)])
        let textOnlyConnected = await exec.execute(
            name: "dispatch",
            arguments: .object([
                "prompt": .string("Generate cover"),
                "connected_app": .string("Gemini Notebook"),
                "output_file": .string(refusedPng.path),
            ]))
        #expect(textOnlyConnected.isError == false)
        #expect(textOnlyConnected.payload["status"]?.stringValue == "done")
        #expect(textOnlyConnected.payload["image_generated"]?.boolValue == false)
        #expect(textOnlyConnected.payload["saved_to"] == nil)
        #expect(textOnlyConnected.payload["error"] == nil)
        #expect(textOnlyConnected.payload["note"]?.stringValue?.contains("text_only_no_image_card") == true)
        #expect(!FileManager.default.fileExists(atPath: refusedPng.path))
    }

    @Test(
        "DriverError.connectedAppUnavailable maps to CONNECTED_APP_UNAVAILABLE with recoverable=false and never retries"
    )
    func connectedAppUnavailableMapsErrorCodeWithoutRetry() async throws {
        let root = try makeTempDir("gdd-ca-unavail")
        defer { try? FileManager.default.removeItem(at: root) }
        let driver = makeDriver()
        let exec = try ToolExecutor(
            driver: driver, pollIntervalNanoseconds: 5_000_000,
            profileStateDir: root.appendingPathComponent("state", isDirectory: true),
            slotsRoot: root.appendingPathComponent("slots", isDirectory: true))

        let unavailErr = DriverError.connectedAppUnavailable(
            "Connected App 'Google Flow' is not available in desktop Gemini.app (available: Gemini Notebook).")
        #expect(unavailErr.errorCode == "CONNECTED_APP_UNAVAILABLE")
        #expect(unavailErr.isRecoverableTransient == false)

        await driver.setSubmitError(forApp: "Google Flow", error: unavailErr)
        let directOut = await exec.execute(
            name: "dispatch",
            arguments: .object([
                "prompt": .string("Generate storyboard"),
                "connected_app": .string("Google Flow"),
            ]))
        #expect(directOut.isError == true)
        #expect(directOut.payload["error_code"]?.stringValue == "CONNECTED_APP_UNAVAILABLE")
        #expect(directOut.payload["recoverable"] == nil)
        #expect(directOut.payload["error"]?.stringValue?.contains("Google Flow") == true)
        #expect(await driver.getSubmittedRequests().count == 1)

        await driver.setResponses(
            for: "conv-ca-1", states: [.done(markdown: "Notebook summary ok", steps: [], imageCardCount: 0)])
        let detachedBatch = await exec.execute(
            name: "dispatch",
            arguments: .object([
                "detach": .bool(true),
                "tasks": .array([
                    .object(["prompt": .string("Task 1"), "connected_app": .string("Google Flow")]),
                    .object(["prompt": .string("Task 2"), "connected_app": .string("Gemini Notebook")]),
                ]),
            ]))
        #expect(detachedBatch.isError == false)
        let batchIds = try #require(detachedBatch.payload["job_ids"]?.arrayValue).compactMap(\.stringValue)
        #expect(batchIds.count == 2)

        let started = await exec.pipeline.drainQueueIfPossible()
        #expect(started.map(\.runId) == [batchIds[1]])
        let failedFirst = try #require(exec.pipeline.ledger.getRun(batchIds[0]))
        #expect(failedFirst.status == .failed)
        #expect(failedFirst.queuedSpecJSON == nil)
        #expect(failedFirst.errorReason?.contains("Google Flow") == true)
        #expect(await driver.getSubmittedRequests().count == 3)
    }

    @Test("Approval keeps connected_app while plain follow-up clears stale connected_app and image metadata")
    func approvalPreservesAndPlainFollowupClearsConnectedAppMetadata() async throws {
        let root = try makeTempDir("gdd-ca-followup-clean")
        defer { try? FileManager.default.removeItem(at: root) }
        let driver = makeDriver()
        let exec = try ToolExecutor(
            driver: driver, pollIntervalNanoseconds: 5_000_000,
            profileStateDir: root.appendingPathComponent("state", isDirectory: true),
            slotsRoot: root.appendingPathComponent("slots", isDirectory: true))

        await driver.setResponses(
            for: "conv-ca-1",
            states: [.needsApproval(prompt: "Connect Google Pomelli?", buttons: ["Allow", "Cancel"])])
        let r1 = await exec.execute(
            name: "dispatch",
            arguments: .object([
                "prompt": .string("Create studio campaign"),
                "connected_app": .string("Google Pomelli"),
            ]))
        #expect(r1.isError == false)
        #expect(r1.payload["status"]?.stringValue == "needs_approval")
        #expect(r1.payload["connected_app"]?.stringValue == "Google Pomelli")
        let jobId = try #require(r1.payload["job_id"]?.stringValue)

        await driver.setResponses(
            for: "conv-ca-1", states: [.done(markdown: "Campaign image ready", steps: [], imageCardCount: 1)])
        let approved = await exec.execute(
            name: "continue",
            arguments: .object([
                "action": .string("approve"),
                "job_id": .string(jobId),
                "approve_button": .string("Allow"),
            ]))
        #expect(approved.isError == false)
        #expect(approved.payload["status"]?.stringValue == "done")
        #expect(approved.payload["connected_app"]?.stringValue == "Google Pomelli")
        #expect(approved.payload["image_generated"]?.boolValue == true)

        await driver.setBeforeCardCountForFollowup(1)
        await driver.setResponses(
            for: "conv-ca-1",
            states: [.done(markdown: "Here is the copywriting summary.", steps: [], imageCardCount: 0)])
        let plainReply = await exec.execute(
            name: "continue",
            arguments: .object([
                "action": .string("reply"),
                "job_id": .string(jobId),
                "prompt": .string("Write 3 short captions"),
            ]))
        #expect(plainReply.isError == false)
        #expect(plainReply.payload["status"]?.stringValue == "done")
        #expect(plainReply.payload["connected_app"] == nil)
        #expect(plainReply.payload["image_generated"] == nil)
        let rec = try #require(exec.pipeline.ledger.getRun(jobId))
        #expect(rec.connectedApp == nil)
        #expect(rec.imageGenerated == nil)
        #expect(rec.beforeImageCardCount == 1)
    }

    @Test("Blind-review P0/P1/P2: graceful .ask image fallback, stale .png cleanup, browser handoff & sync isolation")
    func blindReviewGracefulImageFallbackStaleBinaryCleanupBrowserHandoffAndSyncIsolation() async throws {
        let root = try makeTempDir("gdd-ca-br-fixes")
        defer { try? FileManager.default.removeItem(at: root) }
        let driver = makeDriver()
        let exec = try ToolExecutor(
            driver: driver, pollIntervalNanoseconds: 5_000_000,
            profileStateDir: root.appendingPathComponent("state", isDirectory: true),
            slotsRoot: root.appendingPathComponent("slots", isDirectory: true))

        let extlessOut = root.appendingPathComponent("report-text")
        await driver.setResponses(
            for: "conv-ca-1",
            states: Array(
                repeating: .done(markdown: "Detailed chart analysis.", steps: [], imageCardCount: 1), count: 5))
        await driver.setExtractError(
            for: "conv-ca-1", error: DriverError.submissionFailed("Copy image menu item not found"))
        let degradedAsk = await exec.execute(
            name: "dispatch",
            arguments: .object([
                "prompt": .string("Analyze sales chart"),
                "mode": .string("ask"),
                "slot_mode": .string("none"),
                "output_file": .string(extlessOut.path),
            ]))
        #expect(degradedAsk.isError == false)
        #expect(degradedAsk.payload["status"]?.stringValue == "done")
        #expect(degradedAsk.payload["image_generated"]?.boolValue == false)
        #expect(degradedAsk.payload["markdown"]?.stringValue == "Detailed chart analysis.")
        #expect(try String(contentsOf: extlessOut, encoding: .utf8) == "Detailed chart analysis.")
        let call1 = try #require(await driver.getExtractedCalls().last)
        #expect(call1.minShortEdge == 256)
        #expect(call1.outputPath != extlessOut.path)

        let posterPng = root.appendingPathComponent("poster.png")
        await driver.setResponses(
            for: "conv-ca-2", states: [.done(markdown: "Poster ready", steps: [], imageCardCount: 1)])
        let r1 = await exec.execute(
            name: "dispatch",
            arguments: .object([
                "prompt": .string("Generate campaign poster"),
                "connected_app": .string("Google Pomelli"),
                "output_file": .string(posterPng.path),
            ]))
        #expect(r1.isError == false)
        let r1JobId = try #require(r1.payload["job_id"]?.stringValue)
        let originalPosterBytes = try Data(contentsOf: posterPng)

        await driver.setBeforeCardCountForFollowup(0)
        await driver.setResponses(
            for: "conv-ca-2", states: [.done(markdown: "Three catchy captions.", steps: [], imageCardCount: 0)])
        let r2 = await exec.execute(
            name: "continue",
            arguments: .object([
                "action": .string("reply"),
                "job_id": .string(r1JobId),
                "prompt": .string("Write 3 captions"),
            ]))
        #expect(r2.isError == false)
        #expect(r2.payload["status"]?.stringValue == "done")
        #expect(r2.payload["error"] == nil)
        #expect(try Data(contentsOf: posterPng) == originalPosterBytes)
        let r2Rec = try #require(exec.pipeline.ledger.getRun(r1JobId))
        #expect(r2Rec.outputFile == nil)
        #expect(r2Rec.connectedApp == nil)
        #expect(r2Rec.errorReason == nil)
        #expect((r2Rec.beforeImageCardCount ?? 0) >= 1)

        await driver.setResponses(
            for: "conv-ca-4",
            states: [.needsApproval(prompt: "暂不支持桌面端，请在浏览器中打开。", buttons: ["在浏览器中打开"])])
        let puntRun = await exec.execute(
            name: "dispatch",
            arguments: .object([
                "prompt": .string("Open web tool"),
                "connected_app": .string("Google Flow"),
            ]))
        let puntJobId = try #require(puntRun.payload["job_id"]?.stringValue)
        #expect(puntRun.payload["status"]?.stringValue == "needs_approval")
        let handoffApproved = await exec.execute(
            name: "continue",
            arguments: .object([
                "action": .string("approve"),
                "job_id": .string(puntJobId),
                "approve_button": .string("在浏览器中打开"),
            ]))
        #expect(handoffApproved.isError == false)
        #expect(handoffApproved.payload["status"]?.stringValue == "done")
        #expect(handoffApproved.payload["note"]?.stringValue?.contains("handed_off_to_browser") == true)

        await driver.setSubmitError(
            forApp: "Missing App",
            error: DriverError.connectedAppUnavailable("Connected App 'Missing App' is not available."))
        await driver.setResponses(
            for: "conv-ca-6", states: [.done(markdown: "Notebook ok", steps: [], imageCardCount: 0)])
        let syncBatch = await exec.execute(
            name: "dispatch",
            arguments: .object([
                "tasks": .array([
                    .object(["prompt": .string("List notes"), "connected_app": .string("Gemini Notebook")]),
                    .object(["prompt": .string("Run missing"), "connected_app": .string("Missing App")]),
                ]),
            ]))
        let batchResults = try #require(syncBatch.payload["results"]?.arrayValue)
        #expect(batchResults.count == 2)
        #expect(batchResults[0]["status"]?.stringValue == "done")
        #expect(batchResults[1]["status"]?.stringValue == "failed")
        #expect(batchResults[1]["error"]?.stringValue?.contains("Missing App") == true)
        #expect(syncBatch.payload["manifest_path"] == nil)
    }
}
