import XCTest
import Foundation
@testable import NightrCore
@testable import NightrController
@testable import NightrPowerProtocol
@testable import NightrPlatform
#if os(macOS)
import IOKit.ps
#endif

final class BatterySleepTests: XCTestCase {
    func testRestorationMustBeConfirmedBeforeSleep() {
        XCTAssertTrue(BatterySleepCommand.restorationAllowsSleep(active: false, blocked: false))
        XCTAssertFalse(BatterySleepCommand.restorationAllowsSleep(active: true, blocked: false))
        XCTAssertFalse(BatterySleepCommand.restorationAllowsSleep(active: false, blocked: true))
    }

    func testUnacknowledgedStartAndLateAcquireCannotClearNewOwnershipReset() throws {
        var ownership = PowerOwnershipState()
        let previous = UUID()
        let newer = UUID()
        ownership.observe(.init(active: false, restorationBlocked: false, ownershipReset: previous))
        XCTAssertThrowsError(try ownership.authorizeAcquire(
            after: .init(active: false, restorationBlocked: false, ownershipReset: newer),
            using: ProtectionAuthorization()
        ) { (false, 90) }) {
            XCTAssertEqual(($0 as? PowerLeaseRevocation)?.ownershipLoss, newer)
        }
        ownership.acquired(acknowledging: previous)
        XCTAssertEqual(ownership.loss, newer)
    }

    func testRevokedLeaseReleaseRequiresInactiveUnblockedHelperStatus() async throws {
        for (reason, batteryTriggered, expected) in [
            ("externalChange", true, PowerLeaseLoss.ownership),
            ("unsafeBattery", false, PowerLeaseLoss.battery)
        ] {
            let error = NSError(domain: "ai.nightr.powerhelper", code: 1, userInfo: [NSLocalizedDescriptionKey: reason])
            XCTAssertEqual(try PowerLeaseLoss.revocationOnRelease(error, batteryTriggered: batteryTriggered), expected)
            for (active, blocked) in [(true, false), (false, true), (false, false)] {
                do {
                    try await PowerLeaseLoss.confirmRestoration { .init(active: active, restorationBlocked: blocked) }
                    XCTAssertFalse(active || blocked)
                } catch {
                    XCTAssertTrue(active || blocked)
                    XCTAssertEqual(error.localizedDescription, ProtectionFailure.helperRestoration.localizedDescription)
                }
            }
            do {
                try await PowerLeaseLoss.confirmRestoration { throw IPCError.invalid("Power helper unavailable") }
                XCTFail("unavailable status confirmed revocation cleanup")
            } catch {
                XCTAssertEqual(error.localizedDescription, "Power helper unavailable")
            }
        }
    }

    func testFreshPowerReadingRejectsACUnknownAndRecoveredBattery() {
        XCTAssertFalse(BatterySleepCommand.shouldSleep(onBattery: false, percent: 9, cutoff: 10))
        XCTAssertFalse(BatterySleepCommand.shouldSleep(onBattery: nil, percent: 9, cutoff: 10))
        XCTAssertFalse(BatterySleepCommand.shouldSleep(onBattery: true, percent: nil, cutoff: 10))
        XCTAssertFalse(BatterySleepCommand.shouldSleep(onBattery: true, percent: 10, cutoff: 10))
        XCTAssertFalse(BatterySleepCommand.shouldSleep(onBattery: true, percent: 11, cutoff: 10))
        XCTAssertFalse(BatterySleepCommand.shouldSleep(onBattery: true, percent: -1, cutoff: 10))
    }

    func testUnavailableSourceIsDistinctFromExternalPowerAndUnknownCharge() throws {
        #if os(macOS)
        let source = [kIOPSTypeKey: kIOPSInternalBatteryType, kIOPSPowerSourceStateKey: kIOPSBatteryPowerValue]
        let battery = MacPowerSource(descriptions: [source], provider: kIOPMBatteryPowerKey)
        XCTAssertEqual(battery.onBattery, true)
        XCTAssertNil(battery.percent)
        let ac = MacPowerSource(descriptions: [[kIOPSTypeKey: kIOPSInternalBatteryType,
                                                kIOPSPowerSourceStateKey: kIOPSACPowerValue]], provider: kIOPMACPowerKey)
        XCTAssertEqual(ac.onBattery, false)
        XCTAssertNil(ac.percent)
        XCTAssertEqual(MacPowerSource(descriptions: [], provider: kIOPMACPowerKey).onBattery, false)
        XCTAssertNil(MacPowerSource(descriptions: [], provider: nil).onBattery)
        for entry: [String: Any]? in [nil, [:], [kIOPSTypeKey: kIOPSInternalBatteryType],
                                     [kIOPSTypeKey: kIOPSInternalBatteryType, kIOPSPowerSourceStateKey: kIOPSOffLineValue,
                                      kIOPSCurrentCapacityKey: 9, kIOPSMaxCapacityKey: 100]] {
            let unknown = MacPowerSource(descriptions: [entry], provider: kIOPMACPowerKey)
            XCTAssertNil(unknown.onBattery)
            XCTAssertNil(unknown.percent)
        }
        #endif
        struct LegacySample: Decodable { let onBattery: Bool }
        let encoded = try JSONEncoder().encode(missingSource)
        _ = try JSONDecoder().decode(LegacySample.self, from: encoded)
        let sample = try JSONDecoder().decode(MachineSample.self, from: encoded)
        XCTAssertNil(sample.batteryReading.onBattery)
        var engine = MonitorEngine(sample: sample)
        _ = engine.handle(.start, now: Date())
        XCTAssertEqual(engine.state.pause, .battery)
        XCTAssertFalse(engine.holding)
        XCTAssertTrue(ForegroundStatus.lines(.init(engine: engine)).contains { $0.contains("Power: unknown") })
        _ = engine.handle(.tick(.init(onBattery: false)), now: Date())
        XCTAssertTrue(engine.holding)
    }

    func testDisabledCutoffAndStopNeverRequestSleep() {
        var settings = Settings()
        settings.forever = true
        settings.batteryProtection = false
        var engine = MonitorEngine(settings: settings)
        let now = Date()
        _ = engine.handle(.start, now: now)
        XCTAssertFalse(engine.handle(.tick(.init(onBattery: true, batteryPercent: 1)), now: now).contains(.releaseHoldForBattery(cutoff: 20)))
        _ = engine.handle(.stop, now: now)
        XCTAssertFalse(engine.handle(.tick(.init(onBattery: true, batteryPercent: 1)), now: now).contains(.releaseHoldForBattery(cutoff: 20)))
    }
}

private actor DelayedBatteryActivity: ControllerActivitySampling {
    let captured = XCTestExpectation(description: "periodic power read before delayed activity")
    private var gate: CheckedContinuation<Void, Never>?
    private var snapshots = 0
    func snapshot(checkAgentActivity: Bool) async -> (AgentObservation, ActivityObservation) {
        snapshots += 1
        if snapshots == 2 {
            await withCheckedContinuation {
                gate = $0
                captured.fulfill()
            }
        }
        return (.idle, .init(cpuPercent: snapshots))
    }
    func resume() { gate?.resume(); gate = nil }
    func drain() async { resume() }
}

private actor RecordingBatteryPlatform: ControllerPlatform {
    nonisolated let activitySampler: (any ControllerActivitySampling)?
    init(activity: DelayedBatteryActivity? = nil) { activitySampler = activity }
    var sampleValue = MachineSample(onBattery: true, batteryPercent: 11)
    var commands: [[String]] = []
    var helperFailed = false
    var acquisitions = 0
    private var leaseBattery = LeaseBatteryEvidence(threshold: 0)
    private var hasLease = false
    private(set) var acceptedUpdates = 0
    func leaseBatteryObservation() async -> LeaseBatteryObservation { leaseBattery.observation }
    func managedHelperReady() async -> Bool { true }
    private var delayAcquire = false
    private var acquireGate: CheckedContinuation<Void, Never>?
    var acquireBlocked: Bool { acquireGate != nil }
    func delayNextAcquire() { delayAcquire = true }
    func completeAcquire() {
        delayAcquire = false
        acquireGate?.resume()
        acquireGate = nil
    }
    private var updateRejection: (reason: String, sample: MachineSample)?
    private var delayUpdate = false
    private var renewal: Task<Void, Never>?
    private var renewalGate: CheckedContinuation<Void, Never>?
    var renewalBlocked: Bool { renewalGate != nil }
    var joiningRenewal: Bool { renewal?.isCancelled == true }
    func delayNextUpdate() { delayUpdate = true }
    func startRenewal() { renewal = Task { await acceptDelayedRenewal(threshold: nil) } }
    func completeRenewal() { renewalGate?.resume(); renewalGate = nil }
    func finishRenewal() async {
        completeRenewal()
        await renewal?.value
        renewal = nil
    }
    private func acceptDelayedRenewal(threshold: Int?) async {
        let precedingLow = leaseBattery.beginRenewal(threshold: threshold)
        await withCheckedContinuation { renewalGate = $0 }
        if updateRejection == nil {
            leaseBattery.acceptRenewal(threshold: threshold, precedingLow: precedingLow)
            if threshold != nil { acceptedUpdates += 1 }
        }
    }
    func acquireProtection(settings: Settings, authorization: ProtectionAuthorization) async throws {
        try authorization.checkOwnership(sampleValue.powerOwnershipLoss) { sampleValue.batteryReading }
        try await acquireProtection(settings: settings)
        try await authorization.checkBeforeLocalEffects()
    }
    func acquireProtection(settings: Settings) async throws {
        acquisitions += 1
        if delayAcquire {
            delayAcquire = false
            await withCheckedContinuation { acquireGate = $0 }
            try Task.checkCancellation()
        }
        if delayUpdate {
            delayUpdate = false
            await acceptDelayedRenewal(threshold: settings.batteryProtection ? settings.batteryBelow : 0)
            if updateRejection == nil { return }
        }
        if let updateRejection {
            self.updateRejection = nil
            if let revocation = simulateRevocation(updateRejection.reason, sample: updateRejection.sample,
                                                   requestedThreshold: settings.batteryProtection ? settings.batteryBelow : 0) {
                throw revocation
            }
            throw helperError(updateRejection.reason)
        }
        let threshold = settings.batteryProtection ? settings.batteryBelow : 0
        if hasLease {
            let precedingLow = leaseBattery.beginRenewal(threshold: threshold)
            leaseBattery.acceptRenewal(threshold: threshold, precedingLow: precedingLow)
            acceptedUpdates += 1
        } else {
            leaseBattery = LeaseBatteryEvidence(threshold: threshold)
            hasLease = true
        }
    }
    private var releaseGate: CheckedContinuation<Void, Never>?
    var releaseBlocked: Bool { releaseGate != nil }
    private var releaseWaiter: CheckedContinuation<Void, Never>?
    private var delayRelease = false
    private var failNextRelease = false
    var sleepAttempts = 0
    var releases = 0
    func delayNextRelease() { delayRelease = true }
    func failReleaseOnce() { failNextRelease = true }
    func failHelper() { helperFailed = true }
    func waitForRelease() async {
        if releaseGate != nil { return }
        await withCheckedContinuation { releaseWaiter = $0 }
    }
    func completeRelease() { releaseGate?.resume(); releaseGate = nil }
    func releaseProtection() async throws {
        leaseBattery.beginRelease()
        renewal?.cancel()
        await renewal?.value
        renewal = nil
        if delayRelease {
            delayRelease = false
            await withCheckedContinuation {
                releaseGate = $0
                releaseWaiter?.resume(); releaseWaiter = nil
            }
        }
        releases += 1
        hasLease = false
        if failNextRelease {
            failNextRelease = false
            throw IPCError.invalid("synthetic restoration failure")
        }
    }
    func requestBatterySleep(cutoff: @Sendable () async -> Int?) async {
        sleepAttempts += 1
        try? await BatterySleepCommand.request(
            cutoff: cutoff,
            restoration: { (false, self.helperFailed) },
            hasLease: { false },
            battery: { self.sampleValue.batteryReading },
            execute: { executable, arguments, timeout in
                XCTAssertEqual(timeout, 3)
                self.commands.append([executable.path] + arguments)
            }
        )
    }
    func sample() async -> MachineSample {
        if hasLease || sampleValue.batteryReading.onBattery == false { leaseBattery.observe(sampleValue.batteryReading) }
        return sampleValue
    }
    func update(_ sample: MachineSample) { sampleValue = sample }
    func sampleDuringRelease(_ sample: MachineSample) {
        sampleValue = sample
        leaseBattery.observe(sample.batteryReading)
    }
    func discoverRevocationOnRelease(_ reason: String, sample: MachineSample) throws {
        XCTAssertTrue(releaseBlocked)
        sampleValue = sample
        let loss = try PowerLeaseLoss.revocationOnRelease(
            helperError(reason), batteryTriggered: leaseBattery.observe(sample.batteryReading))
        if loss == .battery { leaseBattery.recordBatteryRevocation() }
        if loss == .ownership { sampleValue.powerOwnershipLoss = UUID() }
    }
    func powerOwnershipLoss() async -> UUID? { sampleValue.powerOwnershipLoss }
    func recordRenewalFailure(_ reason: String, sample: MachineSample) -> MachineSample {
        _ = simulateRevocation(reason, sample: sample)
        return sampleValue
    }
    func rejectNextPolicyUpdate(_ reason: String, sample: MachineSample) {
        updateRejection = (reason, sample)
    }
    private func helperError(_ reason: String) -> NSError {
        let code = reason == "retired" ? 3 : reason == "timeout" ? 2 : 1
        return NSError(domain: "ai.nightr.powerhelper", code: code, userInfo: [NSLocalizedDescriptionKey: reason])
    }
    private func simulateRevocation(_ reason: String, sample: MachineSample, requestedThreshold: Int? = nil) -> PowerLeaseRevocation? {
        let error = helperError(reason)
        let previousLoss = sampleValue.powerOwnershipLoss
        sampleValue = sample
        sampleValue.powerOwnershipLoss = sample.powerOwnershipLoss ?? previousLoss
        sampleValue.setupReady = false
        if let requestedThreshold { _ = leaseBattery.beginRenewal(threshold: requestedThreshold) }
        guard let loss = leaseBattery.classifyRejection(error, reading: sample.batteryReading) else { return nil }
        if case .battery = loss { leaseBattery.recordBatteryRevocation() }
        if case .ownership = loss {
            sampleValue.powerOwnershipLoss = sample.powerOwnershipLoss ?? UUID()
        }
        return PowerLeaseRevocation(ownershipLoss: loss == .ownership ? sampleValue.powerOwnershipLoss : nil, onBattery: sample.batteryReading.onBattery,
                                    batteryPercent: sample.batteryPercent)
    }
    func restoreReadiness(on sample: MachineSample) -> MachineSample {
        let loss = sampleValue.powerOwnershipLoss
        sampleValue = sample
        sampleValue.powerOwnershipLoss = loss
        return sampleValue
    }
    func verifyInternet(timeout: TimeInterval) async -> Bool { false }
    func joinHotspot(ssid: String, timeout: TimeInterval) async -> JoinResult { .failed }
}

// The same serialized lease engine as the daemon, with no system power calls.
private actor TimerRevocationHelper {
    private final class Storage: PowerBackend, JournalStore {
        var disabled = 0
        var onBattery = false
        var record: PowerJournal?
        var resets: [UInt32: UUID] = [:]
        var writes: [Bool] = []

        var battery: (onBattery: Bool, percent: Int?) { (onBattery, onBattery ? 9 : 90) }
        func readDisabledSleep() throws -> Int { disabled }
        func setDisabledSleep(_ value: Bool) throws {
            writes.append(value)
            disabled = value ? 1 : 0
        }
        func batteryIsSafe(threshold: Int) throws -> Bool { !onBattery || 9 >= threshold }
        func load() throws -> PowerJournal? { record }
        func save(_ journal: PowerJournal) throws { record = journal }
        func clear() throws { record = nil }
        func loadOwnershipReset(uid: UInt32) throws -> UUID? { resets[uid] }
        func saveOwnershipReset(_ observation: UUID, uid: UInt32) throws { resets[uid] = observation }
        func clearOwnershipReset(uid: UInt32) throws { resets[uid] = nil }
    }

    private let storage: Storage
    private var engine: PowerLeaseEngine
    private let uid: UInt32 = 501

    init() {
        let storage = Storage()
        self.storage = storage
        engine = PowerLeaseEngine(backend: storage, journal: storage, now: { 0 })
    }

    func acquire(connection: UUID, threshold: Int, acknowledgingReset: UUID? = nil) throws -> LeaseIdentity {
        try engine.acquire(uid: uid, connection: connection, batteryThreshold: threshold, acknowledgingReset: acknowledgingReset)
    }
    func renew(_ token: LeaseIdentity, threshold: Int) throws {
        try engine.renew(token, batteryThreshold: threshold)
    }
    func release(_ token: LeaseIdentity) throws { try engine.release(token) }
    func disconnect(_ connection: UUID) throws { try engine.disconnected(connection) }
    func status() -> PowerReply { engine.status(uid: uid).serviceStatus(registrationBuild: PowerServiceBuild.current) }
    func acquireForOtherUser() throws -> LeaseIdentity {
        try engine.acquire(uid: 502, connection: UUID(), batteryThreshold: 20)
    }
    func battery() -> (onBattery: Bool, percent: Int?) { storage.battery }
    func writes() -> [Bool] { storage.writes }
    func connectAC() { storage.onBattery = false }

    func revokeAndDisconnect(_ token: LeaseIdentity, forExternalReset: Bool) throws {
        if forExternalReset {
            storage.disabled = 0
            do {
                try engine.tick()
                XCTFail("the timer did not observe the external reset")
            } catch PowerError.externalChange {}
        } else {
            storage.onBattery = true
            try engine.tick()
        }
        XCTAssertNil(engine.activeLease)
        // The controller died without renewing or issuing a Release.
        try engine.disconnected(token.connection)
    }

    func restart() throws {
        let replacement = PowerLeaseEngine(backend: storage, journal: storage, now: { 0 })
        try replacement.recover()
        engine = replacement
    }
}

private actor TimedAcquirePlatform: ControllerPlatform {
    private let helper: TimerRevocationHelper
    private let connection = UUID()
    private let scheduled: ScheduledPowerAcquire?
    private var readiness = HelperReadinessCache()
    private var lease: LeaseIdentity?
    private var drainedSampling = false
    private var samplingDrain: CheckedContinuation<Void, Never>?
    private(set) var acquisitionAttempts = 0
    private(set) var restorationChecks = 0
    private(set) var localEffects = 0
    private(set) var sleepRequests = 0

    init(helper: TimerRevocationHelper, timesOut: Bool = false) {
        self.helper = helper
        scheduled = timesOut ? ScheduledPowerAcquire() : nil
    }

    var acquireStarted: Bool { scheduled?.started == true }
    func reachDeadline() { scheduled?.reachDeadline() }

    var drainingSampling: Bool { samplingDrain != nil }
    func drainSampling() async {
        if scheduled != nil, !drainedSampling {
            await withCheckedContinuation { samplingDrain = $0 }
        }
    }
    func finishSamplingDrain() {
        drainedSampling = true
        samplingDrain?.resume()
        samplingDrain = nil
    }

    func deliverDelayedSuccess() async throws {
        let scheduled = try XCTUnwrap(scheduled)
        XCTAssertTrue(scheduled.retired)
        let late = try await helper.acquire(connection: connection, threshold: 20)
        scheduled.deliver(.success(.init(active: true, restorationBlocked: false, lease: late.generation.uuidString)))
    }

    func finishDisconnect() async throws { try await helper.disconnect(connection) }

    func acquireProtection(settings: Settings) async throws {
        try await acquireProtection(settings: settings, authorization: ProtectionAuthorization())
    }

    func acquireProtection(settings: Settings, authorization: ProtectionAuthorization) async throws {
        acquisitionAttempts += 1
        if let unacknowledgedAcquire = readiness.unacknowledgedAcquire { throw unacknowledgedAcquire }
        if let scheduled {
            do {
                let _: PowerReply = try await withCheckedThrowingContinuation { continuation in
                    scheduled.start { continuation.resume(with: $0) }
                }
            } catch {
                readiness.recordAcquireFailure(error, at: ProcessInfo.processInfo.systemUptime)
                if let unacknowledgedAcquire = readiness.unacknowledgedAcquire { throw unacknowledgedAcquire }
                throw error
            }
        } else {
            do { lease = try await helper.acquire(connection: connection, threshold: settings.batteryBelow) }
            catch {
                let rejection = NSError(domain: "ai.nightr.powerhelper", code: 1,
                                        userInfo: [NSLocalizedDescriptionKey: String(describing: error)])
                if case .refused(let reason) = readiness.recordAcquireFailure(rejection, at: ProcessInfo.processInfo.systemUptime) {
                    throw reason
                }
                try await confirmPreviousPowerRestoration()
                throw rejection
            }
        }
        try await authorization.checkBeforeLocalEffects()
        localEffects += 1
    }

    func releaseProtection() async throws {
        if let unacknowledgedAcquire = readiness.unacknowledgedAcquire { throw unacknowledgedAcquire }
        if let lease {
            self.lease = nil
            try await helper.release(lease)
        }
    }

    func confirmPreviousPowerRestoration() async throws {
        restorationChecks += 1
        if let unacknowledgedAcquire = readiness.unacknowledgedAcquire { throw unacknowledgedAcquire }
        try await PowerLeaseLoss.confirmRestoration { await helper.status() }
    }

    func sample() async -> MachineSample {
        let now = ProcessInfo.processInfo.systemUptime
        if readiness.beginRead(at: now, hasLease: lease != nil) {
            let observation = await ManagedHelperReadiness.check(enabled: { true }) { await helper.status() }
            readiness.finishRead(at: now, observation: observation)
        }
        return MachineSample(onBattery: false, batteryPercent: 90, setupReady: readiness.ready)
    }

    func requestBatterySleep(cutoff: @Sendable () async -> Int?) async {
        if await cutoff() != nil { sleepRequests += 1 }
    }

    func verifyInternet(timeout: TimeInterval) async -> Bool { false }
    func joinHotspot(ssid: String, timeout: TimeInterval) async -> JoinResult { .failed }
}

private actor TimerRevocationPlatform: ControllerPlatform {
    private let helper: TimerRevocationHelper
    private let connection = UUID()
    private var ownership = PowerOwnershipState()
    private var lease: LeaseIdentity?
    private(set) var acquireAttempts = 0
    private(set) var localEffects = 0
    private(set) var sleepAttempts = 0

    init(helper: TimerRevocationHelper) { self.helper = helper }

    func acquireProtection(settings: Settings) async throws {
        try await acquireProtection(settings: settings, authorization: ProtectionAuthorization())
    }
    func acquireProtection(settings: Settings, authorization: ProtectionAuthorization) async throws {
        acquireAttempts += 1
        let status = await helper.status()
        let battery = await helper.battery()
        let acknowledgement = try ownership.authorizeAcquire(after: status, using: authorization) { battery }
        lease = try await helper.acquire(connection: connection, threshold: settings.batteryBelow,
                                         acknowledgingReset: acknowledgement.helperAcknowledgement)
        ownership.acquired(acknowledging: acknowledgement.observed)
        try await authorization.checkBeforeLocalEffects()
        try authorization.checkOwnership(ownership.loss) { battery }
        localEffects += 1
    }
    func releaseProtection() async throws {
        guard let lease else { return }
        self.lease = nil
        try await helper.release(lease)
    }
    func confirmPreviousPowerRestoration() async throws {
        try await PowerLeaseLoss.confirmRestoration {
            let status = await helper.status()
            ownership.observe(status)
            return status
        }
    }
    func sample() async -> MachineSample {
        let status = await helper.status()
        ownership.observe(status)
        let battery = await helper.battery()
        return MachineSample(onBattery: battery.onBattery, batteryPercent: battery.percent,
                             setupReady: !status.restorationBlocked, powerOwnershipLoss: ownership.loss)
    }
    func powerOwnershipLoss() async -> UUID? { ownership.loss }
    func requestBatterySleep(cutoff: @Sendable () async -> Int?) async {
        if await cutoff() != nil { sleepAttempts += 1 }
    }
    func verifyInternet(timeout: TimeInterval) async -> Bool { false }
    func joinHotspot(ssid: String, timeout: TimeInterval) async -> JoinResult { .failed }
}

#if os(macOS)
private actor ClosedLidDisplayPlatform: ControllerPlatform {
    enum Effect: Equatable, Sendable {
        case acquired(brightness: Float)
        case updated(LeaseIdentity, brightness: Float)
        case assertion(Bool, brightness: Float)
        case sleep(assertionHeld: Bool, brightness: Float)
        case batterySleep(powerHeld: Bool, brightness: Float)
    }

    struct Snapshot: Sendable {
        let brightness: DisplayRestoration
        let writes: [Float]
        let lease: LeaseIdentity?
        let effects: [Effect]
    }

    private let helper = TimerRevocationHelper()
    private let connection = UUID()
    private let brightness: SyntheticDisplayBrightness
    private let display: DisplayActions
    private var lease: LeaseIdentity?
    private var effects: [Effect] = []
    private var displayAssertion = false
    private var lid = LidObservation(closed: true, causesSleep: true)
    private var online = true
    private var lowBattery = false
    private(set) var confirmations = 0
    private(set) var sleepRequests = 0

    init(directory: URL, inheritedDim: Bool = false) {
        let brightness = SyntheticDisplayBrightness()
        if inheritedDim {
            brightness.level = 0
            brightness.displayID = nil
            lid = LidObservation(closed: true, causesSleep: false)
        }
        self.brightness = brightness
        display = DisplayActions(directory: directory, brightness: brightness)
    }

    func snapshot() throws -> Snapshot {
        try .init(brightness: brightness.read(), writes: brightness.writes, lease: lease, effects: effects)
    }

    func helperWrites() async -> [Bool] { await helper.writes() }
    func setPanel(_ id: UUID?) {
        brightness.displayID = id
        lid = LidObservation(closed: id == nil, causesSleep: false)
    }
    func setOnline(_ value: Bool) { online = value }
    func setLowBattery(_ value: Bool) { lowBattery = value }
    func requestBatterySleep(cutoff: @Sendable () async -> Int?) async {
        guard await cutoff() != nil else { return }
        let power = await helper.status()
        effects.append(.batterySleep(powerHeld: power.active, brightness: brightness.level))
        sleepRequests += 1
    }
    func failBrightnessWrites(_ fail: Bool) {
        if fail { brightness.beforeWrite = { _ in throw TestFailure.failure } }
        else { brightness.beforeWrite = nil }
    }
    func roundBrightnessRestoration() {
        brightness.applyWrites = false
        brightness.beforeWrite = { [weak brightness] value in
            brightness?.level = value == 0 ? 0 : value.nextDown
        }
    }

    func acquireProtection(settings: Settings) async throws {
        try await acquireProtection(settings: settings, authorization: ProtectionAuthorization())
    }

    func acquireProtection(settings: Settings, authorization: ProtectionAuthorization) async throws {
        try authorization.check()
        let threshold = settings.batteryProtection ? settings.batteryBelow : 0
        if let lease {
            guard !display.restorationPending else { throw ProtectionFailure.localRestoration }
            try await helper.renew(lease, threshold: threshold)
            effects.append(.updated(lease, brightness: brightness.level))
        } else {
            try display.retryBeforeAcquiring(assertionsReleased: !displayAssertion)
            try authorization.check()
            lease = try await helper.acquire(connection: connection, threshold: threshold)
            effects.append(.acquired(brightness: brightness.level))
        }
        try await authorization.checkBeforeLocalEffects()
        try display.applyPolicy(
            settings: settings, lidClosed: lid.appliesClosedLidPolicy, authorization: authorization,
            setDisplayAssertion: { keepAwake in
                displayAssertion = keepAwake
                effects.append(.assertion(keepAwake, brightness: brightness.level))
            },
            sleepDisplay: {
                effects.append(.sleep(assertionHeld: displayAssertion, brightness: brightness.level))
            }
        )
    }

    func releaseProtection() async throws {
        displayAssertion = false
        display.restore(assertionsReleased: !displayAssertion)
        if let lease {
            self.lease = nil
            try await helper.release(lease)
        }
        try display.requireRestored()
    }

    func confirmPreviousPowerRestoration() async throws {
        display.restore(assertionsReleased: !displayAssertion)
        confirmations += 1
        try await PowerLeaseLoss.confirmRestoration { await helper.status() }
        try display.requireRestored()
    }

    func managedHelperReady() async -> Bool { !display.restorationPending }
    func sample() async -> MachineSample {
        .init(onBattery: lowBattery, batteryPercent: lowBattery ? 5 : 90, lidClosed: lid.closed)
    }
    func verifyInternet(timeout: TimeInterval) async -> Bool { online }
    func joinHotspot(ssid: String, timeout: TimeInterval) async -> JoinResult { .failed }
}

extension BatterySleepTests {
    private func startDimmedController(monitorInternet: Bool = false) async throws -> (
        controller: ControllerService, platform: ClosedLidDisplayPlatform, client: ControllerClient,
        runtime: URL, store: SettingsStore, original: DisplayRestoration
    ) {
        let directory = URL(fileURLWithPath: "/tmp/nd-" + UUID().uuidString.prefix(8))
        let runtime = directory.appendingPathComponent("run")
        let store = SettingsStore(url: directory.appendingPathComponent("config.json"))
        var settings = Settings()
        settings.dim = true
        settings.lock = false
        settings.forever = !monitorInternet
        settings.agent = false
        settings.internet = monitorInternet
        settings.every = 1
        settings.grace = 0
        settings.retries = 0
        try store.save(settings, expected: nil)
        let platform = ClosedLidDisplayPlatform(directory: runtime)
        let original = try await platform.snapshot().brightness
        let controller = try ControllerService(platform: platform, settingsStore: store, runtimeDirectory: runtime)
        addTeardownBlock {
            await controller.shutdown()
            try FileManager.default.removeItem(at: directory)
        }
        try await controller.start()
        let client = ControllerClient(runtimeDirectory: runtime)
        XCTAssertNil(try client.request(.init(command: .start, startIntent: client.startIntent())).error)
        try await waitFor("confirmed Dim hold", attempts: 800) {
            let status = await controller.status()
            return status.holding && (!monitorInternet || status.state.lastInternetVerified)
        }
        XCTAssertEqual(try DisplayRestorationStore.load(directory: runtime), original)
        return (controller, platform, client, runtime, store, original)
    }

    func testDockedConnectivityPauseRecoversWithoutOwnershipReset() async throws {
        let f = try await startDimmedController(monitorInternet: true)
        await f.platform.setPanel(nil)
        await f.platform.setOnline(false)
        try await waitFor("offline release", attempts: 1400) {
            await f.controller.status().message != nil
        }
        let paused = try XCTUnwrap(try f.client.request(.init(command: .status)).status)
        XCTAssertEqual(paused.state.pause, .connectivity)
        XCTAssertTrue(paused.state.desiredEnabled)
        XCTAssertTrue(paused.state.requiresPowerRestoration)
        XCTAssertNotEqual(paused.state.powerOwnershipResetRequired, true)
        XCTAssertEqual(paused.message, DisplayRestorationDeferred().localizedDescription)
        XCTAssertTrue(paused.sample.lidClosed)
        XCTAssertTrue(ForegroundStatus.lines(paused).contains { $0.contains("Lid: closed") })
        XCTAssertTrue(paused.message?.contains("Open the lid") == true)
        XCTAssertTrue(paused.message?.contains("brightness") == true)
        XCTAssertTrue(ForegroundStatus.lines(paused).contains { $0.contains("Open the lid") })
        XCTAssertEqual(GUIProtectionActions(status: paused, helper: .enabled).leading.command, .stop)
        XCTAssertFalse(GUIProtectionSummary(status: paused).detail.contains("Choose Start"))
        var confirmation = ControllerRequest(command: .status)
        confirmation.confirmManagedResume = true
        let blocked = try f.client.request(confirmation)
        XCTAssertTrue(blocked.error?.contains("Open the lid") == true)
        XCTAssertEqual(blocked.status?.state.pause, .connectivity)
        await f.platform.setOnline(true)
        try await waitFor("verified internet while docked", attempts: 1000) {
            await f.controller.status().state.lastInternetVerified
        }
        let pending = await f.controller.status()
        XCTAssertFalse(pending.holding)
        XCTAssertTrue(pending.state.requiresPowerRestoration)
        XCTAssertEqual(try DisplayRestorationStore.load(directory: f.runtime), f.original)
        let before = await f.platform.helperWrites()
        XCTAssertEqual(before, [true, false])

        await f.platform.setPanel(f.original.displayID)
        try await waitFor("automatic recovery after undocking", attempts: 1000) {
            await f.controller.status().holding
        }
        let recovered = try await f.platform.snapshot()
        XCTAssertEqual(recovered.writes, [0, f.original.brightness])
        XCTAssertEqual(recovered.effects.filter { if case .acquired = $0 { return true }; return false },
                       [.acquired(brightness: f.original.brightness), .acquired(brightness: f.original.brightness)])
        let after = await f.platform.helperWrites()
        XCTAssertEqual(after, [true, false, true])
        XCTAssertNil(try DisplayRestorationStore.load(directory: f.runtime))
        let opened = try XCTUnwrap(try f.client.request(.init(command: .status)).status)
        XCTAssertNil(opened.message)
        XCTAssertFalse(opened.sample.lidClosed)
        XCTAssertTrue(ForegroundStatus.lines(opened).contains { $0.contains("Lid: open") })
    }

    func testRoundedBrightnessRestoreKeepsConnectivityPause() async throws {
        let fixture = try await startDimmedController(monitorInternet: true)
        await fixture.platform.roundBrightnessRestoration()
        await fixture.platform.setOnline(false)
        try await waitFor("connectivity release after Dim", attempts: 1400) {
            let status = await fixture.controller.status()
            return !status.holding && (!status.state.requiresPowerRestoration || status.message != nil)
        }
        let paused = await fixture.controller.status()
        XCTAssertEqual(paused.state.pause, .connectivity)
        XCTAssertTrue(paused.state.desiredEnabled)
        XCTAssertNil(paused.message)
        XCTAssertNil(try DisplayRestorationStore.load(directory: fixture.runtime))
        let restored = try await fixture.platform.snapshot()
        XCTAssertEqual(restored.brightness.brightness, fixture.original.brightness.nextDown)
        XCTAssertEqual(restored.writes, [0, fixture.original.brightness])

        await fixture.platform.setOnline(true)
        try await waitFor("verified internet resumes protection", attempts: 1000) {
            await fixture.controller.status().holding
        }
        let recovered = await fixture.controller.status()
        XCTAssertNil(recovered.state.pause)
        let power = await fixture.platform.helperWrites()
        XCTAssertEqual(power, [true, false, true])
    }

    func testPanelReturnCannotClearConnectivityPauseBeforeVerification() async throws {
        let f = try await startDimmedController(monitorInternet: true)
        await f.platform.setPanel(nil)
        await f.platform.setOnline(false)
        try await waitFor("offline release", attempts: 1400) {
            await f.controller.status().message?.contains("Open the lid") == true
        }
        await f.platform.setPanel(f.original.displayID)
        try await waitFor("brightness restored while still offline", attempts: 800) {
            await !f.controller.status().state.requiresPowerRestoration
        }
        let waiting = await f.controller.status()
        XCTAssertEqual(waiting.state.pause, .connectivity)
        XCTAssertFalse(waiting.holding)
        XCTAssertFalse(waiting.state.lastInternetVerified)
        XCTAssertNil(waiting.message)
        let power = await f.platform.helperWrites()
        XCTAssertEqual(power, [true, false])
        XCTAssertNil(try DisplayRestorationStore.load(directory: f.runtime))
        await f.platform.setOnline(true)
        try await waitFor("verified internet after brightness recovery", attempts: 1000) {
            await f.controller.status().holding
        }
        let resumed = await f.controller.status()
        XCTAssertTrue(resumed.state.lastInternetVerified)
        XCTAssertNil(resumed.state.pause)
    }

    func testFirstStartRestoresReturnedPanelBeforeSameOwnerAcquisition() async throws {
        let f = try await startDimmedController()
        await f.platform.setPanel(nil)
        XCTAssertNil(try f.client.request(.init(command: .stop)).error)
        try await waitFor("unresolved Stop") { await f.controller.status().message != nil }
        let stopped = await f.controller.status()
        XCTAssertEqual(stopped.state.pause, .stopped)
        XCTAssertTrue(stopped.state.requiresPowerRestoration)
        XCTAssertEqual(try DisplayRestorationStore.load(directory: f.runtime), f.original)
        await f.platform.setPanel(f.original.displayID)
        XCTAssertNil(try f.client.request(.init(command: .start, startIntent: f.client.startIntent())).error)
        try await waitFor("first Start result", attempts: 800) {
            let state = await f.controller.status()
            return state.holding || state.state.pause == .ownership
        }
        let resumed = await f.controller.status()
        XCTAssertTrue(resumed.holding)
        XCTAssertNil(resumed.message)
        let snapshot = try await f.platform.snapshot()
        XCTAssertEqual(snapshot.writes, [0, f.original.brightness])
        XCTAssertEqual(snapshot.effects.filter { if case .acquired = $0 { return true }; return false }.count, 2)
        let power = await f.platform.helperWrites()
        XCTAssertEqual(power, [true, false, true])
        XCTAssertNil(try DisplayRestorationStore.load(directory: f.runtime))
    }

    func testStoppedOwnerAndReplacementRestoreReturnedPanelWithoutRearming() async throws {
        for replace in [false, true] {
            let f = try await startDimmedController()
            await f.platform.setPanel(nil)
            XCTAssertNil(try f.client.request(.init(command: .stop)).error)
            try await waitFor("deferred Stop") { await f.controller.status().message?.contains("Open the lid") == true }
            let stopped = try StateJournal.load(directory: f.runtime)
            XCTAssertFalse(stopped.desiredEnabled)
            XCTAssertTrue(stopped.requiresPowerRestoration)
            let owner: ControllerService, platform: ClosedLidDisplayPlatform
            if replace {
                let blocked = await f.controller.request(.init(command: .prepareUpdate))
                XCTAssertTrue(blocked.error?.contains("Open the lid") == true)
                XCTAssertThrowsError(try OfflineController.assertQuiescent(runtimeDirectory: f.runtime))
                platform = ClosedLidDisplayPlatform(directory: f.runtime, inheritedDim: true)
                owner = try ControllerService(platform: platform, settingsStore: f.store, runtimeDirectory: f.runtime)
                addTeardownBlock { await owner.shutdown() }
                try await owner.start()
                try await waitFor("previous helper confirmation while docked") {
                    await owner.status().message?.contains("Open the lid") == true
                }
                let confirmed = await platform.confirmations
                XCTAssertEqual(confirmed, 1)
            } else {
                owner = f.controller
                platform = f.platform
            }
            XCTAssertEqual(try DisplayRestorationStore.load(directory: f.runtime), f.original)
            await platform.setPanel(f.original.displayID)
            try await waitFor("idle brightness recovery", attempts: 800) {
                await !owner.status().state.requiresPowerRestoration
            }
            let status = await owner.status()
            XCTAssertNil(status.message)
            XCTAssertFalse(status.holding)
            XCTAssertEqual(status.state.pause, .stopped)
            XCTAssertEqual(status.state.lastStopID, stopped.lastStopID)
            XCTAssertNil(try DisplayRestorationStore.load(directory: f.runtime))
            let restored = try await platform.snapshot()
            XCTAssertEqual(restored.brightness, f.original)
            XCTAssertEqual(restored.writes, replace ? [f.original.brightness] : [0, f.original.brightness])
            let power = await platform.helperWrites()
            XCTAssertEqual(power, replace ? [] : [true, false])
            let prepared = await owner.request(.init(command: .prepareUpdate))
            XCTAssertNil(prepared.error)
            try OfflineController.assertQuiescent(runtimeDirectory: f.runtime, requireJournal: true)
        }
    }

    func testFirstStartCanRepairFailedDisplayWriteButCannotIgnoreFailure() async throws {
        let f = try await startDimmedController()
        await f.platform.setPanel(f.original.displayID)
        await f.platform.failBrightnessWrites(true)
        XCTAssertNil(try f.client.request(.init(command: .stop)).error)
        try await waitFor("strict restoration failure") {
            await f.controller.status().message?.contains(ProtectionFailure.localRestoration.localizedDescription) == true
        }
        let failedPower = await f.platform.helperWrites()
        XCTAssertEqual(failedPower, [true, false])
        XCTAssertEqual(try DisplayRestorationStore.load(directory: f.runtime), f.original)
        await f.platform.failBrightnessWrites(false)
        XCTAssertNil(try f.client.request(.init(command: .start, startIntent: f.client.startIntent())).error)
        try await waitFor("repair and acquire on first Start", attempts: 800) { await f.controller.status().holding }
        let repaired = try await f.platform.snapshot()
        XCTAssertEqual(repaired.brightness, f.original)
        XCTAssertEqual(repaired.writes, [0, f.original.brightness, f.original.brightness])
        XCTAssertEqual(repaired.effects.suffix(2).first, .acquired(brightness: f.original.brightness))
        let power = await f.platform.helperWrites()
        XCTAssertEqual(power, [true, false, true])
        XCTAssertNil(try DisplayRestorationStore.load(directory: f.runtime))
    }

    func testOnlyOfflineInitialReadCanDeferLocalRestoration() throws {
        for fault in ["offline", "assertion", "identity", "write", "readback"] {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            defer { try? FileManager.default.removeItem(at: directory) }
            let panel = SyntheticDisplayBrightness()
            let original = try panel.read()
            let display = DisplayActions(directory: directory, brightness: panel)
            try display.dim()
            switch fault {
            case "identity": panel.displayID = UUID()
            case "write": panel.beforeWrite = { _ in throw DisplayBrightnessError.panelOffline }
            case "readback": panel.beforeWrite = { [weak panel] _ in panel?.displayID = nil }
            default: panel.displayID = nil
            }
            XCTAssertFalse(display.restore(assertionsReleased: fault != "assertion"), fault)
            XCTAssertThrowsError(try display.requireRestored(), fault) { error in
                if fault == "offline" { XCTAssertTrue(error is DisplayRestorationDeferred) }
                else { XCTAssertEqual(error as? ProtectionFailure, .localRestoration) }
            }
            panel.displayID = nil
            XCTAssertThrowsError(try display.retryBeforeAcquiring(assertionsReleased: true), fault) { error in
                XCTAssertEqual(error is DisplayRestorationDeferred, fault == "offline", fault)
            }
            XCTAssertEqual(try DisplayRestorationStore.load(directory: directory), original)
            panel.beforeWrite = nil
            panel.displayID = original.displayID
            if fault == "assertion" {
                XCTAssertThrowsError(try display.retryBeforeAcquiring(assertionsReleased: false))
                XCTAssertEqual(panel.writes, [0])
            }
            try display.retryBeforeAcquiring(assertionsReleased: true)
            XCTAssertFalse(display.restorationPending)
            XCTAssertEqual(try panel.read(), original)
            XCTAssertNil(try DisplayRestorationStore.load(directory: directory))
        }
    }

    func testOfflineRetryCannotForgetOrReplacePendingBrightness() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let panel = SyntheticDisplayBrightness()
        let original = try panel.read()
        let owner = DisplayActions(directory: directory, brightness: panel)
        try owner.dim()
        panel.displayID = nil
        XCTAssertFalse(owner.restore())
        panel.displayID = original.displayID
        try DisplayRestorationStore.clear(directory: directory)
        XCTAssertFalse(owner.restore(), "a missing record is not evidence of restored brightness")
        let different = DisplayRestoration(displayID: original.displayID, brightness: 0.25)
        try DisplayRestorationStore.save(different, directory: directory)
        XCTAssertFalse(owner.restore())
        XCTAssertEqual(try DisplayRestorationStore.load(directory: directory), different)
        XCTAssertEqual(panel.writes, [0])
        try DisplayRestorationStore.clear(directory: directory)
        try DisplayRestorationStore.save(original, directory: directory)
        XCTAssertTrue(owner.restore())
        XCTAssertEqual(panel.writes, [0, original.brightness])
        XCTAssertNil(try DisplayRestorationStore.load(directory: directory))
    }

    func testBrightnessRetryCannotReplayBatterySleepOrBypassNormalWake() async throws {
        let f = try await startDimmedController()
        await f.platform.setPanel(nil)
        await f.platform.setLowBattery(true)
        await f.controller.send(.tick(await f.platform.sample()))
        try await waitFor("deferred battery release") {
            await f.controller.status().message?.contains("Open the lid") == true
        }
        let low = await f.controller.status()
        XCTAssertEqual(low.state.pause, .battery)
        XCTAssertFalse(low.holding)
        await f.platform.setPanel(f.original.displayID)
        await f.controller.send(.tick(await f.platform.sample()))
        try await waitFor("brightness restored on low battery") {
            await !f.controller.status().state.requiresPowerRestoration
        }
        let restored = await f.controller.status()
        XCTAssertEqual(restored.state.pause, .battery)
        XCTAssertNil(restored.message)
        XCTAssertNil(try DisplayRestorationStore.load(directory: f.runtime))
        await f.controller.send(.maintenanceWake)
        await f.platform.setLowBattery(false)
        await f.controller.send(.tick(await f.platform.sample()))
        let maintenance = await f.controller.status()
        XCTAssertEqual(maintenance.state.pause, .maintenanceWake)
        XCTAssertFalse(maintenance.holding)
        let power = await f.platform.helperWrites()
        XCTAssertEqual(power, [true, false])
        await f.controller.send(.normalWake)
        try await waitFor("resume only on normal wake") { await f.controller.status().holding }
        let requests = await f.platform.sleepRequests
        XCTAssertEqual(requests, 0)
        let recoveredPower = await f.platform.helperWrites()
        XCTAssertEqual(recoveredPower, [true, false, true])
    }

    func testRoundedBrightnessRestoreAllowsBatterySleepAfterRelease() async throws {
        let fixture = try await startDimmedController()
        await fixture.platform.roundBrightnessRestoration()
        await fixture.platform.setLowBattery(true)
        await fixture.controller.send(.tick(await fixture.platform.sample()))
        try await waitFor("completed low-battery release after Dim") {
            let status = await fixture.controller.status()
            return !status.holding && (!status.state.requiresPowerRestoration || status.message != nil)
        }
        let paused = await fixture.controller.status()
        XCTAssertEqual(paused.state.pause, .battery)
        XCTAssertNil(paused.message)
        XCTAssertNil(try DisplayRestorationStore.load(directory: fixture.runtime))
        await fixture.controller.send(.tick(await fixture.platform.sample()))
        let restored = try await fixture.platform.snapshot()
        XCTAssertEqual(restored.writes, [0, fixture.original.brightness])
        XCTAssertEqual(restored.effects.last, .batterySleep(powerHeld: false, brightness: fixture.original.brightness.nextDown))
        let requests = await fixture.platform.sleepRequests
        XCTAssertEqual(requests, 1)
        let power = await fixture.platform.helperWrites()
        XCTAssertEqual(power, [true, false])
    }

    func testDeferredPanelKeepsLeaseButBlocksCleanRetirementAndBatterySleep() async throws {
        for cutoff in [false, true] {
            let fixture = try await startClosedLidDimFixture()
            await fixture.platform.setPanel(nil)
            var on = fixture.dim
            on.dim = false
            await fixture.executor.submit(on, epoch: 2)
            let updateFailure = await fixture.executor.flush()
            XCTAssertNil(updateFailure)
            let held = await fixture.platform.helperWrites()
            XCTAssertEqual(held, [true])
            if cutoff {
                await fixture.executor.submit(nil, epoch: 3, sleepCutoff: { 20 })
            } else {
                await fixture.executor.retire(epoch: 3)
            }
            let releaseFailure = await fixture.executor.flush()
            XCTAssertTrue(releaseFailure?.contains("Open the lid") == true)
            let power = await fixture.platform.helperWrites()
            let sleepRequests = await fixture.platform.sleepRequests
            XCTAssertEqual(power, [true, false])
            XCTAssertEqual(sleepRequests, 0)
            XCTAssertEqual(try DisplayRestorationStore.load(directory: fixture.directory), fixture.original)
            XCTAssertThrowsError(try OfflineController.assertQuiescent(runtimeDirectory: fixture.directory))

            await fixture.platform.setPanel(fixture.original.displayID)
            let recovery = ProtectionExecutor(platform: fixture.platform, previousRestorationPending: true,
                                              runtimeDirectory: fixture.directory) { _, _, _ in }
            await recovery.submit(nil, epoch: 1)
            let recoveryFailure = await recovery.flush()
            XCTAssertNil(recoveryFailure)
            let restored = try await fixture.platform.snapshot()
            XCTAssertEqual(restored.brightness, fixture.original)
            XCTAssertNil(restored.lease)
            XCTAssertEqual(restored.writes, [0, fixture.original.brightness])
            XCTAssertNil(try DisplayRestorationStore.load(directory: fixture.directory))
            try OfflineController.assertQuiescent(runtimeDirectory: fixture.directory)
        }
    }

    func testClosedLidDimExitRestoresBrightnessOnTheHeldLease() async throws {
        for displayOn in [true, false] {
            let fixture = try await startClosedLidDimFixture()
            let initial = try await fixture.platform.snapshot()
            let token = try XCTUnwrap(initial.lease)
            let mode = displayOn ? "On" : "Off"
            var revised = fixture.dim
            revised.dim = false
            revised.displayOn = displayOn
            await fixture.executor.submit(revised, epoch: 2)
            let failure = await fixture.executor.flush()
            XCTAssertNil(failure, mode)

            let updated = try await fixture.platform.snapshot()
            XCTAssertEqual(updated.lease, token, mode)
            XCTAssertEqual(updated.brightness, fixture.original, mode)
            XCTAssertEqual(updated.writes, [0, fixture.original.brightness], mode)
            XCTAssertNil(try DisplayRestorationStore.load(directory: fixture.directory), mode)
            var expected = initial.effects + [
                .updated(token, brightness: 0), .assertion(displayOn, brightness: fixture.original.brightness)
            ]
            if !displayOn { expected.append(.sleep(assertionHeld: false, brightness: fixture.original.brightness)) }
            XCTAssertEqual(updated.effects, expected, mode)
            let helperWrites = await fixture.platform.helperWrites()
            XCTAssertEqual(helperWrites, [true], "the same helper hold remains active for \(mode)")

            await fixture.executor.retire(epoch: 3)
            await fixture.executor.flush()
        }
    }

    func testLidOpenKeepsHoldAfterRoundedBrightnessRestore() async throws {
        let fixture = try await startClosedLidDimFixture()
        let initial = try await fixture.platform.snapshot()
        let token = try XCTUnwrap(initial.lease)
        await fixture.platform.roundBrightnessRestoration()
        await fixture.platform.setPanel(fixture.original.displayID)
        await fixture.executor.submit(fixture.dim, epoch: 2)
        let failure = await fixture.executor.flush()
        XCTAssertNil(failure)

        let restored = try await fixture.platform.snapshot()
        XCTAssertEqual(restored.lease, token)
        XCTAssertEqual(restored.brightness.displayID, fixture.original.displayID)
        XCTAssertEqual(restored.brightness.brightness, fixture.original.brightness.nextDown)
        XCTAssertEqual(restored.writes, [0, fixture.original.brightness])
        XCTAssertEqual(restored.effects, initial.effects + [
            .updated(token, brightness: 0), .assertion(true, brightness: fixture.original.brightness.nextDown)
        ])
        XCTAssertNil(try DisplayRestorationStore.load(directory: fixture.directory))
        let power = await fixture.platform.helperWrites()
        XCTAssertEqual(power, [true])
        await fixture.executor.retire(epoch: 3)
        await fixture.executor.flush()
    }

    func testClosedLidDimExitRetriesFailedRestoreBeforeReacquiring() async throws {
        let fixture = try await startClosedLidDimFixture()
        let initial = try await fixture.platform.snapshot()
        let token = try XCTUnwrap(initial.lease)
        var off = fixture.dim
        off.dim = false
        off.displayOn = false
        await fixture.platform.failBrightnessWrites(true)
        await fixture.executor.submit(off, epoch: 2)
        let failure = await fixture.executor.flush()
        XCTAssertTrue(failure?.contains(ProtectionFailure.localRestoration.localizedDescription) == true)

        let failed = try await fixture.platform.snapshot()
        XCTAssertNil(failed.lease)
        XCTAssertEqual(failed.brightness, initial.brightness)
        XCTAssertEqual(failed.writes, [0, fixture.original.brightness, fixture.original.brightness],
                       "the policy exit and its serialized cleanup must both attempt restoration")
        XCTAssertEqual(failed.effects, initial.effects + [.updated(token, brightness: 0)])
        XCTAssertEqual(try DisplayRestorationStore.load(directory: fixture.directory), fixture.original)
        let retiredPower = await fixture.platform.helperWrites()
        XCTAssertEqual(retiredPower, [true, false])

        // A new executor with unresolved restoration must replay the record before acquiring.
        await fixture.platform.failBrightnessWrites(false)
        let recovery = ProtectionExecutor(platform: fixture.platform, previousRestorationPending: true,
                                          runtimeDirectory: fixture.directory) { _, _, _ in }
        await recovery.submit(off, epoch: 1)
        let recoveryFailure = await recovery.flush()
        XCTAssertNil(recoveryFailure)
        let recovered = try await fixture.platform.snapshot()
        XCTAssertNotNil(recovered.lease)
        XCTAssertNotEqual(recovered.lease, token)
        XCTAssertEqual(recovered.brightness, fixture.original)
        XCTAssertEqual(recovered.writes, failed.writes + [fixture.original.brightness])
        XCTAssertEqual(recovered.effects, failed.effects + [
            .acquired(brightness: fixture.original.brightness),
            .assertion(false, brightness: fixture.original.brightness),
            .sleep(assertionHeld: false, brightness: fixture.original.brightness)
        ])
        XCTAssertNil(try DisplayRestorationStore.load(directory: fixture.directory))
        let recoveredPower = await fixture.platform.helperWrites()
        XCTAssertEqual(recoveredPower, [true, false, true])

        await recovery.retire(epoch: 2)
        await recovery.flush()
    }

    private func startClosedLidDimFixture() async throws -> (
        directory: URL, platform: ClosedLidDisplayPlatform, executor: ProtectionExecutor,
        dim: Settings, original: DisplayRestoration
    ) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]
        )
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        let platform = ClosedLidDisplayPlatform(directory: directory)
        let executor = ProtectionExecutor(platform: platform, runtimeDirectory: directory) { _, _, _ in }
        var dim = Settings()
        dim.dim = true
        dim.displayOn = true
        dim.lock = false
        let original = try await platform.snapshot().brightness
        await executor.submit(dim, epoch: 1)
        let failure = await executor.flush()
        XCTAssertNil(failure)
        let held = try await platform.snapshot()
        XCTAssertEqual(held.brightness.brightness, 0)
        XCTAssertEqual(held.writes, [0])
        XCTAssertEqual(held.effects, [.acquired(brightness: original.brightness), .assertion(true, brightness: original.brightness)])
        XCTAssertEqual(try DisplayRestorationStore.load(directory: directory), original)
        return (directory, platform, executor, dim, original)
    }
}
#endif

extension BatterySleepTests {
    func testHelperTimerResetBlocksDirtyLoginRecoveryUntilExplicitStart() async throws {
        let helper = TimerRevocationHelper()
        let token = try await helper.acquire(connection: UUID(), threshold: 10)
        let (runtime, store) = try dirtyLoginFixture()
        try await helper.revokeAndDisconnect(token, forExternalReset: true)
        let reset = await helper.status().ownershipReset
        XCTAssertNotNil(reset)

        let (first, firstPlatform) = try await startRecoveredController(helper: helper, runtime: runtime, store: store)
        let firstBoot = await first.status()
        XCTAssertEqual(firstBoot.state.crashRestarts, 1)
        XCTAssertEqual(firstBoot.state.pause, .ownership)
        await assertOwnershipPause(first, platform: firstPlatform)
        await first.shutdown(preserveIntent: true)

        try await helper.restart()
        let (replacement, platform) = try await startRecoveredController(helper: helper, runtime: runtime, store: store)
        await assertOwnershipPause(replacement, platform: platform)
        let beforeStart = await helper.writes()
        XCTAssertEqual(beforeStart, [true])
        let resetAfterRestart = await helper.status().ownershipReset
        XCTAssertEqual(resetAfterRestart, reset)

        await replacement.send(.start)
        try await waitFor("explicit Start after the helper reset") { await replacement.status().holding }
        let effects = await platform.localEffects
        XCTAssertEqual(effects, 1)
        let afterStart = await helper.status()
        XCTAssertNil(afterStart.ownershipReset)
        XCTAssertTrue(afterStart.active)
    }

    func testHelperTimerBatteryRevocationAllowsACAfterDirtyLoginRecovery() async throws {
        let helper = TimerRevocationHelper()
        let token = try await helper.acquire(connection: UUID(), threshold: 10)
        let (runtime, store) = try dirtyLoginFixture()
        try await helper.revokeAndDisconnect(token, forExternalReset: false)
        try await helper.restart()

        let (controller, platform) = try await startRecoveredController(helper: helper, runtime: runtime, store: store)
        let paused = await controller.status()
        XCTAssertEqual(paused.state.pause, .battery)
        XCTAssertNotEqual(paused.state.powerOwnershipResetRequired, true)
        XCTAssertFalse(paused.holding)

        await helper.connectAC()
        await controller.send(.tick(await platform.sample()))
        try await waitFor("AC power without explicit Start after a battery revocation") { await controller.status().holding }
        let effects = await platform.localEffects
        let sleepAttempts = await platform.sleepAttempts
        let writes = await helper.writes()
        XCTAssertEqual(effects, 1)
        XCTAssertEqual(sleepAttempts, 0)
        XCTAssertEqual(writes, [true, false, true])
    }

    private func dirtyLoginFixture() throws -> (URL, SettingsStore) {
        let directory = URL(fileURLWithPath: "/tmp/nb-" + UUID().uuidString.prefix(8))
        let runtime = directory.appendingPathComponent("run")
        try FileManager.default.createDirectory(at: runtime, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        let store = SettingsStore(url: directory.appendingPathComponent("config.json"))
        var settings = Settings()
        settings.forever = true
        settings.launchAtLogin = true
        settings.batteryBelow = 10
        try store.save(settings, expected: nil)
        // This is the on-disk state while the old controller held protection,
        // before it could learn the timer's reason for retiring the lease.
        var state = ControllerState()
        state.desiredEnabled = true
        state.pause = nil
        state.uncleanShutdown = true
        state.powerRestorationPending = true
        let journal = runtime.appendingPathComponent("state.json")
        try JSONEncoder().encode(state).write(to: journal)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: journal.path)
        return (runtime, store)
    }

    private func startRecoveredController(
        helper: TimerRevocationHelper, runtime: URL, store: SettingsStore
    ) async throws -> (ControllerService, TimerRevocationPlatform) {
        let platform = TimerRevocationPlatform(helper: helper)
        let controller = try ControllerService(platform: platform, settingsStore: store, runtimeDirectory: runtime)
        addTeardownBlock { await controller.shutdown() }
        try await controller.start()
        return (controller, platform)
    }

    private func assertOwnershipPause(_ controller: ControllerService, platform: TimerRevocationPlatform) async {
        await controller.send(.tick(await platform.sample()))
        await controller.send(.normalWake)
        await controller.send(.beginForce)
        await controller.send(.tick(await platform.sample()))
        let paused = await controller.status()
        XCTAssertEqual(paused.state.pause, .ownership)
        XCTAssertEqual(paused.state.powerOwnershipResetRequired, true)
        XCTAssertEqual(paused.forceMode, false)
        XCTAssertFalse(paused.holding)
        let attempts = await platform.acquireAttempts
        let effects = await platform.localEffects
        let sleepAttempts = await platform.sleepAttempts
        XCTAssertEqual(attempts, 0)
        XCTAssertEqual(effects, 0)
        XCTAssertEqual(sleepAttempts, 0)
    }
}

extension BatterySleepTests {
    func testStaleRenewalWithoutBatteryEvidenceRequiresExplicitStartAcrossRestart() async throws {
        try await checkStaleRenewal(afterRecovery: false)
    }

    func testLegacyStaleLeaseAfterACAndRenewalRequiresExplicitStartAcrossRestart() async throws {
        try await checkStaleRenewal(afterRecovery: true)
    }

    func testLegacyStaleLeaseExpiresOnlyLowEvidencePredatingSuccessfulRenewal() async throws {
        for mode in ["policy", "renewal", "duringRenewal"] {
            let platform = RecordingBatteryPlatform()
            let (controller, _, store) = try await startLeaseFixture(platform)
            addTeardownBlock { await platform.completeRenewal() }
            let low = MachineSample(onBattery: true, batteryPercent: 9)
            // Power was read before activity and never delivered to the
            // controller. A policy edit can still reuse its cached 11% tick.
            if mode == "policy" {
                await platform.update(low)
                _ = await platform.sample()
                var edit = try store.load()
                edit.batteryBelow = 8
                let commit = try store.commit(edit, expected: Data(contentsOf: store.url))
                let reply = await controller.request(commit.request)
                XCTAssertNil(reply.error)
                await controller.send(.tick(.init(onBattery: true, batteryPercent: 11)))
                try await waitFor("accepted lowered cutoff") { await platform.acceptedUpdates == 1 }
            } else {
                if mode == "renewal" {
                    await platform.update(low)
                    _ = await platform.sample()
                    await platform.update(.init(onBattery: true, batteryPercent: 11))
                }
                await platform.startRenewal()
                try await waitFor("pending renewal") { await platform.renewalBlocked }
                if mode == "duringRenewal" {
                    await platform.update(low)
                    _ = await platform.sample()
                }
                await platform.finishRenewal()
            }
            // No AC observation. The old helper has no exact-token reason.
            // Only a low newer than the successful call can explain this loss.
            let safe = MachineSample(onBattery: true, batteryPercent: mode == "policy" ? 9 : 11)
            _ = await platform.recordRenewalFailure("staleLease", sample: safe)
            let prepared = await controller.request(.init(command: .prepareUpdate))
            XCTAssertNil(prepared.error)
            XCTAssertEqual(prepared.status?.state.powerOwnershipResetRequired == true, mode != "duringRenewal", mode)
            let commands = await platform.commands
            XCTAssertTrue(commands.isEmpty)
        }
    }

    private func checkStaleRenewal(afterRecovery: Bool) async throws {
        let platform = RecordingBatteryPlatform()
        let (controller, runtime, store) = try await startLeaseFixture(platform)
        if afterRecovery {
            // A delayed activity tick never delivered this low to the owner.
            // The same token then renewed successfully on external power.
            await platform.update(.init(onBattery: true, batteryPercent: 9))
            _ = await platform.sample()
            await platform.update(.init())
            await controller.send(.tick(await platform.sample()))
            await changeDisplayPolicy(controller)
            try await waitFor("accepted AC renewal") { await platform.acceptedUpdates == 1 }
            try await waitFor("continuing hold") { await controller.status().holding }
        }
        let failed = await platform.recordRenewalFailure("staleLease", sample: MachineSample())
        await controller.send(.tick(failed))
        try await waitFor("release of the revoked lease") { await platform.releases == 1 }

        let ready = await platform.restoreReadiness(on: MachineSample())
        await controller.send(.tick(ready))
        let prepared = await controller.request(.init(command: .prepareUpdate))
        XCTAssertNil(prepared.error)
        XCTAssertEqual(prepared.status?.state.pause, .ownership)
        XCTAssertEqual(prepared.status?.holding, false)
        let oldAcquisitions = await platform.acquisitions
        XCTAssertEqual(oldAcquisitions, afterRecovery ? 2 : 1)

        let replacementPlatform = RecordingBatteryPlatform()
        let replacement = try ControllerService(platform: replacementPlatform, settingsStore: store, runtimeDirectory: runtime)
        addTeardownBlock { await replacement.shutdown() }
        try await replacement.start(afterUpdate: true)
        await replacement.send(.tick(.init()))
        await replacement.send(.normalWake)
        await replacement.send(.beginForce)
        let paused = await replacement.status()
        XCTAssertEqual(paused.state.pause, .ownership)
        XCTAssertFalse(paused.holding)
        let before = await replacementPlatform.acquisitions
        XCTAssertEqual(before, 0)

        await replacement.send(.start)
        try await waitFor("explicit Start to reacquire") { await replacement.status().holding }
        let after = await replacementPlatform.acquisitions
        XCTAssertEqual(after, 1)
    }

    func testBatteryTriggeredStaleRenewalAllowsCutoffAndACRecovery() async throws {
        try await checkLowBatteryLeaseRevocation(reason: "staleLease", expectsOwnershipPause: false)
    }

    func testExplicitBatteryRevocationAllowsCutoffAndACRecovery() async throws {
        try await checkLowBatteryLeaseRevocation(reason: "unsafeBattery", expectsOwnershipPause: false)
    }

    func testExternalResetOnLowBatteryAllowsCutoffButNotACRearm() async throws {
        try await checkLowBatteryLeaseRevocation(reason: "externalChange", expectsOwnershipPause: true)
    }

    func testPolicyUpdateExternalResetAllowsCutoffButNotACRearm() async throws {
        try await checkLowBatteryLeaseRevocation(reason: "externalChange", expectsOwnershipPause: true, duringUpdate: true)
    }

    func testRepeatedAcquireRejectionRequiresFreshStartEvenWithSameHelperObservation() async throws {
        let platform = RecordingBatteryPlatform()
        let (controller, runtime, store) = try await startLeaseFixture(platform)
        let client = ControllerClient(runtimeDirectory: runtime)
        XCTAssertNil(try client.request(.init(command: .stop)).error)
        try await waitFor("initial hold to drain") { await !controller.status().state.requiresPowerRestoration }

        // A legacy helper has no reset slot. The platform retains one local
        // observation until a successful acquire, even across failures.
        var ownership = PowerOwnershipState()
        var intent = try client.startIntent()
        for attempt in 1...2 {
            ownership.recordLegacyLoss()
            let rejected = MachineSample(powerOwnershipLoss: ownership.loss)
            await platform.rejectNextPolicyUpdate("externalChange", sample: rejected)
            XCTAssertNil(try client.request(.init(command: .start, startIntent: intent)).error)
            try await waitFor("failed acquire \(attempt) to settle") {
                let attempts = await platform.acquisitions
                return await controller.status().state.requiresPowerRestoration == false && attempts == attempt + 1
            }
            let paused = await controller.status()
            XCTAssertEqual(paused.state.pause, .ownership)
            XCTAssertTrue(paused.state.forceRequiresStart)
            XCTAssertEqual(paused.state.lastPowerOwnershipLoss, ownership.loss)
            let fresh = try client.startIntent()
            XCTAssertNotEqual(fresh, intent)
            let ready = await platform.restoreReadiness(on: .init())
            await controller.send(.tick(ready))
            await controller.send(.normalWake)
            XCTAssertEqual(try client.startIntent(), fresh, "passive observations cannot invalidate a fresh Start")
            XCTAssertNotNil(try client.request(.init(command: .beginForce, startIntent: fresh)).error)
            XCTAssertNotNil(try client.request(.init(command: .start, startIntent: intent)).error)
            intent = fresh
        }
        let prepared = await controller.request(.init(command: .prepareUpdate))
        XCTAssertNil(prepared.error)
        XCTAssertEqual(prepared.status?.state.pause, .ownership)
        let attempts = await platform.acquisitions
        XCTAssertEqual(attempts, 3, "a healthy sample or Force cannot retry a rejected Start")

        let replacement = try ControllerService(platform: platform, settingsStore: store, runtimeDirectory: runtime)
        addTeardownBlock { await replacement.shutdown() }
        try await replacement.start(afterUpdate: true)
        let waiting = await replacement.status()
        XCTAssertEqual(waiting.state.pause, .ownership)
        XCTAssertFalse(waiting.holding)
        XCTAssertNil(try client.request(.init(command: .start, startIntent: intent)).error)
        try await waitFor("explicit recovery on the replacement") { await replacement.status().holding }
        let recovered = await replacement.status()
        XCTAssertNil(recovered.message)
    }

    func testConfirmedStartClearsResolvedOwnershipGuidance() async throws {
        let platform = RecordingBatteryPlatform()
        let (controller, runtime, _) = try await startLeaseFixture(platform)
        await platform.rejectNextPolicyUpdate("externalChange", sample: .init())
        await changeDisplayPolicy(controller)
        try await waitFor("revoked lease to finish restoring power") {
            let state = await controller.status().state
            return state.pause == .ownership && !state.requiresPowerRestoration
        }
        let client = ControllerClient(runtimeDirectory: runtime)
        let revoked = try client.request(.init(command: .status))
        XCTAssertTrue(ForegroundStatus.snapshot(revoked).contains("Choose Start"))
        let restart = try client.request(.init(command: .start, startIntent: client.startIntent()))
        XCTAssertNil(restart.error)
        XCTAssertEqual(restart.status?.holding, false)
        XCTAssertEqual(restart.status?.message, revoked.status?.message, "accepting Start is not proof of a new hold")
        let ready = await platform.restoreReadiness(on: .init())
        await controller.send(.tick(ready))
        try await waitFor("confirmed recovery after explicit Start") { await controller.status().holding }
        let recovered = try client.request(.init(command: .status))
        XCTAssertTrue(ForegroundStatus.snapshot(recovered).hasPrefix("Nightr On"))
        XCTAssertFalse(ForegroundStatus.snapshot(recovered).contains("Choose Start"))
        XCTAssertNil(recovered.status?.message)
    }

    func testBusyAcquireLeavesOtherUserProtectedAndOurShutdownClean() async throws {
        let directory = URL(fileURLWithPath: "/tmp/nb-" + UUID().uuidString.prefix(8))
        let runtime = directory.appendingPathComponent("run")
        let store = SettingsStore(url: directory.appendingPathComponent("config.json"))
        var settings = Settings()
        settings.forever = true
        try store.save(settings, expected: nil)
        let helper = TimerRevocationHelper()
        let other = try await helper.acquireForOtherUser()
        let platform = TimedAcquirePlatform(helper: helper)
        let controller = try ControllerService(platform: platform, settingsStore: store, runtimeDirectory: runtime)
        addTeardownBlock {
            await controller.shutdown()
            try await helper.disconnect(other.connection)
            try FileManager.default.removeItem(at: directory)
        }
        try await controller.start()
        let client = ControllerClient(runtimeDirectory: runtime)
        XCTAssertNil(try client.request(.init(command: .start, startIntent: client.startIntent())).error)
        try await waitFor("busy to pause without a restoration obligation") {
            let status = await controller.status()
            return status.state.pause == .ownership && !status.state.requiresPowerRestoration
        }
        let paused = try client.request(.init(command: .status))
        XCTAssertTrue(paused.status?.message?.contains("Another Nightr session") == true)
        XCTAssertFalse(ForegroundStatus.snapshot(paused).contains("restoration"))
        XCTAssertNil(try client.request(.init(command: .stop)).error)
        let prepared = await controller.request(.init(command: .prepareUpdate))
        XCTAssertNil(prepared.error)
        try OfflineController.assertQuiescent(runtimeDirectory: runtime, requireJournal: true)
        let checks = await platform.restorationChecks
        let writes = await helper.writes()
        XCTAssertEqual(checks, 0)
        XCTAssertEqual(writes, [true])
        try await helper.renew(other, threshold: 20)
        try await helper.release(other)
    }

    func testAcquireTimeoutRequiresStopAndReplacementBeforePowerCanRearm() async throws {
        let directory = URL(fileURLWithPath: "/tmp/nb-" + UUID().uuidString.prefix(8))
        let runtime = directory.appendingPathComponent("run")
        let store = SettingsStore(url: directory.appendingPathComponent("config.json"))
        var settings = Settings()
        settings.forever = true
        try store.save(settings, expected: nil)
        let helper = TimerRevocationHelper()
        let platform = TimedAcquirePlatform(helper: helper, timesOut: true)
        let controller = try ControllerService(platform: platform, settingsStore: store, runtimeDirectory: runtime)
        addTeardownBlock {
            await platform.reachDeadline()
            await platform.finishSamplingDrain()
            await controller.shutdown()
            try await platform.finishDisconnect()
            try FileManager.default.removeItem(at: directory)
        }
        try await controller.start()
        let client = ControllerClient(runtimeDirectory: runtime)
        XCTAssertNil(try client.request(.init(command: .start, startIntent: client.startIntent())).error)
        try await waitFor("the original helper acquire") { await platform.acquireStarted }
        await platform.reachDeadline()
        try await waitFor("the failed acquire to be reported") {
            let failed = await controller.status()
            return failed.controllerRestartRequired == true && failed.state.pause == .ownership
        }

        // A second connection sees a reachable helper before the original
        // connection's queued acquire has completed.
        let setup = await ManagedHelperReadiness.check(enabled: { true }) { await helper.status() }
        XCTAssertTrue(setup.ready)
        try await platform.deliverDelayedSuccess()
        let lateStatus = await helper.status()
        XCTAssertTrue(lateStatus.active)
        await controller.send(.tick(await platform.sample()))
        let pending = try client.request(.init(command: .status))
        let status = try XCTUnwrap(pending.status)
        XCTAssertFalse(status.holding)
        XCTAssertEqual(status.controllerRestartRequired, true)
        XCTAssertTrue(status.state.requiresPowerRestoration)
        let message = try XCTUnwrap(status.message)
        XCTAssertTrue(ForegroundStatus.snapshot(pending).contains("Stop and Quit"))
        XCTAssertTrue(message.contains("nightr stop"))
        let actions = GUIProtectionActions(status: status, helper: .enabled)
        XCTAssertEqual(actions.leading.command, .stop)
        XCTAssertTrue(actions.leading.isEnabled)
        XCTAssertFalse(actions.trailing.isEnabled)
        for command in [ControllerCommand.start, .beginForce] {
            let retry = try client.request(.init(command: command, startIntent: client.startIntent()))
            XCTAssertEqual(retry.error, message)
            XCTAssertEqual(retry.status?.state.lastPowerOwnershipLoss, status.state.lastPowerOwnershipLoss)
        }
        var confirmResume = ControllerRequest(command: .status)
        confirmResume.confirmManagedResume = true
        XCTAssertEqual(try client.request(confirmResume).error, message)
        await controller.send(.normalWake)
        let attempts = await platform.acquisitionAttempts
        let oldEffects = await platform.localEffects
        let oldSleep = await platform.sleepRequests
        XCTAssertEqual(attempts, 1)
        XCTAssertEqual(oldEffects, 0)
        XCTAssertEqual(oldSleep, 0)

        // Stop from a separate client must retire the owner even though
        // the original connection's restoration is still unconfirmed.
        let stopped = try await StopRecovery.stop(runtimeDirectory: runtime)
        XCTAssertEqual(stopped?.state.desiredEnabled, false)
        XCTAssertEqual(stopped?.holding, false)
        XCTAssertEqual(stopped?.state.requiresPowerRestoration, true)
        XCTAssertTrue(stopped?.message?.contains("Power restoration is unconfirmed") == true)
        try await waitFor("old sampling to drain after the Stop reply") { await platform.drainingSampling }
        let finishedBeforeDrain = await controller.hasFinishedShutdown()
        XCTAssertFalse(finishedBeforeDrain)
        await platform.finishSamplingDrain()
        try await waitFor("the timed-out owner to retire") { await controller.hasFinishedShutdown() }
        let journal = try StateJournal.load(directory: runtime)
        XCTAssertFalse(journal.desiredEnabled)
        XCTAssertTrue(journal.requiresPowerRestoration)
        let writesBeforeReplacement = await helper.writes()
        XCTAssertEqual(writesBeforeReplacement, [true], "retirement never guesses that the old lease is gone")

        let replacementPlatform = TimedAcquirePlatform(helper: helper)
        let replacement = try ControllerService(platform: replacementPlatform, settingsStore: store, runtimeDirectory: runtime)
        addTeardownBlock { await replacement.shutdown() }
        try await replacement.start()
        try await waitFor("the replacement to check the still-active helper lease") {
            await replacement.status().message?.contains(ProtectionFailure.helperRestoration.localizedDescription) == true
        }
        XCTAssertNil(try client.request(.init(command: .start, startIntent: client.startIntent())).error)
        try await waitFor("the replacement to check restoration again") {
            await replacementPlatform.restorationChecks >= 2
        }
        let blockedAttempts = await replacementPlatform.acquisitionAttempts
        let blockedStatus = await replacement.status()
        XCTAssertEqual(blockedAttempts, 0)
        XCTAssertFalse(blockedStatus.holding)
        XCTAssertTrue(blockedStatus.state.requiresPowerRestoration)
        try await waitFor("the replacement's failed Start to finish") { await replacement.status().state.pause == .ownership }

        try await platform.finishDisconnect()
        XCTAssertNil(try client.request(.init(command: .start, startIntent: client.startIntent())).error)
        try await waitFor("the replacement's confirmed hold") { await replacement.status().holding }
        let recovery = await replacement.status()
        XCTAssertNil(recovery.message)
        XCTAssertNil(recovery.controllerRestartRequired)
        let newEffects = await replacementPlatform.localEffects
        let writesAfterRecovery = await helper.writes()
        XCTAssertEqual(newEffects, 1)
        XCTAssertEqual(writesAfterRecovery, [true, false, true], "the old connection restored before a new acquire changed power")
    }

    func testSampledOwnershipResetKeepsStartGuidanceUntilConfirmedHold() async throws {
        let platform = RecordingBatteryPlatform()
        let (controller, runtime, _) = try await startLeaseFixture(platform)
        let client = ControllerClient(runtimeDirectory: runtime)
        try await revokeOwnershipInSample(controller, platform: platform)
        let revoked = try client.request(.init(command: .status))
        XCTAssertEqual(revoked.status?.state.pause, .ownership)
        XCTAssertEqual(revoked.status?.state.ownershipRecoveryPending, true)

        await controller.send(.tick(await platform.restoreReadiness(on: .init())))
        await platform.delayNextAcquire()
        addTeardownBlock { await platform.completeAcquire() }
        let start = try client.request(.init(command: .start, startIntent: client.startIntent()))
        XCTAssertNil(start.error)
        XCTAssertEqual(start.status?.holding, false)
        try await confirmBlockedOwnershipRecovery(controller, platform: platform, client: client)
        XCTAssertTrue(ForegroundStatus.snapshot(revoked).contains("Start"))
        XCTAssertTrue(start.status?.message?.contains("Start") == true)
    }

    func testReplacementKeepsAcknowledgedOwnershipGuidanceThroughOffAndBlockedAcquisition() async throws {
        let platform = RecordingBatteryPlatform()
        let (controller, runtime, store) = try await startLeaseFixture(platform)
        let client = ControllerClient(runtimeDirectory: runtime)
        await platform.delayNextRelease()
        addTeardownBlock { await platform.completeRelease() }
        let sample = await platform.recordRenewalFailure("externalChange", sample: .init())
        await controller.send(.tick(sample))
        try await waitFor("cleanup after the sampled reset") { await platform.releaseBlocked }

        let stopped = try client.request(.init(command: .stop))
        XCTAssertNil(stopped.error)
        XCTAssertEqual(stopped.status?.state.pause, .stopped)
        XCTAssertEqual(stopped.status?.state.ownershipRecoveryPending, true)
        XCTAssertNil(stopped.status?.message)
        await platform.completeRelease()
        try await waitFor("power restoration while Off") { !(await controller.status()).state.requiresPowerRestoration }
        let restored = try client.request(.init(command: .status))
        XCTAssertEqual(restored.status?.state.ownershipRecoveryPending, true)
        XCTAssertNil(restored.status?.message)

        // Accept Start with the helper unavailable, so acknowledgement reaches
        // disk without a new hold. The replacement inherits the recovery state.
        let start = try client.request(.init(command: .start, startIntent: client.startIntent()))
        XCTAssertNil(start.error)
        XCTAssertEqual(start.status?.state.pause, .setup)
        XCTAssertNotEqual(start.status?.state.powerOwnershipResetRequired, true)
        XCTAssertEqual(start.status?.state.ownershipRecoveryPending, true)
        let prepared = await controller.request(.init(command: .prepareUpdate))
        XCTAssertNil(prepared.error)
        XCTAssertEqual(prepared.status?.state.ownershipRecoveryPending, true)

        let replacementPlatform = RecordingBatteryPlatform()
        await replacementPlatform.update(.init(powerOwnershipLoss: try XCTUnwrap(sample.powerOwnershipLoss)))
        let replacement = try ControllerService(platform: replacementPlatform, settingsStore: store, runtimeDirectory: runtime)
        addTeardownBlock { await replacement.shutdown() }
        await replacementPlatform.delayNextAcquire()
        addTeardownBlock { await replacementPlatform.completeAcquire() }
        try await replacement.start(afterUpdate: true)
        try await confirmBlockedOwnershipRecovery(replacement, platform: replacementPlatform, client: client)
    }

    func testSampledOwnershipRecoverySurvivesFailureWithoutMaskingIndependentErrors() async throws {
        let platform = RecordingBatteryPlatform()
        let (controller, runtime, _) = try await startLeaseFixture(platform)
        let client = ControllerClient(runtimeDirectory: runtime)
        try await revokeOwnershipInSample(controller, platform: platform)
        await controller.send(.tick(await platform.restoreReadiness(on: .init())))
        await platform.rejectNextPolicyUpdate("retired", sample: .init())

        XCTAssertNil(try client.request(.init(command: .start, startIntent: client.startIntent())).error)
        try await waitFor("failed acquisition to require Start again") {
            let status = await controller.status()
            return status.state.pause == .ownership && !status.state.requiresPowerRestoration
        }
        let failed = try client.request(.init(command: .status))
        XCTAssertFalse(try XCTUnwrap(failed.status).holding)
        XCTAssertEqual(failed.status?.state.ownershipRecoveryPending, true)
        XCTAssertEqual(failed.status?.message, "retired")
        XCTAssertEqual(GUIProtectionActions(status: failed.status, helper: .enabled).trailing.command, .start)

        await controller.send(.tick(await platform.restoreReadiness(on: .init())))
        await platform.rejectNextPolicyUpdate("retired", sample: .init())
        await platform.failReleaseOnce()
        XCTAssertNil(try client.request(.init(command: .start, startIntent: client.startIntent())).error)
        try await waitFor("failed restoration to take precedence") {
            await controller.status().message?.contains("synthetic restoration failure") == true
        }
        let restoring = await controller.status()
        XCTAssertEqual(restoring.state.ownershipRecoveryPending, true)
        XCTAssertFalse(restoring.holding)

        // A directory at this private journal path makes the next save fail
        // without relying on permissions or the identity of the test runner.
        let obstruction = runtime.appendingPathComponent("wake.pending")
        try FileManager.default.createDirectory(at: obstruction, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: obstruction) }
        let error = await controller.send(.pathChanged)
        XCTAssertTrue(error?.contains("Unable to persist controller safety state") == true)
        let unpersisted = await controller.status()
        XCTAssertEqual(unpersisted.message, error)
        XCTAssertEqual(unpersisted.state.ownershipRecoveryPending, true)
    }

    private func revokeOwnershipInSample(_ controller: ControllerService, platform: RecordingBatteryPlatform) async throws {
        let reset = await platform.recordRenewalFailure("externalChange", sample: .init())
        await controller.send(.tick(reset))
        try await waitFor("power restoration after a sampled reset") {
            let state = await controller.status().state
            return state.pause == .ownership && !state.requiresPowerRestoration
        }
    }

    private func confirmBlockedOwnershipRecovery(_ controller: ControllerService, platform: RecordingBatteryPlatform,
                                                  client: ControllerClient) async throws {
        try await waitFor("new acquisition to reach its gate") { await platform.acquireBlocked }
        let pending = try client.request(.init(command: .status))
        let status = try XCTUnwrap(pending.status)
        XCTAssertFalse(status.holding)
        XCTAssertEqual(status.state.ownershipRecoveryPending, true)
        XCTAssertNotEqual(status.state.powerOwnershipResetRequired, true)
        XCTAssertTrue(ForegroundStatus.snapshot(pending).contains("Start"))
        let actions = GUIProtectionActions(status: status, helper: .enabled)
        XCTAssertEqual(actions.leading.command, .stop)
        XCTAssertEqual(actions.trailing.command, .start)

        await platform.completeAcquire()
        try await waitFor("confirmed ownership recovery") { await controller.status().holding }
        let recovered = try client.request(.init(command: .status))
        XCTAssertTrue(ForegroundStatus.snapshot(recovered).hasPrefix("Nightr On"))
        XCTAssertNil(recovered.status?.state.ownershipRecoveryPending)
        XCTAssertNil(recovered.status?.message)
        XCTAssertEqual(GUIProtectionActions(status: recovered.status, helper: .enabled).trailing.command, .beginForce)
        XCTAssertNil(try StateJournal.load(directory: client.runtimeDirectory).ownershipRecoveryPending)
    }

    func testPolicyUpdateBatteryRevocationAllowsACRecoveryWithoutSleep() async throws {
        let platform = RecordingBatteryPlatform()
        let (controller, _, _) = try await startLeaseFixture(platform)
        let ac = MachineSample(onBattery: false, batteryPercent: 9)
        await platform.rejectNextPolicyUpdate("unsafeBattery", sample: ac)
        await changeDisplayPolicy(controller)
        try await waitFor("the battery rejection to retire the update") { await controller.status().state.pause == .setup }
        let recovered = await platform.restoreReadiness(on: ac)
        await controller.send(.tick(recovered))
        try await waitFor("AC to permit a new hold") { await controller.status().holding }
        let acquisitions = await platform.acquisitions
        XCTAssertEqual(acquisitions, 3)
        let commands = await platform.commands
        XCTAssertTrue(commands.isEmpty)
    }

    private func checkLowBatteryLeaseRevocation(reason: String, expectsOwnershipPause: Bool, duringUpdate: Bool = false) async throws {
        let platform = RecordingBatteryPlatform()
        let (controller, _, _) = try await startLeaseFixture(platform)
        let low = MachineSample(onBattery: true, batteryPercent: 9)
        if duringUpdate {
            await platform.rejectNextPolicyUpdate(reason, sample: low)
            await changeDisplayPolicy(controller)
        } else {
            let failed = await platform.recordRenewalFailure(reason, sample: low)
            await controller.send(.tick(failed))
        }
        try await waitFor("a single sleep request after confirmed release") { await platform.commands.count == 1 }
        let status = await controller.status()
        XCTAssertEqual(status.state.pause, expectsOwnershipPause ? .ownership : .battery)

        let ac = await platform.restoreReadiness(on: .init(onBattery: false, batteryPercent: 9))
        await controller.send(.tick(ac))
        if expectsOwnershipPause {
            let paused = await controller.status()
            XCTAssertEqual(paused.state.pause, .ownership)
            XCTAssertFalse(paused.holding)
        } else {
            try await waitFor("AC power to permit reacquisition") { await controller.status().holding }
        }
        let acquisitions = await platform.acquisitions
        XCTAssertEqual(acquisitions, 1 + (duringUpdate ? 1 : 0) + (expectsOwnershipPause ? 0 : 1))
        let commands = await platform.commands
        XCTAssertEqual(commands, [["/usr/bin/pmset", "sleepnow"]])
    }

    private func changeDisplayPolicy(_ controller: ControllerService) async {
        var settings = await controller.status().settings
        settings.lock.toggle()
        await controller.send(.settings(settings))
        await controller.send(.tick(.init()))
    }

    func testPreparePersistsOwnershipLossBeforeNextMachineSample() async throws {
        let platform = RecordingBatteryPlatform()
        let (controller, _, _) = try await startLeaseFixture(platform)
        _ = await platform.recordRenewalFailure("externalChange", sample: MachineSample())
        let prepared = await controller.request(.init(command: .prepareUpdate))
        XCTAssertNil(prepared.error)
        XCTAssertEqual(prepared.status?.state.pause, .ownership)
        XCTAssertEqual(prepared.status?.state.powerOwnershipResetRequired, true)
    }

    func testRetiredClientUpdateDuringInferenceHeartbeatHonorsRenewalCutoff() async throws {
        for mode in ["low", "unknown", "prepare", "stop", "optOut", "ac", "failedRelease", "ownership", "timeout", "noEvidence"] {
            let platform = RecordingBatteryPlatform()
            let (controller, runtime, store) = try await startLeaseFixture(platform, inferenceOnly: true)
            let client = ControllerClient(runtimeDirectory: runtime)
            let begin = ControllerRequest(command: .inferenceBegin, inference: .init(runtime: .mlx, model: "Synthetic"))
            let token = try XCTUnwrap(client.request(begin).inferenceToken)
            try await waitFor("confirmed inference hold") { await controller.status().holding }
            var settings = try store.load()
            settings.lock.toggle()
            let commit = try store.commit(settings, expected: Data(contentsOf: store.url))
            XCTAssertNil(try client.request(commit.request).error)
            let low = MachineSample(onBattery: true, batteryPercent: 9)
            let unavailable = MachineSample(onBattery: nil)
            if mode != "timeout" {
                _ = await platform.recordRenewalFailure(mode == "ownership" ? "externalChange" : "unsafeBattery",
                                                       sample: mode == "noEvidence" ? unavailable : low)
            }
            let updateSample = mode == "unknown" || mode == "noEvidence" ? unavailable : low
            await platform.rejectNextPolicyUpdate(mode == "timeout" ? "timeout" : "retired", sample: updateSample)
            await platform.delayNextRelease()
            addTeardownBlock { await platform.completeRelease() }
            let response = try client.request(.init(command: .inferenceHeartbeat, inferenceToken: token))
            XCTAssertNil(response.error)
            XCTAssertEqual(response.status?.sample.batteryPercent, 11)
            try await waitFor("policy failure to release the hold") { await platform.releaseBlocked }
            let prepare = mode == "prepare" ? Task { await controller.request(.init(command: .prepareUpdate)) } : nil
            if prepare != nil { try await waitFor("prepare to join release") { !(await controller.isRunning()) } }
            switch mode {
            case "stop": XCTAssertNil(try client.request(.init(command: .stop)).error)
            case "optOut":
                settings.batteryProtection = false
                try store.save(settings, expected: Data(contentsOf: store.url))
            case "ac": await platform.sampleDuringRelease(.init(onBattery: false))
            case "failedRelease": await platform.failReleaseOnce()
            default: break
            }
            await platform.update(.init(onBattery: true, batteryPercent: 8))
            await platform.completeRelease()
            if let prepare {
                let prepared = await prepare.value
                XCTAssertNil(prepared.error)
            } else if mode == "failedRelease" {
                try await waitFor("failed restoration") { await controller.status().message?.contains("restoration") == true }
                let prepared = await controller.request(.init(command: .prepareUpdate))
                XCTAssertNotNil(prepared.error)
            } else {
                try await waitFor("lease cleanup confirmation") { await controller.status().state.powerRestorationPending == false }
            }
            let commands = await platform.commands
            let releases = await platform.releases
            XCTAssertEqual(releases, 1, mode)
            let expected = ["low", "unknown", "prepare", "ownership", "timeout"].contains(mode)
            XCTAssertEqual(commands, expected ? [["/usr/bin/pmset", "sleepnow"]] : [], mode)
            if ["low", "unknown", "noEvidence", "ac", "ownership"].contains(mode) {
                await controller.send(.tick(await platform.restoreReadiness(on: .init(onBattery: false))))
                let next = try client.request(begin)
                if mode == "ownership" {
                    XCTAssertNotNil(next.error)
                    let paused = await controller.status()
                    XCTAssertEqual(paused.state.pause, .ownership)
                } else {
                    XCTAssertNil(next.error, mode)
                    try await waitFor("AC recovery without explicit Start") { await controller.status().holding }
                }
            }
        }
    }

    func testPeriodicACDelayedByActivityCannotCancelNewerPolicyCutoff() async throws {
        for mode in ["low", "newAC", "stop", "failedRelease"] {
            let activity = DelayedBatteryActivity()
            let platform = RecordingBatteryPlatform(activity: activity)
            let ac = MachineSample(onBattery: false, batteryPercent: 11)
            await platform.update(ac)
            let (controller, _, _) = try await startLeaseFixture(platform)
            addTeardownBlock { await activity.resume(); await platform.completeRenewal(); await platform.completeRelease() }
            await platform.delayNextUpdate()
            await changeDisplayPolicy(controller)
            try await waitFor("pending display update") { await platform.renewalBlocked }
            await fulfillment(of: [activity.captured], timeout: 4)
            let low = MachineSample(onBattery: true, batteryPercent: 9)
            await platform.delayNextRelease()
            await platform.rejectNextPolicyUpdate("unsafeBattery", sample: low)
            await platform.completeRenewal()
            try await waitFor("new rejection to release the lease") { await platform.releaseBlocked }
            let cutoff = await controller.status()
            XCTAssertEqual(cutoff.state.pause, .battery)
            await activity.resume()
            try await waitFor("delayed activity delivery", attempts: 600) {
                (await controller.status().sample.activity?.cpuPercent ?? 0) >= 2
            }
            let after = await controller.status()
            XCTAssertEqual(after.state.pause, .battery, mode)
            XCTAssertEqual(after.sample.batteryPercent, 9, mode)
            XCTAssertFalse(after.sample.setupReady)
            switch mode {
            case "newAC": await controller.send(.tick(await platform.restoreReadiness(on: ac)))
            case "stop": await controller.send(.stop)
            case "failedRelease": await platform.failReleaseOnce()
            default: break
            }
            await platform.update(.init(onBattery: true, batteryPercent: 8))
            await platform.completeRelease()
            if mode == "newAC" {
                try await waitFor("fresh AC rearm") { await controller.status().holding }
            } else if mode == "failedRelease" {
                try await waitFor("restoration error") { await controller.status().message?.contains("restoration") == true }
            } else {
                try await waitFor("restoration after activity delivery") { await controller.status().state.powerRestorationPending == false }
            }
            let commands = await platform.commands
            let acquisitions = await platform.acquisitions
            let releases = await platform.releases
            XCTAssertEqual(commands.count, mode == "low" ? 1 : 0, mode)
            XCTAssertEqual(acquisitions, mode == "newAC" ? 3 : 2, mode)
            XCTAssertEqual(releases, 1, mode)
        }
    }

    func testContinuingLeaseCanTriggerANewLowAfterACCancelledAnEarlierEpisode() async throws {
        for mode in ["sample", "renewal", "release", "releaseThenAC", "laterAC", "noSecondLow"] {
            let activity = DelayedBatteryActivity()
            let platform = RecordingBatteryPlatform(activity: activity)
            let ac = MachineSample(onBattery: false, batteryPercent: 11)
            let low = MachineSample(onBattery: true, batteryPercent: 9)
            await platform.update(ac)
            let (controller, runtime, store) = try await startLeaseFixture(platform, inferenceOnly: true)
            addTeardownBlock { await activity.resume(); await platform.completeRelease() }
            let client = ControllerClient(runtimeDirectory: runtime)
            let begin = ControllerRequest(command: .inferenceBegin, inference: .init(runtime: .mlx, model: "Synthetic"))
            let token = try XCTUnwrap(client.request(begin).inferenceToken)
            try await waitFor("confirmed inference lease") { await controller.status().holding }
            await platform.update(low)
            await fulfillment(of: [activity.captured], timeout: 4)
            let firstLow = await platform.leaseBatteryObservation()
            XCTAssertEqual(firstLow, .confirmedLow)

            // While the low tick is waiting on activity, a heartbeat applies a
            // display edit on AC. The helper accepts it without a new lease.
            await platform.update(ac)
            var edit = try store.load()
            edit.lock.toggle()
            let commit = try store.commit(edit, expected: Data(contentsOf: store.url))
            XCTAssertNil(try client.request(commit.request).error)
            XCTAssertNil(try client.request(.init(command: .inferenceHeartbeat, inferenceToken: token)).error)
            try await waitFor("same lease policy accepted") { await platform.acceptedUpdates == 1 }
            await activity.resume()
            await controller.send(.tick(await platform.sample()))
            let continuing = await controller.status()
            XCTAssertTrue(continuing.holding)
            let earlyReleases = await platform.releases
            XCTAssertEqual(earlyReleases, 0)

            await platform.delayNextRelease()
            if mode == "sample" || mode == "laterAC" {
                await platform.update(low)
                await controller.send(.tick(await platform.sample()))
            } else {
                if mode == "renewal" { _ = await platform.recordRenewalFailure("unsafeBattery", sample: low) }
                XCTAssertNil(try client.request(.init(command: .inferenceEnd, inferenceToken: token)).error)
            }
            try await waitFor("second episode release") { await platform.releaseBlocked }
            if mode == "release" || mode == "releaseThenAC" {
                // The helper timer revoked the lease. No periodic sample or
                // renewal reply reached the owner before inference ended.
                try await platform.discoverRevocationOnRelease("unsafeBattery", sample: low)
                if mode == "releaseThenAC" { await platform.sampleDuringRelease(ac) }
            }
            if mode == "laterAC" {
                await platform.sampleDuringRelease(ac)
                _ = await platform.recordRenewalFailure("unsafeBattery", sample: low)
            }
            await platform.update(.init(onBattery: true, batteryPercent: 8))
            await platform.completeRelease()
            try await waitFor("second episode decision") { await controller.status().state.powerRestorationPending == false }
            let commands = await platform.commands
            let releases = await platform.releases
            XCTAssertEqual(commands.count, ["sample", "renewal", "release"].contains(mode) ? 1 : 0, mode)
            XCTAssertEqual(releases, 1, mode)
        }
    }

    func testRaisedCutoffAfterACOnTheSameHoldRequiresANewMeasuredEpisode() async throws {
        for mode in ["low", "heartbeat", "newerAC", "releaseAC", "stop", "optOut", "failedRelease", "recovered", "missing", "noEdit"] {
            let platform = RecordingBatteryPlatform()
            let ac = MachineSample(onBattery: false, batteryPercent: 11)
            let battery = MachineSample(onBattery: true, batteryPercent: 11)
            await platform.update(ac)
            let (controller, runtime, store) = try await startLeaseFixture(platform, inferenceOnly: true)
            addTeardownBlock { await platform.completeRelease() }
            let client = ControllerClient(runtimeDirectory: runtime)
            let begin = ControllerRequest(command: .inferenceBegin, inference: .init(runtime: .mlx, model: "Synthetic"))
            let token = try XCTUnwrap(client.request(begin).inferenceToken)
            let heartbeat = ControllerRequest(command: .inferenceHeartbeat, inferenceToken: token)
            try await waitFor("confirmed inference lease") { await controller.status().holding }

            // A low read awaits activity delivery. A successful display edit
            // supersedes that tick, then AC is sampled on the continuing hold.
            await platform.update(.init(onBattery: true, batteryPercent: 9))
            _ = await platform.sample()
            await platform.update(ac)
            var edit = try store.load()
            edit.lock.toggle()
            let commit = try store.commit(edit, expected: Data(contentsOf: store.url))
            XCTAssertNil(try client.request(commit.request).error)
            XCTAssertNil(try client.request(heartbeat).error)
            try await waitFor("accepted display edit") { await platform.acceptedUpdates == 1 }
            await controller.send(.tick(await platform.sample()))
            let recovered = await controller.status()
            XCTAssertTrue(recovered.holding)
            XCTAssertEqual(recovered.settings.batteryBelow, 10)

            // Only the controller's new policy considers 11% low. It goes
            // straight to release without installing 15% on the helper.
            await platform.delayNextRelease()
            await platform.update(mode == "missing" ? missingSource : battery)
            let reading = await platform.sample()
            if mode == "heartbeat" || mode == "noEdit" { await controller.send(.tick(reading)) }
            if mode == "noEdit" {
                XCTAssertNil(try client.request(.init(command: .inferenceEnd, inferenceToken: token)).error)
            } else {
                edit.batteryBelow = 15
                let second = try store.commit(edit, expected: Data(contentsOf: store.url))
                XCTAssertNil(try client.request(second.request).error)
                if mode == "newerAC" {
                    await platform.update(ac)
                    _ = await platform.sample()
                }
                if mode == "heartbeat" { XCTAssertNil(try client.request(heartbeat).error) }
                else { await controller.send(.tick(reading)) }
            }
            try await waitFor("release under edited cutoff") { await platform.releaseBlocked }
            let early = await platform.sleepAttempts
            XCTAssertEqual(early, 0, mode)
            switch mode {
            case "releaseAC": await platform.sampleDuringRelease(ac)
            case "stop": XCTAssertNil(try client.request(.init(command: .stop)).error)
            case "optOut":
                edit.batteryProtection = false
                try store.save(edit, expected: Data(contentsOf: store.url))
            case "failedRelease": await platform.failReleaseOnce()
            default: break
            }
            let fresh = mode == "recovered" ? 15 : mode == "noEdit" ? 9 : 11
            await platform.update(.init(onBattery: true, batteryPercent: fresh))
            await platform.completeRelease()
            if mode == "failedRelease" {
                try await waitFor("restoration error") { await controller.status().message?.contains("restoration") == true }
            } else {
                try await waitFor("new episode decision") { await controller.status().state.powerRestorationPending == false }
            }
            let commands = await platform.commands
            let releases = await platform.releases
            let updates = await platform.acceptedUpdates
            XCTAssertEqual(commands.count, ["low", "heartbeat"].contains(mode) ? 1 : 0, mode)
            XCTAssertEqual(releases, 1, mode)
            XCTAssertEqual(updates, 1, mode)
            await controller.shutdown(preserveIntent: true)
        }
    }

    func testIdleActivityWithEarlierACStillChecksTheLastRenewal() async throws {
        for mode in ["low", "laterAC", "noEvidence"] {
            let activity = DelayedBatteryActivity()
            let platform = RecordingBatteryPlatform(activity: activity)
            let ac = MachineSample(onBattery: false, batteryPercent: 11)
            await platform.update(ac)
            let (controller, _, _) = try await startLeaseFixture(platform, inferenceOnly: true)
            addTeardownBlock { await activity.resume(); await platform.completeRelease() }
            var active = ac
            let now = Date()
            active.activity = .init(runtimes: [.init(runtime: .mlx, observedAt: now, models: [
                .init(id: "Synthetic", activity: .generating, inferenceExpiresAt: now.addingTimeInterval(15))
            ])])
            await controller.send(.tick(active))
            try await waitFor("confirmed activity hold") { await controller.status().holding }
            await fulfillment(of: [activity.captured], timeout: 4)
            // The renewal doesn't change the controller epoch. The idle
            // activity result itself ends the hold, using the earlier AC read.
            if mode != "noEvidence" {
                _ = await platform.recordRenewalFailure("unsafeBattery", sample: .init(onBattery: true, batteryPercent: 9))
            }
            await platform.delayNextRelease()
            await activity.resume()
            try await waitFor("idle activity release") { await platform.releaseBlocked }
            if mode == "laterAC" { await platform.sampleDuringRelease(ac) }
            await platform.update(.init(onBattery: true, batteryPercent: 8))
            await platform.completeRelease()
            try await waitFor("joined last renewal") { await controller.status().state.powerRestorationPending == false }
            let commands = await platform.commands
            let releases = await platform.releases
            XCTAssertEqual(commands.count, mode == "low" ? 1 : 0, mode)
            XCTAssertEqual(releases, 1, mode)
        }
    }

    func testSupersededPolicyRejectionStillEndsTheConfirmedHold() async throws {
        for mode in ["low", "lowered", "stop", "ac", "failedRelease", "restart", "timeout", "cancelledLow", "cancelledClean"] {
            let platform = RecordingBatteryPlatform()
            let (controller, _, store) = try await startLeaseFixture(platform)
            addTeardownBlock { await platform.completeRenewal(); await platform.completeRelease() }
            await platform.delayNextUpdate()
            await changeDisplayPolicy(controller)
            try await waitFor("first policy update") { await platform.renewalBlocked }
            if mode == "restart" {
                await controller.send(.stop)
                await controller.send(.start)
            } else {
                // A second edit supersedes the display policy but still
                // depends on the same confirmed lease as the first edit.
                var next = try store.load()
                if mode == "lowered" { next.batteryBelow = 8 }
                let commit = try store.commit(next, expected: Data(contentsOf: store.url))
                let reply = await controller.request(commit.request)
                XCTAssertNil(reply.error)
                await controller.send(.tick(.init(onBattery: false, batteryPercent: 11)))
            }
            await platform.delayNextRelease()
            let low = MachineSample(onBattery: true, batteryPercent: 9)
            let cancelled = mode == "cancelledLow" || mode == "cancelledClean"
            if cancelled {
                // A successful update can still lose its authorization before
                // applying local effects. Only the low case has sleep evidence.
                if mode == "cancelledLow" { await platform.sampleDuringRelease(low) }
            } else {
                await platform.rejectNextPolicyUpdate(mode == "timeout" ? "timeout" : "unsafeBattery", sample: low)
            }
            await platform.completeRenewal()
            try await waitFor("revoked lease cleanup") { await platform.releaseBlocked }
            if mode != "restart" && mode != "timeout" && !cancelled {
                let pending = await controller.status()
                XCTAssertFalse(pending.holding, mode)
                XCTAssertEqual(pending.state.pause, .battery, mode)
            }
            if mode == "stop" { await controller.send(.stop) }
            if mode == "ac" { await platform.sampleDuringRelease(.init(onBattery: false)) }
            if mode == "failedRelease" { await platform.failReleaseOnce() }
            let rearm = mode == "restart" || mode == "cancelledClean"
            await platform.update(rearm ? .init() : .init(onBattery: true, batteryPercent: 8))
            await platform.completeRelease()
            if rearm {
                try await waitFor("new acquire after cleanup") { await platform.acquisitions == 3 }
                try await waitFor("independent new hold") { await controller.status().holding }
            } else if mode == "failedRelease" {
                try await waitFor("failed restoration") { await controller.status().message?.contains("restoration") == true }
            } else {
                try await waitFor("retired superseded policy") { await controller.status().state.powerRestorationPending == false }
            }
            let commands = await platform.commands
            let acquisitions = await platform.acquisitions
            let releases = await platform.releases
            XCTAssertEqual(commands.count, ["low", "timeout", "cancelledLow"].contains(mode) ? 1 : 0, mode)
            XCTAssertEqual(acquisitions, rearm ? 3 : 2, mode)
            XCTAssertEqual(releases, 1, mode)
        }
    }

    func testSuccessfulRenewalCannotDiscardNewerLowSampleDuringRetirement() async throws {
        for (update, percent): (Int?, Int) in [(nil, 9), (10, 9), (8, 9), (20, 15)] {
            let platform = RecordingBatteryPlatform()
            let (controller, _, store) = try await startLeaseFixture(platform)
            addTeardownBlock { await platform.completeRenewal(); await platform.completeRelease() }
            if let update {
                var settings = try store.load()
                settings.batteryBelow = update
                settings.lock.toggle()
                let commit = try store.commit(settings, expected: Data(contentsOf: store.url))
                await platform.delayNextUpdate()
                let applied = await controller.request(commit.request)
                XCTAssertNil(applied.error)
                await controller.send(.tick(.init(onBattery: true, batteryPercent: 50)))
            } else {
                await platform.startRenewal()
            }
            try await waitFor("accepted renewal awaiting delivery") { await platform.renewalBlocked }
            // Platform sampled low, then retirement cancelled delivery of the tick.
            await platform.sampleDuringRelease(.init(onBattery: true, batteryPercent: percent))
            await platform.delayNextRelease()
            let prepare = Task { await controller.request(.init(command: .prepareUpdate)) }
            try await waitFor("retirement during renewal") { !(await controller.isRunning()) }
            if update == nil {
                try await waitFor("release joining renewal") { await platform.joiningRenewal }
            }
            await platform.completeRenewal()
            try await waitFor("helper release after renewal") { await platform.releaseBlocked }
            let early = await platform.commands
            XCTAssertTrue(early.isEmpty)
            await platform.update(.init(onBattery: true, batteryPercent: 7))
            await platform.completeRelease()
            let prepared = await prepare.value
            XCTAssertNil(prepared.error)
            let commands = await platform.commands
            let releases = await platform.releases
            XCTAssertEqual(releases, 1)
            XCTAssertEqual(commands, [["/usr/bin/pmset", "sleepnow"]])
        }
    }

    func testACObservedOnlyDuringHelperCleanupCancelsConfirmedCutoff() async throws {
        for mode in ["normal", "retiring", "lateRejection", "acBeforeLow"] {
            let platform = RecordingBatteryPlatform()
            let (controller, _, _) = try await startLeaseFixture(platform)
            await platform.delayNextRelease()
            addTeardownBlock { await platform.completeRelease() }
            let low = MachineSample(onBattery: true, batteryPercent: 9)
            let ac = MachineSample(onBattery: false)
            if mode == "acBeforeLow" { await platform.sampleDuringRelease(ac) }
            await platform.sampleDuringRelease(low)
            await controller.send(.tick(low))
            try await waitFor("release of confirmed hold") { await platform.releaseBlocked }
            let prepare = mode == "retiring" ? Task { await controller.request(.init(command: .prepareUpdate)) } : nil
            if prepare != nil { try await waitFor("controller retirement") { !(await controller.isRunning()) } }
            // Only the platform sees the AC sample while reconciling a revoked
            // lease. The next (fresh) reading is already on battery again.
            if mode != "acBeforeLow" { await platform.sampleDuringRelease(ac) }
            if mode == "lateRejection" {
                _ = await platform.recordRenewalFailure("unsafeBattery", sample: low)
            }
            await platform.update(.init(onBattery: true, batteryPercent: 8))
            await platform.completeRelease()
            if let prepare {
                let prepared = await prepare.value
                XCTAssertNil(prepared.error)
            } else {
                try await waitFor("restored protection") { await controller.status().state.powerRestorationPending == false }
            }
            let commands = await platform.commands
            let releases = await platform.releases
            XCTAssertEqual(releases, 1, mode)
            XCTAssertEqual(commands.count, mode == "acBeforeLow" ? 1 : 0, mode)
        }
    }

    func testPrepareHonorsBatteryRevocationBeforeNextMachineSample() async throws {
        for change in ["low", "late", "reset", "stop", "optOut", "ac", "savedCutoff", "unknown", "noRevocation"] {
            let platform = RecordingBatteryPlatform()
            let (controller, _, store) = try await startLeaseFixture(platform)
            let low = MachineSample(onBattery: true, batteryPercent: change == "unknown" ? nil : 9)
            if change != "late" && change != "noRevocation" {
                _ = await platform.recordRenewalFailure(change == "reset" ? "externalChange" : "unsafeBattery", sample: low)
            }
            // No tick between the helper reply and prepare. A renewal already
            // in flight can also finish while release is joining the renewer.
            await platform.delayNextRelease()
            let prepare = Task { await controller.request(.init(command: .prepareUpdate)) }
            await platform.waitForRelease()
            switch change {
            case "late": _ = await platform.recordRenewalFailure("unsafeBattery", sample: low)
            case "stop":
                let stopped = await controller.request(.init(command: .stop))
                XCTAssertNil(stopped.error)
            case "optOut", "savedCutoff":
                var settings = try store.load()
                if change == "optOut" { settings.batteryProtection = false }
                else { settings.batteryBelow = 9 }
                try store.save(settings, expected: Data(contentsOf: store.url))
            case "ac": await platform.update(MachineSample(onBattery: false, batteryPercent: 9))
            case "unknown", "noRevocation": await platform.update(MachineSample(onBattery: true, batteryPercent: 9))
            default: break
            }
            await platform.completeRelease()
            let prepared = await prepare.value
            XCTAssertNil(prepared.error)
            let commands = await platform.commands
            let releases = await platform.releases
            XCTAssertEqual(releases, 1, change)
            XCTAssertEqual(commands, ["low", "late", "reset"].contains(change) ? [["/usr/bin/pmset", "sleepnow"]] : [], change)
            if change == "reset" { XCTAssertEqual(prepared.status?.state.powerOwnershipResetRequired, true) }
        }
    }

    func testInferenceEndChecksRetainedRenewalEvidenceBeforeDiscardingTheHold() async throws {
        for change in ["low", "late", "cachedAC", "newProducer", "prepare", "stop", "optOut", "ac", "acTick", "sleep",
                       "lowered", "equal", "unknown", "noEvidence", "failedRelease"] {
            let platform = RecordingBatteryPlatform()
            if change == "cachedAC" || change == "newProducer" {
                await platform.update(.init(onBattery: false, batteryPercent: 11))
            }
            let (controller, runtime, store) = try await startLeaseFixture(platform, inferenceOnly: true)
            let client = ControllerClient(runtimeDirectory: runtime)
            func begin() async throws -> UUID {
                let response = try client.request(.init(command: .inferenceBegin, inference: .init(runtime: .mlx, model: "Synthetic")))
                let token = try XCTUnwrap(response.inferenceToken)
                try await waitFor("confirmed inference hold") { await controller.status().holding }
                return token
            }
            let token = try await begin()
            let low = MachineSample(onBattery: true, batteryPercent: 9)
            if change != "late" && change != "noEvidence" {
                _ = await platform.recordRenewalFailure("unsafeBattery", sample: low)
            }
            await platform.delayNextRelease()
            addTeardownBlock { await platform.completeRelease() }
            // No new machine sample: the producer ends while the controller
            // still has a safe reading, even though the helper lost the lease.
            let ended = try client.request(.init(command: .inferenceEnd, inferenceToken: token))
            XCTAssertNil(ended.error)
            XCTAssertEqual(ended.status?.sample.batteryPercent, 11)
            try await waitFor("inference release") { await platform.releaseBlocked }
            let early = await platform.sleepAttempts
            XCTAssertEqual(early, 0)
            let retiring = change == "prepare" || change == "failedRelease"
            let prepare = retiring ? Task { await controller.request(.init(command: .prepareUpdate)) } : nil
            if retiring { try await waitFor("retirement") { !(await controller.isRunning()) } }
            switch change {
            case "late": _ = await platform.recordRenewalFailure("unsafeBattery", sample: low)
            case "newProducer":
                let next = try client.request(.init(command: .inferenceBegin, inference: .init(runtime: .mlx, model: "Next")))
                XCTAssertNotNil(next.inferenceToken)
                XCTAssertEqual(next.status?.holding, false)
            case "stop": XCTAssertNil(try client.request(.init(command: .stop)).error)
            case "sleep": await controller.send(.sleep)
            case "acTick": await controller.send(.tick(.init(onBattery: false, batteryPercent: 9)))
            case "optOut", "lowered", "equal":
                var settings = try store.load()
                settings.batteryProtection = change != "optOut"
                settings.batteryBelow = 9
                let commit = try store.commit(settings, expected: Data(contentsOf: store.url))
                if change != "optOut" {
                    XCTAssertNil(try client.request(commit.request).error)
                    await controller.send(.tick(await platform.sample()))
                }
            case "failedRelease": await platform.failReleaseOnce()
            default: break
            }
            let fresh: Int? = change == "unknown" ? nil : (change == "lowered" ? 8 : 9)
            await platform.update(.init(onBattery: change != "ac", batteryPercent: fresh))
            await platform.completeRelease()
            if let prepare {
                let prepared = await prepare.value
                XCTAssertEqual(prepared.error != nil, change == "failedRelease")
            } else {
                try await waitFor("inference release decision") { await controller.status().state.powerRestorationPending == false }
            }
            let commands = await platform.commands
            let releases = await platform.releases
            let attempts = await platform.sleepAttempts
            let shouldSleep = ["low", "late", "cachedAC", "newProducer", "prepare", "lowered"].contains(change)
            XCTAssertEqual(commands, shouldSleep ? [["/usr/bin/pmset", "sleepnow"]] : [], change)
            XCTAssertEqual(attempts, shouldSleep || ["ac", "equal", "unknown"].contains(change) ? 1 : 0, change)
            XCTAssertEqual(releases, 1, change)
            if change == "newProducer" {
                await controller.send(.tick(low))
                let acquisitions = await platform.acquisitions
                XCTAssertEqual(acquisitions, 1, "cached AC must not supersede the release")
            }
            if change == "low" {
                await controller.send(.tick(await platform.restoreReadiness(on: .init())))
                let next = try await begin()
                XCTAssertNil(try client.request(.init(command: .inferenceEnd, inferenceToken: next)).error)
                try await waitFor("next inference release") { await controller.status().state.powerRestorationPending == false }
                let total = await platform.sleepAttempts
                XCTAssertEqual(total, 1, "the new hold must not inherit old battery evidence")
            }
        }
    }

    func testEndForceChecksRenewalEvenWhenRestoringOff() async throws {
        try await checkForceRelease(sampled: false)
    }

    func testEndForcePreservesTriggeredCutoffWhenRestoringLoginOptOut() async throws {
        try await checkForceRelease(sampled: true)
    }

    private func checkForceRelease(sampled: Bool) async throws {
        for prior in sampled ? [PauseReason.loginOptOut, .stopped] : [.stopped, .loginOptOut] {
            for change in ["low", "prepare", "stop", "optOut", "ac", "sleep", "edit", "noEvidence"] {
                if sampled && change == "noEvidence" { continue }
                let platform = RecordingBatteryPlatform()
                let (controller, runtime, store) = try await startLeaseFixture(platform, forceOver: prior)
                let client = ControllerClient(runtimeDirectory: runtime)
                let low = MachineSample(onBattery: true, batteryPercent: 9)
                let detail = "\(prior) \(change), sampled: \(sampled)"
                await platform.delayNextRelease()
                addTeardownBlock { await platform.completeRelease() }
                if sampled {
                    await platform.update(low)
                    await controller.send(.tick(low))
                    try await waitFor("force cutoff to release") { await platform.releaseBlocked }
                } else if change != "noEvidence" {
                    _ = await platform.recordRenewalFailure("unsafeBattery", sample: low)
                }
                let ended = try client.request(.init(command: .endForce))
                XCTAssertNil(ended.error)
                XCTAssertEqual(ended.status?.state.pause, prior, detail)
                XCTAssertEqual(ended.status?.state.desiredEnabled, prior != .stopped)
                XCTAssertEqual(ended.status?.forceMode, false)
                try await waitFor("End Force to release") { await platform.releaseBlocked }
                // Keep processing events with the restored intent during cleanup.
                await controller.send(.tick(low))
                switch change {
                case "stop": XCTAssertNil(try client.request(.init(command: .stop)).error)
                case "sleep": await controller.send(.sleep)
                case "ac": await controller.send(.tick(.init()))
                case "optOut", "edit":
                    var changed = try store.load()
                    changed.batteryProtection = change != "optOut"
                    changed.batteryBelow = 9
                    let commit = try store.commit(changed, expected: Data(contentsOf: store.url))
                    XCTAssertNil(try client.request(commit.request).error)
                default: break
                }
                let prepare = change == "prepare" ? Task { await controller.request(.init(command: .prepareUpdate)) } : nil
                if prepare != nil { try await waitFor("force retirement") { !(await controller.isRunning()) } }
                await platform.update(low)
                await platform.completeRelease()
                if let prepare {
                    let reply = await prepare.value
                    XCTAssertNil(reply.error)
                } else {
                    try await waitFor("force restoration") { await controller.status().state.powerRestorationPending == false }
                }
                let commands = await platform.commands
                let releases = await platform.releases
                let acquisitions = await platform.acquisitions
                let expected = change == "low" || change == "prepare"
                XCTAssertEqual(commands, expected ? [["/usr/bin/pmset", "sleepnow"]] : [], detail)
                XCTAssertEqual(releases, 1, detail)
                XCTAssertEqual(acquisitions, 1, detail)
                let saved = try StateJournal.load(directory: runtime)
                XCTAssertEqual(saved.pause, change == "stop" ? .stopped : prior, detail)
            }
        }
    }

    func testCancelledSleepCannotMaskFailedRestorationWithASecondRelease() async throws {
        for change in ["stop", "optOut"] {
            let platform = RecordingBatteryPlatform()
            let (controller, _, store) = try await startLeaseFixture(platform)
            await platform.failReleaseOnce()
            await platform.delayNextRelease()
            addTeardownBlock { await platform.completeRelease() }
            let low = MachineSample(onBattery: true, batteryPercent: 9)
            await platform.update(low)
            await controller.send(.tick(low))
            try await waitFor("pending battery release") { await platform.releaseBlocked }
            if change == "stop" {
                await controller.send(.stop)
            } else {
                var changed = try store.load()
                changed.batteryProtection = false
                await controller.send(.settings(changed))
            }
            await platform.completeRelease()
            try await waitFor("first restoration result") {
                let status = await controller.status()
                return status.message != nil || !status.state.requiresPowerRestoration
            }
            let prepared = await controller.request(.init(command: .prepareUpdate))
            XCTAssertNotNil(prepared.error, change)
            XCTAssertEqual(prepared.status?.state.requiresPowerRestoration, true)
            let releases = await platform.releases
            let attempts = await platform.sleepAttempts
            XCTAssertEqual(releases, 1)
            XCTAssertEqual(attempts, 0)
        }
    }

    func testSecondCutoffEditDuringRejectedUpdateChecksFreshChargeWhileRunning() async throws {
        for (fresh, tick, expected) in [(18, false, 1), (19, false, 0), (18, true, 1), (19, true, 0)] {
            let platform = RecordingBatteryPlatform()
            let (controller, _, store) = try await startLeaseFixture(platform)
            var settings = try store.load()
            func apply(_ threshold: Int) async throws {
                settings.batteryBelow = threshold
                let commit = try store.commit(settings, expected: Data(contentsOf: store.url))
                let reply = await controller.request(commit.request)
                XCTAssertNil(reply.error)
            }
            let rejected = MachineSample(onBattery: true, batteryPercent: 19)
            await platform.delayNextRelease()
            addTeardownBlock { await platform.completeRelease() }
            await platform.rejectNextPolicyUpdate("unsafeBattery", sample: rejected)
            try await apply(20)
            await controller.send(.tick(.init(onBattery: false, batteryPercent: 19)))
            await platform.waitForRelease()
            try await apply(19)
            if tick { await controller.send(.tick(await platform.sample())) }
            await platform.update(.init(onBattery: true, batteryPercent: fresh))
            await platform.completeRelease()
            try await waitFor("release and cutoff decision without retirement") {
                await controller.status().state.powerRestorationPending == false
            }
            let attempts = await platform.sleepAttempts
            let commands = await platform.commands
            let releases = await platform.releases
            XCTAssertEqual(commands.count, expected, "fresh \(fresh), tick \(tick)")
            XCTAssertEqual(attempts, 1, "revalidate even when the old reading equals the new cutoff")
            XCTAssertEqual(releases, 1)
        }
    }

    func testLoweredCutoffRejectionRetainsInstalledLeaseEvidenceUntilFreshCheck() async throws {
        for change in ["low", "equal", "prepare", "reset", "stop", "ac", "optOut", "unknown", "unconfirmed", "failedRelease"] {
            let platform = RecordingBatteryPlatform()
            let (controller, _, store) = try await startLeaseFixture(platform)
            var settings = try store.load()
            settings.batteryBelow = 9
            let commit = try store.commit(settings, expected: Data(contentsOf: store.url))
            await platform.delayNextRelease()
            addTeardownBlock { await platform.completeRelease() }
            // The helper checks the installed 10% lease before it can accept 9%.
            // The controller's last AC sample did not cause this release.
            let rejected = MachineSample(onBattery: true, batteryPercent: change == "unconfirmed" ? nil : 9)
            await platform.rejectNextPolicyUpdate(change == "reset" ? "externalChange" : "unsafeBattery", sample: rejected)
            let applied = await controller.request(commit.request)
            XCTAssertNil(applied.error)
            await controller.send(.tick(.init(onBattery: false, batteryPercent: 9)))
            await platform.waitForRelease()
            let confirmed = await platform.leaseBatteryObservation() == .confirmedLow
            XCTAssertEqual(confirmed, change != "unconfirmed", change)
            let early = await platform.sleepAttempts
            XCTAssertEqual(early, 0)
            let prepare: Task<ControllerResponse, Never>?
            if change == "prepare" || change == "failedRelease" {
                prepare = Task { await controller.request(.init(command: .prepareUpdate)) }
                try await waitFor("retirement during policy rejection") { !(await controller.isRunning()) }
            } else {
                prepare = nil
                await controller.send(.tick(await platform.sample()))
            }
            switch change {
            case "stop":
                let stopped = await controller.request(.init(command: .stop))
                XCTAssertNil(stopped.error)
            case "optOut":
                settings.batteryProtection = false
                try store.save(settings, expected: Data(contentsOf: store.url))
            case "failedRelease": await platform.failReleaseOnce()
            default: break
            }
            let charge: Int? = change == "unknown" ? nil : (change == "equal" ? 9 : 8)
            await platform.update(.init(onBattery: change != "ac", batteryPercent: charge))
            await platform.completeRelease()
            if let prepare {
                let prepared = await prepare.value
                XCTAssertEqual(prepared.error != nil, change == "failedRelease")
            } else {
                try await waitFor("low-charge release decision") {
                    await controller.status().state.powerRestorationPending == false
                }
            }
            let commands = await platform.commands
            let attempts = await platform.sleepAttempts
            let releases = await platform.releases
            XCTAssertEqual(commands.count, ["low", "prepare", "reset"].contains(change) ? 1 : 0, change)
            XCTAssertEqual(attempts, ["stop", "optOut", "unconfirmed", "failedRelease"].contains(change) ? 0 : 1, change)
            XCTAssertEqual(releases, 1, change)
            if change == "reset" {
                let paused = await controller.status()
                XCTAssertEqual(paused.state.pause, .ownership)
            }
        }
    }

    func testRaisedCutoffRejectionDuringPrepareUsesUpdatedPolicyAndOneRelease() async throws {
        for change in ["low", "stop", "ac", "optOut", "failedRelease"] {
            let platform = RecordingBatteryPlatform()
            let (controller, _, store) = try await startLeaseFixture(platform)
            var settings = try store.load()
            settings.batteryBelow = 20
            let commit = try store.commit(settings, expected: Data(contentsOf: store.url))
            await platform.delayNextRelease()
            addTeardownBlock { await platform.completeRelease() }
            // Last controller sample is AC; the helper sees 15% on battery
            // while installing the new 20% threshold on a confirmed 10% lease.
            await platform.rejectNextPolicyUpdate("unsafeBattery", sample: .init(onBattery: true, batteryPercent: 15))
            let applied = await controller.request(commit.request)
            XCTAssertNil(applied.error)
            await controller.send(.tick(.init(onBattery: false, batteryPercent: 15)))
            await platform.waitForRelease()
            let prepare = Task { await controller.request(.init(command: .prepareUpdate)) }
            try await waitFor("preparation during rejected policy cleanup") { !(await controller.isRunning()) }
            switch change {
            case "stop":
                let stopped = await controller.request(.init(command: .stop))
                XCTAssertNil(stopped.error)
            case "ac": await platform.update(.init(onBattery: false, batteryPercent: 15))
            case "optOut":
                settings.batteryProtection = false
                try store.save(settings, expected: Data(contentsOf: store.url))
            case "failedRelease": await platform.failReleaseOnce()
            default: break
            }
            await platform.completeRelease()
            let prepared = await prepare.value
            let commands = await platform.commands
            let releases = await platform.releases
            XCTAssertEqual(commands.count, change == "low" ? 1 : 0, change)
            XCTAssertEqual(releases, 1, change)
            XCTAssertEqual(prepared.error != nil, change == "failedRelease", change)
        }
    }

    func testDelayedIPCStartCannotAcknowledgeNewerOwnershipReset() async throws {
        let platform = RecordingBatteryPlatform()
        let (controller, runtime, store) = try await startLeaseFixture(platform)
        let client = ControllerClient(runtimeDirectory: runtime)
        let pending = try client.startIntent()
        let failed = await platform.recordRenewalFailure("externalChange", sample: .init())
        await controller.send(.tick(failed))
        try await waitFor("release after external reset") { await platform.releases == 1 }
        let ready = await platform.restoreReadiness(on: .init())
        await controller.send(.tick(ready))

        for command in [ControllerCommand.start, .beginForce] {
            let reply = try client.request(.init(command: command, startIntent: pending))
            XCTAssertNotNil(reply.error, "a request captured before the reset must be rejected")
            XCTAssertEqual(reply.status?.state.pause, .ownership)
        }
        let firstReset = try client.startIntent()
        XCTAssertNotEqual(firstReset, pending)
        let attempts = await platform.acquisitions
        XCTAssertEqual(attempts, 1)
        XCTAssertNil(try client.request(.init(command: .start, startIntent: firstReset)).error)
        try await waitFor("fresh Start after the first reset") { await controller.status().holding }

        // A second reset is discovered by the retiring controller, before
        // its next tick. A Start for the first one cannot acknowledge both.
        let newer = await platform.recordRenewalFailure("externalChange", sample: .init())
        XCTAssertNotEqual(newer.powerOwnershipLoss, failed.powerOwnershipLoss)
        let prepared = await controller.request(.init(command: .prepareUpdate))
        XCTAssertNil(prepared.error)
        let secondReset = try client.startIntent()
        let replacementPlatform = RecordingBatteryPlatform()
        await replacementPlatform.update(.init(powerOwnershipLoss: newer.powerOwnershipLoss))
        let replacement = try ControllerService(platform: replacementPlatform, settingsStore: store, runtimeDirectory: runtime)
        addTeardownBlock { await replacement.shutdown() }
        try await replacement.start(afterUpdate: true)
        let stale = try client.request(.init(command: .start, startIntent: firstReset))
        XCTAssertNotNil(stale.error)
        XCTAssertEqual(stale.status?.state.powerOwnershipResetRequired, true)
        let before = await replacementPlatform.acquisitions
        XCTAssertEqual(before, 0)
        XCTAssertNil(try client.request(.init(command: .start, startIntent: secondReset)).error)
        try await waitFor("fresh Start after handoff") { await replacement.status().holding }
        let after = await replacementPlatform.acquisitions
        XCTAssertEqual(after, 1)
    }

    func testWakeQueuedBeforeExternalResetReplyRequiresExplicitStart() async throws {
        let platform = RecordingBatteryPlatform()
        let (controller, _, _) = try await startLeaseFixture(platform)
        await platform.delayNextRelease()
        addTeardownBlock { await platform.completeRelease() }
        await controller.send(.sleep)
        await platform.waitForRelease()
        await controller.send(.normalWake)
        // The old release learns why the helper revoked the token only after
        // wake. The controller has not had a fresh machine sample yet.
        _ = await platform.recordRenewalFailure("externalChange", sample: .init())
        await platform.completeRelease()
        try await waitFor("an unacknowledged reset to block wake") { await controller.status().state.pause == .ownership }
        let ready = await platform.restoreReadiness(on: .init())
        await controller.send(.tick(ready))
        await controller.send(.beginForce)
        let before = await platform.acquisitions
        XCTAssertEqual(before, 1)
        await controller.send(.start)
        try await waitFor("explicit Start after the release reply") { await controller.status().holding }
        let after = await platform.acquisitions
        XCTAssertEqual(after, 2)
    }

    private func startLeaseFixture(_ platform: RecordingBatteryPlatform, inferenceOnly: Bool = false,
                                   forceOver: PauseReason? = nil) async throws -> (ControllerService, URL, SettingsStore) {
        let directory = URL(fileURLWithPath: "/tmp/nb-" + UUID().uuidString.prefix(8))
        let runtime = directory.appendingPathComponent("run")
        let store = SettingsStore(url: directory.appendingPathComponent("config.json"))
        var settings = Settings()
        settings.forever = !inferenceOnly
        if inferenceOnly { settings.agent = false; settings.internet = false; settings.localInference = true }
        if forceOver == .loginOptOut {
            settings.launchAtLogin = false
            var state = ControllerState()
            state.desiredEnabled = true
            state.pause = nil
            state.powerRestorationPending = false
            try FileManager.default.createDirectory(at: runtime, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try StateJournal.save(state, directory: runtime)
        }
        settings.batteryBelow = 10
        try store.save(settings, expected: nil)
        let controller = try ControllerService(platform: platform, settingsStore: store, runtimeDirectory: runtime)
        addTeardownBlock {
            await controller.shutdown()
            try FileManager.default.removeItem(at: directory)
        }
        try await controller.start()
        if let forceOver {
            let client = ControllerClient(runtimeDirectory: runtime)
            let before = await controller.status()
            XCTAssertEqual(before.state.pause, forceOver)
            XCTAssertNil(try client.request(.init(command: .beginForce, startIntent: client.startIntent())).error)
        } else { await controller.send(.start) }
        if !inferenceOnly { try await waitFor("protection to be confirmed") { await controller.status().holding } }
        return (controller, runtime, store)
    }

    private func waitFor(_ operation: String, attempts: Int = 100, _ condition: () async -> Bool) async throws {
        for _ in 0..<attempts {
            if await condition() { return }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        throw IPCError.invalid("Timed out waiting for \(operation)")
    }
}

extension BatterySleepTests {
    func testControllerServiceReachesTheProductionCommandRecorder() async throws {
        let directory = URL(fileURLWithPath: "/tmp/nb-" + UUID().uuidString.prefix(8))
        defer { try? FileManager.default.removeItem(at: directory) }
        var settings = Settings()
        settings.forever = true
        settings.batteryBelow = 10
        let store = SettingsStore(url: directory.appendingPathComponent("config.json"))
        try store.save(settings, expected: nil)
        let platform = RecordingBatteryPlatform()
        let controller = try ControllerService(platform: platform, settingsStore: store, runtimeDirectory: directory.appendingPathComponent("run"))
        try await controller.start()
        await controller.send(.start)
        for _ in 0..<100 {
            if await controller.status().holding { break }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        let holding = await controller.status().holding
        XCTAssertTrue(holding)
        for percent in [11, 10, 9] {
            let sample = MachineSample(onBattery: true, batteryPercent: percent)
            await platform.update(sample)
            await controller.send(.tick(sample))
            let status = await controller.status()
            XCTAssertEqual(status.holding, percent >= 10)
        }
        for _ in 0..<100 {
            if await platform.commands.count == 1 { break }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        let atNine = await platform.commands
        XCTAssertEqual(atNine, [["/usr/bin/pmset", "sleepnow"]])
        let lower = MachineSample(onBattery: true, batteryPercent: 8)
        await platform.update(lower)
        await controller.send(.tick(lower))
        await controller.shutdown()
        let final = await platform.commands
        XCTAssertEqual(final, atNine)
    }
}

extension BatterySleepTests {
    func testACDuringReleaseSuppressesSystemSleep() async throws { try await checkReleaseInterruption("ac") }
    func testOptOutDuringReleaseSuppressesSystemSleep() async throws { try await checkReleaseInterruption("optout") }
    private var missingSource: MachineSample {
        #if os(macOS)
        let reading = MacPowerSource(snapshot: nil)
        return MachineSample(onBattery: reading.onBattery, batteryPercent: reading.percent)
        #else
        return MachineSample(onBattery: nil)
        #endif
    }

    func testUnreadablePowerSourceDuringCutoffStillRequiresFreshLowBattery() async throws {
        for outcome in ["low", "missing", "unknownCharge", "recovered", "ac", "acThenLow"] {
            let platform = RecordingBatteryPlatform()
            let (controller, _, _) = try await startLeaseFixture(platform)
            await platform.delayNextRelease()
            addTeardownBlock { await platform.completeRelease() }
            let low = MachineSample(onBattery: true, batteryPercent: 9)
            await platform.update(low)
            await controller.send(.tick(low))
            try await waitFor("cutoff release") { await platform.releaseBlocked }
            await platform.sampleDuringRelease(missingSource)
            await controller.send(.tick(missingSource))
            let interrupted = await controller.status()
            XCTAssertEqual(interrupted.state.pause, .battery)
            XCTAssertFalse(interrupted.holding)
            if outcome == "acThenLow" {
                // A real AC observation cancels even without a charge reading.
                await controller.send(.tick(.init(onBattery: false)))
            }
            let before = await platform.commands
            XCTAssertTrue(before.isEmpty)
            switch outcome {
            case "missing": await platform.update(missingSource)
            case "unknownCharge": await platform.update(.init(onBattery: true))
            case "recovered": await platform.update(.init(onBattery: true, batteryPercent: 10))
            case "ac": await platform.update(.init(onBattery: false, batteryPercent: 8))
            default: await platform.update(.init(onBattery: true, batteryPercent: 8))
            }
            await platform.completeRelease()
            let prepared = await controller.request(.init(command: .prepareUpdate))
            XCTAssertNil(prepared.error)
            let commands = await platform.commands
            XCTAssertEqual(commands.count, outcome == "low" ? 1 : 0, outcome)
            if outcome != "acThenLow" {
                let acquisitions = await platform.acquisitions
                let releases = await platform.releases
                XCTAssertEqual(acquisitions, 1, outcome)
                XCTAssertEqual(releases, 1, outcome)
            }
        }
    }

    func testMissingSourceRetainsRenewalEvidenceDuringRetirement() async throws {
        for outcome in ["missing", "ac", "noEvidence"] {
            let platform = RecordingBatteryPlatform()
            let (controller, _, _) = try await startLeaseFixture(platform)
            if outcome != "noEvidence" {
                _ = await platform.recordRenewalFailure("unsafeBattery", sample: .init(onBattery: true, batteryPercent: 9))
            }
            await platform.delayNextRelease()
            addTeardownBlock { await platform.completeRelease() }
            let prepare = Task { await controller.request(.init(command: .prepareUpdate)) }
            try await waitFor("retirement release") { await platform.releaseBlocked }
            let reading = outcome == "ac" ? MachineSample(onBattery: false) : missingSource
            await platform.sampleDuringRelease(reading)
            await controller.send(.tick(reading))
            let retained = await platform.leaseBatteryObservation() == .confirmedLow
            await platform.update(.init(onBattery: true, batteryPercent: 8))
            await platform.completeRelease()
            let prepared = await prepare.value
            XCTAssertNil(prepared.error)
            let commands = await platform.commands
            XCTAssertEqual(retained, outcome == "missing", outcome)
            XCTAssertEqual(commands.count, outcome == "missing" ? 1 : 0, outcome)
        }
    }

    func testChangingCutoffDuringReleaseUsesNewThresholdAndFreshChargeOnce() async throws {
        for (initial, cutoff, fresh, expected) in [
            (19, 19, 18, 1), (19, 19, 19, 0), (19, 15, 14, 1),
            (9, 15, 9, 1), (9, 9, 9, 0), (9, 15, 16, 0), (9, 25, 21, 1),
        ] {
            let platform = RecordingBatteryPlatform()
            await platform.update(.init(onBattery: true, batteryPercent: 30))
            let (controller, _, store) = try await startLeaseFixture(platform)
            var settings = try store.load()
            settings.batteryBelow = 20
            await controller.send(.settings(settings))
            await controller.send(.tick(await platform.sample()))
            try await waitFor("new cutoff to be installed") { await platform.acquisitions == 2 }
            await platform.delayNextRelease()
            let low = MachineSample(onBattery: true, batteryPercent: initial)
            await platform.update(low)
            await controller.send(.tick(low))
            await platform.waitForRelease()
            settings.batteryBelow = cutoff
            await controller.send(.settings(settings))
            if initial > cutoff {
                // The timer may consume the new policy before release returns.
                await controller.send(.tick(low))
                let paused = await controller.status()
                XCTAssertEqual(paused.state.pause, .battery)
                XCTAssertFalse(paused.verificationEligible)
            }
            await platform.update(.init(onBattery: true, batteryPercent: fresh))
            await platform.completeRelease()
            let prepared = await controller.request(.init(command: .prepareUpdate))
            XCTAssertNil(prepared.error)
            let recorded = await platform.commands
            XCTAssertEqual(recorded.count, expected, "initial \(initial), cutoff \(cutoff), fresh \(fresh)")
        }
    }
    func testNextRunDefaultsDoNotReplaceTheActiveBatteryPolicy() async throws {
        for mode in ["lower", "raise", "disable", "duringPrepare", "desktopLower", "desktopDisable", "desktopThenCLI", "lateIPC", "override"] {
            let platform = RecordingBatteryPlatform()
            await platform.update(.init(onBattery: true, batteryPercent: 50))
            let (controller, runtime, store) = try await startLeaseFixture(platform)
            addTeardownBlock { await platform.completeRelease() }
            let client = ControllerClient(runtimeDirectory: runtime)
            XCTAssertNil(try client.request(.init(command: .stop)).error)
            var settings = try store.load()
            settings.batteryBelow = mode == "override" ? 12 : 20
            try store.save(settings, expected: Data(contentsOf: store.url))
            var run = settings
            run.batteryBelow = 20
            XCTAssertNil(try client.request(.init(command: .start, settings: run, startIntent: client.startIntent())).error)
            try await waitFor("confirmed 20% hold") { await controller.status().holding }

            // A defaults writer replaces the JSON without applying Settings
            // to the running controller. Exercise the real CLI separately in
            // check_terminal.py, including its editor and next Start.
            settings.batteryBelow = mode == "raise" ? 25 : 10
            settings.batteryProtection = mode != "disable"
            let defaults = try JSONEncoder().encode(settings)
            if mode != "duringPrepare" { try defaults.write(to: store.url, options: .atomic) }
            await platform.delayNextRelease()
            let low = MachineSample(onBattery: true, batteryPercent: 19)
            await platform.update(low)
            await controller.send(.tick(low))
            try await waitFor("release at the active cutoff") { await platform.releaseBlocked }
            let prepare = Task { await controller.request(.init(command: .prepareUpdate)) }
            try await waitFor("retirement with pending sleep") { !(await controller.isRunning()) }
            if mode == "duringPrepare" { try defaults.write(to: store.url, options: .atomic) }
            if mode.hasPrefix("desktop") {
                // A later desktop Save commits the very same threshold before
                // its IPC arrives. Value comparison cannot identify the writer.
                if mode == "desktopDisable" { settings.batteryProtection = false }
                try store.save(settings, expected: defaults)
                if mode == "desktopThenCLI" {
                    settings.batteryBelow = 25
                    try JSONEncoder().encode(settings).write(to: store.url, options: .atomic)
                }
            } else if mode == "lateIPC" {
                var earlier = settings
                earlier.batteryProtection = false
                let first = try store.commit(earlier, expected: defaults)
                settings.batteryBelow = 21
                let second = try store.commit(settings, expected: first.bytes)
                _ = try client.request(second.request)
                let stale = try client.request(first.request)
                XCTAssertNotNil(stale.error)
            }
            let fresh = mode == "raise" ? 20 : mode == "desktopDisable" ? 9 : 19
            await platform.update(.init(onBattery: true, batteryPercent: fresh))
            await platform.completeRelease()
            let reply = await prepare.value
            XCTAssertNil(reply.error)
            let commands = await platform.commands
            let expected = mode == "raise" || mode.hasPrefix("desktop") ? 0 : 1
            XCTAssertEqual(commands.count, expected, mode)
            XCTAssertEqual(try store.load(), settings, mode)
        }
    }

    func testCutoffSavedWhilePreparingUsesFinalPolicyBeforeAndAfterIPC() async throws {
        for (notify, fresh, expected) in [(false, 8, 0), (true, 8, 0), (true, 7, 1)] {
            let platform = RecordingBatteryPlatform()
            let (controller, runtime, store) = try await startLeaseFixture(platform)
            await platform.delayNextRelease()
            addTeardownBlock { await platform.completeRelease() }
            let low = MachineSample(onBattery: true, batteryPercent: 9)
            await platform.update(low)
            await controller.send(.tick(low))
            await platform.waitForRelease()
            let prepare = Task { await controller.request(.init(command: .prepareUpdate)) }
            try await waitFor("handoff with a pending cutoff") { !(await controller.isRunning()) }
            var settings = try store.load()
            settings.batteryBelow = 8
            let commit = try store.commit(settings, expected: Data(contentsOf: store.url))
            if notify {
                let client = ControllerClient(runtimeDirectory: runtime)
                _ = try client.request(commit.request)
            }
            await platform.update(.init(onBattery: true, batteryPercent: fresh))
            await platform.completeRelease()
            let prepared = await prepare.value
            XCTAssertNil(prepared.error)
            let commands = await platform.commands
            XCTAssertEqual(commands.count, expected, "notify \(notify), fresh \(fresh)")
        }
    }
    func testHelperFailureDuringReleaseSuppressesSystemSleep() async throws { try await checkReleaseInterruption("helper") }

    private func checkReleaseInterruption(_ kind: String) async throws {
        let directory = URL(fileURLWithPath: "/tmp/nb-" + UUID().uuidString.prefix(8))
        defer { try? FileManager.default.removeItem(at: directory) }
        var settings = Settings()
        settings.forever = true
        settings.batteryBelow = 10
        let store = SettingsStore(url: directory.appendingPathComponent("config.json"))
        try store.save(settings, expected: nil)
        let platform = RecordingBatteryPlatform()
        let controller = try ControllerService(platform: platform, settingsStore: store, runtimeDirectory: directory.appendingPathComponent("run"))
        try await controller.start()
        await controller.send(.start)
        for _ in 0..<100 {
            if await controller.status().holding { break }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        let holding = await controller.status().holding
        XCTAssertTrue(holding)
        await platform.delayNextRelease()
        let low = MachineSample(onBattery: true, batteryPercent: 9)
        await platform.update(low)
        await controller.send(.tick(low))
        await platform.waitForRelease()
        switch kind {
        case "ac":
            await platform.update(.init(onBattery: false, batteryPercent: 9))
        case "optout":
            settings.batteryProtection = false
            await controller.send(.settings(settings))
        default:
            await platform.failHelper()
        }
        await platform.completeRelease()
        // Shutdown drains the serial executor. For guard tests, wait until the
        // request is attempted so shutdown cancellation cannot hide a regression.
        if kind == "optout" {
            try await waitFor("opted-out release decision") {
                await controller.status().state.powerRestorationPending == false
            }
            let attempts = await platform.sleepAttempts
            let releases = await platform.releases
            XCTAssertEqual(attempts, 0)
            XCTAssertEqual(releases, 1)
        } else {
            for _ in 0..<100 {
                if await platform.sleepAttempts == 1 { break }
                try await Task.sleep(nanoseconds: 5_000_000)
            }
            let attempts = await platform.sleepAttempts
            XCTAssertEqual(attempts, 1)
        }
        await controller.shutdown()
        let commands = await platform.commands
        XCTAssertTrue(commands.isEmpty)
    }
}
