import Foundation
import os

internal struct MonotonicLeaseEntry: Sendable {
    var leaseId: String
    var runId: String?
    var recordedWallAcquiredAt: Double
    var recordedWallExpiresAt: Double
    var acquiredUptime: Double
    var lastSampledUptime: Double
    var accumulatedActiveSeconds: Double
    var expiresAtUptime: Double
}

/// Process-safe monotonic uptime lease store backing `WorkspaceEngine`.
///
/// Defaults to the process-wide shared table (`WorkspaceEngine.monotonicLeaseTable`) so independent
/// `WorkspaceEngine` struct values referencing the same `slotsRoot` observe unified sleep-resistant leases,
/// while supporting isolated per-instance stores in unit tests.
public final class MonotonicLeaseStore: Sendable {
    internal let table: OSAllocatedUnfairLock<[String: MonotonicLeaseEntry]>

    public static let shared = MonotonicLeaseStore(table: WorkspaceEngine.monotonicLeaseTable)

    public init() {
        self.table = OSAllocatedUnfairLock(initialState: [:])
    }

    internal init(table: OSAllocatedUnfairLock<[String: MonotonicLeaseEntry]>) {
        self.table = table
    }
}

extension WorkspaceEngine {
    internal func monotonicLeaseKey(for slotId: String) -> String {
        "\(Self.normalizePathForAuthMatch(slotsRoot.path))::\(slotId)"
    }

    internal func effectiveUptime(at _: Double = 0) -> Double { uptimeProvider() }

    internal func recordMonotonicLease(
        slotId: String, leaseId: String, runId: String?, wallAcquiredAt: Double, wallExpiresAt: Double,
        acquiredUptime: Double, lastSampledUptime: Double? = nil,
        accumulatedActiveSeconds: Double = 0, expiresAtUptime: Double
    ) {
        let key = monotonicLeaseKey(for: slotId)
        monotonicLeaseStore.table.withLock { table in
            table[key] = MonotonicLeaseEntry(
                leaseId: leaseId, runId: runId, recordedWallAcquiredAt: wallAcquiredAt,
                recordedWallExpiresAt: wallExpiresAt, acquiredUptime: acquiredUptime,
                lastSampledUptime: lastSampledUptime ?? acquiredUptime,
                accumulatedActiveSeconds: max(0, accumulatedActiveSeconds),
                expiresAtUptime: expiresAtUptime)
        }
    }

    internal func clearMonotonicLease(slotId: String, expectedLeaseId: String? = nil) {
        let key = monotonicLeaseKey(for: slotId)
        monotonicLeaseStore.table.withLock { table in
            guard let existing = table[key],
                expectedLeaseId == nil || existing.leaseId == expectedLeaseId
            else { return }
            table.removeValue(forKey: key)
        }
    }

    internal func isActivelyOwnedSlot(
        _ slot: SlotLeaseRecord, runLookup: ((String) -> RunRecord?)? = nil
    ) -> Bool {
        if slot.status == "leased" || slot.status == "acquiring" { return true }
        guard slot.status == "harvested", let rid = slot.runId,
            let run = (runLookup ?? ledger.getRun)(rid)
        else { return false }
        return (run.status == .running || run.status == .needsApproval)
            && ExecutionPipeline.slotOwnsRun(slot, run)
    }

    internal func validMonotonicEntry(
        for slot: SlotLeaseRecord, runLookup: ((String) -> RunRecord?)? = nil
    ) -> MonotonicLeaseEntry? {
        guard isActivelyOwnedSlot(slot, runLookup: runLookup), let leaseId = slot.leaseId,
            let entry = monotonicLeaseStore.table.withLock({ $0[monotonicLeaseKey(for: slot.slotId)] }),
            entry.leaseId == leaseId
        else { return nil }
        if let wallExp = slot.expiresAt, abs(wallExp - entry.recordedWallExpiresAt) > 1.0 {
            return nil
        }
        return entry
    }

    public func remainingMonotonicLeaseSeconds(
        for slot: SlotLeaseRecord, at wallNow: Double? = nil,
        runLookup: ((String) -> RunRecord?)? = nil
    ) -> Double? {
        guard let entry = validMonotonicEntry(for: slot, runLookup: runLookup) else { return nil }
        return entry.expiresAtUptime - effectiveUptime(at: wallNow ?? wallNowProvider())
    }

    public func isMonotonicLeaseActive(
        for slot: SlotLeaseRecord, at wallNow: Double? = nil,
        runLookup: ((String) -> RunRecord?)? = nil
    ) -> Bool {
        (remainingMonotonicLeaseSeconds(for: slot, at: wallNow, runLookup: runLookup) ?? 0) > 0
    }

    public func isWithinMonotonicPostExpiryGrace(
        for slot: SlotLeaseRecord, graceSeconds: Double = 600.0, at wallNow: Double? = nil,
        runLookup: ((String) -> RunRecord?)? = nil
    ) -> Bool {
        guard let rem = remainingMonotonicLeaseSeconds(for: slot, at: wallNow, runLookup: runLookup) else {
            return false
        }
        return rem > -max(0, graceSeconds)
    }

    internal static func matchesPendingApprovalOwner(
        slot: SlotLeaseRecord, run: RunRecord?
    ) -> Bool {
        guard slot.status == "leased" || slot.status == "harvested", let run else { return false }
        return run.status == .needsApproval && run.slotId == slot.slotId
            && ExecutionPipeline.slotOwnsRun(slot, run)
    }

    public func isSlotOwnedByPendingApproval(_ slot: SlotLeaseRecord) -> Bool {
        guard slot.status == "leased" || slot.status == "harvested", let rid = slot.runId else {
            return false
        }
        return Self.matchesPendingApprovalOwner(slot: slot, run: ledger.getRun(rid))
    }

    public func isSlotClaimable(
        _ slot: SlotLeaseRecord, at wallNow: Double? = nil,
        runLookup: ((String) -> RunRecord?)? = nil
    ) -> Bool {
        let refWall = wallNow ?? wallNowProvider()
        if slot.status == "idle" { return true }
        if isActivelyOwnedSlot(slot, runLookup: runLookup),
            let rid = slot.runId, let run = (runLookup ?? ledger.getRun)(rid),
            run.slotId == slot.slotId, ExecutionPipeline.slotOwnsRun(slot, run)
        {
            if run.status == .needsApproval { return false }
            if run.status == .running,
                activeLeaseElapsedSeconds(
                    for: slot, wallNow: refWall, fallbackCreatedAt: run.createdAt) < 10_800
            {
                return false
            }
        }
        return !isMonotonicLeaseActive(for: slot, at: refWall, runLookup: runLookup)
            && slot.isClaimable(at: refWall)
    }

    public func activeLeaseElapsedSeconds(
        for slot: SlotLeaseRecord, wallNow: Double, fallbackCreatedAt: Double
    ) -> Double {
        let persisted = slot.accumulatedActiveSeconds.flatMap { $0.isFinite ? max(0, $0) : nil }
        if let leaseId = slot.leaseId,
            let entry = monotonicLeaseStore.table.withLock({ $0[monotonicLeaseKey(for: slot.slotId)] }),
            entry.leaseId == leaseId
        {
            let liveTail = max(0, effectiveUptime(at: wallNow) - entry.lastSampledUptime)
            return max(persisted ?? 0, entry.accumulatedActiveSeconds + liveTail)
        }
        if let persisted { return persisted }
        let bounded = min(max(0, wallNow - fallbackCreatedAt), Self.defaultTTLSeconds)
        if isActivelyOwnedSlot(slot), let leaseId = slot.leaseId {
            let nowUptime = effectiveUptime(at: wallNow)
            let rem = slot.expiresAt.map { $0 - wallNow } ?? 0
            recordMonotonicLease(
                slotId: slot.slotId, leaseId: leaseId, runId: slot.runId,
                wallAcquiredAt: slot.acquiredAt ?? fallbackCreatedAt,
                wallExpiresAt: slot.expiresAt ?? wallNow,
                acquiredUptime: nowUptime - bounded, lastSampledUptime: nowUptime,
                accumulatedActiveSeconds: bounded, expiresAtUptime: nowUptime + rem)
        }
        return bounded
    }

    @discardableResult
    public func healWallClockLeaseIfNeeded(
        for slot: SlotLeaseRecord, wallNow: Double
    ) -> SlotLeaseRecord {
        guard isActivelyOwnedSlot(slot), slot.status != "acquiring",
            let wallExp = slot.expiresAt, wallExp <= wallNow,
            let remaining = remainingMonotonicLeaseSeconds(for: slot, at: wallNow), remaining > 0
        else { return slot }
        let extensionSec = max(300.0, remaining)
        let healedWallExp = wallNow + extensionSec
        let curUptime = effectiveUptime(at: wallNow)
        let key = monotonicLeaseKey(for: slot.slotId)
        let healedAccumulated = monotonicLeaseStore.table.withLock { table -> Double? in
            guard var entry = table[key], entry.leaseId == slot.leaseId else { return nil }
            let delta = max(0, curUptime - entry.lastSampledUptime)
            let base = max(slot.accumulatedActiveSeconds ?? 0, entry.accumulatedActiveSeconds)
            entry.accumulatedActiveSeconds = base + delta
            entry.lastSampledUptime = curUptime
            entry.recordedWallExpiresAt = healedWallExp
            entry.expiresAtUptime = max(entry.expiresAtUptime, curUptime + extensionSec)
            table[key] = entry
            return entry.accumulatedActiveSeconds
        }
        var updated = slot
        mutateSlot(slot.slotId, expectedLeaseId: slot.leaseId) { rec in
            guard rec.status == "leased" || rec.status == "harvested" else { return }
            rec.expiresAt = healedWallExp
            if let healedAccumulated {
                rec.accumulatedActiveSeconds = max(rec.accumulatedActiveSeconds ?? 0, healedAccumulated)
            }
            updated = rec
        }
        return updated
    }

    /// Seeds an in-memory monotonic safety window (`graceSeconds`, default `300s`) on daemon startup
    /// for in-flight `"leased"` or active `"harvested"` slots owned by `.running` or `.needsApproval` runs.
    @discardableResult
    public func seedStartupLeaseProtection(
        now: Double? = nil, graceSeconds: Double = 300.0
    ) -> Int {
        let refNow = now ?? wallNowProvider()
        let nowUptime = effectiveUptime(at: refNow)
        let boundedGrace = max(60.0, graceSeconds)
        var seededCount = 0
        for slot in ledger.loadAllSlots() where isActivelyOwnedSlot(slot) && slot.status != "acquiring" {
            guard let leaseId = slot.leaseId, let rid = slot.runId, let run = ledger.getRun(rid),
                run.status == .running || run.status == .needsApproval,
                ExecutionPipeline.slotOwnsRun(slot, run), validMonotonicEntry(for: slot) == nil
            else { continue }
            let fallbackWall = max(0, min(refNow, slot.expiresAt ?? refNow) - (slot.acquiredAt ?? refNow))
            let priorElapsed = slot.accumulatedActiveSeconds.flatMap {
                $0.isFinite ? max(0, $0) : nil
            } ?? fallbackWall
            let acqWall = slot.acquiredAt ?? refNow
            let rem = (slot.expiresAt.flatMap {
                $0 > refNow ? min(max(0, $0 - refNow), Self.defaultTTLSeconds) : nil
            }) ?? boundedGrace
            let targetWallExp = refNow + rem
            var applied = false
            mutateSlot(slot.slotId, expectedLeaseId: leaseId) { rec in
                guard rec.status == "leased" || rec.status == "harvested" else { return }
                rec.expiresAt = targetWallExp
                rec.accumulatedActiveSeconds = max(rec.accumulatedActiveSeconds ?? 0, priorElapsed)
                applied = true
            }
            guard applied else { continue }
            recordMonotonicLease(
                slotId: slot.slotId, leaseId: leaseId, runId: rid, wallAcquiredAt: acqWall,
                wallExpiresAt: targetWallExp, acquiredUptime: nowUptime - priorElapsed,
                lastSampledUptime: nowUptime, accumulatedActiveSeconds: priorElapsed,
                expiresAtUptime: nowUptime + rem)
            seededCount += 1
        }
        return seededCount
    }

    @discardableResult
    public func renewSlotLease(
        slotId: String, restoreLeased: Bool = false, accrueActiveTime: Bool = true,
        expectedLeaseId: String? = nil, ttlSec: Double = defaultTTLSeconds, now: Double? = nil
    ) -> Bool {
        let refNow = now ?? wallNowProvider()
        let effectiveTTL = max(300, ttlSec)
        let newWallExp = refNow + effectiveTTL
        let nowUptime = effectiveUptime(at: refNow)
        let key = monotonicLeaseKey(for: slotId)
        let prevEntry = monotonicLeaseStore.table.withLock { $0[key] }
        struct CommittedRenewal {
            let runId: String?
            let leaseId: String
            let acquiredWall: Double
            let acquiredUptime: Double
            let accumulatedActive: Double
        }
        guard
            let committed = try? ledger.withSlotTransaction({ map -> CommittedRenewal? in
                guard var rec = map[slotId],
                    rec.status == "leased" || rec.status == "acquiring" || rec.status == "harvested",
                    let leaseId = rec.leaseId,
                    expectedLeaseId == nil || leaseId == expectedLeaseId
                else { return nil }
                if restoreLeased { rec.status = "leased" }
                let persistedPrior = rec.accumulatedActiveSeconds.flatMap { $0.isFinite ? max(0, $0) : nil }
                let acqWall: Double
                let acqUp: Double
                let nextAccumulated: Double
                if let prev = prevEntry, prev.leaseId == leaseId {
                    acqWall = prev.recordedWallAcquiredAt
                    acqUp = prev.acquiredUptime
                    let baseAcc = max(persistedPrior ?? 0, prev.accumulatedActiveSeconds)
                    let delta = accrueActiveTime ? max(0, nowUptime - prev.lastSampledUptime) : 0
                    nextAccumulated = baseAcc + delta
                } else {
                    acqWall = rec.acquiredAt ?? refNow
                    let priorElapsed = persistedPrior ?? (accrueActiveTime ? max(0, refNow - acqWall) : 0)
                    acqUp = nowUptime - priorElapsed
                    nextAccumulated = priorElapsed
                }
                rec.expiresAt = newWallExp
                rec.accumulatedActiveSeconds = nextAccumulated
                map[slotId] = rec
                return CommittedRenewal(
                    runId: rec.runId, leaseId: leaseId, acquiredWall: acqWall,
                    acquiredUptime: acqUp, accumulatedActive: nextAccumulated)
            })
        else { return false }
        recordMonotonicLease(
            slotId: slotId, leaseId: committed.leaseId, runId: committed.runId,
            wallAcquiredAt: committed.acquiredWall, wallExpiresAt: newWallExp,
            acquiredUptime: committed.acquiredUptime, lastSampledUptime: nowUptime,
            accumulatedActiveSeconds: committed.accumulatedActive,
            expiresAtUptime: nowUptime + effectiveTTL)
        return true
    }
}
