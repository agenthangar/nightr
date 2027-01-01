import Foundation
import NightrController
import NightrCore
import NightrPowerProtocol

package extension PowerReply {
    var desktopVerification: GUIHelperVerification {
        guard !restorationBlocked, lease == nil else { return .restorationBlocked }
        return isCurrentHelper ? .verified : .outdated
    }
}

package struct ManagedHelperReadiness: Sendable {
    package let registrationEnabled: Bool
    package let restorationBlocked: Bool?
    var ready: Bool { registrationEnabled && restorationBlocked == false }

    package var setupCheck: (message: String, exitStatus: Int32) {
        if ready { return ("Nightr setup is ready.", 0) }
        return ("Nightr setup needs attention. Run `nightr setup` to authorize the power helper.", 1)
    }

    static func check(enabled: () -> Bool, signedStatus: () async throws -> PowerReply) async -> Self {
        let notEnabled = Self(registrationEnabled: false, restorationBlocked: nil)
        guard enabled() else { return notEnabled }
        guard !Task.isCancelled else { return Self(registrationEnabled: true, restorationBlocked: nil) }
        let reply = try? await signedStatus()
        // A reachable daemon can outlive its Service Management registration.
        guard enabled() else { return notEnabled }
        let verified = !Task.isCancelled && reply?.isCurrentHelper == true && reply?.lease == nil
        return Self(registrationEnabled: true, restorationBlocked: verified ? reply?.restorationBlocked : nil)
    }
}

struct HelperReadinessCache {
    private(set) var ready = false
    private var lastReadAt: TimeInterval = -.infinity
    private(set) var readingAt: TimeInterval?
    private(set) var unacknowledgedAcquire: UnacknowledgedPowerAcquire?
    private var invalidation = 0

    mutating func beginRead(at now: TimeInterval, hasLease: Bool) -> Bool {
        guard unacknowledgedAcquire == nil, !hasLease, readingAt == nil, now - lastReadAt >= 10 else { return false }
        readingAt = now
        lastReadAt = now
        return true
    }

    mutating func finishRead(at started: TimeInterval, observation: ManagedHelperReadiness) {
        guard readingAt == started else { return }
        readingAt = nil
        ready = observation.ready
        if !ready { invalidation += 1 }
    }

    // The managed request supersedes any older idle probe, including one
    // that finishes while the new signed status is still in flight.
    mutating func beginManagedRead(at now: TimeInterval) -> Int {
        readingAt = nil
        lastReadAt = now
        return invalidation
    }

    // A delayed response must not undo a newer failure or lease transition.
    mutating func confirmIdleRead(since generation: Int, at now: TimeInterval) -> Bool {
        guard generation == invalidation, unacknowledgedAcquire == nil else { return false }
        readingAt = nil
        lastReadAt = now
        ready = true
        return true
    }

    mutating func observeRegistration(enabled: Bool) {
        if !enabled {
            readingAt = nil
            ready = false
            invalidation += 1
        }
    }

    mutating func acquiredLease(at now: TimeInterval) {
        // A token is not a new readiness observation. Retire any pending idle read.
        readingAt = nil
        lastReadAt = now
        invalidation += 1
    }

    mutating func recordFailure(at now: TimeInterval) {
        readingAt = nil
        lastReadAt = now
        ready = false
        invalidation += 1
    }

    enum AcquireFailure {
        case refused(Error)
        case verifyRestoration
    }

    @discardableResult mutating func recordAcquireFailure(_ error: Error, at now: TimeInterval) -> AcquireFailure {
        recordFailure(at: now)
        let failure = error as NSError
        // An explicit rejection finished on the helper's serial queue. A
        // fresh status cannot order itself after an unacknowledged acquire.
        if failure.domain != "ai.nightr.powerhelper" || failure.code != 1 {
            unacknowledgedAcquire = UnacknowledgedPowerAcquire()
        }
        if let unacknowledgedAcquire { return .refused(unacknowledgedAcquire) }
        // Both supported helpers return busy before writing a new journal
        // or changing power. The active lease belongs to a different client.
        if failure.localizedDescription == String(describing: PowerError.busy) {
            return .refused(ProtectionFailure.busy)
        }
        if failure.localizedDescription == String(describing: PowerError.incompatibleService) {
            return .refused(ProtectionFailure.setup)
        }
        return .verifyRestoration
    }
}

struct PowerOwnershipState {
    private(set) var loss: UUID?

    mutating func observe(_ status: PowerReply) {
        if let reset = status.ownershipReset { loss = reset }
    }

    mutating func authorizeAcquire(
        after status: PowerReply, using authorization: ProtectionAuthorization,
        battery: () -> BatteryReading
    ) throws -> (observed: UUID?, helperAcknowledgement: UUID?) {
        observe(status)
        try authorization.checkOwnership(loss, battery: battery)
        guard !status.restorationBlocked, status.lease == nil else { throw ProtectionFailure.helperRestoration }
        guard status.isCurrentHelper else { throw ProtectionFailure.setup }
        // Never submit a locally synthesized observation to the daemon.
        return (loss, status.ownershipReset)
    }

    mutating func recordLegacyLoss() {
        if loss == nil { loss = UUID() }
    }

    mutating func acquired(acknowledging observation: UUID?) {
        if loss == observation { loss = nil }
    }
}

/// The helper can revoke a lease for unknown charge. That can explain a
/// subsequent stale token, but only a measured low charge can authorize sleep.
struct LeaseBatteryEvidence {
    private enum Phase { case active, releasing, cancelledByAC }
    private var threshold: Int
    private var pendingThreshold: Int?
    private(set) var observation = LeaseBatteryObservation.none
    private var phase = Phase.active
    private var lowUnderInstalledPolicy: UUID?
    private(set) var revokedForBattery = false
    init(threshold: Int) { self.threshold = threshold }
    mutating func beginRenewal(threshold: Int?) -> UUID? {
        if let threshold { pendingThreshold = threshold }
        return lowUnderInstalledPolicy
    }
    mutating func acceptRenewal(threshold: Int?, precedingLow: UUID?) {
        // The helper still owned the token after any pre-dispatch low. That
        // low cannot explain a future stale token. The reply says nothing
        // about newer samples or the independent sleep decision for this hold.
        if lowUnderInstalledPolicy == precedingLow { lowUnderInstalledPolicy = nil }
        guard let threshold else { return }
        self.threshold = threshold
        pendingThreshold = nil
        if threshold == 0 { observation = .none; lowUnderInstalledPolicy = nil }
    }
    mutating func beginRelease() {
        if phase == .active { phase = .releasing }
    }
    @discardableResult mutating func observe(_ reading: BatteryReading, endingLease: Bool = false) -> Bool {
        if endingLease { beginRelease() }
        if reading.onBattery == false {
            // A live return to AC ends this episode, including its hint for
            // legacy stale tokens. An explicit helper revocation is independent.
            lowUnderInstalledPolicy = nil
            if phase == .releasing { phase = .cancelledByAC }
            // The controller may already consider an earlier reading low
            // under an edit that never reached the helper.
            observation = .cancelledByExternalPower
        } else if phase == .active, observation == .cancelledByExternalPower,
                  reading.onBattery == true, let percent = reading.percent, (0...100).contains(percent) {
            // A new live measurement supersedes the earlier AC veto. Only the
            // controller can judge it against a not-yet-installed cutoff.
            observation = .none
        }
        let installedLow = BatterySleepCommand.shouldSleep(onBattery: reading.onBattery, percent: reading.percent, cutoff: threshold)
        if installedLow { lowUnderInstalledPolicy = UUID() }
        let requestedLow = BatterySleepCommand.shouldSleep(onBattery: reading.onBattery, percent: reading.percent, cutoff: pendingThreshold ?? 0)
        // Release itself can discover the next low. Only AC seen during
        // retirement vetoes later readings from the retiring connection.
        if installedLow || requestedLow, phase != .cancelledByAC {
            observation = .confirmedLow
        }
        return lowUnderInstalledPolicy != nil || revokedForBattery
    }
    mutating func classifyRejection(_ error: Error, reading: BatteryReading) -> PowerLeaseLoss? {
        // Classify legacy stale tokens against the installed lease. A rejected
        // update can also confirm low charge under the *requested* policy.
        let loss = PowerLeaseLoss.classify(error, batteryTriggered: observe(reading, endingLease: true))
        // A signed client retires its connection before delivering an error.
        // The next operation on this token may see only a transport failure.
        // Retain the actual cause, never infer it from low charge alone.
        return loss ?? (revokedForBattery ? .battery : nil)
    }
    mutating func recordBatteryRevocation() { revokedForBattery = true }
}

enum PowerLeaseLoss: Equatable {
    case ownership, battery

    static func classify(_ error: Error, batteryTriggered: Bool) -> Self? {
        let failure = error as NSError
        guard failure.domain == "ai.nightr.powerhelper", failure.code == 1 else { return nil }
        switch failure.localizedDescription {
        case String(describing: PowerError.externalChange), String(describing: PowerError.ownershipResetRequired): return .ownership
        case String(describing: PowerError.unsafeBattery): return .battery
        case String(describing: PowerError.staleLease): return batteryTriggered ? .battery : .ownership
        default: return nil
        }
    }

    static func revocationOnRelease(_ error: Error, batteryTriggered: Bool) throws -> Self? {
        if let loss = classify(error, batteryTriggered: batteryTriggered) { return loss }
        let failure = error as NSError
        // A renewal error can retire the connection before the release call.
        guard failure.domain == "ai.nightr.powerhelper", failure.code == 3 else { throw error }
        return nil
    }

    static func confirmRestoration(status: () async throws -> PowerReply) async throws {
        let reply = try await status()
        guard !reply.active, !reply.restorationBlocked, reply.lease == nil else { throw ProtectionFailure.helperRestoration }
    }
}

/// Notification Center provides callbacks but no cancellation handle. Late
/// replies only finish a closed stream; they can never submit a notification.
enum HotspotNotificationReply {
    static func wait(timeout: Duration = .seconds(2),
                     start: (@escaping @Sendable (Bool) -> Void) async -> Void) async -> Bool {
        guard !Task.isCancelled else { return false }
        let (stream, reply) = AsyncStream<Bool>.makeStream()
        let deadline = Task {
            do { try await Task.sleep(for: timeout) } catch { return }
            reply.finish()
        }
        defer { deadline.cancel(); reply.finish() }
        await start { result in reply.yield(result); reply.finish() }
        var iterator = stream.makeAsyncIterator()
        return await iterator.next() ?? false
    }
}

public enum ProtectionFailure: Error, LocalizedError {
    case setup, busy, lease, assertion, helperRestoration, localRestoration
    public var errorDescription: String? {
        switch self {
        case .setup: return "The signed power helper needs setup. Closed-lid protection is unavailable."
        case .busy: return "Another Nightr session is keeping this Mac awake. Stop protection there, then choose Start here."
        case .lease: return "The power helper lease is no longer confirmed."
        case .assertion: return "macOS could not create the awake assertion."
        case .helperRestoration: return "The power helper did not confirm that system sleep was restored."
        case .localRestoration: return "macOS could not restore the display or release the awake assertions."
        }
    }
}

#if os(macOS)
import CoreGraphics
import IOKit
import IOKit.pwr_mgt
import UserNotifications
import Security
import ServiceManagement
import OSLog
import NightrPowerClient

extension ManagedHelperReadiness {
    package static func checkInstalled() async -> Self {
        await check(enabled: { MacControllerPlatform.helperRegistrationEnabled }, signedStatus: {
            try await MacControllerPlatform.helperStatus(teamID: MacControllerPlatform.signedTeam())
        })
    }
}

private final class NoRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
}

struct LidObservation: Sendable {
    let closed: Bool
    let causesSleep: Bool

    // A docked Mac can report a physically closed lid without sleeping.
    // Only the latter policy controls lock, dim and display sleep.
    var appliesClosedLidPolicy: Bool { closed && causesSleep }

    static func read() -> Self {
        let root = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard root != 0 else { return Self(closed: false, causesSleep: false) }
        defer { IOObjectRelease(root) }
        func flag(_ key: String) -> Bool {
            IORegistryEntryCreateCFProperty(root, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? Bool ?? false
        }
        return Self(closed: flag("AppleClamshellState"), causesSleep: flag("AppleClamshellCausesSleep"))
    }
}

public actor MacControllerPlatform: ControllerPlatform {
    private let powerTeam: String?
    private typealias HelperLease = (client: SignedPowerClient, token: String)
    private var lease: HelperLease?
    private var leaseBattery = LeaseBatteryEvidence(threshold: 0)
    private var ownership = PowerOwnershipState()
    private var helperRestorationNeeded = false
    private var renewer: Task<Void, Never>?
    private var assertions: [IOPMAssertionID] = []
    private var displayAssertion: IOPMAssertionID?
    private var assertionsReleased: Bool { displayAssertion == nil && assertions.isEmpty }
    private var heldPolicy: (settings: Settings, authorization: ProtectionAuthorization)?
    private var closedLidPolicyActive = false
    private let displayActions = DisplayActions()
    private var activeJoin: BoundedProcess?
    private var internetTask: URLSessionDataTask?
    private var leaseHealthy = false
    private var readiness = HelperReadinessCache()
    public nonisolated let activitySampler: (any ControllerActivitySampling)? =
        ActivitySampler(agents: AgentActivityMonitor(), telemetry: ActivityTelemetry())
    private let worker: NetworkWorkerClient?
    private var session: URLSession?
    public init() {
        // Both owners ship next to the worker. argv[0] can be a bare command
        // name or the public /usr/local/bin link, not the running image.
        var path = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        if proc_pidpath(getpid(), &path, UInt32(path.count)) > 0,
           let image = String(validatingUTF8: path), image.hasPrefix("/") {
            let directory = URL(fileURLWithPath: image).deletingLastPathComponent()
            worker = NetworkWorkerClient(executable: directory.appendingPathComponent("NightrNetworkWorker"))
        } else {
            worker = nil
        }
        powerTeam = Self.signedTeam()
    }
    public static func signedTeam() -> String? {
        var code: SecCode?
        var staticCode: SecStaticCode?
        var information: CFDictionary?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
              SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode,
              SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &information) == errSecSuccess,
              let values = information as? [String: Any],
              let identifier = values[kSecCodeInfoIdentifier as String] as? String,
              ["ai.nightr.app", "ai.nightr.controller"].contains(identifier),
              let team = values[kSecCodeInfoTeamIdentifier as String] as? String,
              let expression = try? SigningPolicy.requirement(teamID: team, identifiers: [identifier]) else { return nil }
        var requirement: SecRequirement?
        guard SecRequirementCreateWithString(expression as CFString, [], &requirement) == errSecSuccess,
              SecCodeCheckValidity(code, [], requirement) == errSecSuccess else { return nil }
        return team
    }
    fileprivate static var helperRegistrationEnabled: Bool {
        SMAppService.daemon(plistName: "ai.nightr.powerhelper.plist").status == .enabled
    }

    public func acquireProtection(settings: Settings) async throws {
        try await acquireProtection(settings: settings, authorization: ProtectionAuthorization())
    }
    public func acquireProtection(settings: Settings, authorization: ProtectionAuthorization) async throws {
        if let unacknowledgedAcquire = readiness.unacknowledgedAcquire { throw unacknowledgedAcquire }
        try authorization.checkOwnership(ownership.loss, battery: Self.batteryStatus)
        let threshold = settings.batteryProtection ? settings.batteryBelow : 0
        if let lease {
            guard !displayActions.restorationPending else { throw ProtectionFailure.localRestoration }
            try requireHelperRegistration()
            do {
                try await renewHelperLease(lease, threshold: threshold)
            } catch {
                throw await failedPolicyUpdate(error)
            }
            try await authorization.checkBeforeLocalEffects()
            guard leaseHealthy else { throw await failedPolicyUpdate(ProtectionFailure.lease) }
            try requireHelperRegistration()
            try installDisplayPolicy(settings: settings, authorization: authorization)
            return
        }
        if helperRestorationNeeded {
            try await confirmHelperRestoration()
            helperRestorationNeeded = false
            try authorization.checkOwnership(ownership.loss, battery: Self.batteryStatus)
        }
        // An offline panel is the only remaining obligation only after any
        // previous helper failure has been checked on a fresh connection.
        try displayActions.retryBeforeAcquiring(assertionsReleased: assertionsReleased)
        try authorization.check()
        guard let powerTeam else { throw ProtectionFailure.setup }
        let client = try SignedPowerClient(teamID: powerTeam)
        let acknowledgement: (observed: UUID?, helperAcknowledgement: UUID?)
        do {
            try requireHelperRegistration()
            let status = try await Self.helperStatus(using: client)
            acknowledgement = try ownership.authorizeAcquire(after: status, using: authorization, battery: Self.batteryStatus)
            try requireHelperRegistration()
        } catch {
            client.invalidate()
            if !(error is CancellationError) { readiness.recordFailure(at: ProcessInfo.processInfo.systemUptime) }
            throw error
        }
        let reply: NightrPowerProtocol.PowerReply
        // No cause or charge from a previous token applies to a new attempt.
        leaseBattery = LeaseBatteryEvidence(threshold: threshold)
        do {
            reply = try await withCheckedThrowingContinuation { continuation in
                client.acquire(batteryThreshold: threshold, acknowledgingReset: acknowledgement.helperAcknowledgement) {
                    continuation.resume(with: $0)
                }
            }
        } catch {
            client.invalidate()
            leaseHealthy = false
            if case .refused(let reason) = readiness.recordAcquireFailure(error, at: ProcessInfo.processInfo.systemUptime) {
                throw reason
            }
            helperRestorationNeeded = true
            if let revocation = await recordLeaseLoss(error) { throw revocation }
            throw error
        }
        guard let token = reply.lease, reply.active else {
            client.invalidate()
            helperRestorationNeeded = true
            throw ProtectionFailure.lease
        }
        lease = (client, token)
        leaseHealthy = true
        readiness.acquiredLease(at: ProcessInfo.processInfo.systemUptime)
        ownership.acquired(acknowledging: acknowledgement.observed)
        // A canceled or partially failed acquire still gets released by the executor.
        try await authorization.checkBeforeLocalEffects()
        try authorization.checkOwnership(ownership.loss, battery: Self.batteryStatus)
        try requireHelperRegistration()
        try assertion(kIOPMAssertionTypePreventUserIdleSystemSleep as CFString)
        try installDisplayPolicy(settings: settings, authorization: authorization)
        renewer = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(nanoseconds: 10_000_000_000) } catch { return }
                await self?.renew()
            }
        }
    }
    private func requireHelperRegistration() throws {
        guard Self.helperRegistrationEnabled else {
            readiness.recordFailure(at: ProcessInfo.processInfo.systemUptime)
            throw ProtectionFailure.setup
        }
    }
    private func recordProtectionFailure() {
        leaseHealthy = false
        readiness.recordFailure(at: ProcessInfo.processInfo.systemUptime)
    }
    private func assertion(_ kind: CFString) throws {
        var id: IOPMAssertionID = 0
        guard IOPMAssertionCreateWithName(kind, IOPMAssertionLevel(kIOPMAssertionLevelOn), "Nightr coding-agent protection" as CFString, &id) == kIOReturnSuccess else { throw ProtectionFailure.assertion }
        assertions.append(id)
    }
    private func renewHelperLease(_ current: HelperLease, threshold: Int? = nil) async throws {
        let precedingLow = leaseBattery.beginRenewal(threshold: threshold)
        _ = try await withCheckedThrowingContinuation { continuation in
            if let threshold {
                current.client.update(lease: current.token, batteryThreshold: threshold) { continuation.resume(with: $0) }
            } else {
                current.client.renew(lease: current.token) { continuation.resume(with: $0) }
            }
        }
        if lease?.token == current.token, leaseHealthy {
            leaseBattery.acceptRenewal(threshold: threshold, precedingLow: precedingLow)
        }
    }
    private func renew() async {
        guard !Task.isCancelled, let lease else { return }
        do {
            try await renewHelperLease(lease)
        } catch {
            // The next sample tells the controller to release in its serialized lane.
            if self.lease?.token == lease.token {
                recordProtectionFailure()
                _ = await recordLeaseLoss(error)
            }
        }
    }
    private func failedPolicyUpdate(_ error: Error) async -> Error {
        recordProtectionFailure()
        if let revocation = await recordLeaseLoss(error) { return revocation }
        // Invalidation can reach the updater before the outstanding renewal's
        // callback reaches this actor. Join that bounded reply before deciding
        // whether an otherwise unclassified failure needs an ownership pause.
        let renewal = renewer
        renewal?.cancel(); renewer = nil
        await renewal?.value
        guard leaseBattery.revokedForBattery || ownership.loss != nil else { return error }
        let reading = Self.batteryStatus()
        leaseBattery.observe(reading)
        return PowerLeaseRevocation(ownershipLoss: ownership.loss, onBattery: reading.onBattery, batteryPercent: reading.percent)
    }
    private func recordLeaseLoss(_ error: Error) async -> PowerLeaseRevocation? {
        let battery = Self.batteryStatus()
        guard let loss = leaseBattery.classifyRejection(error, reading: battery) else { return nil }
        if loss == .ownership, !Task.isCancelled, let status = try? await helperStatus() {
            ownership.observe(status)
            // An explicit acquire rejection was already ordered before this
            // status, so a second restoration query is unnecessary.
            if lease == nil, !status.active, !status.restorationBlocked, status.lease == nil { helperRestorationNeeded = false }
        }
        recordLeaseLoss(loss)
        // A battery veto can occur while retrying an acknowledged loss. Do
        // not turn the retained observation into a new ownership rejection.
        return PowerLeaseRevocation(ownershipLoss: loss == .ownership ? ownership.loss : nil,
                                    onBattery: battery.onBattery, batteryPercent: battery.percent)
    }
    private func recordLeaseLoss(_ loss: PowerLeaseLoss) {
        switch loss {
        case .ownership:
            ownership.recordLegacyLoss()
        case .battery:
            leaseBattery.recordBatteryRevocation()
        }
    }
    public func powerOwnershipLoss() async -> UUID? { ownership.loss }
    public func leaseBatteryObservation() async -> LeaseBatteryObservation { leaseBattery.observation }
    public func releaseProtection() async throws {
        leaseBattery.beginRelease()
        let renewal = renewer
        renewal?.cancel(); renewer = nil
        heldPolicy = nil
        if let id = displayAssertion, IOPMAssertionRelease(id) == kIOReturnSuccess { displayAssertion = nil }
        assertions.removeAll { IOPMAssertionRelease($0) == kIOReturnSuccess }
        displayActions.restore(assertionsReleased: assertionsReleased)

        // A bounded in-flight renew can tell us why the helper revoked the lease.
        await renewal?.value
        do {
            if let unacknowledgedAcquire = readiness.unacknowledgedAcquire { throw unacknowledgedAcquire }
            if let lease {
                self.lease = nil
                helperRestorationNeeded = true
                try await releaseHelperLease(client: lease.client, token: lease.token)
            } else if helperRestorationNeeded {
                // A missing local token does not settle a previous release error.
                try await confirmHelperRestoration()
            }
            helperRestorationNeeded = false
        } catch {
            recordProtectionFailure()
            throw error
        }
        try displayActions.requireRestored()
    }
    private func releaseHelperLease(client: SignedPowerClient, token: String) async throws {
        defer { client.invalidate() }
        do {
            let reply: NightrPowerProtocol.PowerReply = try await withCheckedThrowingContinuation { continuation in
                client.release(lease: token) { continuation.resume(with: $0) }
            }
            // The success reply follows the helper's verified restore and journal clear.
            guard !reply.active, !reply.restorationBlocked else { throw ProtectionFailure.helperRestoration }
        } catch {
            // The helper may already have revoked the lease for low battery or
            // retired the connection after a renewal failed. Verify on a fresh connection.
            let battery = Self.batteryStatus()
            if let loss = try PowerLeaseLoss.revocationOnRelease(error, batteryTriggered: leaseBattery.observe(battery)) {
                recordLeaseLoss(loss)
            }
            try await confirmHelperRestoration()
        }
    }
    private func helperStatus() async throws -> PowerReply {
        try await Self.helperStatus(teamID: powerTeam)
    }
    fileprivate static func helperStatus(teamID: String?) async throws -> PowerReply {
        guard let teamID else { throw ProtectionFailure.setup }
        let client = try SignedPowerClient(teamID: teamID)
        defer { client.invalidate() }
        return try await helperStatus(using: client)
    }
    private static func helperStatus(using client: SignedPowerClient) async throws -> PowerReply {
        return try await withCheckedThrowingContinuation { continuation in
            client.status { continuation.resume(with: $0) }
        }
    }
    public func managedHelperReady() async -> Bool {
        guard readiness.unacknowledgedAcquire == nil, !displayActions.restorationPending else { return false }
        let generation = readiness.beginManagedRead(at: ProcessInfo.processInfo.systemUptime)
        let token = lease?.token
        let observed = await ManagedHelperReadiness.check(enabled: {
            Self.helperRegistrationEnabled
        }, signedStatus: {
            // Use a new, bounded signed connection even during a live lease.
            let reply = try await helperStatus()
            if token == lease?.token {
                ownership.observe(reply)
                if token != nil && !reply.active { throw ProtectionFailure.lease }
            }
            return reply
        })
        let now = ProcessInfo.processInfo.systemUptime
        guard observed.ready else {
            if token == lease?.token { readiness.recordFailure(at: now) }
            return false
        }
        guard readiness.unacknowledgedAcquire == nil, !displayActions.restorationPending else { return false }
        if lease != nil { return leaseHealthy && readiness.ready }
        guard token == nil else { return readiness.ready }
        return readiness.confirmIdleRead(since: generation, at: now)
    }
    private func confirmHelperRestoration() async throws {
        try await PowerLeaseLoss.confirmRestoration {
            let reply = try await helperStatus()
            ownership.observe(reply)
            return reply
        }
    }
    public func confirmPreviousPowerRestoration() async throws {
        if let unacknowledgedAcquire = readiness.unacknowledgedAcquire { throw unacknowledgedAcquire }
        displayActions.restore(assertionsReleased: assertionsReleased)
        // A replacement cannot classify the remaining work as display-only
        // until it has independently confirmed the previous helper is idle.
        try await confirmHelperRestoration()
        try displayActions.requireRestored()
    }
    public func requestBatterySleep(cutoff: @Sendable () async -> Int?) async {
        guard readiness.unacknowledgedAcquire == nil, !Task.isCancelled, let powerTeam,
              let client = try? SignedPowerClient(teamID: powerTeam) else { return }
        defer { client.invalidate() }
        let process = BoundedProcess()
        await withTaskCancellationHandler {
            do {
                try await BatterySleepCommand.request(
                    cutoff: cutoff,
                    restoration: {
                        let reply = try await withCheckedThrowingContinuation { continuation in
                            client.status { continuation.resume(with: $0) }
                        }
                        return (reply.active, reply.restorationBlocked || !reply.isCurrentHelper || reply.lease != nil)
                    },
                    hasLease: {
                        self.lease != nil || self.helperRestorationNeeded ||
                            self.readiness.unacknowledgedAcquire != nil || self.displayActions.restorationPending
                    },
                    battery: { Self.batteryStatus() },
                    execute: { executable, arguments, timeout in
                        try await Task.detached {
                            _ = try process.run(executable: executable, arguments: arguments, timeout: timeout)
                        }.value
                    }
                )
            } catch NativeOperationError.cancelled {
                return
            } catch {
                Logger(subsystem: "ai.nightr", category: "battery").error("macOS battery cutoff sleep request failed: \(error.localizedDescription, privacy: .public)")
            }
        } onCancel: { process.cancel() }
    }
    private func installDisplayPolicy(settings: Settings, authorization: ProtectionAuthorization) throws {
        try authorization.checkOwnership(ownership.loss, battery: Self.batteryStatus)
        try updateDisplay(settings: settings, lidClosed: closedLidPolicyActive, authorization: authorization)
        heldPolicy = (settings, authorization)
    }
    private func updateDisplay(
        settings: Settings, lidClosed: Bool, authorization: ProtectionAuthorization, onlyIfDeferred: Bool = false
    ) throws {
        try displayActions.applyPolicy(
            settings: settings, lidClosed: lidClosed, authorization: authorization,
            onlyIfDeferred: onlyIfDeferred, setDisplayAssertion: setDisplayAssertion
        ) {
            _ = try BoundedProcess().run(executable: URL(fileURLWithPath: "/usr/bin/pmset"), arguments: ["displaysleepnow"], timeout: 3)
        }
    }
    private func setDisplayAssertion(_ keepDisplay: Bool) throws {
        if keepDisplay && displayAssertion == nil {
            var id: IOPMAssertionID = 0
            guard IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn), "Nightr display policy" as CFString, &id) == kIOReturnSuccess else { throw ProtectionFailure.assertion }
            displayAssertion = id
        } else if !keepDisplay, let id = displayAssertion {
            guard IOPMAssertionRelease(id) == kIOReturnSuccess else { throw ProtectionFailure.localRestoration }
            displayAssertion = nil
        }
    }
    public func cancelOperations() async {
        activeJoin?.cancel(); internetTask?.cancel(); session?.invalidateAndCancel(); session = nil
        // Await the bounded reply to an acquire in the executor before releasing
        // its token. Canceling the connection here could leave unknown ownership.
    }
    public func verifyInternet(timeout: TimeInterval) async -> Bool {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = min(5, max(0.1, timeout / 2))
        configuration.timeoutIntervalForResource = min(5, max(0.1, timeout / 2))
        configuration.httpCookieStorage = nil; configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        let checking = URLSession(configuration: configuration, delegate: NoRedirects(), delegateQueue: nil); session = checking
        defer { checking.invalidateAndCancel(); session = nil; internetTask = nil }
        // A TLS exchange, rather than path association, proves usable internet.
        for address in ["https://api.anthropic.com/", "https://api.openai.com/"] {
            guard !Task.isCancelled else { return false }
            var request = URLRequest(url: URL(string: address)!); request.httpMethod = "HEAD"
            do {
                let (_, response) = try await checking.data(for: request)
                if let http = response as? HTTPURLResponse, http.url?.host == URL(string: address)?.host,
                   (200...499).contains(http.statusCode) { return true }
            } catch {}
        }
        return false
    }
    public func joinHotspot(ssid: String, timeout: TimeInterval) async -> JoinResult {
        guard let worker else { return .unavailable }
        let process = BoundedProcess(); activeJoin = process
        defer { activeJoin = nil }
        let result = await withTaskCancellationHandler {
            await Task.detached { try? worker.join(ssid: ssid, timeout: timeout, process: process) }.value
        } onCancel: { process.cancel() }
        switch result {
        case .associated: return .associated
        case .credentialMissing: return .missingCredential
        case .permissionDenied: return .permissionDenied
        case .notSeen, .unavailable: return .unavailable
        default: return .failed
        }
    }
    public func sample() async -> MachineSample {
        let now = ProcessInfo.processInfo.systemUptime
        if readiness.beginRead(at: now, hasLease: lease != nil) {
            let observed = await ManagedHelperReadiness.check(enabled: { Self.helperRegistrationEnabled }, signedStatus: {
                let reply = try await helperStatus()
                if readiness.readingAt == now { ownership.observe(reply) }
                return reply
            })
            readiness.finishRead(at: now, observation: observed)
        }
        // Registration is current even when the signed reply is cached or a lease is held.
        readiness.observeRegistration(enabled: Self.helperRegistrationEnabled)
        let lid = LidObservation.read()
        let source = MacPowerSource()
        let battery: BatteryReading = (source.onBattery, source.percent)
        // After detaching the token, AC can still cancel its pending cutoff.
        // A new low reading without a token cannot establish an active hold.
        if lease != nil || battery.onBattery == false { leaseBattery.observe(battery) }
        if readiness.ready, lease != nil, leaseHealthy, ownership.loss == nil,
           let (settings, authorization) = heldPolicy,
           !settings.batteryProtection || (try? source.isSafe(threshold: settings.batteryBelow)) == true {
            do {
                try updateDisplay(settings: settings, lidClosed: lid.appliesClosedLidPolicy, authorization: authorization,
                                  onlyIfDeferred: lid.appliesClosedLidPolicy == closedLidPolicyActive)
            } catch is CancellationError {
                // Stop and policy replacement revoke their display work.
            } catch { recordProtectionFailure() }
        }
        closedLidPolicyActive = lid.appliesClosedLidPolicy
        var sample = MachineSample(onBattery: battery.onBattery, batteryPercent: battery.percent,
                                   lidClosed: lid.closed, setupReady: readiness.ready,
                                   powerOwnershipLoss: ownership.loss)
        // CoreGraphics defines active as connected, awake and drawable.
        let display = CGMainDisplayID()
        sample.displayAwake = display != kCGNullDirectDisplay && CGDisplayIsActive(display) != 0
        return sample
    }
    private static func batteryStatus() -> BatteryReading {
        let source = MacPowerSource()
        return (source.onBattery, source.percent)
    }
    // Use the callback API so a late permission lookup cannot stall retirement.
    private static func checkNotificationPermission(_ reply: @escaping @Sendable (Bool) -> Void) {
        UNUserNotificationCenter.current().getNotificationSettings { settings in
            reply(settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional)
        }
    }
    public func notifyHotspot(commit: HotspotNotificationCommit) async {
        // No implicit notification permission prompt during recovery.
        let allowed = await HotspotNotificationReply.wait(start: Self.checkNotificationPermission)
        guard allowed, !Task.isCancelled else { return }
        _ = await HotspotNotificationReply.wait { reply in
            let submitted = await commit {
                let content = UNMutableNotificationContent()
                content.title = "Check Personal Hotspot"
                content.body = "Turn on Personal Hotspot on your phone if the saved network is not broadcasting. Open Nightr for retry and repair options."
                let request = UNNotificationRequest(identifier: "nightr-hotspot", content: content, trigger: nil)
                UNUserNotificationCenter.current().add(request) { error in reply(error == nil) }
            }
            if !submitted { reply(false) }
        }
    }
}
#endif
