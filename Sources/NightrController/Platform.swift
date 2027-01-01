import Foundation
import NightrCore

public struct PowerLeaseRevocation: LocalizedError, Sendable {
    static let ownershipMessage = "Power protection was revoked. Choose Start to regain protection."
    public let ownershipLoss: UUID?
    public let onBattery: Bool?
    public let batteryPercent: Int?

    public init(ownershipLoss: UUID?, onBattery: Bool?, batteryPercent: Int?) {
        self.ownershipLoss = ownershipLoss; self.onBattery = onBattery; self.batteryPercent = batteryPercent
    }

    public var errorDescription: String? {
        ownershipLoss == nil ? "The power helper released protection on battery." : Self.ownershipMessage
    }
}

/// The acquire connection retired without an ordered acknowledgement from
/// the helper. Only a different controller can take on further restoration.
package struct UnacknowledgedPowerAcquire: LocalizedError {
    static let recoveryMessage = "The power helper did not confirm the protection request. Choose Stop and Quit, reopen Nightr, then choose Start protection. In Terminal, run `nightr stop`, then `nightr start`."

    package init() {}
    package var errorDescription: String? { Self.recoveryMessage }
}

/// The helper and local power assertions have been released, but the dimmed
/// built-in display is positively offline. An ordered release retries brightness.
package struct DisplayRestorationDeferred: LocalizedError, Sendable {
    package init() {}
    package var errorDescription: String? {
        "Open the lid so Nightr can restore the built-in display’s brightness."
    }
}

/// A controller can revoke an acquire before it has submitted the next effect.
public final class ProtectionAuthorization: @unchecked Sendable {
    private let acknowledgedOwnershipLoss: UUID?
    private let lock = NSLock()
    private let controllerAllowsEffects: @Sendable () async -> Bool
    private var revoked = false
    private var attempt: Task<Void, Error>?

    public init() { acknowledgedOwnershipLoss = nil; controllerAllowsEffects = { true } }
    init(acknowledgedOwnershipLoss: UUID?, controllerAllowsEffects: @escaping @Sendable () async -> Bool) {
        self.acknowledgedOwnershipLoss = acknowledgedOwnershipLoss
        self.controllerAllowsEffects = controllerAllowsEffects
    }

    public func check() throws {
        lock.lock(); defer { lock.unlock() }
        if revoked || Task.isCancelled { throw CancellationError() }
    }
    /// An earlier release can discover a reset after wake has already queued
    /// a new acquire. Only Start acknowledging that exact reset can supersede it.
    public func checkOwnership(_ observed: UUID?, battery: () -> BatteryReading) throws {
        try check()
        if let observed, observed != acknowledgedOwnershipLoss {
            let reading = battery()
            throw PowerLeaseRevocation(ownershipLoss: observed, onBattery: reading.onBattery, batteryPercent: reading.percent)
        }
    }
    public func checkBeforeLocalEffects() async throws {
        try check()
        guard await controllerAllowsEffects() else { throw CancellationError() }
        try check()
    }

    func start(_ acquire: @escaping @Sendable () async throws -> Void) throws -> Task<Void, Error> {
        lock.lock(); defer { lock.unlock() }
        guard !revoked else { throw CancellationError() }
        let task = Task {
            try Task.checkCancellation()
            try await acquire()
        }
        attempt = task
        return task
    }

    func revoke() {
        lock.lock()
        revoked = true
        let task = attempt
        attempt = nil
        lock.unlock()
        task?.cancel()
    }

    func acquisitionFinished() {
        lock.lock(); defer { lock.unlock() }
        attempt = nil
    }
}

/// Submit synchronously on the owner's actor after checking the join is still current.
public typealias HotspotNotificationCommit = @Sendable (@Sendable () -> Void) async -> Bool

/// Cleanup can contribute evidence even when the sampling loop has stopped.
/// A missing reading neither establishes nor cancels a controller observation.
public enum LeaseBatteryObservation: Sendable {
    case none, confirmedLow, cancelledByExternalPower
}

/// Activity probes run only while awake. Power and display observations are
/// independent so that a replacement can still recognize a missed wake.
public protocol ControllerActivitySampling: Sendable {
    func snapshot(checkAgentActivity: Bool) async -> (AgentObservation, ActivityObservation)
    func drain() async
}

/// Production implementations must bound and cancel their own underlying operations.
public protocol ControllerPlatform: Sendable {
    func acquireProtection(settings: Settings) async throws
    func acquireProtection(settings: Settings, authorization: ProtectionAuthorization) async throws
    /// Succeeds only once all owned protection is confirmed released, including
    /// any protection left uncertain by a failed acquire or earlier release.
    /// An unacknowledged acquire must keep returning that failure for this owner.
    /// After `DisplayRestorationDeferred`, a release retries the local display
    /// without releasing the helper again.
    func releaseProtection() async throws
    /// Requires a positive helper observation when a previous controller may
    /// have owned protection. A fresh platform has no token of its own to release.
    /// `DisplayRestorationDeferred` may follow that positive observation.
    func confirmPreviousPowerRestoration() async throws
    /// A managed resume needs current registration and a fresh signed reply,
    /// independently of the normal sampling interval or a previously held lease.
    /// A positive idle result must be visible to the next ordinary sample
    /// unless superseded by a newer failure or registration change.
    func managedHelperReady() async -> Bool
    func powerOwnershipLoss() async -> UUID?
    /// Includes a renewal joined by release, even if the controller's last
    /// periodic sample preceded the revocation. Unknown charge is not evidence.
    func leaseBatteryObservation() async -> LeaseBatteryObservation
    /// Read the current authorization after restoration and the fresh power check.
    func requestBatterySleep(cutoff: @Sendable () async -> Int?) async
    func verifyInternet(timeout: TimeInterval) async -> Bool
    func joinHotspot(ssid: String, timeout: TimeInterval) async -> JoinResult
    func sample() async -> MachineSample
    var activitySampler: (any ControllerActivitySampling)? { get }
    func drainSampling() async
    func notifyHotspot(commit: HotspotNotificationCommit) async
    func cancelOperations() async
}
public extension ControllerPlatform {
    func acquireProtection(settings: Settings, authorization: ProtectionAuthorization) async throws {
        try authorization.check()
        try await acquireProtection(settings: settings)
    }
    func confirmPreviousPowerRestoration() async throws {
        throw IPCError.invalid("Previous power restoration has not been confirmed")
    }
    func managedHelperReady() async -> Bool { false }
    func powerOwnershipLoss() async -> UUID? { nil }
    func leaseBatteryObservation() async -> LeaseBatteryObservation { .none }
    func requestBatterySleep(cutoff: @Sendable () async -> Int?) async {}
    var activitySampler: (any ControllerActivitySampling)? { nil }
    func drainSampling() async { await activitySampler?.drain() }
    func notifyHotspot(commit: HotspotNotificationCommit) async {}
    func cancelOperations() async {}
}
