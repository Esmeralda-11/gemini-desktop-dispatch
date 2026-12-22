import Foundation
import GDDCore
import IOKit
import IOKit.pwr_mgt
import os

public enum PowerAssertionKind: String, Codable, Sendable, Equatable {
    case preventUserIdleSystemSleep = "PreventUserIdleSystemSleep"
}

public struct PowerAssertionSnapshot: Codable, Sendable, Equatable {
    public var activeExecutionLeaseCount: Int
    public var observedWorkloadCount: Int
    public var holdingSystemSleepAssertion: Bool
    public var holdingProcessActivity: Bool
    public var holdingDisplaySleepAssertion: Bool

    public init(
        activeExecutionLeaseCount: Int = 0,
        observedWorkloadCount: Int = 0,
        holdingSystemSleepAssertion: Bool = false,
        holdingProcessActivity: Bool = false,
        holdingDisplaySleepAssertion: Bool = false
    ) {
        self.activeExecutionLeaseCount = activeExecutionLeaseCount
        self.observedWorkloadCount = observedWorkloadCount
        self.holdingSystemSleepAssertion = holdingSystemSleepAssertion
        self.holdingProcessActivity = holdingProcessActivity
        self.holdingDisplaySleepAssertion = holdingDisplaySleepAssertion
    }

    public var isCompletelyIdleZeroFootprint: Bool {
        !holdingSystemSleepAssertion && !holdingProcessActivity && !holdingDisplaySleepAssertion
    }
}

public protocol PowerAssertionDriving: Sendable {
    func createAssertion(kind: PowerAssertionKind, reason: String) -> UInt32?
    func releaseAssertion(id: UInt32)
    func beginProcessActivity(reason: String) -> (any Sendable)?
    func endProcessActivity(_ token: any Sendable)
}

public struct LivePowerAssertionDriver: PowerAssertionDriving, Sendable {
    private struct ActivityTokenBox: @unchecked Sendable {
        let raw: NSObjectProtocol
    }

    public init() {}

    public func createAssertion(kind: PowerAssertionKind, reason: String) -> UInt32? {
        var assertionID = IOPMAssertionID(kIOPMNullAssertionID)
        let rc = IOPMAssertionCreateWithName(
            kind.rawValue as CFString,
            IOPMAssertionLevel(kIOPMAssertionLevelOn),
            reason as CFString,
            &assertionID
        )
        guard rc == kIOReturnSuccess, assertionID != IOPMAssertionID(kIOPMNullAssertionID) else {
            return nil
        }
        return UInt32(assertionID)
    }

    public func releaseAssertion(id: UInt32) {
        guard id != UInt32(kIOPMNullAssertionID) else { return }
        _ = IOPMAssertionRelease(IOPMAssertionID(id))
    }

    public func beginProcessActivity(reason: String) -> (any Sendable)? {
        let raw = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiatedAllowingIdleSystemSleep],
            reason: reason
        )
        return ActivityTokenBox(raw: raw)
    }

    public func endProcessActivity(_ token: any Sendable) {
        guard let box = token as? ActivityTokenBox else { return }
        ProcessInfo.processInfo.endActivity(box.raw)
    }
}

/// Reference-counted macOS power & App-Nap assertion controller:
/// - Holds `PreventUserIdleSystemSleep` + `ProcessInfo.beginActivity` while in-flight workload > 0
///   and system sleep / DarkWake freeze is not active.
/// - Never creates display-wake assertions so human monitor sleep / screen lock are never interrupted.
/// - Immediately releases both `systemAssertionID` and `processActivityToken` on system sleep / DarkWake
///   (`setSystemSleepFrozen(true)`), idle, or shutdown.
public final class PowerAssertionController: Sendable {
    public static let systemSleepReason = "gdd.active-in-flight-workload"

    private struct State: @unchecked Sendable {
        var executionLeases: Set<UUID> = []
        var observedWorkloadCount: Int = 0
        var systemAssertionID: UInt32?
        var processActivityToken: (any Sendable)?
        var isSystemSleepFrozen = false
        var isShutdown = false

        var shouldHoldAssertions: Bool {
            !isShutdown && !isSystemSleepFrozen && (!executionLeases.isEmpty || observedWorkloadCount > 0)
        }
    }

    private struct ReleasedHandles: @unchecked Sendable {
        let systemID: UInt32?
        let activityToken: (any Sendable)?
    }

    private let driver: any PowerAssertionDriving
    private let state = OSAllocatedUnfairLock<State>(initialState: State())

    public init(driver: any PowerAssertionDriving = LivePowerAssertionDriver()) {
        self.driver = driver
    }

    deinit {
        shutdown()
    }

    public var isShutdown: Bool {
        state.withLockUnchecked { $0.isShutdown }
    }

    public var isSystemSleepFrozen: Bool {
        state.withLockUnchecked { $0.isSystemSleepFrozen }
    }

    public var snapshot: PowerAssertionSnapshot {
        state.withLockUnchecked { s in
            PowerAssertionSnapshot(
                activeExecutionLeaseCount: s.executionLeases.count,
                observedWorkloadCount: s.observedWorkloadCount,
                holdingSystemSleepAssertion: s.systemAssertionID != nil,
                holdingProcessActivity: s.processActivityToken != nil,
                // Permanently disabled: display-sleep assertions are never held so monitors sleep freely.
                holdingDisplaySleepAssertion: false
            )
        }
    }

    public func setSystemSleepFrozen(_ frozen: Bool) {
        let changed = state.withLockUnchecked { s -> Bool in
            guard !s.isShutdown, s.isSystemSleepFrozen != frozen else { return false }
            s.isSystemSleepFrozen = frozen
            return true
        }
        if changed {
            reconcileSystemSleepAssertion()
        }
    }

    public func shutdown() {
        state.withLockUnchecked { $0.isShutdown = true }
        releaseAll()
    }

    @discardableResult
    public func acquireExecutionLease() -> UUID {
        let id = UUID()
        let accepted = state.withLockUnchecked { s -> Bool in
            guard !s.isShutdown else { return false }
            s.executionLeases.insert(id)
            return true
        }
        if accepted {
            reconcileSystemSleepAssertion()
        }
        return id
    }

    public func releaseExecutionLease(_ id: UUID) {
        state.withLockUnchecked { _ = $0.executionLeases.remove(id) }
        reconcileSystemSleepAssertion()
    }

    public func withExecutionLease<T>(_ operation: () async throws -> T) async rethrows -> T {
        let token = acquireExecutionLease()
        defer { releaseExecutionLease(token) }
        return try await operation()
    }

    public func syncInFlightWorkloadCount(_ count: Int) {
        let normalized = max(0, count)
        state.withLockUnchecked { s in
            guard !s.isShutdown else { return }
            s.observedWorkloadCount = normalized
        }
        reconcileSystemSleepAssertion()
    }

    public func releaseAll() {
        let released = state.withLockUnchecked { s -> ReleasedHandles in
            s.executionLeases.removeAll()
            s.observedWorkloadCount = 0
            let out = ReleasedHandles(systemID: s.systemAssertionID, activityToken: s.processActivityToken)
            s.systemAssertionID = nil
            s.processActivityToken = nil
            return out
        }
        releaseDriverHandles(released)
    }

    private func releaseDriverHandles(_ handles: ReleasedHandles) {
        if let sysID = handles.systemID {
            driver.releaseAssertion(id: sysID)
        }
        if let actTok = handles.activityToken {
            driver.endProcessActivity(actTok)
        }
    }

    private func reconcileSystemSleepAssertion() {
        let demand = state.withLockUnchecked { s -> (hold: Bool, needSys: Bool, needAct: Bool) in
            guard s.shouldHoldAssertions else { return (false, false, false) }
            return (true, s.systemAssertionID == nil, s.processActivityToken == nil)
        }
        if demand.hold {
            guard demand.needSys || demand.needAct else { return }
            let createdSys =
                demand.needSys
                ? driver.createAssertion(kind: .preventUserIdleSystemSleep, reason: Self.systemSleepReason)
                : nil
            let createdAct =
                demand.needAct ? driver.beginProcessActivity(reason: Self.systemSleepReason) : nil
            let redundant = state.withLockUnchecked { s -> ReleasedHandles in
                guard s.shouldHoldAssertions else {
                    return ReleasedHandles(systemID: createdSys, activityToken: createdAct)
                }
                var unusedSys: UInt32?
                var unusedAct: (any Sendable)?
                if let createdSys {
                    if s.systemAssertionID == nil {
                        s.systemAssertionID = createdSys
                    } else {
                        unusedSys = createdSys
                    }
                }
                if let createdAct {
                    if s.processActivityToken == nil {
                        s.processActivityToken = createdAct
                    } else {
                        unusedAct = createdAct
                    }
                }
                return ReleasedHandles(systemID: unusedSys, activityToken: unusedAct)
            }
            releaseDriverHandles(redundant)
            return
        }

        let released = state.withLockUnchecked { s -> ReleasedHandles in
            guard !s.shouldHoldAssertions else {
                return ReleasedHandles(systemID: nil, activityToken: nil)
            }
            let out = ReleasedHandles(systemID: s.systemAssertionID, activityToken: s.processActivityToken)
            s.systemAssertionID = nil
            s.processActivityToken = nil
            return out
        }
        releaseDriverHandles(released)
    }
}
