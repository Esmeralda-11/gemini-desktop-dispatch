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
/// - Briefly holds `PreventUserIdleDisplaySleep` (with 45s hard timeout auto-release) when UI automation
///   is active while headless or all displays are asleep.
/// - Releases 100% of assertions immediately when idle or shut down (0 assertions, 0 power overhead).
public final class PowerAssertionController: Sendable {
    public static let defaultDisplayAssertionMaxNanoseconds: UInt64 = 45_000_000_000
    public static let systemSleepReason = "gdd.active-in-flight-workload"
    public static let displayWakeReason = "gdd.active-headless-or-asleep-ui-automation"

    private struct State: @unchecked Sendable {
        var executionLeases: Set<UUID> = []
        var observedWorkloadCount: Int = 0
        var systemAssertionID: UInt32?
        var processActivityToken: (any Sendable)?
        var displayAssertionID: UInt32?
        var displayAssertionGeneration: UInt64 = 0
        var displayTimeoutTask: Task<Void, Never>?
        var beginObserverID: UUID?
        var idleObserverID: UUID?
        var isShutdown = false
    }

    private let driver: any PowerAssertionDriving
    private let automationState: StageAutomationState
    private let isHeadlessOrDisplayAsleepProvider: @Sendable () -> Bool
    private let displayAssertionMaxNanoseconds: UInt64
    private let state = OSAllocatedUnfairLock<State>(initialState: State())

    public init(
        driver: any PowerAssertionDriving = LivePowerAssertionDriver(),
        automationState: StageAutomationState = .shared,
        displayController: (any SystemDisplayControlling)? = nil,
        isHeadlessOrDisplayAsleepProvider: (@Sendable () -> Bool)? = nil,
        displayAssertionMaxNanoseconds: UInt64 = PowerAssertionController
            .defaultDisplayAssertionMaxNanoseconds
    ) {
        self.driver = driver
        self.automationState = automationState
        if let isHeadlessOrDisplayAsleepProvider {
            self.isHeadlessOrDisplayAsleepProvider = isHeadlessOrDisplayAsleepProvider
        } else if let displayController {
            self.isHeadlessOrDisplayAsleepProvider = {
                Self.evaluateHeadlessOrDisplayAsleep(displays: displayController.onlineDisplays())
            }
        } else {
            self.isHeadlessOrDisplayAsleepProvider = { false }
        }
        self.displayAssertionMaxNanoseconds = max(1_000_000, displayAssertionMaxNanoseconds)

        let beginID = automationState.registerBeginHandler { [weak self] in
            self?.evaluateAutomationDisplayPulse()
        }
        let idleID = automationState.registerIdleReleaseHandler { [weak self] in
            self?.releaseDisplayAssertion()
        }
        state.withLockUnchecked {
            $0.beginObserverID = beginID
            $0.idleObserverID = idleID
        }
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
                holdingDisplaySleepAssertion: s.displayAssertionID != nil
            )
        }
    }

    /// Permanently marks controller shut down, detaches `StageAutomationState` observers,
    /// and releases all system, display, and `ProcessInfo` activity assertions.
    public func shutdown() {
        let (beginID, idleID) = state.withLockUnchecked { s -> (UUID?, UUID?) in
            s.isShutdown = true
            let ids = (s.beginObserverID, s.idleObserverID)
            s.beginObserverID = nil
            s.idleObserverID = nil
            return ids
        }
        if let beginID {
            automationState.unregisterBeginHandler(beginID)
        }
        if let idleID {
            automationState.unregisterIdleReleaseHandler(idleID)
        }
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
        state.withLockUnchecked { s in
            _ = s.executionLeases.remove(id)
        }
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

    public func evaluateAutomationDisplayPulse() {
        guard !isShutdown else { return }
        let isActive = (automationState.probeState(tailDebounceMs: 0) == .active)
        guard isActive, isHeadlessOrDisplayAsleepProvider() else {
            if !isActive {
                releaseDisplayAssertion()
            }
            return
        }
        acquireDisplayAssertionIfNeeded()
    }

    public func releaseDisplayAssertion() {
        let (oldID, oldTask) = state.withLockUnchecked { s -> (UInt32?, Task<Void, Never>?) in
            let id = s.displayAssertionID
            let task = s.displayTimeoutTask
            s.displayAssertionID = nil
            s.displayTimeoutTask = nil
            s.displayAssertionGeneration &+= 1
            return (id, task)
        }
        oldTask?.cancel()
        if let oldID {
            driver.releaseAssertion(id: oldID)
        }
    }

    public func releaseAll() {
        let (sysID, actTok, dispID, dispTask) = state.withLockUnchecked {
            s -> (UInt32?, (any Sendable)?, UInt32?, Task<Void, Never>?) in
            s.executionLeases.removeAll()
            s.observedWorkloadCount = 0
            let captured = (
                s.systemAssertionID,
                s.processActivityToken,
                s.displayAssertionID,
                s.displayTimeoutTask
            )
            s.systemAssertionID = nil
            s.processActivityToken = nil
            s.displayAssertionID = nil
            s.displayTimeoutTask = nil
            s.displayAssertionGeneration &+= 1
            return captured
        }
        dispTask?.cancel()
        if let dispID {
            driver.releaseAssertion(id: dispID)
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
                guard stillNeeded else {
                    return (createdSys, createdAct)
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

    // Lock order contract: PowerAssertionController.state -> StageAutomationState.lock (never invert;
    // StageAutomationState invokes observers strictly outside its own lock).
    private func acquireDisplayAssertionIfNeeded() {
        let startGen: UInt64? = state.withLockUnchecked { s in
            guard !s.isShutdown, s.displayAssertionID == nil else { return nil }
            return s.displayAssertionGeneration
        }
        guard let startGen else { return }
        guard
            let newID = driver.createAssertion(
                kind: .preventUserIdleDisplaySleep,
                reason: Self.displayWakeReason
            )
        else {
            return
        }
        let maxNs = displayAssertionMaxNanoseconds
        let (installedGen, rejectedID) = state.withLockUnchecked { s -> (UInt64?, UInt32?) in
            let stillActive =
                !s.isShutdown
                && s.displayAssertionID == nil
                && s.displayAssertionGeneration == startGen
                && automationState.probeState(tailDebounceMs: 0) == .active
            guard stillActive else {
                return (nil, newID)
            }
            s.displayAssertionGeneration &+= 1
            let gen = s.displayAssertionGeneration
            s.displayAssertionID = newID
            return (gen, nil)
        }
        if let rejectedID {
            driver.releaseAssertion(id: rejectedID)
            return
        }
        guard let gen = installedGen else { return }
        let timeoutTask = Task.detached(priority: .utility) { [weak self] in
            try? await Task.sleep(nanoseconds: maxNs)
            guard !Task.isCancelled, let self else { return }
            self.expireDisplayAssertionIfMatching(generation: gen)
        }
        let staleTask = state.withLockUnchecked { s -> Task<Void, Never>? in
            guard !s.isShutdown,
                s.displayAssertionGeneration == gen,
                s.displayAssertionID != nil
            else {
                return timeoutTask
            }
            let prev = s.displayTimeoutTask
            s.displayTimeoutTask = timeoutTask
            return prev
        }
        staleTask?.cancel()
    }

    private func expireDisplayAssertionIfMatching(generation: UInt64) {
        let expiredID = state.withLockUnchecked { s -> UInt32? in
            guard s.displayAssertionGeneration == generation else { return nil }
            let id = s.displayAssertionID
            s.displayAssertionID = nil
            s.displayTimeoutTask = nil
            s.displayAssertionGeneration &+= 1
            return id
        }
        if let expiredID {
            driver.releaseAssertion(id: expiredID)
        }
    }
}
