import Foundation

public enum JobStatus: String, Codable, Sendable, Equatable {
    case running
    case needsApproval = "needs_approval"
    case done
    case failed
}

/// In-memory job state (never persisted to disk and never stores user prompts).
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
        note: String? = nil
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
            return "Job '\(id)' was not found in memory."
        }
    }
}

/// In-memory actor storing active/completed jobs and a bounded ring buffer of redacted session metrics.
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

    public init(maxMetrics: Int = JobStore.defaultMaxMetrics) {
        self.maxMetrics = max(1, maxMetrics)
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
        note: String? = nil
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
            note: scrubbedNote
        )
        jobs[id] = state
        recordedTerminalJobs.remove(id)
        return state
    }

    public func getJob(_ jobId: String) -> JobState? {
        jobs[jobId]
    }

    public func findJob(byConversationId convId: String) -> JobState? {
        jobs.values
            .filter { $0.conversation.id == convId }
            .max(by: { $0.updatedAt < $1.updatedAt })
    }

    /// Marks an existing job as running again (e.g., on follow-up `reply`).
    public func reopenJob(
        _ jobId: String,
        model: String? = nil,
        level: String?? = nil,
        note: String? = nil
    ) throws -> JobState {
        guard var job = jobs[jobId] else {
            throw JobStoreError.jobNotFound(jobId)
        }
        if let model { job.model = model }
        if let level { job.level = level }
        if let note { job.note = Security.scrubSecrets(note) }
        job.status = .running
        job.updatedAt = Date()
        job.approvalPrompt = nil
        job.approvalButtons = []
        job.errorReason = nil
        jobs[jobId] = job
        recordedTerminalJobs.remove(jobId)
        return job
    }

    @discardableResult
    public func applyTurnState(jobId: String, state: TurnState, elapsedOverride: Double? = nil) throws -> JobState {
        guard var job = jobs[jobId] else {
            throw JobStoreError.jobNotFound(jobId)
        }
        let now = Date()
        job.updatedAt = now
        let wallElapsed = max(0, now.timeIntervalSince(job.createdAt))

        switch state {
        case .running(let elapsed):
            job.status = .running
            job.elapsedSeconds = elapsedOverride ?? max(elapsed, wallElapsed)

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
        if initial.status == .done || initial.status == .failed || initial.status == .needsApproval {
            return initial
        }

        let clampedWait = TimeInterval(JobStore.clampWaitSeconds(waitSeconds))
        let budget = deadlineOverrideSeconds ?? clampedWait
        let start = Date()
        let deadline = start.addingTimeInterval(budget)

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
                let remainingNs = UInt64(max(0.01, deadline.timeIntervalSinceNow) * 1_000_000_000)
                let sleepNs = min(pollIntervalNanoseconds, remainingNs)
                try await Task.sleep(nanoseconds: sleepNs)
            }
        }
    }
}
