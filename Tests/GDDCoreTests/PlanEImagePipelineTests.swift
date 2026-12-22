import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
import os

@testable import GDDCore

private actor PlanEMockDriver: GeminiDriving {
    var submittedRequests: [SubmitRequest] = []
    var extractedCalls: [(convId: String, beforeCount: Int, outputPath: String)] = []
    var turnStatesByConvId: [String: [TurnState]] = [:]
    var readySidebarIds: Set<String> = []
    var listReadyCalls: Int = 0
    var readCalls: Int = 0
    var submitErrorAtIndex: [Int: Error] = [:]
    var submitErrorOnce: Error?
    var beforeCardCountForFollowup: Int = 1
    var onSubmit: (@Sendable (SubmitRequest) -> Void)?
    var extractErrorOnceByConvId: [String: Error] = [:]
    var prepareClipboardCalls: Int = 0
    var onPrepareClipboard: (@Sendable () async throws -> Void)?
    private var nextId = 0

    func setSubmitErrorOnce(_ error: Error?) {
        submitErrorOnce = error
    }

    func getReadCalls() -> Int { readCalls }

    func setExtractErrorOnce(for convId: String, error: Error) {
        extractErrorOnceByConvId[convId] = error
    }

    func setOnPrepareClipboard(_ hook: (@Sendable () async throws -> Void)?) {
        onPrepareClipboard = hook
    }

    func getPrepareClipboardCalls() -> Int { prepareClipboardCalls }

    func prepareForClipboardOperation() async throws {
        prepareClipboardCalls += 1
        if let hook = onPrepareClipboard {
            try await hook()
        }
    }

    func setResponses(for convId: String, states: [TurnState]) {
        turnStatesByConvId[convId] = states
    }

    func setReadySidebarIds(_ ids: Set<String>) {
        readySidebarIds = ids
    }

    func setSubmitError(atZeroBasedIndex index: Int, error: Error) {
        submitErrorAtIndex[index] = error
    }

    func setOnSubmit(_ hook: @escaping @Sendable (SubmitRequest) -> Void) {
        onSubmit = hook
    }

    func doctor(includeModels: Bool, includeFolders: Bool) async -> DoctorReport {
        DoctorReport(
            ok: true,
            appInstalled: true,
            appRunning: true,
            axTrusted: true,
            focusPreserved: true,
            availableModels: includeModels ? ["auto", "hydrogen", "neon", "carbon"] : [],
            availableLevelsByModel: includeModels
                ? [
                    "auto": [],
                    "hydrogen": ["low", "medium", "high"],
                    "neon": ["low", "medium", "high"],
                    "carbon": ["low", "medium", "high"],
                ]
                : [:],
            authorizedFolders: includeFolders
                ? [AuthorizedFolderEntry(path: "/tmp/slot-1", name: "slot-1")]
                : [],
            notes: []
        )
    }

    func submit(_ request: SubmitRequest) async throws -> SubmitResult {
        if let err = submitErrorOnce {
            submitErrorOnce = nil
            throw err
        }
        let currentIdx = nextId
        nextId += 1
        if let err = submitErrorAtIndex[currentIdx] {
            throw err
        }
        submittedRequests.append(request)
        onSubmit?(request)
        let convId = request.conversation?.id ?? "conv-img-\(currentIdx + 1)"
        let beforeCards = request.conversation != nil ? beforeCardCountForFollowup : 0
        return SubmitResult(
            conversation: ConversationRef(id: convId, title: "Mock \(currentIdx + 1)"),
            appliedModel: request.model,
            appliedLevel: request.mode == .task ? nil : request.level,
            appliedMode: request.mode,
            appliedFolder: request.folder,
            beforeImageCardCount: beforeCards
        )
    }

    func read(_ conversation: ConversationRef) async throws -> TurnState {
        readCalls += 1
        if var seq = turnStatesByConvId[conversation.id], !seq.isEmpty {
            let next = seq.removeFirst()
            if !seq.isEmpty {
                turnStatesByConvId[conversation.id] = seq
            }
            return next
        }
        return .done(markdown: "", steps: [], imageCardCount: 1)
    }

    func waitForTurnSignal(_ conversation: ConversationRef, maxWait: TimeInterval) async {
        try? await Task.sleep(nanoseconds: UInt64(min(maxWait, 0.01) * 1_000_000_000))
    }

    func listReadySidebarConversationIds() async throws -> Set<String> {
        listReadyCalls += 1
        return readySidebarIds
    }

    func extractLatestImage(
        _ conv: ConversationRef,
        beforeCardCount: Int,
        outputPath: String,
        minShortEdge: Int
    ) async throws -> ExtractedImageResult {
        if let err = extractErrorOnceByConvId.removeValue(forKey: conv.id) {
            throw err
        }
        extractedCalls.append((conv.id, beforeCardCount, outputPath))
        let pngHeader = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00])
        let url = URL(fileURLWithPath: outputPath)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try pngHeader.write(to: url, options: .atomic)
        return ExtractedImageResult(
            savedTo: url.standardizedFileURL.path,
            width: 1408,
            height: 1024,
            byteCount: pngHeader.count,
            sha256Prefix: "deadbeef01234567"
        )
    }

    func getListReadyCalls() -> Int { listReadyCalls }
    func getExtractedCalls() -> [(convId: String, beforeCount: Int, outputPath: String)] {
        extractedCalls
    }
    func getSubmittedRequests() -> [SubmitRequest] { submittedRequests }
}

@Suite("Plan E Desktop Image Pipeline, Binary File Bus & Session Scope")
struct PlanEImagePipelineTests {
    private func makeTempDir(_ prefix: String) throws -> URL {
        let dir = URL(fileURLWithPath: "/tmp", isDirectory: true)
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func writeFakePNG(at url: URL, marker: UInt8 = 0x42) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let cs = CGColorSpaceCreateDeviceRGB()
        let ctx = try #require(
            CGContext(
                data: nil, width: 2, height: 2, bitsPerComponent: 8, bytesPerRow: 8,
                space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )
        )
        ctx.setFillColor(red: CGFloat(marker) / 255.0, green: 0.4, blue: 0.7, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: 2, height: 2))
        let img = try #require(ctx.makeImage())
        let buf = NSMutableData()
        let dest = try #require(
            CGImageDestinationCreateWithData(buf, UTType.png.identifier as CFString, 1, nil)
        )
        CGImageDestinationAddImage(dest, img, nil)
        #expect(CGImageDestinationFinalize(dest))
        try (buf as Data).write(to: url, options: .atomic)
    }

    // MARK: - RouteCompiler Plan E Tests

    @Test("RouteCompiler routes image to desktop ask_image, enforces 12-track cap, and guards binary full-slot")
    func routeCompilerImageAndBinaryRules() throws {
        // 1. Desktop command="image" routes to .askImage (pure desktop pool).
        let desktopImg = try RouteCompiler.compile(RouteCompileRequest(
            prompt: "Draw a cozy watercolor cat",
            profile: .power,
            command: "image",
            aspectRatio: "16:9",
            imageInputFiles: ["/tmp/ref.png"]
        ))
        #expect(desktopImg.tracks.count == 1)
        #expect(desktopImg.tracks[0].strategy == .askImage)
        #expect(desktopImg.tracks[0].strategy.usesSlot == false)
        #expect(desktopImg.tracks[0].mode == .ask)
        #expect(desktopImg.tracks[0].aspectRatio == "16:9")
        #expect(desktopImg.tracks[0].inputFiles == ["/tmp/ref.png"])

        // 2. Desktop image pool supports 1..12 tracks (first 6 run concurrently, 7..12 queue FIFO); >12 rejected.
        let twelveTasks = (1...12).map { ExplicitTrackInput(prompt: "Cat \($0)") }
        let twelvePlan = try RouteCompiler.compile(RouteCompileRequest(
            prompt: "",
            profile: .power,
            command: "image",
            explicitTrackInputs: twelveTasks
        ))
        #expect(twelvePlan.tracks.count == 12)
        #expect(twelvePlan.tracks.allSatisfy { $0.strategy == .askImage })

        let thirteenTasks = (1...13).map { ExplicitTrackInput(prompt: "Cat \($0)") }
        var capError: String?
        do {
            _ = try RouteCompiler.compile(RouteCompileRequest(
                prompt: "",
                profile: .power,
                command: "image",
                explicitTrackInputs: thirteenTasks
            ))
        } catch {
            capError = error.localizedDescription
        }
        #expect(capError?.contains("at most 12 tracks per batch") == true)

        // 3. Brainstorm / review lens fan-out is disabled on .askImage.
        let brainstormImg = try RouteCompiler.compile(RouteCompileRequest(
            prompt: "Brainstorm three poster styles",
            requestedIntent: .brainstorm,
            profile: .power,
            command: "image"
        ))
        #expect(brainstormImg.tracks.count == 1)
        #expect(brainstormImg.tracks[0].strategy == .askImage)

        // 4. Binary files with 0 idle slots still force .slotPack (never degrade to .ask!).
        let binaryFullSlot = try RouteCompiler.compile(RouteCompileRequest(
            prompt: "Inspect these screenshots",
            requestedIntent: .deep,
            profile: .power,
            hasBinaryFiles: true,
            hasIdleSlot: false,
            idleSlotCount: 0
        ))
        #expect(binaryFullSlot.tracks[0].strategy == .slotPack)
        #expect(binaryFullSlot.tracks[0].mode == .task)
    }

    // MARK: - WorkspaceEngine Binary & asName Tests

    @Test("WorkspaceEngine detects binary files, stages CoW with asName, and excludes binary from estimateContext")
    func workspaceBinaryDetectionCoWAndEstimateContext() async throws {
        let root = try makeTempDir("gdd-plane-ws")
        defer { try? FileManager.default.removeItem(at: root) }

        let dirA = root.appendingPathComponent("dirA", isDirectory: true)
        let dirB = root.appendingPathComponent("dirB", isDirectory: true)
        let pngA = dirA.appendingPathComponent("out.png")
        let pngB = dirB.appendingPathComponent("out.png")
        let nulBlob = root.appendingPathComponent("opaque.dat")
        let textFile = root.appendingPathComponent("notes.md")
        try writeFakePNG(at: pngA, marker: 0x11)
        try writeFakePNG(at: pngB, marker: 0x22)
        try Data([0x41, 0x42, 0x00, 0x43]).write(to: nulBlob)
        try "Plain UTF-8 text without NUL\n".write(to: textFile, atomically: true, encoding: .utf8)

        #expect(WorkspaceEngine.isBinaryFile(atPath: pngA.path) == true)
        #expect(WorkspaceEngine.isBinaryFile(atPath: nulBlob.path) == true)
        #expect(WorkspaceEngine.isBinaryFile(atPath: textFile.path) == false)

        // estimateContext excludes binary image bytes.
        let est = WorkspaceEngine.estimateContext(
            files: [
                ContextFileSpec(path: pngA.path, asName: "cand-a.png"),
                ContextFileSpec(path: textFile.path),
            ],
            repoDir: nil
        )
        #expect(est.bytes < 100)

        let ledger = try LedgerStore.persistent(
            stateDir: root.appendingPathComponent("state", isDirectory: true))
        let ws = WorkspaceEngine(
            ledger: ledger,
            slotsRoot: root.appendingPathComponent("slots", isDirectory: true),
            runsRoot: root.appendingPathComponent("runs", isDirectory: true)
        )
        _ = try ws.initSlots(count: 1)

        let acq = try await ws.acquireSlot(
            mode: "pack",
            runId: "job-bin-1",
            runNonce: "nonce-bin-1",
            brief: "Compare two images",
            inputFiles: [
                ContextFileSpec(path: pngA.path, asName: "cand-a.png"),
                ContextFileSpec(path: pngB.path, asName: "cand-b.png"),
            ]
        )
        let stagedA = URL(fileURLWithPath: acq.slotPath).appendingPathComponent("inputs/cand-a.png")
        let stagedB = URL(fileURLWithPath: acq.slotPath).appendingPathComponent("inputs/cand-b.png")
        #expect(try Data(contentsOf: stagedA) == Data(contentsOf: pngA))
        #expect(try Data(contentsOf: stagedB) == Data(contentsOf: pngB))
    }

    // MARK: - LedgerStore Plan E Tests

    @Test("LedgerStore exempts ask_image from auto-delete and decodes legacy RunRecord without Plan E fields")
    func ledgerAskImageExemptionAndBackwardCompat() throws {
        let root = try makeTempDir("gdd-plane-ledger")
        defer { try? FileManager.default.removeItem(at: root) }
        let ledger = try LedgerStore.persistent(stateDir: root)

        let imgRun = RunRecord(
            runId: "job-img-keep",
            conversationId: "c_img_keep",
            batchOutputDir: "/tmp/img-batch",
            trackIndex: 2,
            mode: .ask,
            strategy: .askImage,
            status: .done,
            deliveryState: .delivered,
            imageGenerated: true,
            imageWidth: 1408,
            imageHeight: 1024,
            imageByteCount: 12345,
            imageSha256Prefix: "0123456789abcdef",
            aspectRatio: "4:3",
            beforeImageCardCount: 0
        )
        try ledger.upsertRun(imgRun)
        // v5.7 guardrail 4: generated ask_image with `savedTo == nil` is protected from GC until saved to disk.
        #expect(ledger.isManagedConversationSafeForGC("c_img_keep") == false)
        _ = try ledger.mutateRun("job-img-keep") { $0.savedTo = "/tmp/img-batch/track-2.png" }
        #expect(ledger.isManagedConversationSafeForGC("c_img_keep") == true)

        let loaded = try #require(ledger.getRun("job-img-keep"))
        #expect(loaded.strategy == .askImage)
        #expect(loaded.batchOutputDir == "/tmp/img-batch")
        #expect(loaded.trackIndex == 2)
        #expect(loaded.imageGenerated == true)
        #expect(loaded.imageWidth == 1408)
        #expect(loaded.imageHeight == 1024)
        #expect(loaded.imageByteCount == 12345)
        #expect(loaded.imageSha256Prefix == "0123456789abcdef")
        #expect(loaded.aspectRatio == "4:3")

        // Backward-compatible JSON decode of an older RunRecord without Plan E keys.
        let legacyJSON = """
            {
              "runId": "job-legacy-1",
              "conversationId": "c_legacy",
              "title": "Old",
              "mode": "ask",
              "strategy": "ask",
              "model": "neon",
              "status": "done",
              "stage": "primary",
              "createdAt": 1700000000,
              "updatedAt": 1700000001
            }
            """
        let decoded = try JSONDecoder().decode(RunRecord.self, from: Data(legacyJSON.utf8))
        #expect(decoded.runId == "job-legacy-1")
        #expect(decoded.imageGenerated == nil)
        #expect(decoded.imageWidth == nil)
        #expect(decoded.aspectRatio == nil)
    }

    // MARK: - ExecutionPipeline & ToolSurface End-to-End Plan E Tests

    @Test("Multi-track ask_image uses zero-switch ready gating, isolates failures/refusals, and writes manifest.json")
    func multiTrackAskImageBatchManifestAndIsolation() async throws {
        let root = try makeTempDir("gdd-plane-batch")
        defer { try? FileManager.default.removeItem(at: root) }
        let outDir = root.appendingPathComponent("batch-out", isDirectory: true)
        let refImg = root.appendingPathComponent("ref-cat.png")
        try writeFakePNG(at: refImg)

        let driver = PlanEMockDriver()
        // Track 1 (conv-img-1): image generated.
        // Track 2 (index 1): submit throws error -> MUST NOT roll back Track 1 or stop Track 3!
        // Track 3 (conv-img-3): text-only refusal (imageCardCount == 0).
        await driver.setSubmitError(atZeroBasedIndex: 1, error: DriverError.unavailable("Transient UI hiccup"))
        await driver.setResponses(for: "conv-img-1", states: [.done(markdown: "", steps: [], imageCardCount: 1)])
        await driver.setResponses(
            for: "conv-img-3",
            states: [.done(markdown: "Sorry, cannot draw that.", steps: [], imageCardCount: 0)]
        )
        await driver.setReadySidebarIds(["conv-img-1", "conv-img-3"])

        let exec = try ToolExecutor(
            driver: driver,
            pollIntervalNanoseconds: 5_000_000,
            profileStateDir: root.appendingPathComponent("state", isDirectory: true),
            slotsRoot: root.appendingPathComponent("slots", isDirectory: true)
        )

        let agWin1 = DaemonClientIdentity(clientKind: .antigravity, sessionId: "antigravity-win-1")
        let agWin2 = DaemonClientIdentity(clientKind: .antigravity, sessionId: "antigravity-win-2")
        let codexSess = DaemonClientIdentity(clientKind: .codex, sessionId: "codex-session-99")

        let outcome = await exec.execute(
            name: "dispatch",
            arguments: .object([
                "command": .string("image"),
                "aspect_ratio": .string("1:1"),
                "output_dir": .string(outDir.path),
                "session_id": .string("antigravity-win-1"),
                "tasks": .array([
                    .object([
                        "prompt": .string("Draw cat 1"),
                        "role": .string("warm-watercolor"),
                        "input_files": .array([.string(refImg.path)]),
                    ]),
                    .object([
                        "prompt": .string("Draw cat 2"),
                        "role": .string("failing-track"),
                    ]),
                    .object([
                        "prompt": .string("Draw cat 3"),
                        "role": .string("refusal-track"),
                    ]),
                ]),
            ]),
            boundIdentity: agWin1
        )

        // Track 2 failed while Track 1 generated an image -> partial-success semantics.
        #expect(outcome.isError == false)
        #expect(outcome.payload["partial_failure"]?.boolValue == true)
        #expect(outcome.payload["succeeded_count"]?.intValue == 2)
        #expect(outcome.payload["generated_count"]?.intValue == 1)
        #expect(outcome.payload["refused_count"]?.intValue == 1)
        #expect(outcome.payload["session_id"]?.stringValue == "antigravity-win-1")
        #expect(await driver.getListReadyCalls() >= 1)

        let artifacts = try #require(outcome.payload["artifacts"]?.arrayValue)
        #expect(artifacts.count == 3)

        // Track 1 succeeded with extracted image.
        #expect(artifacts[0]["status"]?.stringValue == "done")
        #expect(artifacts[0]["image_generated"]?.boolValue == true)
        #expect(artifacts[0]["width"]?.intValue == 1408)
        #expect(artifacts[0]["height"]?.intValue == 1024)
        let saved1 = try #require(artifacts[0]["saved_to"]?.stringValue)
        #expect(FileManager.default.fileExists(atPath: saved1))

        // Track 2 failed cleanly without aborting siblings.
        #expect(artifacts[1]["status"]?.stringValue == "failed")
        #expect(artifacts[1]["error"]?.stringValue?.contains("Transient UI hiccup") == true)

        // Track 3 returned text-only refusal without writing an empty image file.
        #expect(artifacts[2]["status"]?.stringValue == "done")
        #expect(artifacts[2]["image_generated"]?.boolValue == false)
        #expect(artifacts[2]["note"]?.stringValue == "text_only_no_image_card")
        #expect(!FileManager.default.fileExists(atPath: outDir.appendingPathComponent("cand-03.png").path))

        // Verify atomic output_dir/manifest.json.
        let manifestPath = try #require(outcome.payload["manifest_path"]?.stringValue)
        let manifestData = try Data(contentsOf: URL(fileURLWithPath: manifestPath))
        let manifestObj = try JSONDecoder().decode(JSONValue.self, from: manifestData)
        #expect(manifestObj["schema"]?.stringValue == "gdd-image-batch/v1")
        #expect(manifestObj["artifacts"]?.arrayValue?.count == 3)

        // Follow-up in-place refinement on Track 1 from another Antigravity window succeeds via explicit job_id.
        let job1Id = try #require(artifacts[0]["job_id"]?.stringValue)
        let refinedPath = outDir.appendingPathComponent("cand-01-v2.png").path
        await driver.setResponses(for: "conv-img-1", states: [.done(markdown: "", steps: [], imageCardCount: 1)])
        let replyOut = await exec.execute(
            name: "continue",
            arguments: .object([
                "action": .string("reply"),
                "job_id": .string(job1Id),
                "prompt": .string("Make the lighting warmer"),
                "aspect_ratio": .string("16:9"),
                "input_files": .array([.string(refImg.path)]),
                "output_file": .string(refinedPath),
            ]),
            boundIdentity: agWin2
        )
        #expect(replyOut.isError == false)
        #expect(replyOut.payload["image_generated"]?.boolValue == true)
        #expect(FileManager.default.fileExists(atPath: refinedPath))

        let extracted = await driver.getExtractedCalls()
        #expect(extracted.last?.beforeCount == 1)
        let extractedPath = try #require(extracted.last?.outputPath)
        #expect(
            URL(fileURLWithPath: extractedPath).resolvingSymlinksInPath().path
                == URL(fileURLWithPath: refinedPath).resolvingSymlinksInPath().path
        )

        // Codex session is strictly blocked from accessing Antigravity run even by explicit job_id!
        let codexBlocked = await exec.execute(
            name: "continue",
            arguments: .object([
                "action": .string("wait"),
                "job_id": .string(job1Id),
            ]),
            boundIdentity: codexSess
        )
        #expect(codexBlocked.isError == true)
    }

    @Test("ToolSurface validates reference input_files and handles slot binary followup & binary output_file copy")
    func inputFilesValidationAndSlotBinaryFollowupAndOutput() async throws {
        let root = try makeTempDir("gdd-plane-slotbin")
        defer { try? FileManager.default.removeItem(at: root) }
        let driver = PlanEMockDriver()
        let exec = try ToolExecutor(
            driver: driver,
            pollIntervalNanoseconds: 5_000_000,
            profileStateDir: root.appendingPathComponent("state", isDirectory: true),
            slotsRoot: root.appendingPathComponent("slots", isDirectory: true)
        )

        // 1. Non-image extension in input_files is rejected.
        let txtFile = root.appendingPathComponent("not-an-image.txt")
        try "hello".write(to: txtFile, atomically: true, encoding: .utf8)
        let badExt = await exec.execute(
            name: "dispatch",
            arguments: .object([
                "command": .string("image"),
                "prompt": .string("Draw"),
                "input_files": .array([.string(txtFile.path)]),
            ])
        )
        #expect(badExt.isError == true)

        // 2. More than 6 reference images are rejected.
        var sevenImgs: [JSONValue] = []
        for i in 1...7 {
            let p = root.appendingPathComponent("r\(i).png")
            try writeFakePNG(at: p, marker: UInt8(i))
            sevenImgs.append(.string(p.path))
        }
        let tooManyRefs = await exec.execute(
            name: "dispatch",
            arguments: .object([
                "command": .string("image"),
                "prompt": .string("Draw"),
                "input_files": .array(sevenImgs),
            ])
        )
        #expect(tooManyRefs.isError == true)

        // 3. Active slot run followup with binary file stages CoW into slot/inputs/ without crashing,
        //    and explicit binary output_file copies raw PNG bytes atomically on completion!
        let refPng = root.appendingPathComponent("extra-ref.png")
        try writeFakePNG(at: refPng, marker: 0x77)
        let explicitPngOut = root.appendingPathComponent("final-export.png")

        let launchSlot = await exec.execute(
            name: "dispatch",
            arguments: .object([
                "prompt": .string("Process image in slot"),
                "intent": .string("build"),
                "slot_mode": .string("pack"),
                "output_file": .string(explicitPngOut.path),
                "detach": .bool(true),
            ])
        )
        let slotJobId = try #require(launchSlot.payload["job_id"]?.stringValue)
        let slotRec = try #require(exec.pipeline.ledger.getRun(slotJobId))
        let slotFolder = try #require(slotRec.folder)

        let followBin = await exec.execute(
            name: "continue",
            arguments: .object([
                "action": .string("reply"),
                "job_id": .string(slotJobId),
                "prompt": .string("Use this new reference"),
                "files": .array([
                    .object(["path": .string(refPng.path), "as_name": .string("extra-ref.png")])
                ]),
                "detach": .bool(true),
            ])
        )
        #expect(followBin.isError == false)
        let stagedInSlot = URL(fileURLWithPath: slotFolder).appendingPathComponent("inputs/extra-ref.png")
        #expect(try Data(contentsOf: stagedInSlot) == Data(contentsOf: refPng))

        // Write a binary PNG deliverable in slot/outputs/ and mark done via STATUS.json.
        let updatedRec = try #require(exec.pipeline.ledger.getRun(slotJobId))
        let slotOutPng = URL(fileURLWithPath: slotFolder).appendingPathComponent("outputs/result.png")
        try writeFakePNG(at: slotOutPng, marker: 0x99)
        let expectedOutBytes = try Data(contentsOf: slotOutPng)
        let doneBeacon = """
            {
              "schema":"gdd-slot-pack/v1",
              "run_nonce":"\(updatedRec.runNonce)",
              "status":"done",
              "summary":"Rendered PNG",
              "outputs":["outputs/result.png"]
            }
            """
        try doneBeacon.write(
            to: URL(fileURLWithPath: slotFolder).appendingPathComponent("STATUS.json"),
            atomically: true,
            encoding: .utf8
        )

        let waitSlot = await exec.execute(
            name: "continue",
            arguments: .object(["action": .string("wait"), "job_id": .string(slotJobId)])
        )
        #expect(waitSlot.isError == false)
        #expect(waitSlot.payload["status"]?.stringValue == "done")
        #expect(try Data(contentsOf: explicitPngOut) == expectedOutBytes)
    }

    // MARK: - Red-Team Regression Tests (P0/P1 Closure)

    @Test("Detached ask_image writes manifest.json, keeps trackIndex alignment, and harvests via keeper")
    func detachedAskImageManifestKeeperAndStaleQuery() async throws {
        let root = try makeTempDir("gdd-plane-detach")
        defer { try? FileManager.default.removeItem(at: root) }
        let outDir = root.appendingPathComponent("detached-batch", isDirectory: true)

        let driver = PlanEMockDriver()
        await driver.setResponses(for: "conv-img-1", states: [.done(markdown: "", steps: [], imageCardCount: 1)])
        await driver.setResponses(for: "conv-img-2", states: [.running(elapsed: 1.0)])
        await driver.setReadySidebarIds(["conv-img-1"])

        let exec = try ToolExecutor(
            driver: driver,
            pollIntervalNanoseconds: 5_000_000,
            profileStateDir: root.appendingPathComponent("state", isDirectory: true),
            slotsRoot: root.appendingPathComponent("slots", isDirectory: true)
        )

        let launch = await exec.execute(
            name: "dispatch",
            arguments: .object([
                "command": .string("image"),
                "output_dir": .string(outDir.path),
                "detach": .bool(true),
                "tasks": .array([
                    .object(["prompt": .string("Cat A"), "role": .string("style-a")]),
                    .object(["prompt": .string("Cat B"), "role": .string("style-b")]),
                ]),
            ])
        )
        #expect(launch.isError == false)
        let rawJobIds = try #require(launch.payload["job_ids"]?.arrayValue)
        let jobIds = rawJobIds.compactMap(\.stringValue)
        #expect(jobIds.count == 2)
        let rec1 = try #require(exec.pipeline.ledger.getRun(jobIds[0]))
        let rec2 = try #require(exec.pipeline.ledger.getRun(jobIds[1]))
        #expect(rec1.batchOutputDir != nil)
        #expect(rec1.trackIndex == 1)
        #expect(rec2.trackIndex == 2)

        // Background keeper harvests ready ask_image run (conv-img-1) without switching away.
        let tick = await exec.pipeline.tickBackgroundKeeper()
        #expect(tick.harvestedIds.contains(jobIds[0]))
        let afterTick1 = try #require(exec.pipeline.ledger.getRun(jobIds[0]))
        #expect(afterTick1.status == .done)
        #expect(afterTick1.deliveryState == .pendingDelivery)
        #expect(afterTick1.imageByteCount ?? 0 > 0)
        #expect(afterTick1.imageSha256Prefix?.count == 16)

        // Stale ask query includes ask_image runs.
        let stale = exec.pipeline.ledger.listStaleRunningAskRuns(
            olderThanCutoff: Date().timeIntervalSince1970 + 60)
        #expect(stale.contains { $0.runId == jobIds[1] })

        // Now finish track 2 and query in reverse order [job2, job1] -> candidate_id must stay aligned!
        await driver.setResponses(for: "conv-img-2", states: [.done(markdown: "", steps: [], imageCardCount: 1)])
        await driver.setReadySidebarIds(["conv-img-1", "conv-img-2"])
        let waited = await exec.execute(
            name: "continue",
            arguments: .object([
                "action": .string("wait"),
                "job_ids": .array([.string(jobIds[1]), .string(jobIds[0])]),
            ])
        )
        #expect(waited.isError == false)
        let arts = try #require(waited.payload["artifacts"]?.arrayValue)
        #expect(arts.count == 2)
        #expect(arts[0]["candidate_id"]?.stringValue == "cand-02")
        #expect(arts[1]["candidate_id"]?.stringValue == "cand-01")
        #expect(arts[0]["byte_count"]?.intValue ?? 0 > 0)
        #expect(arts[0]["sha256_prefix"]?.stringValue?.count == 16)

        let manifestPath = try #require(waited.payload["manifest_path"]?.stringValue)
        #expect(FileManager.default.fileExists(atPath: manifestPath))
        let mData = try Data(contentsOf: URL(fileURLWithPath: manifestPath))
        let mObj = try JSONDecoder().decode(JSONValue.self, from: mData)
        let mArts = try #require(mObj["artifacts"]?.arrayValue)
        #expect(mArts.count == 2)
        #expect(mArts[0]["candidate_id"]?.stringValue == "cand-01")
        #expect(mArts[1]["candidate_id"]?.stringValue == "cand-02")
    }

    @Test("Slot followup rejects image args, handles duplicate binary alias, and blocks path traversal")
    func slotFollowupGuardsDuplicateBinaryAndAliasTraversal() async throws {
        let root = try makeTempDir("gdd-plane-slotguard")
        defer { try? FileManager.default.removeItem(at: root) }
        let driver = PlanEMockDriver()
        let exec = try ToolExecutor(
            driver: driver,
            pollIntervalNanoseconds: 5_000_000,
            profileStateDir: root.appendingPathComponent("state", isDirectory: true),
            slotsRoot: root.appendingPathComponent("slots", isDirectory: true)
        )

        // Direct alias validation redlines.
        for bad in ["", ".", "..", ".env", ".git", "../x.png", "a/b.png", "a\\b.png", "bad\u{0000}.png"] {
            #expect(throws: SecurityError.self) {
                _ = try WorkspaceEngine.validateSafeInputAlias(bad)
            }
        }
        #expect(try WorkspaceEngine.validateSafeInputAlias("ref-01.png") == "ref-01.png")

        let ref1 = root.appendingPathComponent("v1.png")
        let ref2 = root.appendingPathComponent("v2.png")
        try writeFakePNG(at: ref1, marker: 0x22)
        try writeFakePNG(at: ref2, marker: 0x88)

        let launch = await exec.execute(
            name: "dispatch",
            arguments: .object([
                "prompt": .string("Slot work"),
                "intent": .string("build"),
                "slot_mode": .string("pack"),
                "detach": .bool(true),
            ])
        )
        let slotJobId = try #require(launch.payload["job_id"]?.stringValue)
        let slotFolder = try #require(exec.pipeline.ledger.getRun(slotJobId)?.folder)

        // P0-2: Passing input_files or aspect_ratio to a slot run MUST fail and NEVER mutate strategy.
        let badImgArg = await exec.execute(
            name: "continue",
            arguments: .object([
                "action": .string("reply"),
                "job_id": .string(slotJobId),
                "prompt": .string("Add image"),
                "input_files": .array([.string(ref1.path)]),
                "detach": .bool(true),
            ])
        )
        #expect(badImgArg.isError == true)
        #expect(exec.pipeline.ledger.getRun(slotJobId)?.strategy == .slotPack)

        // P0-5: Path traversal / hidden alias rejected.
        let badAlias = await exec.execute(
            name: "continue",
            arguments: .object([
                "action": .string("reply"),
                "job_id": .string(slotJobId),
                "prompt": .string("Inject bad alias"),
                "files": .array([
                    .object(["path": .string(ref1.path), "as_name": .string("../escape.png")])
                ]),
                "detach": .bool(true),
            ])
        )
        #expect(badAlias.isError == true)

        // P0-5: Second upload with the exact same as_name overwrites cleanly without crashing.
        let up1 = await exec.execute(
            name: "continue",
            arguments: .object([
                "action": .string("reply"),
                "job_id": .string(slotJobId),
                "prompt": .string("Upload v1"),
                "files": .array([
                    .object(["path": .string(ref1.path), "as_name": .string("hero.png")])
                ]),
                "detach": .bool(true),
            ])
        )
        #expect(up1.isError == false)
        let up2 = await exec.execute(
            name: "continue",
            arguments: .object([
                "action": .string("reply"),
                "job_id": .string(slotJobId),
                "prompt": .string("Upload v2"),
                "files": .array([
                    .object(["path": .string(ref2.path), "as_name": .string("hero.png")])
                ]),
                "detach": .bool(true),
            ])
        )
        #expect(up2.isError == false)
        let stagedHero = URL(fileURLWithPath: slotFolder).appendingPathComponent("inputs/hero.png")
        #expect(try Data(contentsOf: stagedHero) == Data(contentsOf: ref2))
    }

    @Test("Input validation blocks webp, corrupt image header, non-image output_dir, and binary markdown overwrite")
    func inputValidationAndBinaryMarkdownGuard() async throws {
        let root = try makeTempDir("gdd-plane-guards")
        defer { try? FileManager.default.removeItem(at: root) }
        let driver = PlanEMockDriver()
        let exec = try ToolExecutor(
            driver: driver,
            pollIntervalNanoseconds: 5_000_000,
            profileStateDir: root.appendingPathComponent("state", isDirectory: true),
            slotsRoot: root.appendingPathComponent("slots", isDirectory: true)
        )

        // 1. .webp output_file rejected upfront.
        let webpOut = await exec.execute(
            name: "dispatch",
            arguments: .object([
                "command": .string("image"),
                "prompt": .string("Draw"),
                "output_file": .string(root.appendingPathComponent("x.webp").path),
            ])
        )
        #expect(webpOut.isError == true)

        // 2. Non-image command rejects output_dir, aspect_ratio, and Task/slot input_files.
        let badOutDir = await exec.execute(
            name: "dispatch",
            arguments: .object([
                "prompt": .string("Hello"),
                "output_dir": .string(root.appendingPathComponent("out").path),
            ])
        )
        #expect(badOutDir.isError == true)

        let badAspect = await exec.execute(
            name: "dispatch",
            arguments: .object([
                "prompt": .string("Hello"),
                "aspect_ratio": .string("1:1"),
            ])
        )
        #expect(badAspect.isError == true)

        let goodPng = root.appendingPathComponent("valid.png")
        try writeFakePNG(at: goodPng, marker: 0x33)
        let badSlotInput = await exec.execute(
            name: "dispatch",
            arguments: .object([
                "prompt": .string("Hello"),
                "slot_mode": .string("pack"),
                "input_files": .array([.string(goodPng.path)]),
            ])
        )
        #expect(badSlotInput.isError == true)

        // 3. Corrupt PNG bytes fail header validation.
        let corruptPng = root.appendingPathComponent("corrupt.png")
        try Data("not a real png".utf8).write(to: corruptPng)
        let corruptRes = await exec.execute(
            name: "dispatch",
            arguments: .object([
                "command": .string("image"),
                "prompt": .string("Draw"),
                "input_files": .array([.string(corruptPng.path)]),
            ])
        )
        #expect(corruptRes.isError == true)

        // 4. Desktop image rejects binary files in 'files' param.
        let binInFiles = await exec.execute(
            name: "dispatch",
            arguments: .object([
                "command": .string("image"),
                "prompt": .string("Draw"),
                "files": .array([.string(goodPng.path)]),
            ])
        )
        #expect(binInFiles.isError == true)

        // 5. Slot run with binary output_file MUST NOT overwrite it with markdown when binary is missing.
        let missingPng = root.appendingPathComponent("never-text.png")
        let slotRun = await exec.execute(
            name: "dispatch",
            arguments: .object([
                "prompt": .string("Build report"),
                "intent": .string("build"),
                "slot_mode": .string("pack"),
                "output_file": .string(missingPng.path),
                "detach": .bool(true),
            ])
        )
        let slotId = try #require(slotRun.payload["job_id"]?.stringValue)
        let slotRec = try #require(exec.pipeline.ledger.getRun(slotId))
        let slotFolder = try #require(slotRec.folder)
        let doneBeacon = """
            {
              "schema":"gdd-slot-pack/v1",
              "run_nonce":"\(slotRec.runNonce)",
              "status":"done",
              "summary":"Only text",
              "outputs":[]
            }
            """
        try doneBeacon.write(
            to: URL(fileURLWithPath: slotFolder).appendingPathComponent("STATUS.json"),
            atomically: true, encoding: .utf8
        )
        let waited = await exec.execute(
            name: "continue",
            arguments: .object(["action": .string("wait"), "job_id": .string(slotId)])
        )
        #expect(!FileManager.default.fileExists(atPath: missingPng.path))
        #expect(waited.payload["error"]?.stringValue?.contains("output_file_binary_missing") == true)

        // 6. Plain-text followup on ask_image keeps Generate Image enabled by default (clearImageGenTool=false),
        //    still gracefully handles text-only responses, and unknown-ledger image followup persists strategy == .askImage.
        let imgLaunch = await exec.execute(
            name: "dispatch",
            arguments: .object(["command": .string("image"), "prompt": .string("Cat")])
        )
        let imgJobId = try #require(imgLaunch.payload["job_id"]?.stringValue)
        await driver.setResponses(
            for: exec.pipeline.ledger.getRun(imgJobId)!.conversationId,
            states: [.done(markdown: "Just text explanation.", steps: [], imageCardCount: 0)]
        )
        let plainReply = await exec.execute(
            name: "continue",
            arguments: .object([
                "action": .string("reply"),
                "job_id": .string(imgJobId),
                "prompt": .string("Explain the color palette"),
            ])
        )
        #expect(plainReply.isError == false)
        let lastReqs = await driver.getSubmittedRequests()
        #expect(lastReqs.last?.imageGen != nil)
        #expect(lastReqs.last?.clearImageGenTool == false)

        let orphanImgReply = try await exec.pipeline.followup(
            runId: nil, conversationId: "conv-orphan-99", prompt: "Draw sunset",
            approveButton: nil, noWait: true, aspectRatio: "16:9"
        )
        #expect(orphanImgReply.strategy == .askImage)
        #expect(orphanImgReply.aspectRatio == "16:9")
    }

    @Test("Round-2 Carbon P1 regressions: existing output_dir, text followup, inputs symlink, binary ask guard")
    func round2CarbonP1Regressions() async throws {
        let root = try makeTempDir("gdd-plane-r2")
        defer { try? FileManager.default.removeItem(at: root) }
        let driver = PlanEMockDriver()
        let exec = try ToolExecutor(
            driver: driver,
            pollIntervalNanoseconds: 5_000_000,
            profileStateDir: root.appendingPathComponent("state", isDirectory: true),
            slotsRoot: root.appendingPathComponent("slots", isDirectory: true)
        )

        // P1-1: Existing directory accepted as output_dir; existing regular file rejected; compare tracks get cand-XX.
        let existingDir = root.appendingPathComponent("existing-out-dir", isDirectory: true)
        try FileManager.default.createDirectory(at: existingDir, withIntermediateDirectories: true)
        let batchOk = await exec.execute(
            name: "dispatch",
            arguments: .object([
                "command": .string("image"),
                "tasks": .array([.string("Cat 1"), .string("Cat 2")]),
                "output_dir": .string(existingDir.path),
                "detach": .bool(true),
            ])
        )
        #expect(batchOk.isError == false)
        let existingFile = root.appendingPathComponent("not-a-dir.txt")
        try Data("file".utf8).write(to: existingFile)
        let fileAsDir = await exec.execute(
            name: "dispatch",
            arguments: .object([
                "command": .string("image"),
                "prompt": .string("Cat"),
                "output_dir": .string(existingFile.path),
            ])
        )
        #expect(fileAsDir.isError == true)

        // P1-2: Plain-text followup on ask_image with .md output_file writes Markdown, sets clearImageGenTool=true,
        // and reply without output_file clears old outputFile so round-1 image is never overwritten.
        let r1Png = root.appendingPathComponent("round1.png")
        let imgRes = await exec.execute(
            name: "dispatch",
            arguments: .object([
                "command": .string("image"),
                "prompt": .string("Draw cat"),
                "output_file": .string(r1Png.path),
            ])
        )
        #expect(imgRes.isError == false)
        let r1Bytes = try Data(contentsOf: r1Png)
        let jobId = try #require(imgRes.payload["job_id"]?.stringValue)
        let convId = try #require(exec.pipeline.ledger.getRun(jobId)?.conversationId)

        let paletteMd = root.appendingPathComponent("palette.md")
        await driver.setResponses(
            for: convId,
            states: [.done(markdown: "| Color | Hex |\n|---|---|", steps: [], imageCardCount: 0)]
        )
        let mdReply = await exec.execute(
            name: "continue",
            arguments: .object([
                "action": .string("reply"),
                "job_id": .string(jobId),
                "prompt": .string("List color hexes"),
                "output_file": .string(paletteMd.path),
            ])
        )
        #expect(mdReply.isError == false)
        #expect(FileManager.default.fileExists(atPath: paletteMd.path))
        #expect(try String(contentsOf: paletteMd, encoding: .utf8).contains("| Color |"))
        let reqsAfterMd = await driver.getSubmittedRequests()
        #expect(reqsAfterMd.last?.imageGen == nil)
        #expect(reqsAfterMd.last?.clearImageGenTool == true)

        // Reply without output_file must clear previous outputFile so round1.png is untouched.
        await driver.setResponses(
            for: convId,
            states: [.done(markdown: "", steps: [], imageCardCount: 1)]
        )
        let noOutReply = await exec.execute(
            name: "continue",
            arguments: .object([
                "action": .string("reply"),
                "job_id": .string(jobId),
                "prompt": .string("Another angle"),
            ])
        )
        #expect(noOutReply.isError == false)
        #expect(try Data(contentsOf: r1Png) == r1Bytes)
        #expect(noOutReply.payload["saved_to"]?.stringValue != r1Png.path)

        // P1-4: Active slot followup binary staging rejects symlinked slotPath/inputs directory.
        let slotRes = await exec.execute(
            name: "dispatch",
            arguments: .object([
                "prompt": .string("Work in slot"),
                "slot_mode": .string("pack"),
                "detach": .bool(true),
            ])
        )
        let slotJobId = try #require(slotRes.payload["job_id"]?.stringValue)
        let slotPath = try #require(exec.pipeline.ledger.getRun(slotJobId)?.folder)
        let escapeDir = root.appendingPathComponent("outside-target", isDirectory: true)
        try FileManager.default.createDirectory(at: escapeDir, withIntermediateDirectories: true)
        let slotInputs = URL(fileURLWithPath: slotPath).appendingPathComponent("inputs")
        try? FileManager.default.removeItem(at: slotInputs)
        try FileManager.default.createSymbolicLink(atPath: slotInputs.path, withDestinationPath: escapeDir.path)
        let refPng = root.appendingPathComponent("inject.png")
        try writeFakePNG(at: refPng, marker: 0x44)
        let symArgs: JSONValue = .object([
            "action": .string("reply"),
            "job_id": .string(slotJobId),
            "prompt": .string("Check file"),
            "files": .array([.string(refPng.path)]),
            "detach": .bool(true),
        ])
        let symFollowup = await exec.execute(name: "continue", arguments: symArgs)
        #expect(symFollowup.isError == true)
        #expect(!FileManager.default.fileExists(atPath: escapeDir.appendingPathComponent("inject.png").path))

        // P1-5: Plain Ask run with binary .png output_file MUST NOT overwrite with plain text; .gif rejected on image.
        let nextPlainAskConvId = "conv-img-\(await driver.getSubmittedRequests().count + 1)"
        await driver.setResponses(
            for: nextPlainAskConvId,
            states: [.done(markdown: "Just text answer", steps: [], imageCardCount: 0)]
        )
        let badAskPng = root.appendingPathComponent("plain-ask.png")
        let askArgs: JSONValue = .object([
            "prompt": .string("Just text answer"),
            "output_file": .string(badAskPng.path),
        ])
        let askRes = await exec.execute(name: "dispatch", arguments: askArgs)
        #expect(!FileManager.default.fileExists(atPath: badAskPng.path))
        #expect(askRes.payload["saved_to"] == .null || askRes.payload["saved_to"] == nil)

        let gifArgs: JSONValue = .object([
            "command": .string("image"),
            "prompt": .string("Cat"),
            "output_file": .string(root.appendingPathComponent("out.gif").path),
        ])
        let badGif = await exec.execute(name: "dispatch", arguments: gifArgs)
        #expect(badGif.isError == true)
    }

    @Test("Round-3 P1-R3-1 & Carbon P2-4: text output_file protected on unexpected image and convId slot pdf reply")
    func round3AskImageTextOutputProtectionAndConvIdSlotReply() async throws {
        let root = try makeTempDir("gdd-plane-r3-guards")
        defer { try? FileManager.default.removeItem(at: root) }
        let driver = PlanEMockDriver()
        let exec = try ToolExecutor(
            driver: driver,
            pollIntervalNanoseconds: 5_000_000,
            profileStateDir: root.appendingPathComponent("state", isDirectory: true),
            slotsRoot: root.appendingPathComponent("slots", isDirectory: true)
        )

        // 1. Plain-text followup on ask_image with .md output_file where model STILL returns an image card:
        //    must NEVER overwrite .md with PNG bytes; must write clean text to .md and save PNG separately.
        let r1Png = root.appendingPathComponent("base.png")
        let imgRes = await exec.execute(
            name: "dispatch",
            arguments: .object([
                "command": .string("image"),
                "prompt": .string("Draw orange cat"),
                "output_file": .string(r1Png.path),
            ])
        )
        #expect(imgRes.isError == false)
        let jobId = try #require(imgRes.payload["job_id"]?.stringValue)
        let convId = try #require(exec.pipeline.ledger.getRun(jobId)?.conversationId)

        let notesMd = root.appendingPathComponent("unexpected-img.md")
        await driver.setResponses(
            for: convId,
            states: [.done(markdown: "Palette summary: warm amber", steps: [], imageCardCount: 1)]
        )
        let replyRes = await exec.execute(
            name: "continue",
            arguments: .object([
                "action": .string("reply"),
                "job_id": .string(jobId),
                "prompt": .string("Summarize color palette"),
                "output_file": .string(notesMd.path),
            ])
        )
        #expect(replyRes.isError == false)
        let mdContent = try String(contentsOf: notesMd, encoding: .utf8)
        #expect(mdContent == "Palette summary: warm amber")
        let savedImgPath = try #require(replyRes.payload["saved_to"]?.stringValue)
        #expect(savedImgPath != notesMd.path)
        #expect(savedImgPath.hasSuffix(".png"))
        #expect(FileManager.default.fileExists(atPath: savedImgPath))

        // 2. Active slot run replied via conversation_id only with .pdf output_file is NOT misclassified as askImage.
        let slotRes = await exec.execute(
            name: "dispatch",
            arguments: .object([
                "prompt": .string("Export brochure"),
                "slot_mode": .string("pack"),
                "detach": .bool(true),
            ])
        )
        let slotJobId = try #require(slotRes.payload["job_id"]?.stringValue)
        let slotConvId = try #require(exec.pipeline.ledger.getRun(slotJobId)?.conversationId)
        let pdfOut = root.appendingPathComponent("brochure.pdf")
        let slotReplyByConv = await exec.execute(
            name: "continue",
            arguments: .object([
                "action": .string("reply"),
                "conversation_id": .string(slotConvId),
                "prompt": .string("Regenerate pdf"),
                "output_file": .string(pdfOut.path),
                "detach": .bool(true),
            ])
        )
        #expect(slotReplyByConv.isError == false)
    }

    @Test(
        "Orthogonal plain-Ask reference images stay .ask without enabling Generate Image chip across dispatch & reply"
    )
    func orthogonalPlainAskReferenceImages() async throws {
        let root = try makeTempDir("gdd-plane-ask-refimg")
        defer { try? FileManager.default.removeItem(at: root) }
        let driver = PlanEMockDriver()
        let exec = try ToolExecutor(
            driver: driver,
            pollIntervalNanoseconds: 5_000_000,
            profileStateDir: root.appendingPathComponent("state", isDirectory: true),
            slotsRoot: root.appendingPathComponent("slots", isDirectory: true)
        )

        let ref1 = root.appendingPathComponent("ui-v1.png")
        let ref2 = root.appendingPathComponent("ui-v2.png")
        try writeFakePNG(at: ref1, marker: 0x51)
        try writeFakePNG(at: ref2, marker: 0x52)
        let canonRef1 = try Security.validateReferenceImageFiles([ref1.path])[0]
        let canonRef2 = try Security.validateReferenceImageFiles([ref2.path])[0]
        await driver.setResponses(
            for: "conv-img-1", states: [.done(markdown: "Layout critique v1", steps: [])])
        await driver.setResponses(
            for: "conv-img-3", states: [.done(markdown: "Header review ok", steps: [])])
        await driver.setResponses(
            for: "conv-img-4", states: [.done(markdown: "Footer review ok", steps: [])])

        // 1. Plain Ask with a design/build-sounding prompt + input_files must stay `.ask` (no Generate Image chip).
        let askOut = await exec.execute(
            name: "dispatch",
            arguments: .object([
                "prompt": .string("帮我分析这张页面布局并给出修改建议"),
                "input_files": .array([.string(ref1.path)]),
            ])
        )
        #expect(askOut.isError == false)
        #expect(askOut.payload["strategy"]?.stringValue == "ask")
        #expect(askOut.payload["mode"]?.stringValue == "ask")
        #expect(askOut.payload["image_generated"] == nil)
        #expect(askOut.payload["markdown"]?.stringValue == "Layout critique v1")
        let jobId = try #require(askOut.payload["job_id"]?.stringValue)
        let firstReq = try #require(await driver.submittedRequests.last)
        #expect(firstReq.mode == .ask)
        #expect(firstReq.imageGen == nil)
        #expect(firstReq.referenceImages == [canonRef1])
        #expect(firstReq.effectiveReferenceImages == [canonRef1])

        // 2. Follow-up reply on plain Ask with new input_files + .md output_file stays `.ask` & saves text.
        await driver.setResponses(
            for: "conv-img-1", states: [.done(markdown: "Typography comparison v2", steps: [])])
        let notesMd = root.appendingPathComponent("compare.md")
        let replyOut = await exec.execute(
            name: "continue",
            arguments: .object([
                "action": .string("reply"),
                "job_id": .string(jobId),
                "prompt": .string("对比第二版截图的字号层级"),
                "input_files": .array([.string(ref2.path)]),
                "output_file": .string(notesMd.path),
            ])
        )
        #expect(replyOut.isError == false)
        #expect(replyOut.payload["strategy"]?.stringValue == "ask")
        let replyReq = try #require(await driver.submittedRequests.last)
        #expect(replyReq.mode == .ask)
        #expect(replyReq.imageGen == nil)
        #expect(replyReq.referenceImages == [canonRef2])
        #expect(try String(contentsOf: notesMd, encoding: .utf8) == "Typography comparison v2")

        // 3. Per-task input_files on plain Ask tasks works, while aspect_ratio & Task mode are rejected.
        let multiAsk = await exec.execute(
            name: "dispatch",
            arguments: .object([
                "tasks": .array([
                    .object([
                        "prompt": .string("Review header"),
                        "input_files": .array([.string(ref1.path)]),
                    ]),
                    .object([
                        "prompt": .string("Review footer"),
                        "input_files": .array([.string(ref2.path)]),
                    ]),
                ])
            ])
        )
        #expect(multiAsk.isError == false)
        let allReqs = await driver.submittedRequests
        #expect(allReqs.suffix(2).allSatisfy { $0.imageGen == nil && $0.referenceImages.count == 1 })

        let badTaskMode = await exec.execute(
            name: "dispatch",
            arguments: .object([
                "mode": .string("task"),
                "prompt": .string("Check image"),
                "input_files": .array([.string(ref1.path)]),
            ])
        )
        #expect(badTaskMode.isError == true)

        let badPerTaskRatio = await exec.execute(
            name: "dispatch",
            arguments: .object([
                "tasks": .array([
                    .object([
                        "prompt": .string("Review"),
                        "aspect_ratio": .string("16:9"),
                        "input_files": .array([.string(ref1.path)]),
                    ])
                ])
            ])
        )
        #expect(badPerTaskRatio.isError == true)

        // 4. R5 P1-5: Plain Ask with input_files + >16KB text file stays `.ask` (never auto-escalates to slot).
        let bigLog = root.appendingPathComponent("big-context.txt")
        try String(repeating: "log line 0123456789abcdef\n", count: 800)
            .write(to: bigLog, atomically: true, encoding: .utf8)
        await driver.setResponses(
            for: "conv-img-5", states: [.done(markdown: "Big context image review ok", steps: [])])
        let bigAsk = await exec.execute(
            name: "dispatch",
            arguments: .object([
                "prompt": .string("Check screenshot against log"),
                "input_files": .array([.string(ref1.path)]),
                "files": .array([.string(bigLog.path)]),
            ])
        )
        #expect(bigAsk.isError == false)
        #expect(bigAsk.payload["strategy"]?.stringValue == "ask")

        // 5. R5 P2-1 & P2-4: Plain Ask reply rejects .png output_file & output_dir upfront; API media rejects tasks.
        let badPlainBinOut = await exec.execute(
            name: "continue",
            arguments: .object([
                "action": .string("reply"),
                "job_id": .string(jobId),
                "prompt": .string("Summarize"),
                "output_file": .string(root.appendingPathComponent("nope.png").path),
            ])
        )
        #expect(badPlainBinOut.isError == true)

        let badReplyOutDir = await exec.execute(
            name: "continue",
            arguments: .object([
                "action": .string("reply"),
                "job_id": .string(jobId),
                "prompt": .string("Summarize"),
                "output_dir": .string(root.path),
            ])
        )
        #expect(badReplyOutDir.isError == true)

        let unsupportedCmd = await exec.execute(
            name: "dispatch",
            arguments: .object([
                "command": .string("analyze"),
                "prompt": .string("Analyze clip"),
            ])
        )
        #expect(unsupportedCmd.isError == true)
    }

    @Test(
        "v5.3.0 P0/P1: Plain-text image followup keeps Generate Image chip & derives sibling _edit1 path; image quota cooldown does not poison carbon tier"
    )
    func imagePlainTextFollowupPreservesChipAndQuotaCooldownIsolation() async throws {
        let root = try makeTempDir("gdd-v530-img-p0")
        defer { try? FileManager.default.removeItem(at: root) }
        let driver = PlanEMockDriver()
        let exec = try ToolExecutor(
            driver: driver,
            pollIntervalNanoseconds: 5_000_000,
            profileStateDir: root.appendingPathComponent("state", isDirectory: true),
            slotsRoot: root.appendingPathComponent("slots", isDirectory: true)
        )

        // 1. Round 1 image generation into explicit output_dir.
        let batchDir = root.appendingPathComponent("batch", isDirectory: true)
        let r1 = await exec.execute(
            name: "dispatch",
            arguments: .object([
                "command": .string("image"),
                "prompt": .string("Draw orange cat wearing blue hat"),
                "aspect_ratio": .string("16:9"),
                "output_dir": .string(batchDir.path),
            ])
        )
        #expect(r1.isError == false)
        let jobId = try #require(r1.payload["job_id"]?.stringValue)
        let r1Saved = try #require(r1.payload["saved_to"]?.stringValue)
        let r1Bytes = try Data(contentsOf: URL(fileURLWithPath: r1Saved))
        let convId = try #require(exec.pipeline.ledger.getRun(jobId)?.conversationId)

        // 2. Round 2 plain-text edit reply WITHOUT output_file/aspect_ratio/input_files MUST keep imageGen enabled!
        await driver.setResponses(
            for: convId,
            states: [.done(markdown: "", steps: [], imageCardCount: 2)]
        )
        let r2 = await exec.execute(
            name: "continue",
            arguments: .object([
                "action": .string("reply"),
                "job_id": .string(jobId),
                "prompt": .string("Change the hat to red and add warm sunset"),
            ])
        )
        #expect(r2.isError == false)
        let reqs = await driver.getSubmittedRequests()
        let editReq = try #require(reqs.last)
        #expect(editReq.clearImageGenTool == false)
        #expect(editReq.imageGen != nil)
        #expect(editReq.imageGen?.aspectRatio == "16:9")

        // Round 2 saves to sibling _edit1.png inside batchDir without overwriting round 1, and preserves batchOutputDir.
        let r2Saved = try #require(r2.payload["saved_to"]?.stringValue)
        #expect(r2Saved != r1Saved)
        #expect(r2Saved.contains("_edit1.png"))
        #expect(
            URL(fileURLWithPath: r2Saved).deletingLastPathComponent().path
                == URL(fileURLWithPath: r1Saved).deletingLastPathComponent().path)
        #expect(try Data(contentsOf: URL(fileURLWithPath: r1Saved)) == r1Bytes)
        #expect(exec.pipeline.ledger.getRun(jobId)?.batchOutputDir != nil)

        // 3. Image quota rate-limit cools "ask_image" only and never poisons "carbon" text/code tier.
        //    (r1 used nextId=0, r2 followup incremented nextId=1, so this new dispatch gets conv-img-3.)
        await driver.setResponses(
            for: "conv-img-3",
            states: [.failed(reason: "You have reached your image generation quota limit. Please try again later.")]
        )
        let quotaRes = await exec.execute(
            name: "dispatch",
            arguments: .object([
                "command": .string("image"),
                "prompt": .string("Draw sunset"),
            ])
        )
        #expect(quotaRes.payload["status"]?.stringValue == "failed")
        let cooldowns = exec.pipeline.ledger.activeCooldowns()
        #expect(cooldowns["ask_image"] != nil)
        #expect(cooldowns["carbon"] == nil)
        #expect(cooldowns["neon"] == nil)
        #expect(cooldowns["hydrogen"] == nil)

        // 4. Multi-track plain Ask wait uses zero-switch readSidebarReadySnapshot gating.
        let beforeSnapCalls = await driver.listReadyCalls
        await driver.setResponses(for: "conv-img-4", states: [.done(markdown: "Track A done", steps: [])])
        await driver.setResponses(for: "conv-img-5", states: [.done(markdown: "Track B done", steps: [])])
        await driver.setReadySidebarIds(["conv-img-4", "conv-img-5"])
        let multiAsk = await exec.execute(
            name: "dispatch",
            arguments: .object([
                "tasks": .array([.string("Analyze option A"), .string("Analyze option B")]),
                "mode": .string("ask"),
                "slot_mode": .string("none"),
            ])
        )
        #expect(multiAsk.isError == false)
        let afterSnapCalls = await driver.listReadyCalls
        #expect(afterSnapCalls > beforeSnapCalls)
    }

    @Test(
        "v5.3.0 blind-review regressions: ask_image cooldown blocks image only, 0755 dir preserved, extensionless followup, .md clears image chip, keeper 30s stale poll, GDD_SNAPSHOT_GC=0 DB prune, and BFS slot activity"
    )
    func blindReviewImageCooldownPermissionsStrategyAndBFSRegressions() async throws {
        let root = try makeTempDir("gdd-v530-br")
        defer { try? FileManager.default.removeItem(at: root) }
        let driver = PlanEMockDriver()
        let stateDir = root.appendingPathComponent("state", isDirectory: true)
        try GDDConfigStore.update(stateDir: stateDir) { $0.snapshotGC.enabled = false }
        let exec = try ToolExecutor(
            driver: driver,
            pollIntervalNanoseconds: 5_000_000,
            profileStateDir: stateDir,
            slotsRoot: root.appendingPathComponent("slots", isDirectory: true)
        )

        // Doctor echoes unified config snapshot & source.
        let docRes = await exec.execute(name: "inspect", arguments: .object(["scope": .string("doctor")]))
        #expect(docRes.payload["config"]?["source"]?.stringValue == "config.json")
        #expect(docRes.payload["config"]?["snapshot_gc"]?["enabled"]?.boolValue == false)

        // 1. Existing 0755 output_dir stays 0755 when writing image + manifest.json (manifest.json itself is 0600).
        let sharedDir = root.appendingPathComponent("shared-out", isDirectory: true)
        try FileManager.default.createDirectory(at: sharedDir, withIntermediateDirectories: true)
        _ = Darwin.chmod(sharedDir.path, 0o755)
        let r1 = await exec.execute(
            name: "dispatch",
            arguments: .object([
                "command": .string("image"),
                "prompt": .string("Draw blue cat"),
                "output_dir": .string(sharedDir.path),
            ])
        )
        #expect(r1.isError == false)
        var dirSt = Darwin.stat()
        #expect(Darwin.lstat(sharedDir.path, &dirSt) == 0)
        #expect((dirSt.st_mode & 0o777) == 0o755)
        let manifestPath = sharedDir.appendingPathComponent("manifest.json").path
        var manifestSt = Darwin.stat()
        #expect(Darwin.lstat(manifestPath, &manifestSt) == 0)
        #expect((manifestSt.st_mode & 0o777) == 0o600)

        // 2. Extensionless previousOutputFile derives _edit1.png; explicit .md followup switches strategy back to .ask.
        let derivedNoExt = ExecutionPipeline.deriveFollowupImageOutputPath(
            previousOutputFile: sharedDir.appendingPathComponent("poster").path,
            batchOutputDir: nil
        )
        #expect(derivedNoExt?.hasSuffix("/poster_edit1.png") == true)

        let jobId = try #require(r1.payload["job_id"]?.stringValue)
        let convId = try #require(exec.pipeline.ledger.getRun(jobId)?.conversationId)
        let notesMd = sharedDir.appendingPathComponent("notes.md")
        await driver.setResponses(for: convId, states: [.done(markdown: "Palette notes", steps: [], imageCardCount: 0)])
        let mdFollow = await exec.execute(
            name: "continue",
            arguments: .object([
                "action": .string("reply"),
                "job_id": .string(jobId),
                "prompt": .string("Summarize colors"),
                "output_file": .string(notesMd.path),
            ])
        )
        #expect(mdFollow.isError == false)
        #expect(try String(contentsOf: notesMd, encoding: .utf8) == "Palette notes")
        let mdSubmitReqs = await driver.getSubmittedRequests()
        #expect(mdSubmitReqs.last?.clearImageGenTool == true)
        #expect(mdSubmitReqs.last?.imageGen == nil)

        // 3. ask_image cooldown blocks new image dispatch with errorCode "image_quota_cooldown", NOT carbon text ask.
        exec.pipeline.ledger.setTierCooldown(tier: "ask_image", durationSeconds: 300, reason: "daily image limit")
        let blockedImg = await exec.execute(
            name: "dispatch",
            arguments: .object(["command": .string("image"), "prompt": .string("Another cat")])
        )
        #expect(blockedImg.isError == true)
        #expect(blockedImg.payload["error_code"]?.stringValue == "image_quota_cooldown")

        await driver.setResponses(for: "conv-img-3", states: [.done(markdown: "Carbon text OK", steps: [])])
        let textOk = await exec.execute(
            name: "dispatch",
            arguments: .object([
                "prompt": .string("Plain text question"),
                "mode": .string("ask"),
                "model": .string("carbon"),
                "slot_mode": .string("none"),
            ])
        )
        #expect(textOk.isError == false)

        // 4. tickBackgroundKeeper 30s stale fallback polls a detached ask_image run even when not ready/selected.
        let staleNow = Date().timeIntervalSince1970
        let staleRun = RunRecord(
            runId: "job-img-stale-1",
            conversationId: "conv-img-stale",
            mode: .ask,
            strategy: .askImage,
            model: "neon",
            status: .running,
            deliveryState: .running,
            detach: true,
            createdAt: staleNow - 60,
            updatedAt: staleNow - 60,
            lastProgressAt: staleNow - 45,
            beforeImageCardCount: 0
        )
        try exec.pipeline.ledger.upsertRun(staleRun)
        await driver.setReadySidebarIds([])
        await driver.setResponses(
            for: "conv-img-stale",
            states: [.failed(reason: "Policy rejected image")]
        )
        let keeperRep = await exec.pipeline.tickBackgroundKeeper(now: staleNow)
        #expect(keeperRep.failedIds.contains("job-img-stale-1"))
        #expect(exec.pipeline.ledger.getRun("job-img-stale-1")?.status == .failed)

        // 5. GDD_SNAPSHOT_GC=0 still runs DB expired record pruning inside runDiskSnapshotGC.
        let ancient = staleNow - (10 * 86_400)
        try exec.pipeline.ledger.upsertRun(
            RunRecord(
                runId: "job-ancient-db",
                conversationId: "c_abcdef0123456789",
                mode: .ask,
                strategy: .ask,
                model: "carbon",
                status: .done,
                deliveryState: .delivered,
                createdAt: ancient,
                updatedAt: ancient,
                sidebarCleanedAt: ancient + 10
            ))
        _ = await exec.pipeline.runDiskSnapshotGC(now: staleNow, dryRun: false)
        #expect(exec.pipeline.ledger.getRun("job-ancient-db") == nil)

        // 6. hasRecentSlotDiskActivity BFS detects recent sibling source edit despite >300 stale docs files.
        let fakeSlot = root.appendingPathComponent("slot-bfs", isDirectory: true)
        let staleDocs = fakeSlot.appendingPathComponent("workspace/aaa_docs", isDirectory: true)
        let freshSrc = fakeSlot.appendingPathComponent("workspace/zzz_src", isDirectory: true)
        try FileManager.default.createDirectory(at: staleDocs, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: freshSrc, withIntermediateDirectories: true)
        let oldDate = Date(timeIntervalSince1970: staleNow - 3600)
        for i in 0..<300 {
            let f = staleDocs.appendingPathComponent(String(format: "doc-%03d.md", i))
            try Data("old".utf8).write(to: f)
            try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: f.path)
        }
        try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: staleDocs.path)
        let freshFile = freshSrc.appendingPathComponent("main.swift")
        try Data("let x = 1\n".utf8).write(to: freshFile)
        #expect(
            ExecutionPipeline.hasRecentSlotDiskActivity(
                slotPath: fakeSlot.path, withinSeconds: 600, now: staleNow, maxScannedEntries: 256) == true)
    }

    @Test(
        "v5.4 Wave C: unified 1..12 desktop image FIFO queue, sub-second detach pre-enqueue, out-of-lock clipboard idle, and transient clipboard protection"
    )
    func waveCUnified12TrackFIFOImageQueueAndOutOfLockClipboardPrepare() async throws {
        let root = try makeTempDir("gdd-wavec-fifo12")
        defer { try? FileManager.default.removeItem(at: root) }
        let outDir = root.appendingPathComponent("batch-8", isDirectory: true)
        let refPng = root.appendingPathComponent("ref.png")
        try writeFakePNG(at: refPng, marker: 0x61)

        let driver = PlanEMockDriver()
        for i in 1...8 {
            await driver.setResponses(for: "conv-img-\(i)", states: [.running(elapsed: 1.0)])
        }

        let exec = try ToolExecutor(
            driver: driver,
            pollIntervalNanoseconds: 5_000_000,
            profileStateDir: root.appendingPathComponent("state", isDirectory: true),
            slotsRoot: root.appendingPathComponent("slots", isDirectory: true)
        )

        // 1. Multi-track detach: true pre-enqueues all 8 tracks immediately without blocking on driver.submit!
        let enqueuedWakeCount = OSAllocatedUnfairLock<Int>(initialState: 0)
        exec.pipeline.setOnQueueEnqueued { enqueuedWakeCount.withLock { $0 += 1 } }
        let tasksPayload: [JSONValue] = (1...8).map { idx in
            .object(["prompt": .string("Draw cat variant \(idx)"), "role": .string("v\(idx)")])
        }
        let launch = await exec.execute(
            name: "dispatch",
            arguments: .object([
                "command": .string("image"),
                "output_dir": .string(outDir.path),
                "detach": .bool(true),
                "tasks": .array(tasksPayload),
            ])
        )
        #expect(launch.isError == false)
        let rawJobIds = try #require(launch.payload["job_ids"]?.arrayValue)
        let jobIds = rawJobIds.compactMap(\.stringValue)
        #expect(jobIds.count == 8)
        #expect(await driver.getSubmittedRequests().isEmpty)
        #expect(enqueuedWakeCount.withLock { $0 } == 1)
        #expect(jobIds.allSatisfy { exec.pipeline.ledger.getRun($0)?.status == .queued })

        // 2. First drain starts strictly the first 6 tracks FIFO; tracks 7 & 8 stay .queued until capacity frees!
        let firstWave = await exec.pipeline.drainQueueIfPossible()
        #expect(firstWave.map(\.runId) == Array(jobIds.prefix(6)))
        #expect(exec.pipeline.ledger.listActiveRuns(strategy: .askImage).count == 6)
        #expect(exec.pipeline.ledger.getRun(jobIds[6])?.status == .queued)
        #expect(exec.pipeline.ledger.getRun(jobIds[7])?.status == .queued)

        // 3. Completing tracks 1 & 2 via tickBackgroundKeeper harvests 1..2 AND automatically dequeues 7 & 8 FIFO!
        await driver.setResponses(for: "conv-img-1", states: [.done(markdown: "", steps: [], imageCardCount: 1)])
        await driver.setResponses(for: "conv-img-2", states: [.done(markdown: "", steps: [], imageCardCount: 1)])
        await driver.setReadySidebarIds(["conv-img-1", "conv-img-2"])
        let tick = await exec.pipeline.tickBackgroundKeeper()
        #expect(Set(tick.harvestedIds) == Set([jobIds[0], jobIds[1]]))
        #expect(tick.dequeuedIds == [jobIds[6], jobIds[7]])
        #expect(exec.pipeline.ledger.getRun(jobIds[6])?.status == .running)
        #expect(exec.pipeline.ledger.getRun(jobIds[7])?.status == .running)

        // 4. Protected user clipboard on extractLatestImage throws transientWindowLost -> run stays .running and succeeds next poll!
        await driver.setExtractErrorOnce(
            for: "conv-img-3",
            error: DriverError.transientWindowLost("User clipboard holds a large or promised item (>16MB)")
        )
        for i in 3...8 {
            await driver.setResponses(
                for: "conv-img-\(i)",
                states: [
                    .done(markdown: "", steps: [], imageCardCount: 1),
                    .done(markdown: "", steps: [], imageCardCount: 1),
                ])
        }
        await driver.setReadySidebarIds(Set((1...8).map { "conv-img-\($0)" }))
        let waited = await exec.execute(
            name: "continue",
            arguments: .object([
                "action": .string("wait"),
                "job_ids": .array(jobIds.map(JSONValue.string)),
            ])
        )
        #expect(waited.isError == false)
        let arts = try #require(waited.payload["artifacts"]?.arrayValue)
        #expect(arts.count == 8)
        #expect(arts.map { $0["candidate_id"]?.stringValue } == (1...8).map { String(format: "cand-%02d", $0) })

        // 5. prepareForClipboardOperation executes OUTSIDE UIActor.withSerialUI so unrelated UI calls are never starved!
        let uiWasFreeDuringPrepare = OSAllocatedUnfairLock<Bool>(initialState: false)
        let uiActorRef = exec.pipeline.uiActor
        await driver.setOnPrepareClipboard {
            let acquiredWhilePreparing = (try? await uiActorRef.withSerialUI { true }) ?? false
            uiWasFreeDuringPrepare.withLock { $0 = acquiredWhilePreparing }
        }
        let prepBefore = await driver.getPrepareClipboardCalls()
        await driver.setResponses(for: "conv-img-9", states: [.done(markdown: "Layout looks balanced", steps: [])])
        let refDispatch = await exec.execute(
            name: "dispatch",
            arguments: .object([
                "prompt": .string("Analyze this image"),
                "input_files": .array([.string(refPng.path)]),
            ])
        )
        #expect(refDispatch.isError == false)
        #expect(await driver.getPrepareClipboardCalls() > prepBefore)
        #expect(uiWasFreeDuringPrepare.withLock { $0 } == true)
    }

    @Test(
        "v5.4 blind-review regressions: detached ask batch polling, atomic claim cap, transient paste retry, and poll #0 STATUS.json harvest"
    )
    func v54BlindReviewDetachedAskAtomicClaimTransientPasteAndImmediateBeacon() async throws {
        let root = try makeTempDir("gdd-v54-br-core")
        defer { try? FileManager.default.removeItem(at: root) }
        let driver = PlanEMockDriver()
        let exec = try ToolExecutor(
            driver: driver,
            pollIntervalNanoseconds: 5_000_000,
            profileStateDir: root.appendingPathComponent("state", isDirectory: true),
            slotsRoot: root.appendingPathComponent("slots", isDirectory: true)
        )

        // 1. R-02: Detached multi-track `.ask` batch polls via BackgroundKeeper & writes combined batchOutputFile.
        let batchOut = root.appendingPathComponent("ask-batch.md")
        await driver.setResponses(for: "conv-img-1", states: [.done(markdown: "Track 1 answer", steps: [])])
        await driver.setResponses(for: "conv-img-2", states: [.done(markdown: "Track 2 answer", steps: [])])
        let askLaunch = await exec.execute(
            name: "dispatch",
            arguments: .object([
                "mode": .string("ask"),
                "slot_mode": .string("none"),
                "detach": .bool(true),
                "output_file": .string(batchOut.path),
                "tasks": .array([
                    .object(["prompt": .string("Analyze A"), "role": .string("track-a")]),
                    .object(["prompt": .string("Analyze B"), "role": .string("track-b")]),
                ]),
            ])
        )
        #expect(askLaunch.isError == false)
        let askIds = try #require(askLaunch.payload["job_ids"]?.arrayValue).compactMap(\.stringValue)
        #expect(askIds.count == 2)
        // Drain starts both queued tracks; BackgroundKeeper polls them via readSidebarReadySnapshot and writes output.
        let startedAsk = await exec.pipeline.drainQueueIfPossible()
        #expect(startedAsk.count == 2)
        await driver.setReadySidebarIds(["conv-img-1", "conv-img-2"])
        let askTick = await exec.pipeline.tickBackgroundKeeper()
        #expect(Set(askTick.harvestedIds) == Set(askIds))
        #expect(exec.pipeline.ledger.getRun(askIds[0])?.status == .done)
        #expect(exec.pipeline.ledger.getRun(askIds[1])?.status == .done)
        #expect(FileManager.default.fileExists(atPath: batchOut.path))
        let combinedMd = try String(contentsOf: batchOut, encoding: .utf8)
        #expect(combinedMd.contains("Track 1 answer"))
        #expect(combinedMd.contains("Track 2 answer"))

        // 2. R-01/R-10: Transient DriverError on queued non-slot paste retries later (keeps .queued & slotId == nil),
        //    and atomic tryClaimQueuedNonSlotRun enforces maxConcurrent == 6 including "claiming" rows.
        let transientLaunch = await exec.execute(
            name: "dispatch",
            arguments: .object([
                "command": .string("image"),
                "detach": .bool(true),
                "tasks": .array([.string("Retry paste A"), .string("Retry paste B")]),
            ])
        )
        let transIds = try #require(transientLaunch.payload["job_ids"]?.arrayValue).compactMap(\.stringValue)
        await driver.setSubmitErrorOnce(
            DriverError.transientWindowLost("User clipboard holds a large or promised item"))
        let afterTransientDrain = await exec.pipeline.drainQueueIfPossible()
        #expect(afterTransientDrain.isEmpty)
        let keptQueued = try #require(exec.pipeline.ledger.getRun(transIds[0]))
        #expect(keptQueued.status == .queued)
        #expect(keptQueued.slotId == nil)

        // Seed 6 claiming/running ask_image rows and verify atomic claim refuses a 7th.
        let claimLedger = try LedgerStore.persistent(
            stateDir: root.appendingPathComponent("claim-state", isDirectory: true))
        for i in 1...6 {
            try claimLedger.upsertRun(
                RunRecord(
                    runId: "job-img-cap-\(i)",
                    mode: .ask,
                    strategy: .askImage,
                    model: "neon",
                    status: i <= 5 ? .running : .queued,
                    slotId: i == 6 ? "claiming" : nil
                ))
        }
        let capSpecJSON = String(
            decoding: try JSONEncoder().encode(QueuedTaskSpec(prompt: "Cap test 7")), as: UTF8.self)
        try claimLedger.upsertRun(
            RunRecord(
                runId: "job-img-cap-7", mode: .ask, strategy: .askImage, model: "neon",
                status: .queued, queuedSpecJSON: capSpecJSON))
        #expect(claimLedger.activeAndClaimingCount(strategy: .askImage) == 6)
        #expect(
            claimLedger.tryClaimQueuedNonSlotRun(
                runId: "job-img-cap-7", strategy: .askImage, maxConcurrent: 6) == nil)
        // Freeing one slot allows the 7th to be claimed atomically with slotId == "claiming".
        _ = try claimLedger.mutateRun("job-img-cap-1") { $0.status = .done }
        let claimed7 = claimLedger.tryClaimQueuedNonSlotRun(
            runId: "job-img-cap-7", strategy: .askImage, maxConcurrent: 6)
        #expect(claimed7?.prompt == "Cap test 7")
        #expect(claimLedger.getRun("job-img-cap-7")?.slotId == "claiming")

        // 3. R-11: Slot run with pre-written STATUS.json is harvested on poll #0 in awaitRuns with ZERO AX read() calls.
        let slotLaunch = await exec.execute(
            name: "dispatch",
            arguments: .object([
                "prompt": .string("Fast beacon build"),
                "slot_mode": .string("pack"),
                "detach": .bool(true),
            ])
        )
        let slotId = try #require(slotLaunch.payload["job_id"]?.stringValue)
        let slotRec = try #require(exec.pipeline.ledger.getRun(slotId))
        let slotFolder = try #require(slotRec.folder)
        let doneBeacon = """
            {"schema":"gdd-slot-pack/v1","run_nonce":"\(slotRec.runNonce)","status":"done","summary":"Instant done","outputs":[]}
            """
        try doneBeacon.write(
            to: URL(fileURLWithPath: slotFolder).appendingPathComponent("STATUS.json"),
            atomically: true, encoding: .utf8)
        let readsBeforeWait = await driver.getReadCalls()
        let waitSlot = await exec.execute(
            name: "continue",
            arguments: .object(["action": .string("wait"), "job_id": .string(slotId)])
        )
        #expect(waitSlot.isError == false)
        #expect(waitSlot.payload["status"]?.stringValue == "done")
        #expect(await driver.getReadCalls() == readsBeforeWait)
    }
}
