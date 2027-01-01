import XCTest
import NightrCore
import NightrController
import NightrMCP
import NightrMCPController

private final class ControllerFixture: @unchecked Sendable {
    let lock = NSLock()
    var settings = Settings()
    var savedSettings: Settings?
    var state = ControllerState()
    var sample = MachineSample()
    var unavailable = false
    var unsafe = false
    var invalidSettings = false
    var uncertainStart = false
    var startError: String?
    var launchFails = false
    var stopFails = false
    var commands: [ControllerCommand] = []
    var launches = 0
    var stops = 0
    var settingsReads = 0
    var setupReads = 0
    var helperRegistrationEnabled = true
    var helperRestorationBlocked: Bool?
    func operations() -> MCPControllerOperations {
        MCPControllerOperations(request: { [self] request in
            lock.lock(); defer { lock.unlock() }; commands.append(request.command)
            if unsafe { throw IPCError.invalid("private /Users/example/unsafe token=SECRET") }
            if unavailable { throw ControllerUnavailableError(message: "absent") }
            if request.command == .start {
                if uncertainStart { throw ControllerStartUncertainError(message: "private SECRET") }
                if let startError { return .init(error: startError) }
                if state.desiredEnabled && request.settings != settings { return .init(error: "conflicting settings SECRET") }
                settings = request.settings ?? settings; state.desiredEnabled = true; state.pause = nil
            }
            return .init(status: ControllerStatus(engine: MonitorEngine(settings: settings, state: state, sample: sample)))
        }, startIntent: { ControllerStartIntent(lastStop: nil) }, settings: { [self] in
            lock.lock(); defer { lock.unlock() }; settingsReads += 1
            if invalidSettings { throw SettingsError.invalid("SECRET config") }; return savedSettings ?? settings
        }, stop: { [self] in try self.stop() }, launchController: { [self] in try self.launch() }, setupStatus: { [self] in self.setup() })
    }
    private func stop() throws -> ControllerStatus? {
        lock.lock(); defer { lock.unlock() }; stops += 1
        if stopFails { throw IPCError.invalid("SECRET") }
        state.desiredEnabled = false; state.pause = .stopped
        return unavailable ? nil : ControllerStatus(engine: MonitorEngine(settings: settings, state: state, sample: sample))
    }
    private func launch() throws {
        lock.lock(); defer { lock.unlock() }; launches += 1
        if launchFails { throw IPCError.invalid("SECRET") }; unavailable = false
    }
    private func setup() -> MCPToolResult {
        lock.lock(); defer { lock.unlock() }; setupReads += 1
        return MCPProjection.helperSetup(registrationEnabled: helperRegistrationEnabled, restorationBlocked: helperRestorationBlocked)
    }
}
final class ControllerBackendTests: XCTestCase {
    func testStatusDistinguishesUnknownSourceFromACWithoutCharge() async {
        let fixture = ControllerFixture()
        let backend = MCPControllerBackend(operations: fixture.operations())
        let readings: [(Bool?, JSON)] = [(nil, .null), (false, .bool(false)), (true, .bool(true))]
        for (source, expected) in readings {
            fixture.sample = MachineSample(onBattery: source)
            let status = await backend.execute(.status)
            XCTAssertEqual(status.data["battery"], .object(["onBattery": expected, "percent": .null]))
        }
    }

    func testReadOnlyNeverLaunchesOrStopsOrMutatesAndUnavailableIsUnknown() async {
        let fixture = ControllerFixture(); fixture.unavailable = true
        let backend = MCPControllerBackend(operations: fixture.operations())
        let status = await backend.execute(.status)
        XCTAssertEqual(status.data["desiredEnabled"], .null)
        XCTAssertEqual(status.data["holding"], .null)
        _ = await backend.execute(.config); _ = await backend.execute(.setupStatus)
        XCTAssertEqual(fixture.launches, 0); XCTAssertEqual(fixture.stops, 0)
        XCTAssertEqual(fixture.commands, [.status, .status])
        XCTAssertEqual(fixture.settingsReads, 1); XCTAssertEqual(fixture.setupReads, 1)
    }
    func testSetupStatusProjectsOnlyEnabledUnblockedSignedHelper() async {
        let fixture = ControllerFixture()
        let backend = MCPControllerBackend(operations: fixture.operations())
        let cases: [(enabled: Bool, blocked: Bool?, readiness: String, reportedBlocked: JSON?)] = [
            (false, nil, "needs_attention", nil),
            (false, false, "needs_attention", nil), // A stale unblocked reply cannot override lost registration.
            (true, nil, "unknown", nil),
            (true, true, "needs_attention", .bool(true)),
            (true, false, "ready", .bool(false))
        ]
        for state in cases {
            fixture.helperRegistrationEnabled = state.enabled
            fixture.helperRestorationBlocked = state.blocked
            let result = await backend.execute(.setupStatus)
            XCTAssertFalse(result.isError)
            XCTAssertEqual(result.data["scope"], .string("shared_per_user"))
            XCTAssertEqual(result.data["helperReadiness"], .string(state.readiness))
            XCTAssertEqual(result.data["restorationBlocked"], state.reportedBlocked)
            XCTAssertEqual(result.summary == "Signed power helper is ready. No protection was started.", state.readiness == "ready")
        }
        XCTAssertEqual(fixture.setupReads, cases.count)
        XCTAssertEqual(fixture.launches, 0)
        XCTAssertEqual(fixture.stops, 0)
        XCTAssertTrue(fixture.commands.isEmpty)
    }
    func testStartDispatchesOnceAndUncertainResultIsNeverReplayed() async {
        let fixture = ControllerFixture(); fixture.uncertainStart = true
        let backend = MCPControllerBackend(operations: fixture.operations())
        let result = await backend.execute(.start)
        XCTAssertTrue(result.isError)
        XCTAssertEqual(result.data["code"], .string("mutation_outcome_unknown"))
        XCTAssertEqual(fixture.commands, [.status, .start]); XCTAssertEqual(fixture.launches, 0)
        XCTAssertFalse(result.summary.contains("SECRET"))
    }
    func testUnconfirmedAcquireReportsRecoveryWithoutReplayingStart() async {
        let fixture = ControllerFixture()
        var operations = fixture.operations()
        operations.request = { [fixture] request in
            fixture.lock.lock(); defer { fixture.lock.unlock() }
            fixture.commands.append(request.command)
            let status = ControllerStatus(engine: MonitorEngine(), message: "Private SECRET", controllerRestartRequired: true)
            return .init(status: status, error: request.command == .start ? "Private SECRET" : nil)
        }
        let backend = MCPControllerBackend(operations: operations)
        let observed = await backend.execute(.status)
        XCTAssertEqual(observed.data["controllerRestartRequired"], .bool(true))
        XCTAssertFalse(String(describing: observed.data).contains("SECRET"))
        let refused = await backend.execute(.start)
        XCTAssertTrue(refused.isError)
        XCTAssertEqual(refused.data["code"], .string("controller_restart_required"))
        XCTAssertFalse(refused.summary.contains("SECRET"))
        XCTAssertEqual(fixture.commands, [.status, .status, .start])
        XCTAssertEqual(fixture.launches, 0)
        XCTAssertEqual(fixture.stops, 0)
    }
    func testStartReportsIncompatibleControllerWithoutRetry() async {
        let fixture = ControllerFixture()
        fixture.startError = "Incompatible controller protocol. Quit the older Nightr instance and reopen the updated app."
        let backend = MCPControllerBackend(operations: fixture.operations())
        let result = await backend.execute(.start)
        XCTAssertTrue(result.isError)
        XCTAssertEqual(result.data["code"], .string("controller_incompatible"))
        XCTAssertEqual(result.summary, fixture.startError)
        XCTAssertEqual(fixture.commands, [.status, .start])
        XCTAssertEqual(fixture.launches, 0)
        XCTAssertFalse(fixture.state.desiredEnabled)
    }
    func testStartBootstrapsOnlyAbsenceAndReportsBootstrapUncertainty() async {
        let fixture = ControllerFixture(); fixture.unavailable = true; fixture.launchFails = true
        let backend = MCPControllerBackend(operations: fixture.operations())
        let result = await backend.execute(.start)
        XCTAssertEqual(result.data["code"], .string("mutation_outcome_unknown"))
        XCTAssertEqual(fixture.launches, 1); XCTAssertEqual(fixture.commands, [.status])
        fixture.unavailable = false; fixture.unsafe = true
        let unsafeResult = await backend.execute(.start)
        XCTAssertTrue(unsafeResult.isError); XCTAssertEqual(fixture.launches, 1)
        XCTAssertFalse(unsafeResult.summary.contains("SECRET"))
    }
    func testMCPStartUsesDesktopCutoffSavedDuringBootstrap() async throws {
        let root = URL(fileURLWithPath: "/tmp/nm-" + UUID().uuidString.prefix(8))
        defer { try? FileManager.default.removeItem(at: root) }
        let client = ControllerClient(runtimeDirectory: root.appendingPathComponent("run"))
        let store = SettingsStore(url: root.appendingPathComponent("config.json"))
        var initial = Settings()
        initial.forever = true
        let before = try store.save(initial, expected: nil)
        let platform = MCPBootstrapPlatform(power: .init(onBattery: true, batteryPercent: 25))
        let owner = try ControllerService(platform: platform, settingsStore: store, runtimeDirectory: client.runtimeDirectory)
        let backend = MCPControllerBackend(operations: .init(
            request: { try client.request($0) }, startIntent: { try client.startIntent() },
            settingsStore: store, launchController: {
                try await owner.start()
                var raised = try store.load()
                raised.batteryBelow = 30
                try store.save(raised, expected: before)
            }, setupStatus: { .init("unused", data: [:]) }))
        let result = await backend.execute(.start)
        let status = await owner.status()
        await owner.shutdown(preserveIntent: false)
        XCTAssertFalse(result.isError)
        XCTAssertEqual(status.settings.batteryBelow, 30)
        XCTAssertEqual(status.state.pause, .battery)
        XCTAssertTrue(status.state.desiredEnabled)
        XCTAssertFalse(status.holding)
    }
    func testMCPStartRejectsDifferentConfigurationSourcesWhileStopped() async throws {
        let root = URL(fileURLWithPath: "/tmp/nm-" + UUID().uuidString.prefix(8))
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let client = ControllerClient(runtimeDirectory: root.appendingPathComponent("run"))
        let ownerStore = SettingsStore(url: root.appendingPathComponent("desktop/nosleep/config.json"))
        let callerStore = SettingsStore(url: root.appendingPathComponent("client/nosleep/config.json"))
        var defaults = Settings()
        defaults.forever = true
        defaults.batteryBelow = 30
        try ownerStore.save(defaults, expected: nil)
        let owner = try ControllerService(platform: MCPBootstrapPlatform(power: .init(onBattery: true, batteryPercent: 25)),
                                          settingsStore: ownerStore, runtimeDirectory: client.runtimeDirectory)
        addTeardownBlock { await owner.shutdown(preserveIntent: true) }
        try await owner.start()
        let stopped = try client.request(.init(command: .stop))
        XCTAssertNil(stopped.error)
        let intent = try client.startIntent()
        var callerBytes: Data?
        let backend = MCPControllerBackend(operations: .init(
            request: { try client.request($0) }, startIntent: { try client.startIntent() },
            settingsStore: callerStore, stop: { try await StopRecovery.stop(runtimeDirectory: client.runtimeDirectory) },
            launchController: { XCTFail("An existing Off controller must not launch a second owner") },
            setupStatus: { .init("unused", data: [:]) }))

        for (cutoff, enabled) in [(20, true), (30, false), (30, true)] {
            var alternate = defaults
            alternate.batteryBelow = cutoff
            alternate.batteryProtection = enabled
            callerBytes = try callerStore.save(alternate, expected: callerBytes)
            let result = await backend.execute(.start)
            XCTAssertTrue(result.isError)
            XCTAssertEqual(result.data["code"], .string("config_source_mismatch"))
            XCTAssertEqual(result.summary, IPCError.configSourceMismatchMessage)
            let wireData = String(decoding: try JSON.object(result.data).encoded(), as: UTF8.self)
            XCTAssertFalse(wireData.contains(root.lastPathComponent))

            let current = await owner.status()
            XCTAssertEqual(current.settings, defaults)
            XCTAssertEqual(current.state.pause, .stopped)
            XCTAssertFalse(current.state.desiredEnabled)
            XCTAssertFalse(current.holding)
            XCTAssertEqual(try client.startIntent(), intent)
        }
        let stop = await backend.execute(.stop)
        XCTAssertFalse(stop.isError)
        XCTAssertEqual(stop.data["desiredEnabled"], .bool(false))
    }
    func testStopDuringMCPBootstrapSupersedesPendingStart() async throws {
        let root = URL(fileURLWithPath: "/tmp/nm-" + UUID().uuidString.prefix(8))
        defer { try? FileManager.default.removeItem(at: root) }
        let client = ControllerClient(runtimeDirectory: root.appendingPathComponent("run"))
        let owner = try ControllerService(platform: MCPBootstrapPlatform(),
                                          settingsStore: SettingsStore(url: root.appendingPathComponent("config.json")),
                                          runtimeDirectory: client.runtimeDirectory)
        let backend = MCPControllerBackend(operations: .init(
            request: { try client.request($0) }, startIntent: { try client.startIntent() },
            settings: { Settings() }, launchController: {
                try await owner.start()
                _ = try await StopRecovery.stop(runtimeDirectory: client.runtimeDirectory)
            }, setupStatus: { .init("unused", data: [:]) }))
        let result = await backend.execute(.start)
        XCTAssertEqual(result.data["code"], .string("start_rejected"))
        let status = await owner.status()
        XCTAssertFalse(status.state.desiredEnabled)
        await owner.shutdown(preserveIntent: true)
    }
    func testExplicitStartCanBootstrapAndTwoClientsShareOneState() async {
        let fixture = ControllerFixture(); fixture.unavailable = true
        let first = MCPControllerBackend(operations: fixture.operations()), second = MCPControllerBackend(operations: fixture.operations())
        let started = await first.execute(.start)
        XCTAssertEqual(started.data["desiredEnabled"], .bool(true)); XCTAssertEqual(fixture.launches, 1)
        let observed = await second.execute(.status)
        XCTAssertEqual(observed.data["desiredEnabled"], .bool(true))
        _ = await second.execute(.stop)
        let stopped = await first.execute(.status)
        XCTAssertEqual(stopped.data["desiredEnabled"], .bool(false))
        XCTAssertEqual(fixture.launches, 1); XCTAssertEqual(fixture.stops, 1)
    }
    func testStartPreservesConflictingActivePolicy() async {
        let fixture = ControllerFixture(); fixture.settings.forever = true
        fixture.savedSettings = Settings(); fixture.state.desiredEnabled = true
        let backend = MCPControllerBackend(operations: fixture.operations())
        let result = await backend.execute(.start)
        XCTAssertTrue(result.isError); XCTAssertEqual(result.data["code"], .string("start_rejected"))
        XCTAssertTrue(fixture.settings.forever); XCTAssertTrue(fixture.state.desiredEnabled)
        XCTAssertEqual(fixture.launches, 0); XCTAssertEqual(fixture.stops, 0)
        XCTAssertEqual(fixture.commands, [.status, .start])
    }
    func testStopBypassesInvalidSettingsAndUsesDurableOfflineRoute() async {
        let fixture = ControllerFixture(); fixture.unavailable = true; fixture.invalidSettings = true; fixture.state.desiredEnabled = true
        let backend = MCPControllerBackend(operations: fixture.operations())
        let result = await backend.execute(.stop)
        XCTAssertFalse(result.isError); XCTAssertEqual(result.data["durableStopConfirmed"], .bool(true))
        XCTAssertEqual(result.data["desiredEnabled"], .bool(false))
        XCTAssertEqual(fixture.settingsReads, 0); XCTAssertEqual(fixture.stops, 1); XCTAssertEqual(fixture.launches, 0)
        fixture.stopFails = true
        let failure = await backend.execute(.stop)
        XCTAssertTrue(failure.isError); XCTAssertEqual(failure.data["code"], .string("stop_not_confirmed"))
    }
    func testProjectionSeparatesIntentObservedAndCapturedBudgetAndOmitsSecrets() async throws {
        let fixture = ControllerFixture(); fixture.settings.hotspot = true; fixture.settings.hotspotSSID = "SECRET-SSID"
        fixture.settings.hotspotAttempts = 9; fixture.state.desiredEnabled = true; fixture.state.pause = .battery
        fixture.state.internet = .stale; fixture.sample = .init(onBattery: true, batteryPercent: 5)
        var old = Settings(); old.hotspotAttempts = 3
        fixture.state.outage = OutageLedger(now: Date(), settings: old); fixture.state.outage?.consumed = 2
        let backend = MCPControllerBackend(operations: fixture.operations())
        let result = await backend.execute(.status)
        XCTAssertEqual(result.data["desiredEnabled"], .bool(true)); XCTAssertEqual(result.data["holding"], .bool(false))
        XCTAssertEqual(result.data["pauseReason"], .string("battery")); XCTAssertEqual(result.data["internet"], .string("stale"))
        XCTAssertEqual(result.data["hotspotCycle"]?.object?["capturedAttemptLimit"], .integer(3))
        XCTAssertEqual(result.data["activePolicy"]?.object?["nextCycleAttemptLimit"], .integer(9))
        XCTAssertFalse(String(decoding: try JSON.object(result.data).encoded(), as: UTF8.self).contains("SECRET"))
    }
    func testHotspotGuardsUseRunningCapturedBudget() async {
        let fixture = ControllerFixture(); fixture.settings.hotspot = true; fixture.settings.hotspotSSID = "sample"
        fixture.state.desiredEnabled = true; fixture.state.pause = nil
        fixture.state.outage = OutageLedger(now: Date(), settings: fixture.settings)
        let backend = MCPControllerBackend(operations: fixture.operations())
        let retry = await backend.execute(.retryNow); XCTAssertFalse(retry.isError)
        XCTAssertEqual(fixture.commands.last, .retryNow)
        let premature = await backend.execute(.tryAgain); XCTAssertTrue(premature.isError)
        fixture.state.outage?.consumed = 3
        let exhausted = await backend.execute(.retryNow); XCTAssertTrue(exhausted.isError)
        let again = await backend.execute(.tryAgain); XCTAssertFalse(again.isError)
        XCTAssertEqual(fixture.commands.last, .tryAgain)
        fixture.state.pause = .asleep
        let asleep = await backend.execute(.retryNow); XCTAssertTrue(asleep.isError)
        fixture.state.pause = nil; fixture.settings.batteryProtection = true
        fixture.sample = .init(onBattery: true, batteryPercent: 1)
        let battery = await backend.execute(.tryAgain); XCTAssertTrue(battery.isError)
        fixture.sample = .init(setupReady: false)
        let setup = await backend.execute(.tryAgain); XCTAssertTrue(setup.isError)
        let skip = await backend.execute(.skip); XCTAssertFalse(skip.isError)
        XCTAssertEqual(fixture.commands.last, .skipFallback)
    }
}

private struct MCPBootstrapPlatform: ControllerPlatform {
    var power = MachineSample()
    func acquireProtection(settings: Settings) async throws { XCTFail("delayed Start bypassed Stop or the saved battery cutoff") }
    func releaseProtection() async {}
    func verifyInternet(timeout: TimeInterval) async -> Bool { false }
    func joinHotspot(ssid: String, timeout: TimeInterval) async -> JoinResult { .failed }
    func sample() async -> MachineSample { power }
}
