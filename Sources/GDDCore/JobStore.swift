import Darwin
import Foundation

public enum JobStatus: String, Codable, Sendable, Equatable {
    case running
    case needsApproval = "needs_approval"
    case done
    case failed
}

/// Job state stored in memory and optionally persisted atomically (`0600`) without any user prompt text.
public struct JobState: Codable, Sendable, Equatable {
    public var jobId: String
    public var conversation: ConversationRef
    public var model: String
    public var level: String?
    public var mode: GeminiMode
    public var keepHistory: Bool
    public var status: JobStatus
    public var createdAt: Date
    public var updatedAt: Date
    public var elapsedSeconds: Double
    public var markdown: String?
    public var steps: [String]
    public var approvalPrompt: String?
    public var approvalButtons: [String]
    public var errorReason: String?
    public var note: String?
    public var folder: String?
    public var outputFile: String?
    public var savedTo: String?
    public var title: String?

    public init(
        jobId: String,
        conversation: ConversationRef,
        model: String,
        level: String?,
        mode: GeminiMode,
        keepHistory: Bool,
        status: JobStatus = .running,
        createdAt: Date = Date(),
        updatedAt: Date = Date(),
        elapsedSeconds: Double = 0,
        markdown: String? = nil,
        steps: [String] = [],
        approvalPrompt: String? = nil,
        approvalButtons: [String] = [],
        errorReason: String? = nil,
        note: String? = nil,
        folder: String? = nil,
        outputFile: String? = nil,
        savedTo: String? = nil,
        title: String? = nil
    ) {
        self.jobId = jobId
        self.conversation = conversation
        self.model = model
        self.level = level
        self.mode = mode
        self.keepHistory = keepHistory
        self.status = status
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.elapsedSeconds = elapsedSeconds
        self.markdown = markdown
        self.steps = steps
        self.approvalPrompt = approvalPrompt
        self.approvalButtons = approvalButtons
        self.errorReason = errorReason
        self.note = note
        self.folder = folder
        self.outputFile = outputFile
        self.savedTo = savedTo
        self.title = title
    }
}

/// Redacted session metric stored in the bounded in-memory ring buffer (zero prompts stored).
public struct SessionMetric: Codable, Sendable, Equatable {
    public var timestamp: Date
    public var jobId: String
    public var model: String
    public var level: String?
    public var mode: GeminiMode
    public var status: JobStatus
    public var elapsedSeconds: Double
    public var keepHistory: Bool
    public var redactedNote: String?

    public init(
        timestamp: Date = Date(),
        jobId: String,
        model: String,
        level: String?,
        mode: GeminiMode,
        status: JobStatus,
        elapsedSeconds: Double,
        keepHistory: Bool,
        redactedNote: String? = nil
    ) {
        self.timestamp = timestamp
        self.jobId = jobId
        self.model = model
        self.level = level
        self.mode = mode
        self.status = status
        self.elapsedSeconds = elapsedSeconds
        self.keepHistory = keepHistory
        self.redactedNote = redactedNote.map { Security.scrubSecrets($0) }
    }
}

public struct JobStoreSummary: Codable, Sendable, Equatable {
    public var totalJobsInMemory: Int
    public var runningJobs: Int
    public var needsApprovalJobs: Int
    public var recordedTurnsCount: Int
    public var maxMetricsCapacity: Int
    public var recentMetrics: [SessionMetric]
}

public enum JobStoreError: Error, LocalizedError, Sendable, Equatable {
    case jobNotFound(String)

    public var errorDescription: String? {
        switch self {
        case .jobNotFound(let id):
            return "Job '\(id)' was not found."
        }
    }
}

/// Actor storing active/completed jobs (with optional atomic `0600` disk persistence)
/// and a bounded ring buffer of redacted session metrics.
public actor JobStore {
    public static let defaultWaitSeconds = 100
    public static let minWaitSeconds = 15
    public static let maxWaitSeconds = 120
    public static let defaultMaxMetrics = 200

    private var jobs: [String: JobState] = [:]
    private var metricsBuffer: [SessionMetric] = []
    private var metricHead: Int = 0
    private var totalMetricsRecorded: Int = 0
    private let maxMetrics: Int
    private var recordedTerminalJobs: Set<String> = []
    private let persistenceDirectory: URL?

    public init(
        maxMetrics: Int = JobStore.defaultMaxMetrics,
        persistenceDirectory: URL? = nil
    ) {
        self.maxMetrics = max(1, maxMetrics)
        self.persistenceDirectory = persistenceDirectory
    }

    /// Creates a `JobStore` persisted atomically (`0600`) to `<state_dir>/jobs/` (honoring `GDD_STATE_DIR`).
    public static func persistent(
        maxMetrics: Int = JobStore.defaultMaxMetrics,
        stateDir: URL? = nil
    ) -> JobStore {
        let dir = stateDir?.appendingPathComponent("jobs", isDirectory: true)
            ?? GDDPaths.defaultJobsDirectoryURL
        return JobStore(maxMetrics: maxMetrics, persistenceDirectory: dir)
    }

    /// Clamps wait timeout into `15...120` seconds (default `100`).
    public static func clampWaitSeconds(_ raw: Int?, defaultSeconds: Int = defaultWaitSeconds) -> Int {
        let value = raw ?? defaultSeconds
        return min(maxWaitSeconds, max(minWaitSeconds, value))
    }

    /// Formats the concise response footer:
    /// `— Gemini · <Model> · <Level> · <Elapsed>s · <task|temporary chat|kept>`
    public static func formatFooter(
        model: String,
        level: String?,
        elapsedSeconds: Double,
        isTemporary: Bool,
        mode: GeminiMode = .ask
    ) -> String {
        let modelDisplay = Presets.displayName(for: model)
        let levelDisplay: String
        if let level, !level.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            levelDisplay = Presets.displayName(for: level)
        } else {
            levelDisplay = "Auto"
        }
        let elapsedStr = String(format: "%.1f", max(0, elapsedSeconds))
        let chatMode = mode == .task ? "task" : (isTemporary ? "temporary chat" : "kept")
        return "— Gemini · \(modelDisplay) · \(levelDisplay) · \(elapsedStr)s · \(chatMode)"
    }

    public func createJob(
        jobId: String? = nil,
        conversation: ConversationRef,
        model: String,
        level: String?,
        mode: GeminiMode,
        keepHistory: Bool,
        note: String? = nil,
        folder: String? = nil,
        outputFile: String? = nil,
        title: String? = nil
    ) -> JobState {
        let id = jobId ?? "job-\(UUID().uuidString.prefix(12).lowercased())"
        let now = Date()
        let scrubbedNote = note.map { Security.scrubSecrets($0) }
        let state = JobState(
            jobId: id,
            conversation: conversation,
            model: model,
            level: level,
            mode: mode,
            keepHistory: keepHistory,
            status: .running,
            createdAt: now,
            updatedAt: now,
            elapsedSeconds: 0,
            note: scrubbedNote,
            folder: folder,
            outputFile: outputFile,
            savedTo: nil,
            title: title
        )
        jobs[id] = state
        recordedTerminalJobs.remove(id)
        persistJobToDisk(state)
        return state
    }

    public func getJob(_ jobId: String) -> JobState? {
        if let diskJob = loadJobFromDisk(jobId) {
            if let memJob = jobs[jobId] {
                if diskJob.updatedAt > memJob.updatedAt {
                    jobs[jobId] = diskJob
                    return diskJob
                }
                return memJob
            }
            jobs[jobId] = diskJob
            return diskJob
        }
        return jobs[jobId]
    }

    public func findJob(byConversationId convId: String) -> JobState? {
        var best = jobs.values
            .filter { $0.conversation.id == convId }
            .max(by: { $0.updatedAt < $1.updatedAt })

        if let dir = persistenceDirectory,
           let entries = try? FileManager.default.contentsOfDirectory(atPath: dir.path) {
            for entry in entries where entry.hasSuffix(".json") && !entry.hasPrefix(".") {
                let jobId = String(entry.dropLast(5))
                if let diskJob = loadJobFromDisk(jobId), diskJob.conversation.id == convId {
                    if best == nil || diskJob.updatedAt > best!.updatedAt {
                        best = diskJob
                        jobs[diskJob.jobId] = diskJob
                    }
                }
            }
        }
        return best
    }

    /// Marks an existing job as running again (e.g., on follow-up `reply`/`followup`).
    public func reopenJob(
        _ jobId: String,
        model: String? = nil,
        level: String?? = nil,
        note: String? = nil,
        outputFile: String?? = nil
    ) throws -> JobState {
        guard var job = getJob(jobId) else {
            throw JobStoreError.jobNotFound(jobId)
        }
        let now = Date()
        if let model { job.model = model }
        if let level { job.level = level }
        if let note { job.note = Security.scrubSecrets(note) }
        if let outputFile {
            job.outputFile = outputFile
            job.savedTo = nil
        } else {
            job.savedTo = nil
        }
        job.status = .running
        job.createdAt = now
        job.updatedAt = now
        job.elapsedSeconds = 0
        job.approvalPrompt = nil
        job.approvalButtons = []
        job.errorReason = nil
        jobs[jobId] = job
        recordedTerminalJobs.remove(jobId)
        persistJobToDisk(job)
        return job
    }

    /// Records the canonical path where `output_file` was atomically written.
    @discardableResult
    public func markOutputWritten(jobId: String, savedTo path: String) -> JobState? {
        guard var job = getJob(jobId) else { return nil }
        job.savedTo = path
        job.updatedAt = Date()
        jobs[jobId] = job
        persistJobToDisk(job)
        return job
    }

    @discardableResult
    public func applyTurnState(jobId: String, state: TurnState, elapsedOverride: Double? = nil) throws -> JobState {
        guard var job = getJob(jobId) else {
            throw JobStoreError.jobNotFound(jobId)
        }
        let now = Date()
        job.updatedAt = now
        let wallElapsed = max(0, now.timeIntervalSince(job.createdAt))

        switch state {
        case .running(let elapsed):
            job.status = .running
            job.elapsedSeconds = elapsedOverride ?? max(elapsed, wallElapsed)
            job.approvalPrompt = nil
            job.approvalButtons = []
            job.errorReason = nil

        case .needsApproval(let prompt, let buttons):
            job.status = .needsApproval
            job.elapsedSeconds = elapsedOverride ?? wallElapsed
            job.approvalPrompt = Security.scrubSecrets(prompt)
            job.approvalButtons = buttons

        case .done(let markdown, let steps):
            job.status = .done
            job.elapsedSeconds = elapsedOverride ?? wallElapsed
            job.markdown = markdown
            job.steps = steps
            job.approvalPrompt = nil
            job.approvalButtons = []
            if recordedTerminalJobs.insert(jobId).inserted {
                appendMetric(
                    SessionMetric(
                        timestamp: now,
                        jobId: jobId,
                        model: job.model,
                        level: job.level,
                        mode: job.mode,
                        status: .done,
                        elapsedSeconds: job.elapsedSeconds,
                        keepHistory: job.keepHistory,
                        redactedNote: job.note
                    )
                )
            }

        case .failed(let reason):
            job.status = .failed
            job.elapsedSeconds = elapsedOverride ?? wallElapsed
            job.errorReason = Security.scrubSecrets(reason)
            if recordedTerminalJobs.insert(jobId).inserted {
                appendMetric(
                    SessionMetric(
                        timestamp: now,
                        jobId: jobId,
                        model: job.model,
                        level: job.level,
                        mode: job.mode,
                        status: .failed,
                        elapsedSeconds: job.elapsedSeconds,
                        keepHistory: job.keepHistory,
                        redactedNote: job.errorReason
                    )
                )
            }
        }

        jobs[jobId] = job
        persistJobToDisk(job)
        return job
    }

    /// Directly records a metric into the bounded ring buffer (useful for testing and immediate failures).
    public func recordMetric(_ metric: SessionMetric) {
        appendMetric(metric)
    }

    private func appendMetric(_ metric: SessionMetric) {
        totalMetricsRecorded += 1
        if metricsBuffer.count < maxMetrics {
            metricsBuffer.append(metric)
        } else {
            metricsBuffer[metricHead] = metric
            metricHead = (metricHead + 1) % maxMetrics
        }
    }

    /// Returns stored metrics in chronological order (oldest first), up to `limit` most recent items.
    public func recentMetrics(limit: Int = 20) -> [SessionMetric] {
        guard !metricsBuffer.isEmpty, limit > 0 else { return [] }
        let ordered: [SessionMetric]
        if metricsBuffer.count < maxMetrics {
            ordered = metricsBuffer
        } else {
            ordered = Array(metricsBuffer[metricHead...]) + Array(metricsBuffer[..<metricHead])
        }
        if ordered.count <= limit {
            return ordered
        }
        return Array(ordered.suffix(limit))
    }

    public func summary(limit: Int = 20) -> JobStoreSummary {
        let runningCount = jobs.values.filter { $0.status == .running }.count
        let approvalCount = jobs.values.filter { $0.status == .needsApproval }.count
        return JobStoreSummary(
            totalJobsInMemory: jobs.count,
            runningJobs: runningCount,
            needsApprovalJobs: approvalCount,
            recordedTurnsCount: totalMetricsRecorded,
            maxMetricsCapacity: maxMetrics,
            recentMetrics: recentMetrics(limit: limit)
        )
    }

    // MARK: - Optional Atomic Disk Persistence (`0600`, zero user prompt text)

    private func makeDiskEncoder() -> JSONEncoder {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        enc.dateEncodingStrategy = .secondsSince1970
        return enc
    }

    private func makeDiskDecoder() -> JSONDecoder {
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .secondsSince1970
        return dec
    }

    private func jobFileURL(for jobId: String) -> URL? {
        guard let dir = persistenceDirectory else { return nil }
        guard let safeId = try? Security.validateJobId(jobId) else { return nil }
        return dir.appendingPathComponent("\(safeId).json")
    }

    private func persistJobToDisk(_ job: JobState) {
        guard let dir = persistenceDirectory,
              let targetURL = jobFileURL(for: job.jobId) else {
            return
        }

        do {
            try FileManager.default.createDirectory(
                at: dir,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            let data = try makeDiskEncoder().encode(job)
            let tmpURL = dir.appendingPathComponent(".\(job.jobId).\(UUID().uuidString).tmp")
            let tmpPath = tmpURL.path
            let finalPath = targetURL.path

            let fd = Darwin.open(tmpPath, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
            guard fd >= 0 else {
                StderrLog.write("JobStore failed to open temp file for '\(job.jobId)' (errno=\(errno)).")
                return
            }

            var writeOk = true
            data.withUnsafeBytes { rawBuf in
                guard let basePtr = rawBuf.baseAddress else { return }
                var offset = 0
                let total = rawBuf.count
                while offset < total {
                    let n = Darwin.write(fd, basePtr.advanced(by: offset), total - offset)
                    if n > 0 {
                        offset += n
                    } else if n < 0 && errno == EINTR {
                        continue
                    } else {
                        writeOk = false
                        break
                    }
                }
            }
            _ = Darwin.close(fd)

            if !writeOk {
                _ = Darwin.unlink(tmpPath)
                StderrLog.write("JobStore failed to write temp file for '\(job.jobId)'.")
                return
            }

            if Darwin.rename(tmpPath, finalPath) != 0 {
                _ = Darwin.unlink(tmpPath)
                StderrLog.write("JobStore failed atomic rename for '\(job.jobId)' (errno=\(errno)).")
                return
            }
            _ = Darwin.chmod(finalPath, 0o600)
        } catch {
            StderrLog.write("JobStore persistence error for '\(job.jobId)': \(error.localizedDescription)")
        }
    }

    private func loadJobFromDisk(_ jobId: String) -> JobState? {
        guard let targetURL = jobFileURL(for: jobId) else { return nil }
        guard !Security.isSymlink(targetURL.path) else { return nil }
        guard let data = try? Data(contentsOf: targetURL) else { return nil }
        return try? makeDiskDecoder().decode(JobState.self, from: data)
    }
}

/// Polls a `GeminiDriving` driver under `UILock` until terminal state, approval request, or bounded timeout.
public enum JobWaiter {
    public static func waitForTurn(
        jobId: String,
        jobStore: JobStore,
        driver: any GeminiDriving,
        uiLock: UILock,
        waitSeconds: Int?,
        pollIntervalNanoseconds: UInt64 = 500_000_000,
        deadlineOverrideSeconds: TimeInterval? = nil
    ) async throws -> JobState {
        guard let initial = await jobStore.getJob(jobId) else {
            throw JobStoreError.jobNotFound(jobId)
        }
        // Only short-circuit on truly terminal states. For `.needsApproval`, poll `driver.read`
        // so manual approval in Gemini.app resumes and completes cleanly.
        if initial.status == .done || initial.status == .failed {
            return initial
        }

        let clampedWait = TimeInterval(JobStore.clampWaitSeconds(waitSeconds))
        let budget = deadlineOverrideSeconds ?? clampedWait
        let start = Date()
        let deadline = start.addingTimeInterval(budget)
        let baseInterval = max(0.001, Double(pollIntervalNanoseconds) / 1_000_000_000.0)
        var runningPolls = 0

        while true {
            let turnState = try await uiLock.withLock {
                try await driver.read(initial.conversation)
            }
            let updated = try await jobStore.applyTurnState(jobId: jobId, state: turnState)
            switch updated.status {
            case .done, .failed, .needsApproval:
                return updated
            case .running:
                if Date() >= deadline {
                    return updated
                }
                runningPolls += 1
                let multiplier: Double
                switch runningPolls {
                case 1: multiplier = 1.0
                case 2: multiplier = 2.0
                default: multiplier = 3.0
                }
                let adaptiveWait = min(1.5, baseInterval * multiplier)
                let remaining = max(0.001, deadline.timeIntervalSinceNow)
                let sleepSec = min(adaptiveWait, remaining)
                try Task.checkCancellation()
                await driver.waitForTurnSignal(initial.conversation, maxWait: sleepSec)
                try Task.checkCancellation()
            }
        }
    }
}
