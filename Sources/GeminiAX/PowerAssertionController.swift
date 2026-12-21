import Foundation
import GDDCore
import IOKit
import IOKit.pwr_mgt
import os

public enum PowerAssertionKind: String, Codable, Sendable, Equatable {
    case preventUserIdleSystemSleep = "PreventUserIdleSystemSleep"
    case preventUserIdleDisplaySleep = "PreventUserIdleDisplaySleep"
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
        var assertionID: IOPMAssertionID = IOPMAssertionID(kIOPMNullAssertionID)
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
/// - Holds `PreventUserIdleSystemSleep` + `ProcessInfo.beginActivity` while in-flight workload > 0.
/// - Never creates display-wake assertions (`PreventUserIdleDisplaySleep` permanently disabled so
///   human monitor sleep / screen lock are never interrupted).
/// - Releases 100% of assertions immediately when idle or shut down (0 assertions, 0 power overhead).
public final class PowerAssertionController: Sendable {
    public static let systemSleepReason = "gdd.active-in-flight-workload"

    private struct State: @unchecked Sendable {
        var executionLeases: Set<UUID> = []
        var observedWorkloadCount: Int = 0
        var systemAssertionID: UInt32?
        var processActivityToken: (any Sendable)?
        var isShutdown = false
    }

    private let driver: any PowerAssertionDriving
    private let state = OSAllocatedUnfairLock<State>(initialState: State())

    public init(driver: any PowerAssertionDriving = LivePowerAssertionDriver()) {
        self.driver = driver
    }

    deinit {
        shutdown()
    }

    public static func evaluateHeadlessOrDisplayAsleep(displays: [DisplayInfo]) -> Bool {
        let viewers = displays.filter { $0.role.isHumanViewer }
        return viewers.isEmpty || viewers.allSatisfy(\.isAsleep)
    }

    public var isShutdown: Bool {
        state.withLockUnchecked { $0.isShutdown }
    }

    public var snapshot: PowerAssertionSnapshot {
        state.withLockUnchecked { s in
            PowerAssertionSnapshot(
                activeExecutionLeaseCount: s.executionLeases.count,
                observedWorkloadCount: s.observedWorkloadCount,
                holdingSystemSleepAssertion: s.systemAssertionID != nil,
                holdingProcessActivity: s.processActivityToken != nil,
                holdingDisplaySleepAssertion: false
            )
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
        let (sysID, actTok) = state.withLockUnchecked { s -> (UInt32?, (any Sendable)?) in
            s.executionLeases.removeAll()
            s.observedWorkloadCount = 0
            let captured = (s.systemAssertionID, s.processActivityToken)
            s.systemAssertionID = nil
            s.processActivityToken = nil
            return captured
        }
        if let sysID {
            driver.releaseAssertion(id: sysID)
        }
        if let actTok {
            driver.endProcessActivity(actTok)
        }
    }

    private func reconcileSystemSleepAssertion() {
        let (shouldHold, needSys, needAct) = state.withLockUnchecked { s -> (Bool, Bool, Bool) in
            let active = !s.isShutdown && (!s.executionLeases.isEmpty || s.observedWorkloadCount > 0)
            guard active else { return (false, false, false) }
            return (true, s.systemAssertionID == nil, s.processActivityToken == nil)
        }
        if shouldHold {
            guard needSys || needAct else { return }
            let createdSys =
                needSys
                ? driver.createAssertion(
                    kind: .preventUserIdleSystemSleep,
                    reason: Self.systemSleepReason
                )
                : nil
            let createdAct =
                needAct ? driver.beginProcessActivity(reason: Self.systemSleepReason) : nil
            let (redundantSys, redundantAct) = state.withLockUnchecked {
                s -> (UInt32?, (any Sendable)?) in
                let stillNeeded =
                    !s.isShutdown && (!s.executionLeases.isEmpty || s.observedWorkloadCount > 0)
                guard stillNeeded else { return (createdSys, createdAct) }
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
                return (unusedSys, unusedAct)
            }
            if let redundantSys {
                driver.releaseAssertion(id: redundantSys)
            }
            if let redundantAct {
                driver.endProcessActivity(redundantAct)
            }
        } else {
            let (oldSys, oldAct) = state.withLockUnchecked { s -> (UInt32?, (any Sendable)?) in
                guard s.isShutdown || (s.executionLeases.isEmpty && s.observedWorkloadCount == 0)
                else {
                    return (nil, nil)
                }
                let out = (s.systemAssertionID, s.processActivityToken)
                s.systemAssertionID = nil
                s.processActivityToken = nil
                return out
            }
            if let oldSys {
                driver.releaseAssertion(id: oldSys)
            }
            if let oldAct {
                driver.endProcessActivity(oldAct)
            }
        }
    }
}
