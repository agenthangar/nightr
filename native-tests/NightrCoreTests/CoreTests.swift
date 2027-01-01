import XCTest
import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
@testable import NightrCore
@testable import NightrController

extension ControllerService {
    // Serialize live journal assertions with the owner's atomic replacements.
    // An old descriptor can otherwise have zero links by the time of fstat.
    func persistedStateForTest(directory: URL) throws -> ControllerState {
        try StateJournal.load(directory: directory)
    }

    // Capture the private files that survive process loss, without copying
    // the live socket or the ownership lock into the replacement's runtime.
    func snapshotRuntimeForTest(from directory: URL, to destination: URL) throws {
        for file in try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            where file.lastPathComponent != "controller.sock" && file.lastPathComponent != "controller.lock" {
            try FileManager.default.copyItem(at: file, to: destination.appendingPathComponent(file.lastPathComponent))
        }
    }
}

final class CoreTests: XCTestCase {
    let now = Date(timeIntervalSince1970: 1_000)
    func testBatteryPauseCancelsCheckingAndIgnoresLateVerification() throws {
        for sample in [MachineSample(onBattery: true, batteryPercent: 19),
                       MachineSample(onBattery: true), MachineSample(onBattery: nil)] {
            var engine = MonitorEngine()
            _ = engine.handle(.start, now: now)
            let token = try XCTUnwrap(engine.verificationToken)
            XCTAssertEqual(engine.state.internet, .checking)
            let effects = engine.handle(.tick(sample), now: now.addingTimeInterval(1))
            XCTAssertTrue(effects.contains(.cancelOperations))
            XCTAssertNil(engine.verificationToken)
            XCTAssertFalse(engine.verificationEligible)
            XCTAssertEqual(engine.state.pause, .battery)
            XCTAssertTrue(engine.handle(.internetResult(token, true), now: now.addingTimeInterval(2)).isEmpty)
            let status = ControllerStatus(engine: engine)
            let summary = GUIProtectionSummary(status: status)
            XCTAssertEqual(summary.label, "Paused")
            XCTAssertNotEqual(summary.internet, "Checking…")
            XCTAssertEqual(summary.detail.contains("below your cutoff"), sample.batteryPercent != nil)
            XCTAssertEqual(summary.detail.contains("unavailable"), sample.batteryPercent == nil)
            let lines = ForegroundStatus.lines(status)
            XCTAssertEqual(lines.first, "Nightr Paused | battery")
            XCTAssertFalse(lines.contains { $0.contains("Internet: checking") || $0.contains("Internet: verified") })
            _ = engine.handle(.tick(.init(onBattery: false)), now: now.addingTimeInterval(31))
            let fresh = try XCTUnwrap(engine.verificationToken)
            XCTAssertNotEqual(fresh, token)
            _ = engine.handle(.internetResult(token, true), now: now.addingTimeInterval(32))
            XCTAssertEqual(engine.verificationToken, fresh)
            XCTAssertEqual(engine.state.internet, .checking)
        }
    }

    func testCompletedInternetResultsBecomeHistoricalDuringSafetyPauses() throws {
        let pauses: [(MonitorEvent, PauseReason)] = [
            (.tick(.init(onBattery: nil)), .battery),
            (.tick(.init(onBattery: true, batteryPercent: 19)), .battery),
            (.tick(.init(setupReady: false)), .setup),
            (.tick(.init(powerOwnershipLoss: UUID())), .ownership),
            (.maintenanceWake, .maintenanceWake)
        ]
        for (event, reason) in pauses {
            for success in [true, false] {
                var settings = Settings()
                settings.hotspot = true
                settings.hotspotSSID = "Synthetic"
                settings.hotspotAfter = 0
                settings.hotspotAttempts = 1
                var engine = MonitorEngine(settings: settings)
                _ = engine.handle(.start, now: now)
                let token = try XCTUnwrap(engine.verificationToken)
                _ = engine.handle(.internetResult(token, success), now: now.addingTimeInterval(1))
                if !success {
                    let join = try XCTUnwrap(engine.joinToken)
                    _ = engine.handle(.hotspotResult(join, .failed), now: now.addingTimeInterval(2))
                    XCTAssertEqual(engine.state.outage?.consumed, 1)
                }
                let completed = engine.state
                XCTAssertEqual(completed.internet, success ? .verified : .unavailable)
                _ = engine.handle(event, now: now.addingTimeInterval(3))
                XCTAssertTrue(engine.handle(.internetResult(token, true), now: now.addingTimeInterval(4)).isEmpty)
                let status = ControllerStatus(engine: engine)
                XCTAssertEqual(status.state.pause, reason)
                XCTAssertFalse(status.verificationEligible)
                XCTAssertEqual(status.state.internet, .stale)
                XCTAssertFalse(status.state.lastInternetVerified)
                XCTAssertEqual(status.state.verifiedAt, completed.verifiedAt)
                XCTAssertEqual(status.state.lastVerificationStarted, now)
                XCTAssertEqual(status.state.outage, completed.outage)
                let masked = reason == .battery || reason == .maintenanceWake
                XCTAssertEqual(GUIProtectionSummary(status: status).internet, masked ? "Checks paused" : "Stale observation")
                XCTAssertTrue(ForegroundStatus.lines(status).contains { $0.contains("Internet: stale") })
                guard reason == .battery || reason == .setup else { continue }
                _ = engine.handle(.tick(.init()), now: now.addingTimeInterval(5))
                XCTAssertNil(engine.verificationToken)
                XCTAssertFalse(engine.state.lastInternetVerified)
                XCTAssertEqual(engine.state.outage, completed.outage)
                _ = engine.handle(.tick(.init()), now: now.addingTimeInterval(30))
                let fresh = try XCTUnwrap(engine.verificationToken)
                XCTAssertNotEqual(fresh, token)
                XCTAssertNil(engine.joinToken)
                _ = engine.handle(.internetResult(fresh, true), now: now.addingTimeInterval(31))
                XCTAssertEqual(GUIProtectionSummary(status: ControllerStatus(engine: engine)).internet, "Verified")
                XCTAssertNil(engine.state.outage)
            }
        }
    }

    func testBatteryCutoffDefaultsAndSavedOptOut() throws {
        XCTAssertTrue(Settings().batteryProtection)
        XCTAssertTrue(try JSONDecoder().decode(Settings.self, from: Data("{}".utf8)).batteryProtection)
        XCTAssertFalse(try JSONDecoder().decode(Settings.self, from: Data(#"{"battery_protection":false}"#.utf8)).batteryProtection)
    }

    func testForceOverridesChecksButHonorsSafetyAndOriginalIntent() {
        let now = Date()
        var engine = MonitorEngine()
        _ = engine.handle(.beginForce, now: now)
        XCTAssertTrue(engine.holding)
        XCTAssertFalse(engine.verificationEligible)
        _ = engine.handle(.pathChanged, now: now)
        XCTAssertEqual(GUIProtectionSummary(status: ControllerStatus(engine: engine)).internet, "Checks paused")
        XCTAssertFalse(engine.journalState.desiredEnabled)
        _ = engine.handle(.beginForce, now: now)
        let cutoff = engine.handle(.tick(.init(onBattery: true, batteryPercent: 5)), now: now)
        XCTAssertTrue(cutoff.contains(.releaseHoldForBattery(cutoff: 20)))
        XCTAssertFalse(engine.holding)
        XCTAssertEqual(engine.state.pause, .battery)
        _ = engine.handle(.tick(.init(onBattery: false, batteryPercent: 5)), now: now)
        XCTAssertTrue(engine.forceMode)
        XCTAssertTrue(engine.holding)
        XCTAssertNil(engine.state.pause)
        _ = engine.handle(.tick(.init(onBattery: true, batteryPercent: 5)), now: now)
        XCTAssertFalse(engine.holding)
        XCTAssertEqual(engine.state.pause, .battery)
        _ = engine.handle(.endForce, now: now)
        XCTAssertFalse(engine.state.desiredEnabled)
        _ = engine.handle(.start, now: now)
        _ = engine.handle(.beginForce, now: now)
        XCTAssertTrue(engine.journalState.desiredEnabled)
        _ = engine.handle(.endForce, now: now)
        XCTAssertTrue(engine.state.desiredEnabled)
        XCTAssertFalse(engine.settings.forever)
        _ = engine.handle(.beginForce, now: now)
        _ = engine.handle(.stop, now: now)
        XCTAssertFalse(engine.forceMode)
        XCTAssertFalse(engine.holding)
    }

    func testForceAndReplacementPreserveConnectivityUnderLoginOptOut() {
        var settings = Settings()
        settings.launchAtLogin = false
        var saved = ControllerState()
        saved.desiredEnabled = true
        saved.pause = .connectivity
        var engine = MonitorEngine(settings: settings, state: saved)
        _ = engine.handle(.bootstrap(wasUnclean: false), now: now)
        XCTAssertEqual(engine.state.pause, .loginOptOut)
        XCTAssertEqual(engine.state.resumePause, .connectivity)

        _ = engine.handle(.beginForce, now: now)
        XCTAssertEqual(engine.state.resumePause, .connectivity)
        let forced = engine.journalState
        XCTAssertEqual(forced.pause, .loginOptOut)
        XCTAssertEqual(forced.resumePause, .connectivity)

        var replacement = MonitorEngine(settings: settings, state: forced)
        _ = replacement.handle(.bootstrap(wasUnclean: true), now: now)
        XCTAssertEqual(replacement.state.pause, .loginOptOut)
        XCTAssertEqual(replacement.state.resumePause, .connectivity)
        _ = replacement.handle(.normalWake, now: now.addingTimeInterval(1))
        XCTAssertEqual(replacement.state.pause, .loginOptOut)
        XCTAssertEqual(replacement.state.resumePause, .connectivity)

        _ = engine.handle(.endForce, now: now)
        XCTAssertEqual(engine.state.pause, .loginOptOut)
        XCTAssertEqual(engine.state.resumePause, .connectivity)
    }

    func testForceLoginOptOutResumePauseRespectsWakeAndPolicyChanges() {
        for reason in [PauseReason.inactivity, .connectivity] {
            var settings = Settings()
            settings.launchAtLogin = false
            var saved = ControllerState()
            saved.desiredEnabled = true
            saved.pause = reason
            var engine = MonitorEngine(settings: settings, state: saved)
            _ = engine.handle(.bootstrap(wasUnclean: false), now: now)
            _ = engine.handle(.beginForce, now: now)
            _ = engine.handle(.sleep, now: now)
            _ = engine.handle(.normalWake, now: now)
            let expected: PauseReason? = reason == .connectivity ? reason : nil
            XCTAssertEqual(engine.state.resumePause, expected)
            XCTAssertEqual(engine.journalState.resumePause, expected)
        }

        var settings = Settings()
        settings.launchAtLogin = false
        var saved = ControllerState()
        saved.desiredEnabled = true
        saved.pause = .connectivity
        var engine = MonitorEngine(settings: settings, state: saved)
        _ = engine.handle(.bootstrap(wasUnclean: false), now: now)
        _ = engine.handle(.beginForce, now: now)
        var changed = settings
        changed.internet = false
        _ = engine.handle(.settings(changed), now: now)
        _ = engine.handle(.tick(.init()), now: now)
        XCTAssertNil(engine.state.resumePause)
        XCTAssertNil(engine.journalState.resumePause)
    }

    func testForceLoginOptOutHardTransitionsClearResumePause() {
        for transition in ["stop", "start", "ownership"] {
            var saved = ControllerState()
            saved.desiredEnabled = true
            saved.pause = .loginOptOut
            saved.resumePause = .connectivity
            var engine = MonitorEngine(state: saved)
            _ = engine.handle(.beginForce, now: now)
            switch transition {
            case "stop":
                _ = engine.handle(.stop, now: now)
                XCTAssertEqual(engine.state.pause, .stopped)
            case "start":
                _ = engine.handle(.start, now: now)
                XCTAssertNil(engine.state.pause)
            default:
                _ = engine.handle(.tick(.init(powerOwnershipLoss: UUID())), now: now)
                XCTAssertEqual(engine.state.pause, .ownership)
            }
            XCTAssertNil(engine.state.resumePause, transition)
            XCTAssertNil(engine.journalState.resumePause, transition)
        }
    }

    func testLegacyDefaultsAndPoliciesRoundTrip() throws {
        let settings = try JSONDecoder().decode(Settings.self, from: Data("{\"requirement\":99,\"agent\":false,\"internet\":false,\"every\":900,\"grace\":90001,\"dim\":true,\"inactivity\":47}".utf8))
        XCTAssertEqual(settings.requirement, .count(99)); XCTAssertFalse(settings.monitoring)
        XCTAssertEqual(settings.every, 900); XCTAssertEqual(settings.grace, 90001)
        XCTAssertTrue(settings.displayOn); XCTAssertEqual(settings.inactivity, 47)
        XCTAssertEqual(try JSONDecoder().decode(Settings.self, from: JSONEncoder().encode(settings)), settings)
    }
    func testLocalModelCanBeTheOnlyProtectionCondition() throws {
        var settings = Settings()
        settings.setProtectionCondition(\.agent, enabled: false)
        settings.setProtectionCondition(\.internet, enabled: false)
        XCTAssertThrowsError(try settings.validateProtectionSelection(edited: true))
        XCTAssertNoThrow(try settings.validateProtectionSelection(edited: false))
        settings.setProtectionCondition(\.localInference, enabled: true)
        try settings.validateProtectionSelection(edited: true)
        var engine = MonitorEngine(settings: settings)
        _ = engine.handle(.start, now: now)
        XCTAssertFalse(engine.holding)
        XCTAssertFalse(engine.verificationEligible)
        XCTAssertTrue(engine.inferenceEligible)
        XCTAssertEqual(GUIProtectionSummary(status: .init(engine: engine)).detail, "Waiting for local model activity.")

        let model = LocalModelObservation(id: "sample", residency: .loaded, activity: .generating,
                                          inferenceExpiresAt: now.addingTimeInterval(10))
        var sample = MachineSample(activity: .init(runtimes: [.init(runtime: .lmStudio, observedAt: now, models: [model])]))
        XCTAssertTrue(engine.handle(.tick(sample), now: now).contains(.acquireHold(settings)))
        XCTAssertTrue(engine.handle(.tick(sample), now: now.addingTimeInterval(10)).contains(.releaseHold))
        XCTAssertTrue(engine.inferenceEligible)
        sample.activity?.runtimes[0].observedAt = now.addingTimeInterval(12)
        sample.activity?.runtimes[0].models[0].inferenceExpiresAt = now.addingTimeInterval(22)
        XCTAssertTrue(engine.handle(.tick(sample), now: now.addingTimeInterval(12)).contains(.acquireHold(settings)))
        XCTAssertTrue(engine.handle(.stop, now: now.addingTimeInterval(13)).contains(.releaseHold))
        _ = engine.handle(.tick(sample), now: now.addingTimeInterval(14))
        XCTAssertFalse(engine.holding)

        settings.requirement = .none
        var legacy = MonitorEngine(settings: settings)
        XCTAssertTrue(legacy.handle(.start, now: now).contains(.acquireHold(settings)))
        settings.requirement = .all
        settings.setProtectionCondition(\.localInference, enabled: false)
        XCTAssertThrowsError(try settings.validateProtectionSelection(edited: true))
    }

    func testPendingAgentCheckIsVisibleWithoutReportingAnActiveAgent() {
        var settings = Settings()
        settings.internet = false
        var state = ControllerState()
        state.desiredEnabled = true
        state.pause = nil
        var engine = MonitorEngine(settings: settings, state: state, sample: .init(agentObservation: .checking))
        let pending = GUIProtectionSummary(status: .init(engine: engine))
        XCTAssertEqual(pending.label, "Checking…")
        XCTAssertFalse(pending.showsActiveAgent)
        _ = engine.handle(.beginForce, now: now)
        let forced = GUIProtectionSummary(status: .init(engine: engine))
        XCTAssertEqual(forced.label, "Force mode")
        XCTAssertFalse(forced.showsActiveAgent)
    }
    func testStrictSettingsAndExactSSID() throws {
        for json in ["{\"every\":true}", "{\"every\":0}", "{\"retries\":11}", "{\"hotspot_attempts\":0}", "{\"unknown\":1}", "{\"requirement\":0}"] {
            XCTAssertThrowsError(try JSONDecoder().decode(Settings.self, from: Data(json.utf8)), json)
        }
        try Settings.validateSSID("  "); try Settings.validateSSID("éphone ")
        var composed = Settings(); composed.hotspotSSID = "é"
        var decomposed = Settings(); decomposed.hotspotSSID = "e\u{301}"
        XCTAssertNotEqual(composed, decomposed)
        for ssid in ["", "phone\n", String(repeating: "é", count: 17)] { XCTAssertThrowsError(try Settings.validateSSID(ssid)) }
    }
    func testGroupedLegacyFlagsAndModeRetention() throws {
        var saved = Settings(); saved.requirement = .count(1); saved.dim = true; saved.displayOn = true
        let settings = try CLIOptions.applying(["-dML", "-mLI", "-AI", "-f", "-e60", "--grace=1000"], to: saved)
        XCTAssertTrue(settings.dim); XCTAssertFalse(settings.lock); XCTAssertFalse(settings.agent); XCTAssertFalse(settings.internet)
        XCTAssertEqual(settings.every, 60); XCTAssertEqual(settings.grace, 1000)
        XCTAssertEqual(settings.requirement, .count(1)); XCTAssertTrue(settings.forever)
    }
    func testStopWinsLateNetworkAndWake() {
        var engine = MonitorEngine(); _ = engine.handle(.start, now: now)
        let token = engine.verificationToken!
        let effects = engine.handle(.stop, now: now)
        XCTAssertTrue(effects.contains(.releaseHold)); XCTAssertFalse(engine.holding)
        _ = engine.handle(.internetResult(token, true), now: now)
        _ = engine.handle(.normalWake, now: now)
        _ = engine.handle(.pathChanged, now: now)
        XCTAssertFalse(engine.holding); XCTAssertFalse(engine.state.desiredEnabled); XCTAssertNil(engine.verificationToken)
    }
    func testMaintenanceSleepAndBatteryGuards() {
        var settings = Settings(); settings.forever = true; settings.batteryProtection = true
        var engine = MonitorEngine(settings: settings)
        _ = engine.handle(.start, now: now); XCTAssertTrue(engine.holding)
        _ = engine.handle(.tick(MachineSample(onBattery: true, batteryPercent: 19)), now: now)
        XCTAssertFalse(engine.holding); XCTAssertEqual(engine.state.pause, .battery)
        _ = engine.handle(.normalWake, now: now); XCTAssertFalse(engine.holding)
        _ = engine.handle(.tick(MachineSample(onBattery: false, batteryPercent: 5)), now: now)
        XCTAssertTrue(engine.holding)
        _ = engine.handle(.sleep, now: now); _ = engine.handle(.maintenanceWake, now: now)
        _ = engine.handle(.pathChanged, now: now.addingTimeInterval(300))
        XCTAssertFalse(engine.holding); XCTAssertNil(engine.verificationToken)
        _ = engine.handle(.normalWake, now: now.addingTimeInterval(301)); XCTAssertTrue(engine.holding)
    }
    func testBatteryCutoffRequestsSleepOnlyForAnActiveHoldAndKnownLowCharge() {
        var settings = Settings()
        settings.forever = true
        settings.batteryBelow = 10
        let low = MachineSample(onBattery: true, batteryPercent: 9)
        let sleepRelease = MonitorEffect.releaseHoldForBattery(cutoff: 10)
        var engine = MonitorEngine(settings: settings)

        XCTAssertFalse(engine.handle(.tick(low), now: now).contains(sleepRelease))
        _ = engine.handle(.start, now: now)
        XCTAssertFalse(engine.holding)
        _ = engine.handle(.tick(.init(onBattery: false, batteryPercent: 9)), now: now)
        XCTAssertTrue(engine.holding)
        _ = engine.handle(.tick(.init(onBattery: true, batteryPercent: 10)), now: now)
        XCTAssertTrue(engine.holding)
        XCTAssertTrue(engine.handle(.tick(low), now: now).contains(sleepRelease))
        XCTAssertFalse(engine.handle(.tick(low), now: now).contains(sleepRelease))
        _ = engine.handle(.sleep, now: now)
        XCTAssertFalse(engine.handle(.normalWake, now: now).contains(sleepRelease))

        _ = engine.handle(.tick(.init(onBattery: true, batteryPercent: 50)), now: now)
        let unknown = engine.handle(.tick(.init(onBattery: true)), now: now)
        XCTAssertTrue(unknown.contains(.releaseHold))
        XCTAssertFalse(unknown.contains(sleepRelease))

        settings.batteryProtection = false
        _ = engine.handle(.settings(settings), now: now)
        XCTAssertFalse(engine.handle(.tick(low), now: now).contains(sleepRelease))
        XCTAssertTrue(engine.holding)

        // Helper revocation can supply an immediate sample before a saved
        // opt-out or lower threshold is applied by the regular tick.
        for enabled in [true, false] {
            var saved = Settings()
            saved.forever = true
            var pending = MonitorEngine(settings: saved)
            _ = pending.handle(.start, now: now)
            saved.batteryProtection = enabled
            saved.batteryBelow = enabled ? 9 : 20
            _ = pending.handle(.settings(saved), now: now)
            let effects = pending.handle(.sample(low), now: now)
            XCTAssertEqual(effects.contains(.releaseHold), !enabled)
            XCTAssertEqual(effects.contains(.releaseHoldForBattery(cutoff: 20)), enabled)
            XCTAssertEqual(pending.enabledBatteryCutoff, enabled ? 9 : nil)
        }
    }
    func testFreshNormalWakeAndSingleVerificationCadence() {
        var engine = MonitorEngine(); _ = engine.handle(.start, now: now)
        let token = engine.verificationToken!
        _ = engine.handle(.pathChanged, now: now.addingTimeInterval(2)); XCTAssertEqual(engine.verificationToken, token)
        _ = engine.handle(.internetResult(token, true), now: now.addingTimeInterval(3))
        _ = engine.handle(.pathChanged, now: now.addingTimeInterval(4)); XCTAssertNil(engine.verificationToken)
        _ = engine.handle(.sleep, now: now.addingTimeInterval(5))
        _ = engine.handle(.normalWake, now: now.addingTimeInterval(6)); XCTAssertNotNil(engine.verificationToken)
    }
    func testLiveCheckIntervalReschedulesInternetWithoutOverlappingProbes() throws {
        var settings = Settings()
        settings.every = 60
        var engine = MonitorEngine(settings: settings)
        _ = engine.handle(.start, now: now)
        let first = try XCTUnwrap(engine.verificationToken)
        _ = engine.handle(.internetResult(first, true), now: now.addingTimeInterval(1))
        _ = engine.handle(.tick(MachineSample()), now: now.addingTimeInterval(30))
        XCTAssertNil(engine.verificationToken)
        settings.every = 5
        _ = engine.handle(.settings(settings), now: now.addingTimeInterval(31))
        _ = engine.handle(.tick(MachineSample()), now: now.addingTimeInterval(31))
        let second = try XCTUnwrap(engine.verificationToken)
        _ = engine.handle(.tick(MachineSample()), now: now.addingTimeInterval(37))
        XCTAssertEqual(engine.verificationToken, second)
        settings.internet = false
        _ = engine.handle(.settings(settings), now: now.addingTimeInterval(38))
        _ = engine.handle(.tick(MachineSample()), now: now.addingTimeInterval(38))
        _ = engine.handle(.internetResult(second, true), now: now.addingTimeInterval(39))
        XCTAssertNil(engine.verificationToken)
        XCTAssertEqual(engine.state.internet, .unknown)
    }

    func testSavingAnotherHotspotRetiresPreviousAttemptAndPreservesBudget() throws {
        var settings = Settings()
        settings.hotspot = true
        settings.hotspotAfter = 0
        settings.hotspotSSID = "é"
        var engine = MonitorEngine(settings: settings)
        _ = engine.handle(.start, now: now)
        let verify = try XCTUnwrap(engine.verificationToken)
        _ = engine.handle(.internetResult(verify, false), now: now)
        let oldJoin = try XCTUnwrap(engine.joinToken)
        settings.hotspotSSID = "e\u{301}"
        _ = engine.handle(.settings(settings), now: now)
        let applied = engine.handle(.tick(MachineSample()), now: now)
        XCTAssertTrue(applied.contains(.cancelOperations))
        _ = engine.handle(.hotspotResult(oldJoin, .missingCredential), now: now)
        XCTAssertNil(engine.state.outage?.repairRequired)
        let retry = engine.handle(.retryNow, now: now)
        let target = retry.compactMap { effect -> String? in
            if case let .joinHotspot(_, ssid, _) = effect { return ssid }
            return nil
        }.first
        XCTAssertEqual(try XCTUnwrap(target).utf8.map { $0 }, Array(settings.hotspotSSID.utf8))
        XCTAssertEqual(engine.state.outage?.consumed, 2)
        XCTAssertFalse(retry.contains(.promptHotspot))
    }

    func testCapturedOutageBudgetPersistsAndExhaustionStillVerifies() throws {
        var settings = Settings(); settings.agent = false; settings.hotspot = true; settings.hotspotSSID = " phone "; settings.hotspotAfter = 0; settings.hotspotAttempts = 1
        var engine = MonitorEngine(settings: settings)
        _ = engine.handle(.start, now: now)
        _ = engine.handle(.internetResult(engine.verificationToken!, false), now: now)
        let join = engine.joinToken!; XCTAssertEqual(engine.state.outage?.consumed, 1)
        _ = engine.handle(.hotspotResult(join, .associated), now: now.addingTimeInterval(1))
        XCTAssertNotEqual(engine.state.internet, .verified)
        settings.hotspotAttempts = 10
        _ = engine.handle(.settings(settings), now: now.addingTimeInterval(2))
        _ = engine.handle(.tick(MachineSample()), now: now.addingTimeInterval(3))
        XCTAssertEqual(engine.state.outage?.capturedLimit, 1)
        let state = try JSONDecoder().decode(ControllerState.self, from: JSONEncoder().encode(engine.state))
        var restored = MonitorEngine(settings: settings, state: state)
        _ = restored.handle(.tick(MachineSample()), now: now.addingTimeInterval(300))
        XCTAssertNil(restored.joinToken); XCTAssertNotNil(restored.verificationToken)
        _ = restored.handle(.retryNow, now: now.addingTimeInterval(301)); XCTAssertNil(restored.joinToken)
        _ = restored.handle(.tryAgain, now: now.addingTimeInterval(302))
        XCTAssertEqual(restored.state.outage?.capturedLimit, 10); XCTAssertEqual(restored.state.outage?.consumed, 1)
    }
    func testRepairAndPromptOncePerOutage() {
        var settings = Settings(); settings.hotspot = true; settings.hotspotSSID = "phone"; settings.hotspotAfter = 0
        var engine = MonitorEngine(settings: settings); _ = engine.handle(.start, now: now)
        let effects = engine.handle(.internetResult(engine.verificationToken!, false), now: now)
        XCTAssertEqual(effects.filter { $0 == .promptHotspot }.count, 1)
        _ = engine.handle(.hotspotResult(engine.joinToken!, .missingCredential), now: now)
        _ = engine.handle(.tick(MachineSample()), now: now.addingTimeInterval(60))
        XCTAssertNil(engine.joinToken) // Repair is never retried automatically.
        let retry = engine.handle(.retryNow, now: now.addingTimeInterval(61))
        XCTAssertNotNil(engine.joinToken); XCTAssertFalse(retry.contains(.promptHotspot))
        XCTAssertEqual(engine.state.outage?.consumed, 2); XCTAssertEqual(engine.state.outage?.capturedLimit, 3)
        _ = engine.handle(.retryNow, now: now.addingTimeInterval(62))
        XCTAssertEqual(engine.state.outage?.consumed, 2) // An active join cannot spend twice.
    }
    func testInactivityWaitsForNormalWakeWhileConnectivityCanResume() {
        var settings = Settings(); settings.grace = 0; settings.retries = 0; settings.agent = false
        var engine = MonitorEngine(settings: settings)
        _ = engine.handle(.sample(MachineSample(lidClosed: true)), now: now)
        _ = engine.handle(.start, now: now)
        _ = engine.handle(.tick(MachineSample(lidClosed: true)), now: now.addingTimeInterval(31))
        XCTAssertEqual(engine.state.pause, .connectivity)
        _ = engine.handle(.internetResult(engine.verificationToken!, true), now: now)
        XCTAssertTrue(engine.holding)
        settings.agent = true; settings.internet = false
        var idle = MonitorEngine(settings: settings)
        _ = idle.handle(.sample(MachineSample(lidClosed: true)), now: now)
        _ = idle.handle(.start, now: now)
        _ = idle.handle(.tick(MachineSample(lidClosed: true)), now: now.addingTimeInterval(31))
        XCTAssertEqual(idle.state.pause, .inactivity)
        _ = idle.handle(.pathChanged, now: now)
        XCTAssertNil(idle.verificationToken); XCTAssertFalse(idle.holding)
    }
    func testCrashAndBatteryCannotRearmInactivityPause() {
        var state = ControllerState(); state.desiredEnabled = true; state.pause = .inactivity; state.uncleanShutdown = true
        var settings = Settings(); settings.batteryProtection = true
        var engine = MonitorEngine(settings: settings, state: state)
        _ = engine.handle(.bootstrap(wasUnclean: true), now: now)
        XCTAssertEqual(engine.state.pause, .inactivity); XCTAssertFalse(engine.holding)
        _ = engine.handle(.tick(MachineSample(onBattery: true, batteryPercent: 10)), now: now)
        XCTAssertEqual(engine.state.pause, .battery)
        _ = engine.handle(.tick(MachineSample(onBattery: false)), now: now.addingTimeInterval(1))
        XCTAssertEqual(engine.state.pause, .inactivity); XCTAssertFalse(engine.holding)
        state.pause = nil; state.crashRestarts = 3
        var exhausted = MonitorEngine(settings: settings, state: state)
        _ = exhausted.handle(.bootstrap(wasUnclean: true), now: now)
        XCTAssertEqual(exhausted.state.pause, .crashLimit); XCTAssertNil(exhausted.verificationToken); XCTAssertFalse(exhausted.holding)
        _ = exhausted.handle(.normalWake, now: now)
        XCTAssertFalse(exhausted.holding)
    }
    func testSafetyPausesSurviveSleepMaintenanceRestartAndWake() {
        var settings = Settings()
        settings.localInference = true
        settings.hotspot = true
        settings.hotspotSSID = "Test Phone"
        settings.hotspotAfter = 0
        for reason in [PauseReason.ownership, .crashLimit, .loginOptOut, .stopped] {
            for restart in [false, true] {
                settings.launchAtLogin = !restart
                var saved = ControllerState()
                saved.desiredEnabled = reason != .stopped
                saved.pause = reason
                saved.outage = OutageLedger(now: now, settings: settings)
                var engine = MonitorEngine(settings: settings, state: saved)
                for event in [MonitorEvent.sleep, .maintenanceWake, .pathChanged, .normalWake, .tick(.init())] {
                    _ = engine.handle(event, now: now)
                    XCTAssertEqual(engine.journalState.pause, reason)
                    XCTAssertFalse(engine.holding)
                    XCTAssertNil(engine.verificationToken)
                    XCTAssertNil(engine.joinToken)
                    XCTAssertFalse(engine.inferenceEligible)
                    XCTAssertEqual(engine.state.outage?.consumed, 0)
                    if restart, case .maintenanceWake = event {
                        engine = MonitorEngine(settings: settings, state: engine.journalState)
                        _ = engine.handle(.bootstrap(wasUnclean: false), now: now)
                        XCTAssertEqual(engine.journalState.pause, reason)
                    }
                }
                _ = engine.handle(.start, now: now)
                XCTAssertTrue(engine.holding)
                XCTAssertNotNil(engine.verificationToken)
            }
        }
    }
    func testReplacementReconcilesMissedWakeOnlyWithAffirmativeDisplayEvidence() {
        var settings = Settings()
        settings.forever = true
        var awake = MachineSample()
        awake.displayAwake = true
        var dark = MachineSample()
        dark.displayAwake = false
        for reason in [PauseReason.asleep, .maintenanceWake] {
            var saved = ControllerState()
            saved.desiredEnabled = true
            saved.pause = reason
            var replacement = MonitorEngine(settings: settings, state: saved, sample: awake)
            _ = replacement.handle(.bootstrap(wasUnclean: true), now: now)
            XCTAssertTrue(replacement.holding)
            XCTAssertNil(replacement.state.pause)

            var waiting = MonitorEngine(settings: settings, state: saved, sample: dark)
            for event in [MonitorEvent.bootstrap(wasUnclean: true), .start, .tick(.init()), .tick(dark)] {
                _ = waiting.handle(event, now: now)
                XCTAssertFalse(waiting.holding)
                XCTAssertEqual(waiting.journalState.pause, reason)
                XCTAssertNil(waiting.verificationToken)
            }
            _ = waiting.handle(.tick(awake), now: now)
            XCTAssertTrue(waiting.holding)
            _ = waiting.handle(.sleep, now: now)
            _ = waiting.handle(.maintenanceWake, now: now)
            _ = waiting.handle(.tick(awake), now: now)
            XCTAssertFalse(waiting.holding, "a live sleep must wait for normal wake")
            _ = waiting.handle(.stop, now: now)
            var restarted = MonitorEngine(settings: settings, state: waiting.journalState, sample: awake)
            _ = restarted.handle(.bootstrap(wasUnclean: false), now: now)
            XCTAssertEqual(restarted.state.pause, .stopped)
            XCTAssertFalse(restarted.holding)
        }
    }

    func testDesktopInstallRestoresEnabledIntentIndependentlyOfLoginPreference() {
        var settings = Settings(); settings.launchAtLogin = false; settings.forever = true
        var enabled = ControllerState(); enabled.desiredEnabled = true; enabled.pause = nil
        var resumed = MonitorEngine(settings: settings, state: enabled)
        _ = resumed.handle(.bootstrap(wasUnclean: false, afterDesktopInstall: true), now: now)
        XCTAssertTrue(resumed.holding)
        XCTAssertTrue(resumed.state.desiredEnabled)

        var login = MonitorEngine(settings: settings, state: enabled)
        _ = login.handle(.bootstrap(wasUnclean: false), now: now)
        XCTAssertFalse(login.holding)
        XCTAssertEqual(login.state.pause, .loginOptOut)
    }
    func testDesktopInstallRespectsStoppedIntentAndSafetyPauses() {
        var settings = Settings(); settings.launchAtLogin = false; settings.forever = true
        settings.batteryProtection = true
        let afterInstall = MonitorEvent.bootstrap(wasUnclean: false, afterDesktopInstall: true)
        var stopped = MonitorEngine(settings: settings)
        _ = stopped.handle(afterInstall, now: now)
        XCTAssertFalse(stopped.holding)
        XCTAssertFalse(stopped.state.desiredEnabled)
        XCTAssertEqual(stopped.state.pause, .stopped)

        var enabled = ControllerState(); enabled.desiredEnabled = true; enabled.pause = nil
        var battery = MonitorEngine(settings: settings, state: enabled, sample: MachineSample(onBattery: true, batteryPercent: 5))
        _ = battery.handle(afterInstall, now: now)
        XCTAssertFalse(battery.holding)
        XCTAssertEqual(battery.state.pause, .battery)
        XCTAssertTrue(battery.state.desiredEnabled)
    }
    func testConditionCadenceAndBackoffDeadlines() {
        var settings = Settings(); settings.internet = false; settings.grace = 0; settings.retries = 3
        var engine = MonitorEngine(settings: settings, sample: MachineSample(lidClosed: true))
        _ = engine.handle(.start, now: now)
        _ = engine.handle(.tick(MachineSample(lidClosed: true)), now: now.addingTimeInterval(1))
        XCTAssertEqual(engine.state.agentSamples, 1)
        _ = engine.handle(.tick(MachineSample(lidClosed: true)), now: now.addingTimeInterval(31))
        XCTAssertEqual(engine.state.nextConditionRetryAt, now.addingTimeInterval(61))
        _ = engine.handle(.tick(MachineSample(lidClosed: true)), now: now.addingTimeInterval(61))
        XCTAssertEqual(engine.state.conditionRetries, 1)
        XCTAssertEqual(engine.state.nextConditionRetryAt, now.addingTimeInterval(121))
        _ = engine.handle(.tick(MachineSample(lidClosed: true)), now: now.addingTimeInterval(121))
        XCTAssertEqual(engine.state.nextConditionRetryAt, now.addingTimeInterval(241))
        _ = engine.handle(.tick(MachineSample(lidClosed: true)), now: now.addingTimeInterval(241))
        XCTAssertEqual(engine.state.pause, .inactivity); XCTAssertFalse(engine.holding)
    }
    func testAutomaticHoldReleasesAfterBothChecksFailWithEitherLidPosition() {
        var settings = Settings(); settings.requirement = .count(1)
        for lidClosed in [false, true] {
            let idle = MachineSample(lidClosed: lidClosed)
            var engine = MonitorEngine(settings: settings, sample: MachineSample(agentActive: true, lidClosed: lidClosed))
            _ = engine.handle(.start, now: now)
            _ = engine.handle(.internetResult(engine.verificationToken!, true), now: now)
            _ = engine.handle(.tick(idle), now: now.addingTimeInterval(30))
            _ = engine.handle(.internetResult(engine.verificationToken!, false), now: now.addingTimeInterval(31))
            _ = engine.handle(.tick(idle), now: now.addingTimeInterval(930))
            XCTAssertTrue(engine.holding)
            _ = engine.handle(.tick(idle), now: now.addingTimeInterval(960))
            XCTAssertEqual(engine.state.nextConditionRetryAt, now.addingTimeInterval(990))
            _ = engine.handle(.tick(idle), now: now.addingTimeInterval(990))
            _ = engine.handle(.tick(idle), now: now.addingTimeInterval(1050))
            XCTAssertTrue(engine.holding)
            let effects = engine.handle(.tick(idle), now: now.addingTimeInterval(1170))
            XCTAssertTrue(effects.contains(.releaseHold))
            XCTAssertFalse(engine.holding)
            XCTAssertTrue(engine.state.desiredEnabled)
            XCTAssertEqual(engine.state.pause, .connectivity)
            XCTAssertTrue(engine.verificationEligible)
        }
    }
    func testOpeningLidDuringRetriesDoesNotExtendTheHold() {
        var settings = Settings(); settings.internet = false; settings.grace = 0; settings.retries = 1
        let closed = MachineSample(lidClosed: true)
        var engine = MonitorEngine(settings: settings, sample: closed)
        _ = engine.handle(.start, now: now)
        _ = engine.handle(.tick(closed), now: now.addingTimeInterval(30))
        let retryDeadline = now.addingTimeInterval(60)
        XCTAssertEqual(engine.state.nextConditionRetryAt, retryDeadline)
        _ = engine.handle(.tick(MachineSample()), now: now.addingTimeInterval(31))
        XCTAssertEqual(engine.state.nextConditionRetryAt, retryDeadline)
        XCTAssertTrue(engine.holding)
        let effects = engine.handle(.tick(MachineSample()), now: retryDeadline)
        XCTAssertTrue(effects.contains(.releaseHold))
        XCTAssertFalse(engine.holding)
        XCTAssertEqual(engine.state.pause, .inactivity)
    }
    func testDisabledNetworkPoliciesNeverProbeJoinOrSpendOnExplicitRetry() {
        var base = Settings(); base.hotspot = true; base.hotspotSSID = "phone"; base.hotspotAfter = 0
        var policies: [Settings] = []
        var forever = base; forever.forever = true; policies.append(forever)
        var noInternet = base; noInternet.internet = false; policies.append(noInternet)
        var none = base; none.requirement = .none; policies.append(none)
        var noChecks = base; noChecks.agent = false; noChecks.internet = false; policies.append(noChecks)
        for settings in policies {
            var state = ControllerState(); state.desiredEnabled = true; state.pause = nil
            state.outage = OutageLedger(now: now, settings: settings)
            var engine = MonitorEngine(settings: settings, state: state)
            let events: [MonitorEvent] = [.bootstrap(wasUnclean: false), .normalWake, .pathChanged, .retryNow, .tryAgain, .tick(MachineSample())]
            for event in events {
                let effects = engine.handle(event, now: now.addingTimeInterval(100))
                XCTAssertFalse(effects.contains { effect in
                    switch effect { case .verifyInternet, .joinHotspot, .promptHotspot: return true; default: return false }
                })
                XCTAssertNil(engine.verificationToken); XCTAssertNil(engine.joinToken)
            }
            XCTAssertEqual(engine.state.outage?.consumed, 0)
        }
    }
    func testDisablingInternetAtLoopBoundaryCancelsProbeJoinAndLateResults() {
        var settings = Settings(); settings.hotspot = true; settings.hotspotSSID = "phone"; settings.hotspotAfter = 0
        var engine = MonitorEngine(settings: settings)
        _ = engine.handle(.start, now: now)
        _ = engine.handle(.internetResult(engine.verificationToken!, false), now: now)
        let join = engine.joinToken!
        _ = engine.handle(.tick(MachineSample()), now: now.addingTimeInterval(30))
        let probe = engine.verificationToken!
        settings.internet = false
        _ = engine.handle(.settings(settings), now: now.addingTimeInterval(31))
        let effects = engine.handle(.tick(MachineSample()), now: now.addingTimeInterval(31))
        XCTAssertTrue(effects.contains(.cancelOperations))
        XCTAssertNil(engine.joinToken); XCTAssertNil(engine.verificationToken)
        _ = engine.handle(.internetResult(probe, true), now: now.addingTimeInterval(32))
        _ = engine.handle(.hotspotResult(join, .associated), now: now.addingTimeInterval(32))
        XCTAssertEqual(engine.state.internet, .unknown)
        XCTAssertEqual(engine.state.outage?.consumed, 1)
        XCTAssertFalse(engine.verificationEligible)
    }
    func testRetainedOutageCannotHoldAgentOnlyRunPastInactivity() {
        var settings = Settings(); settings.internet = false; settings.hotspot = true; settings.hotspotSSID = "phone"; settings.grace = 0; settings.retries = 0
        var state = ControllerState(); state.desiredEnabled = true; state.pause = nil
        state.outage = OutageLedger(now: now, settings: settings)
        state.lastAgentActiveAt = now.addingTimeInterval(-100); state.agentSamples = 2
        var engine = MonitorEngine(settings: settings, state: state)
        _ = engine.handle(.tick(MachineSample(lidClosed: true)), now: now)
        XCTAssertEqual(engine.state.pause, .inactivity); XCTAssertFalse(engine.holding)
        XCTAssertEqual(engine.state.outage?.capturedLimit, 3); XCTAssertEqual(engine.state.outage?.consumed, 0)
        XCTAssertNil(engine.verificationToken); XCTAssertNil(engine.joinToken)
    }
    func testDisablingInternetPolicyClearsOnlyObsoleteConnectivityPause() {
        var policies: [Settings] = []
        var noInternet = Settings(); noInternet.internet = false; policies.append(noInternet)
        var forever = Settings(); forever.forever = true; policies.append(forever)
        var none = Settings(); none.requirement = .none; policies.append(none)
        var noChecks = Settings(); noChecks.agent = false; noChecks.internet = false; policies.append(noChecks)
        for changed in policies {
            var state = ControllerState(); state.desiredEnabled = true; state.pause = .connectivity
            var engine = MonitorEngine(state: state)
            _ = engine.handle(.settings(changed), now: now)
            _ = engine.handle(.tick(MachineSample(agentActive: true, lidClosed: true)), now: now)
            XCTAssertNil(engine.state.pause); XCTAssertTrue(engine.holding)
            XCTAssertNil(engine.verificationToken); XCTAssertNil(engine.joinToken)
        }
        // Unrelated edits do not bypass verification for the still-selected condition.
        var state = ControllerState(); state.desiredEnabled = true; state.pause = .connectivity
        var engine = MonitorEngine(state: state)
        var changed = Settings(); changed.displayOn = true
        _ = engine.handle(.settings(changed), now: now)
        _ = engine.handle(.tick(MachineSample(agentActive: true)), now: now)
        XCTAssertEqual(engine.state.pause, .connectivity); XCTAssertFalse(engine.holding)
    }
    func testPolicyChangeCannotResumeStopSafetyOrInactivityPauses() {
        let reasons: [PauseReason] = [.stopped, .battery, .inactivity, .asleep, .maintenanceWake, .setup, .ownership, .crashLimit, .loginOptOut]
        for reason in reasons {
            var settings = Settings(); settings.batteryProtection = true
            var state = ControllerState(); state.desiredEnabled = reason != .stopped; state.pause = reason
            if reason == .battery || reason == .setup { state.resumePause = .inactivity }
            var engine = MonitorEngine(settings: settings, state: state)
            settings.forever = true
            _ = engine.handle(.settings(settings), now: now)
            let sample = MachineSample(onBattery: reason == .battery, batteryPercent: reason == .battery ? 10 : 80, agentActive: true, setupReady: reason != .setup)
            let effects = engine.handle(.tick(sample), now: now)
            XCTAssertEqual(engine.state.pause, reason); XCTAssertFalse(engine.holding)
            XCTAssertFalse(effects.contains { if case .acquireHold = $0 { return true }; return false })
            if reason == .battery || reason == .setup { XCTAssertEqual(engine.state.resumePause, .inactivity) }
        }
    }
    func testPolicyChangeDropsSuspendedConnectivityCauseWithoutClearingBattery() {
        var settings = Settings(); settings.batteryProtection = true
        var state = ControllerState(); state.desiredEnabled = true; state.pause = .battery; state.resumePause = .connectivity
        var engine = MonitorEngine(settings: settings, state: state, sample: MachineSample(onBattery: true, batteryPercent: 10))
        settings.forever = true
        _ = engine.handle(.settings(settings), now: now)
        _ = engine.handle(.tick(MachineSample(onBattery: true, batteryPercent: 10)), now: now)
        XCTAssertEqual(engine.state.pause, .battery); XCTAssertNil(engine.state.resumePause); XCTAssertFalse(engine.holding)
        _ = engine.handle(.tick(MachineSample(onBattery: false, batteryPercent: 10)), now: now.addingTimeInterval(1))
        XCTAssertNil(engine.state.pause); XCTAssertTrue(engine.holding)
    }
    func testStatusJSONUsesVersionedEnvelopeForAvailableAndUnavailableStates() throws {
        let failure = ControllerResponse(error: "Nightr status unavailable: private controller socket is unavailable or unsafe")
        let failureData = try JSONEncoder().encode(failure)
        let failureJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: failureData) as? [String: Any])
        XCTAssertEqual(failureJSON["version"] as? Int, 1)
        XCTAssertNil(failureJSON["status"])
        XCTAssertNotNil(failureJSON["error"] as? String)
        XCTAssertNil(failureJSON["running"]); XCTAssertNil(failureJSON["protocol_version"])
        let decoded = try JSONDecoder().decode(ControllerResponse.self, from: failureData)
        XCTAssertNil(decoded.status); XCTAssertEqual(decoded.error, failure.error)
        let off = ControllerResponse(status: ControllerStatus(engine: MonitorEngine()))
        let offJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(off)) as? [String: Any])
        XCTAssertEqual(offJSON["version"] as? Int, 1)
        let status = try XCTUnwrap(offJSON["status"] as? [String: Any])
        XCTAssertEqual(status["holding"] as? Bool, false)
        XCTAssertNil(offJSON["holding"]); XCTAssertNil(offJSON["error"])
    }
    func testBundleVersionReadsBoundedRegularMetadataAndExactVersion() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("nightr-version-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let plist = directory.appendingPathComponent("Info.plist")
        for version in ["0.1.777", "0.1.999999999999999999999999999999"] {
            try PropertyListSerialization.data(fromPropertyList: ["CFBundleShortVersionString": version], format: .xml, options: 0).write(to: plist)
            XCTAssertEqual(AppBundleVersion.read(infoPlist: plist), version)
        }
        let link = directory.appendingPathComponent("linked.plist")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: plist)
        XCTAssertNil(AppBundleVersion.read(infoPlist: link))
        let invalidValues: [Any] = ["0.1", "0.1.7\n", "future", true]
        for invalid in invalidValues {
            try PropertyListSerialization.data(fromPropertyList: ["CFBundleShortVersionString": invalid], format: .binary, options: 0).write(to: plist)
            XCTAssertNil(AppBundleVersion.read(infoPlist: plist))
        }
        try Data(repeating: 32, count: AppBundleVersion.maximumInfoBytes + 1).write(to: plist)
        XCTAssertNil(AppBundleVersion.read(infoPlist: plist))
        try Data("not a plist".utf8).write(to: plist)
        XCTAssertNil(AppBundleVersion.read(infoPlist: plist))
        XCTAssertNil(AppBundleVersion.read(infoPlist: directory.appendingPathComponent("missing")))
    }
    func testFrameLimitsAndProtocolRoundTrip() throws {
        for length in [0, 65_537, UInt32.max] {
            var size = UInt32(length).bigEndian
            XCTAssertThrowsError(try FrameCodec.payloadLength(withUnsafeBytes(of: &size) { Data($0) }))
        }
        let request = ControllerRequest(command: .stop)
        let frame = try FrameCodec.encode(request)
        XCTAssertEqual(try FrameCodec.payloadLength(frame.prefix(4)), frame.count - 4)
        let decoded = try JSONDecoder().decode(ControllerRequest.self, from: frame.dropFirst(4))
        XCTAssertEqual(decoded.command, .stop); XCTAssertEqual(decoded.version, 1)
    }
    func testPrivateLifetimeLockAndUnsafePaths() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("nightr-core-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        var owner: RuntimeOwnership? = try RuntimeOwnership(directory: directory)
        XCTAssertThrowsError(try RuntimeOwnership(directory: directory))
        owner = nil
        _ = owner
        let successor = try RuntimeOwnership(directory: directory)
        withExtendedLifetime(successor) {}
        let unsafe = directory.appendingPathComponent("unsafe")
        try FileManager.default.createDirectory(at: unsafe, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o755])
        XCTAssertThrowsError(try RuntimeOwnership(directory: unsafe))
    }
    func testOptimisticConfigSavePreservesOnConflict() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("nightr-config-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = SettingsStore(url: directory.appendingPathComponent("config.json"))
        try store.save(Settings(), expected: nil)
        var changed = Settings(); changed.grace = 40
        XCTAssertThrowsError(try store.save(changed, expected: nil))
        XCTAssertEqual(try store.load().grace, 900)
    }

    func testCLIWriterCannotCommitInsideLinkedDesktopReplacement() throws {
        let fm = FileManager.default
        let directory = fm.temporaryDirectory.appendingPathComponent("nightr-writers-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: directory) }
        let target = directory.appendingPathComponent("linked/defaults.json")
        let link = directory.appendingPathComponent("config.json")
        try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: target)
        try fm.createSymbolicLink(at: link, withDestinationURL: target)
        let store = SettingsStore(url: link)
        // Pause the real desktop writer between its last comparison and rename.
        // A competing CLI process must see the same lock through the symlink.
        let script = """
        import pathlib,runpy,sys
        config=runpy.run_path("libexec/nosleep_config.py")
        path=pathlib.Path(sys.argv[1])
        values,before=config["read"](path)
        values["battery_below"]=12
        try:
            config["write"](path,before,values)
        except ValueError as error:
            if "save is in progress" not in str(error): raise
            sys.exit(2)
        """
        func edit() throws -> Int32 {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            process.arguments = ["python3", "-I", "-c", script, link.path]
            process.environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("COV_CORE_") }
            process.environment?["HOME"] = directory.path
            process.environment?["XDG_CONFIG_HOME"] = directory.path
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus
        }
        var desktop = Settings()
        desktop.batteryBelow = 30
        try store.save(desktop, expected: Data(contentsOf: link)) { draft, destination in
            XCTAssertEqual(try edit(), 2)
            XCTAssertEqual(try store.load().batteryBelow, 20)
            guard rename(draft.path, destination.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
        }
        XCTAssertEqual(try store.load().batteryBelow, 30)
        XCTAssertEqual(try edit(), 0)
        XCTAssertEqual(try store.load().batteryBelow, 12)
        XCTAssertEqual(try store.desktopPolicy()?.cutoff, 30)
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: link.path), target.path)
    }

    func testUnsafeSettingsReceiptIdentifiesRecoveryWithoutExposingPrivatePath() throws {
        let fm = FileManager.default
        let directory = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: directory) }
        let store = SettingsStore(url: directory.appendingPathComponent("private-fixture.json"))
        let first = try store.commit(Settings(), expected: nil)
        let receipt = directory.appendingPathComponent(".private-fixture.json.nightr-battery")
        let before = try Data(contentsOf: receipt)
        let source = try store.loadForStart().configSource
        try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: receipt.path)
        func check(_ error: Error) {
            let text = error.localizedDescription
            XCTAssertTrue(text.contains(".nightr-battery"))
            XCTAssertTrue(text.contains("0600"))
            XCTAssertFalse(text.contains("private-fixture"))
            XCTAssertFalse(text.contains(directory.lastPathComponent))
        }
        XCTAssertThrowsError(try store.loadForRun()) { check($0) }
        XCTAssertThrowsError(try store.loadForRun(configSource: source)) { check($0) }
        XCTAssertThrowsError(try store.commit(Settings(), expected: first.bytes)) { check($0) }
        XCTAssertEqual(try Data(contentsOf: store.url), first.bytes)
        XCTAssertEqual(try Data(contentsOf: receipt), before)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: receipt.path)
        XCTAssertEqual(try store.loadForRun(configSource: source).desktopID, first.id)
        XCTAssertNotEqual(try store.commit(Settings(), expected: first.bytes).id, first.id)
    }

    func testDesktopPolicyCommitsWithLinkedConfigAndSurvivesNextRunEdits() throws {
        let fm = FileManager.default
        let directory = fm.temporaryDirectory.appendingPathComponent("nightr-config-\(UUID().uuidString)")
        let target = directory.appendingPathComponent("linked/defaults.json")
        let link = directory.appendingPathComponent("config.json")
        try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: directory) }
        let initial = Data("{}".utf8)
        try initial.write(to: target)
        try fm.setAttributes([.posixPermissions: 0o640], ofItemAtPath: target.path)
        try fm.createSymbolicLink(at: link, withDestinationURL: target)
        let store = SettingsStore(url: link)
        XCTAssertNil(try store.desktopPolicy())
        let first = try store.save(Settings(), expected: initial)
        let active = try XCTUnwrap(store.desktopPolicy())
        XCTAssertEqual(active.cutoff, 20)
        var edit = Settings()
        edit.batteryProtection = false
        // Neither a conflict nor a failed target rename publishes opt-out.
        XCTAssertThrowsError(try store.save(edit, expected: initial))
        XCTAssertThrowsError(try store.save(edit, expected: first) { _, _ in
            XCTAssertEqual(try store.desktopPolicy(), active)
            throw CocoaError(.fileWriteUnknown)
        })
        XCTAssertEqual(try store.desktopPolicy(), active)
        XCTAssertEqual(try Data(contentsOf: target), first)

        var defaults = Settings()
        defaults.batteryBelow = 10
        let nextRun = try JSONEncoder().encode(defaults)
        try store.save(edit, expected: first) { temporary, destination in
            XCTAssertEqual(try store.desktopPolicy(), active)
            guard rename(temporary.path, destination.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
            let committed = try XCTUnwrap(store.desktopPolicy())
            XCTAssertNotEqual(committed.id, active.id)
            XCTAssertNil(committed.cutoff)
            XCTAssertEqual(try store.load(), edit)
            XCTAssertEqual(try fm.attributesOfItem(atPath: target.path)[.posixPermissions] as? Int, 0o640)
            // A CLI replacement before the app finishes its Save must not
            // hide the committed opt-out from a retiring controller.
            try nextRun.write(to: target, options: .atomic)
            XCTAssertEqual(try store.desktopPolicy(), committed)
        }
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: link.path), target.path)
        let latest = try XCTUnwrap(store.desktopPolicy())
        XCTAssertNil(latest.cutoff)
        let loaded = try store.loadForRun()
        XCTAssertEqual(loaded.settings, defaults)
        XCTAssertEqual(loaded.desktopID, latest.id)
    }
}

private actor MockControllerPlatform: ControllerPlatform {
    var acquired = 0
    var released = 0
    func acquireProtection(settings: Settings) async throws { acquired += 1 }
    func releaseProtection() async { released += 1 }
    func verifyInternet(timeout: TimeInterval) async -> Bool { false }
    func joinHotspot(ssid: String, timeout: TimeInterval) async -> JoinResult { .failed }
    func sample() async -> MachineSample { MachineSample() }
}

final class ControllerIntegrationTests: XCTestCase {
    func testPublishedOwnerRejectsGuardedWireRequestsAndAcceptsStatusAndStop() async throws {
        let runtime = URL(fileURLWithPath: "/tmp/nw-" + UUID().uuidString.prefix(8))
        try FileManager.default.createDirectory(at: runtime, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: runtime) }
        let endpoint = runtime.appendingPathComponent("controller.sock").path
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: Array(endpoint.utf8) + [0]) }
        #if canImport(Darwin)
        let listener = socket(AF_UNIX, SOCK_STREAM, 0)
        #else
        let listener = socket(AF_UNIX, Int32(SOCK_STREAM.rawValue), 0)
        #endif
        guard listener >= 0 else { throw IPCError.invalid("test socket failed") }
        defer { close(listener) }
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                #if canImport(Darwin)
                Darwin.bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                #else
                Glibc.bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                #endif
            }
        }
        guard bound == 0, chmod(endpoint, 0o600) == 0, listen(listener, 1) == 0 else {
            throw IPCError.invalid("test listener failed")
        }

        let client = ControllerClient(runtimeDirectory: runtime)
        let intent = ControllerStartIntent(lastStop: UUID().uuidString)
        let start = ControllerRequest(command: .start, startIntent: intent, runOptions: [], configSource: Data([1]))
        let settings = ControllerRequest(command: .applySettings, settings: Settings())
        var taggedSettings = settings
        taggedSettings.desktopSaveID = UUID()
        var status = ControllerRequest(command: .status)
        status.confirmManagedResume = false
        status.claimDesktopHandoff = true
        var managed = status
        managed.confirmManagedResume = true
        var setup = ControllerRequest(command: .prepareUpdate)
        setup.onlyIfStopped = true
        let expected: [(ControllerRequest, Int)] = [
            (.init(command: .status), 1), (start, 2), (.init(command: .beginForce, startIntent: intent), 2),
            (settings, 1), (taggedSettings, 2), (status, 1), (managed, 2), (.init(command: .stop), 1),
            (.init(command: .prepareUpdate), 1), (setup, 2),
        ]
        for (request, version) in expected {
            let pending = Task.detached { try client.request(request) }
            let received = try answerAsPublishedController(listener)
            let response = try await pending.value
            XCTAssertEqual(received.command, request.command)
            XCTAssertEqual(received.version, version, request.command.rawValue)
            XCTAssertEqual(response.version, 1)
            if version == 2 {
                XCTAssertNil(response.status)
                XCTAssertTrue(response.error?.contains("Quit the older Nightr instance") == true)
            } else {
                XCTAssertNil(response.error)
                XCTAssertNotNil(response.status)
            }
        }
    }

    private struct PublishedRequest: Decodable {
        let version: Int
        let command: ControllerCommand
    }

    // Match the 0.1.5 envelope: ignore unknown keys and reject versions other
    // than 1 before deciding what the command should do.
    private func answerAsPublishedController(_ listener: Int32) throws -> PublishedRequest {
        var ready = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
        guard poll(&ready, 1, 5_000) == 1 else { throw IPCError.invalid("no test connection") }
        let fd = accept(listener, nil, nil)
        guard fd >= 0 else { throw IPCError.invalid("test accept failed") }
        defer { close(fd) }
        var timeout = timeval(tv_sec: 2, tv_usec: 0)
        guard setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size)) == 0 else {
            throw IPCError.invalid("test receive timeout could not be set")
        }
        func read(_ count: Int) throws -> Data {
            var data = Data(count: count)
            let n = data.withUnsafeMutableBytes { recv(fd, $0.baseAddress, count, Int32(MSG_WAITALL)) }
            guard n == count else { throw IPCError.invalid("incomplete test frame") }
            return data
        }
        let count = try FrameCodec.payloadLength(read(4))
        let request = try JSONDecoder().decode(PublishedRequest.self, from: read(count))
        let response = request.version == 1
            ? ControllerResponse(status: .init(engine: MonitorEngine()))
            : ControllerResponse(error: "incompatible controller protocol; update Nightr")
        let frame = try FrameCodec.encode(response)
        let sent = frame.withUnsafeBytes { send(fd, $0.baseAddress, frame.count, Int32(MSG_NOSIGNAL)) }
        XCTAssertEqual(sent, frame.count)
        return request
    }

    func testOnlyManagedStatusWaitsForHelperReply() async throws {
        let runtime = URL(fileURLWithPath: "/tmp/nw-" + UUID().uuidString.prefix(8))
        try FileManager.default.createDirectory(at: runtime, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: runtime) }
        let socket = try ControllerSocket(directory: runtime) { request, _ in
            XCTAssertEqual(request.version, 1, "the socket should unwrap the guarded request")
            // Outlast the ordinary server's five-second command budget too,
            // so extending only the client timeout cannot pass this test.
            try? await Task.sleep(for: .milliseconds(5_300))
            return .init(status: .init(engine: MonitorEngine()))
        }
        defer { socket.stop() }
        let client = ControllerClient(runtimeDirectory: runtime)
        var managed = ControllerRequest(command: .status)
        managed.confirmManagedResume = true
        let pending = Task.detached { [managed] in try client.request(managed) }

        let before = ContinuousClock.now
        XCTAssertThrowsError(try client.request(.init(command: .status))) { error in
            XCTAssertEqual(error.localizedDescription, "controller frame deadline exceeded")
        }
        XCTAssertLessThan(before.duration(to: .now), .seconds(4))
        let response = try await pending.value
        XCTAssertNil(response.error)
        XCTAssertNotNil(response.status)
        XCTAssertEqual(response.version, 1)
    }

    func testSharedSocketStopAndOfflineStopAreDurable() async throws {
        let directory = URL(fileURLWithPath: "/tmp/nc-" + UUID().uuidString.prefix(8))
        defer { try? FileManager.default.removeItem(at: directory) }
        let config = directory.appendingPathComponent("config.json")
        let runtime = directory.appendingPathComponent("run")
        let service = try ControllerService(platform: MockControllerPlatform(), settingsStore: SettingsStore(url: config), runtimeDirectory: runtime)
        try await service.start()
        let client = ControllerClient(runtimeDirectory: runtime)
        let started = try await Task.detached { try client.request(.init(command: .start, startIntent: client.startIntent())) }.value
        XCTAssertTrue(started.status?.state.desiredEnabled == true)
        let stopped = try await Task.detached { try client.request(.init(command: .stop)) }.value
        XCTAssertFalse(stopped.status!.state.desiredEnabled)
        await service.shutdown(preserveIntent: true)
        XCTAssertFalse(try StateJournal.load(directory: runtime).desiredEnabled)
        try OfflineController.stop(runtimeDirectory: runtime)
        XCTAssertEqual(try StateJournal.load(directory: runtime).pause, .stopped)
    }
    func testMalformedAndSymlinkStateFailClosed() throws {
        let directory = URL(fileURLWithPath: "/tmp/nc-" + UUID().uuidString.prefix(8))
        defer { try? FileManager.default.removeItem(at: directory) }
        let owner = try RuntimeOwnership(directory: directory)
        try withExtendedLifetime(owner) {
            let target = directory.appendingPathComponent("target")
            try Data("private".utf8).write(to: target)
            try FileManager.default.createSymbolicLink(at: directory.appendingPathComponent("state.json"), withDestinationURL: target)
            XCTAssertThrowsError(try StateJournal.load(directory: directory))
            XCTAssertEqual(try String(contentsOf: target), "private")
        }
    }
}

private enum SyntheticReleaseFailure: String, LocalizedError {
    case failed = "Power helper restore failed"
    case timedOut = "Power helper timed out"

    var errorDescription: String? { rawValue }
}

private actor DelayedProtection: ControllerPlatform {
    var events: [String] = []
    var gate: CheckedContinuation<Void, Never>?
    var waiting: [CheckedContinuation<Void, Never>] = []
    var shouldDelay = true
    private var shouldDelaySample = false
    private var sampleGate: CheckedContinuation<Void, Never>?
    private var releaseGate: CheckedContinuation<Void, Never>?
    private var shouldDelayRelease: Bool
    private var nextReleaseError: SyntheticReleaseFailure?
    private var cancellationGate: CheckedContinuation<Void, Never>?
    private var shouldDelayCancellation = false
    private var rejectAcquire = false
    private var verificationGate: CheckedContinuation<Bool, Never>?
    private var delayVerification = false
    private(set) var verifications = 0
    private(set) var cancellations = 0
    private var machineSample = MachineSample()
    private let recordLocalActions: Bool
    private var recoveryError: SyntheticReleaseFailure?
    var releaseBlocked: Bool { releaseGate != nil }
    var cancellationBlocked: Bool { cancellationGate != nil }
    var sampleBlocked: Bool { sampleGate != nil }
    init(delayRelease: Bool = false, releaseError: SyntheticReleaseFailure? = nil,
         recordLocalActions: Bool = false, recoveryError: SyntheticReleaseFailure? = nil) {
        shouldDelayRelease = delayRelease
        nextReleaseError = releaseError
        self.recordLocalActions = recordLocalActions
        self.recoveryError = recoveryError
    }
    func acquireProtection(settings: Settings) async throws {
        try await acquireProtection(settings: settings, authorization: ProtectionAuthorization())
    }
    func acquireProtection(settings: Settings, authorization: ProtectionAuthorization) async throws {
        events.append("acquire")
        if shouldDelay {
            shouldDelay = false
            await withCheckedContinuation { continuation in
                gate = continuation
                waiting.forEach { $0.resume() }; waiting.removeAll()
            }
        }
        if rejectAcquire {
            rejectAcquire = false
            throw IPCError.invalid("synthetic acquisition failure")
        }
        events.append("acquired")
        if recordLocalActions {
            try await authorization.checkBeforeLocalEffects()
            events.append("local display and lock actions")
        }
    }
    func waitForAcquire() async { if gate != nil { return }; await withCheckedContinuation { waiting.append($0) } }
    func completeAcquire() { shouldDelay = false; gate?.resume(); gate = nil }
    func delayNextAcquire() { shouldDelay = true }
    func failNextAcquire() { rejectAcquire = true }
    func releaseProtection() async throws {
        events.append("release")
        if shouldDelayRelease {
            shouldDelayRelease = false
            await withCheckedContinuation { releaseGate = $0 }
        }
        if let failure = nextReleaseError {
            nextReleaseError = nil
            throw failure
        }
    }
    func completeRelease() { shouldDelayRelease = false; releaseGate?.resume(); releaseGate = nil }
    func confirmPreviousPowerRestoration() async throws {
        events.append("confirm previous restoration")
        if let recoveryError { throw recoveryError }
    }
    func restoreHelper() { recoveryError = nil; machineSample.setupReady = true }
    func delayNextCancellation() { shouldDelayCancellation = true }
    func completeCancellation() {
        shouldDelayCancellation = false
        cancellationGate?.resume()
        cancellationGate = nil
    }
    func cancelOperations() async {
        cancellations += 1
        guard shouldDelayCancellation else { return }
        shouldDelayCancellation = false
        await withCheckedContinuation { cancellationGate = $0 }
    }
    func requestBatterySleep(cutoff: @Sendable () async -> Int?) async {
        guard let threshold = await cutoff(), !Task.isCancelled else { return }
        events.append("sleep below \(threshold)")
    }
    func delayNextVerification() { delayVerification = true }
    func finishVerification() {
        delayVerification = false
        verificationGate?.resume(returning: true)
        verificationGate = nil
    }
    func verifyInternet(timeout: TimeInterval) async -> Bool {
        verifications += 1
        guard delayVerification else { return false }
        return await withCheckedContinuation { verificationGate = $0 }
    }
    func joinHotspot(ssid: String, timeout: TimeInterval) async -> JoinResult { .failed }
    func setSample(_ sample: MachineSample) { machineSample = sample }
    func managedHelperReady() async -> Bool { machineSample.setupReady }
    func delayNextSample() { shouldDelaySample = true }
    func completeSample() { shouldDelaySample = false; sampleGate?.resume(); sampleGate = nil }
    func sample() async -> MachineSample {
        if shouldDelaySample {
            shouldDelaySample = false
            await withCheckedContinuation { sampleGate = $0 }
        }
        return machineSample
    }
}
final class ProtectionInterleavingTests: XCTestCase {
    func testOwnershipFailureCleanupCannotCancelFreshStartVerification() async throws {
        let directory = URL(fileURLWithPath: "/tmp/np-" + UUID().uuidString.prefix(8))
        let client = ControllerClient(runtimeDirectory: directory.appendingPathComponent("run"))
        let platform = DelayedProtection()
        let store = SettingsStore(url: directory.appendingPathComponent("config.json"))
        try store.save(Settings(), expected: nil)
        let service = try ControllerService(platform: platform, settingsStore: store, runtimeDirectory: client.runtimeDirectory)
        addTeardownBlock {
            await platform.completeAcquire()
            await platform.completeCancellation()
            await platform.finishVerification()
            await service.shutdown()
            try FileManager.default.removeItem(at: directory)
        }
        try await service.start()
        await platform.failNextAcquire()
        XCTAssertNil(try client.request(.init(command: .beginForce, startIntent: client.startIntent())).error)
        try await waitFor("Force acquisition") { await platform.gate != nil }
        let before = await platform.cancellations
        await platform.delayNextCancellation()
        await platform.completeAcquire()
        try await waitFor("ownership failure cleanup") { await platform.cancellationBlocked }
        let failed = await service.status()
        XCTAssertEqual(failed.state.pause, .ownership)
        await platform.delayNextVerification()
        let fresh = try client.request(.init(command: .start, startIntent: client.startIntent()))
        XCTAssertNil(fresh.error)
        XCTAssertEqual(fresh.status?.state.internet, .checking)
        let premature = await platform.verifications
        XCTAssertEqual(premature, 0)
        await platform.completeCancellation()
        try await waitFor("new acquired hold") { await service.status().holding }
        try await waitFor("verification for the new Start") { await platform.verifications == 1 }
        await platform.finishVerification()
        try await waitFor("committed verification") { await service.status().state.internet == .verified }
        let after = await platform.cancellations
        XCTAssertEqual(after, before + 1, "a superseded event must not retire new operations")
        let recovered = try XCTUnwrap(client.request(.init(command: .status)).status)
        XCTAssertTrue(recovered.state.lastInternetVerified)
        XCTAssertTrue(recovered.holding)
        XCTAssertEqual(GUIProtectionSummary(status: recovered).internet, "Verified")
        await platform.delayNextVerification()
        await service.send(.normalWake)
        try await waitFor("subsequent verification") { await platform.verifications == 2 }
        await platform.finishVerification()
        try await waitFor("committed recheck") { await service.status().state.internet == .verified }
    }

    func testBatterySleepFollowsRelease() async {
        let platform = DelayedProtection()
        let executor = ProtectionExecutor(platform: platform) { _, _, _ in }
        await executor.submit(nil, epoch: 1, sleepCutoff: { 10 })
        await executor.flush()
        let events = await platform.events
        XCTAssertEqual(events, ["release", "sleep below 10"])
    }
    func testStopDuringBatteryReleaseCancelsSleep() async throws {
        let directory = URL(fileURLWithPath: "/tmp/nc-" + UUID().uuidString.prefix(8))
        defer { try? FileManager.default.removeItem(at: directory) }
        let platform = DelayedProtection(delayRelease: true)
        let service = try ControllerService(platform: platform, settingsStore: SettingsStore(url: directory.appendingPathComponent("config.json")), runtimeDirectory: directory.appendingPathComponent("run"))
        try await service.start()
        await service.send(.beginForce)
        await platform.waitForAcquire()
        await platform.completeAcquire()
        for _ in 0..<100 {
            if await service.status().holding { break }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        let holding = await service.status().holding
        XCTAssertTrue(holding)

        let low = MachineSample(onBattery: true, batteryPercent: 1)
        await platform.setSample(low)
        await service.send(.tick(low))
        try await waitFor("battery release to block") { await platform.releaseBlocked }
        await service.send(.stop)
        await platform.completeRelease()
        try await waitFor("the stopped hold's restoration report") {
            await service.status().state.powerRestorationPending == false
        }
        await service.shutdown(preserveIntent: true)
        let events = await platform.events
        XCTAssertEqual(events, ["acquire", "acquired", "release"])
    }
    func testStopDuringAcquireReleasesAfterCompletion() async {
        let platform = DelayedProtection()
        let executor = ProtectionExecutor(platform: platform) { _, _, _ in }
        await executor.submit(Settings(), epoch: 1)
        await platform.waitForAcquire()
        await executor.submit(nil, epoch: 2)
        await platform.completeAcquire()
        await executor.flush()
        let events = await platform.events
        XCTAssertEqual(events, ["acquire", "acquired", "release"])
    }
    func testSupersededLeaseReplyCannotApplyLocalActions() async {
        for retire in [false, true] {
            let platform = DelayedProtection(recordLocalActions: true)
            let executor = ProtectionExecutor(platform: platform) { _, _, _ in }
            await executor.submit(Settings(), epoch: 1)
            await platform.waitForAcquire()
            if retire { await executor.retire(epoch: 2) }
            else { await executor.submit(nil, epoch: 2) }
            await platform.completeAcquire()

            let failure = await executor.flush()
            let events = await platform.events
            XCTAssertNil(failure)
            XCTAssertEqual(events, ["acquire", "acquired", "release"])
        }
    }
    func testRetiringDuringLeaseUpdateDoesNotApplyNewLocalActions() async {
        let platform = DelayedProtection(recordLocalActions: true)
        let executor = ProtectionExecutor(platform: platform) { _, _, _ in }
        await executor.submit(Settings(), epoch: 1)
        await platform.waitForAcquire()
        await platform.completeAcquire()
        await executor.flush()
        await platform.delayNextAcquire()

        var revised = Settings()
        revised.lock.toggle()
        await executor.submit(revised, epoch: 2)
        await platform.waitForAcquire()
        await executor.retire(epoch: 3)
        await platform.completeAcquire()

        let failure = await executor.flush()
        let events = await platform.events
        XCTAssertNil(failure)
        XCTAssertEqual(events, ["acquire", "acquired", "local display and lock actions", "acquire", "acquired", "release"])
    }
    func testStopThenNewStartNeverRunsStaleRelease() async {
        let platform = DelayedProtection()
        let executor = ProtectionExecutor(platform: platform) { _, _, _ in }
        await executor.submit(Settings(), epoch: 1)
        await platform.waitForAcquire()
        await executor.submit(nil, epoch: 2)
        var newer = Settings(); newer.batteryBelow = 30
        await executor.submit(newer, epoch: 3)
        await platform.completeAcquire()
        await executor.flush()
        let events = await platform.events
        XCTAssertEqual(events, ["acquire", "acquired", "acquire", "acquired"])
        await executor.submit(nil, epoch: 4); await executor.flush()
    }
    func testStopThenNewStartReleasesPartialLeaseBeforeRearming() async {
        let platform = DelayedProtection(recordLocalActions: true)
        let executor = ProtectionExecutor(platform: platform) { _, _, _ in }
        await executor.submit(Settings(), epoch: 1)
        await platform.waitForAcquire()
        await executor.submit(nil, epoch: 2)
        await executor.submit(Settings(), epoch: 3)
        await platform.completeAcquire()
        let failure = await executor.flush()
        XCTAssertNil(failure)
        // Unlike a fully installed hold, the cancelled token has no local
        // assertions or renewal task. It must be released before the new hold.
        let events = await platform.events
        XCTAssertEqual(events, ["acquire", "acquired", "release", "acquire", "acquired", "local display and lock actions"])
        await executor.submit(nil, epoch: 4); await executor.flush()
    }
}

extension ProtectionInterleavingTests {
    func testPreparePreservesBatterySleepDuringBlockedRelease() async throws {
        try await checkPrepareDuringBatteryRelease()
    }

    func testStopDuringPrepareCancelsBatterySleep() async throws {
        try await checkPrepareDuringBatteryRelease(stopDuringPrepare: true)
    }

    func testFreshPowerDuringPrepareCancelsBatterySleep() async throws {
        try await checkPrepareDuringBatteryRelease(freshPowerDuringPrepare: true)
    }

    func testSavedOptOutDuringPrepareCancelsBatterySleep() async throws {
        for notify in [true, false] {
            try await checkPrepareDuringBatteryRelease(saveOptOut: true, notifyController: notify)
        }
    }

    private func checkPrepareDuringBatteryRelease(
        stopDuringPrepare: Bool = false,
        freshPowerDuringPrepare: Bool = false,
        saveOptOut: Bool = false,
        notifyController: Bool = false
    ) async throws {
        let platform = DelayedProtection(delayRelease: true)
        let (service, runtime) = try await startHolding(platform)
        let low = MachineSample(onBattery: true, batteryPercent: 1)
        await platform.setSample(low)
        await service.send(.tick(low))
        try await waitFor("battery release to block") { await platform.releaseBlocked }

        let prepare = Task { await service.request(.init(command: .prepareUpdate)) }
        try await waitFor("prepare to begin draining") { !(await service.isRunning()) }
        XCTAssertTrue(try StateJournal.load(directory: runtime).uncleanShutdown)
        XCTAssertThrowsError(try OfflineController.assertQuiescent(runtimeDirectory: runtime)) {
            XCTAssertTrue($0 is RuntimeOwnershipBusyError)
        }
        if stopDuringPrepare {
            let stop = await service.request(.init(command: .stop))
            XCTAssertNil(stop.error)
            let saved = try StateJournal.load(directory: runtime)
            XCTAssertFalse(saved.desiredEnabled)
            XCTAssertTrue(saved.uncleanShutdown)
        }
        if freshPowerDuringPrepare {
            let externalPower = MachineSample(onBattery: false, batteryPercent: 1)
            await platform.setSample(externalPower)
            await service.send(.sample(externalPower))
        }
        if saveOptOut {
            // Settings commits before notifying the controller. The save
            // must be honored even when IPC is rejected or has not arrived.
            let store = SettingsStore(url: runtime.deletingLastPathComponent().appendingPathComponent("config.json"))
            var settings = try store.load()
            settings.batteryProtection = false
            let commit = try store.commit(settings, expected: Data(contentsOf: store.url))
            if notifyController {
                let client = ControllerClient(runtimeDirectory: runtime)
                _ = try client.request(commit.request)
            }
        }
        let blocked = await platform.releaseBlocked
        XCTAssertTrue(blocked)
        await platform.completeRelease()

        let reply = await prepare.value
        XCTAssertNil(reply.error)
        XCTAssertFalse(try StateJournal.load(directory: runtime).uncleanShutdown)
        let events = await platform.events
        let sleep = stopDuringPrepare || freshPowerDuringPrepare || saveOptOut ? [] : ["sleep below 20"]
        XCTAssertEqual(events, ["acquire", "acquired", "release"] + sleep)
    }

    func testPreparePreservesBatterySleepBeforeReleaseIsSubmitted() async throws {
        try await checkPrepareDuringCutoffCancellation()
    }

    func testStopDuringPrepareBeforeBatteryReleaseIsSubmitted() async throws {
        try await checkPrepareDuringCutoffCancellation(stopDuringPrepare: true)
    }

    private func checkPrepareDuringCutoffCancellation(stopDuringPrepare: Bool = false) async throws {
        let platform = DelayedProtection()
        let (service, runtime) = try await startHolding(platform)
        await platform.delayNextCancellation()
        let low = MachineSample(onBattery: true, batteryPercent: 1)
        await platform.setSample(low)
        let cutoff = Task { await service.send(.tick(low)) }
        try await waitFor("battery effect to block during cancellation") { await platform.cancellationBlocked }
        let before = await platform.events
        XCTAssertEqual(before, ["acquire", "acquired"])

        let prepare = Task { await service.request(.init(command: .prepareUpdate)) }
        try await waitFor("prepare to begin draining") { !(await service.isRunning()) }
        if stopDuringPrepare {
            let stop = await service.request(.init(command: .stop))
            XCTAssertNil(stop.error)
            XCTAssertFalse(try StateJournal.load(directory: runtime).desiredEnabled)
        }
        await platform.completeCancellation()

        _ = await cutoff.value
        let reply = await prepare.value
        XCTAssertNil(reply.error)
        let events = await platform.events
        let sleep = stopDuringPrepare ? [] : ["sleep below 20"]
        XCTAssertEqual(events, ["acquire", "acquired", "release"] + sleep)
    }

    func testPrepareFailsWhenPowerRestorationFails() async throws {
        let platform = DelayedProtection(releaseError: .failed)
        let (service, runtime) = try await startHolding(platform)
        let client = ControllerClient(runtimeDirectory: runtime)
        let reply = try await Task.detached { try client.request(.init(command: .prepareUpdate)) }.value

        XCTAssertEqual(reply.error, "Unable to confirm power restoration: Power helper restore failed")
        XCTAssertEqual(reply.status?.holding, false)
        XCTAssertTrue(try StateJournal.load(directory: runtime).uncleanShutdown)
        XCTAssertThrowsError(try OfflineController.assertQuiescent(runtimeDirectory: runtime)) {
            XCTAssertEqual($0.localizedDescription, "controller did not record a clean shutdown")
        }
        try await waitFor("prepare reply to finish") { await service.hasFinishedShutdown() }
    }

    func testTimedOutBatteryReleaseDuringPrepareCannotSleepOrRecoverLostReply() async throws {
        let platform = DelayedProtection(delayRelease: true, releaseError: .timedOut)
        let (service, runtime) = try await startHolding(platform)
        let low = MachineSample(onBattery: true, batteryPercent: 1)
        await platform.setSample(low)
        await service.send(.tick(low))
        try await waitFor("battery release to block") { await platform.releaseBlocked }
        let client = ControllerClient(runtimeDirectory: runtime)
        let prepare = Task.detached { try client.request(.init(command: .prepareUpdate)) }
        try await waitFor("prepare to begin draining") { !(await service.isRunning()) }
        await platform.completeRelease()

        // Model a lost reply: the updater only has the ownership lock and journal.
        _ = try? await prepare.value
        do {
            try await OfflineController.confirmUpdateShutdown(runtimeDirectory: runtime)
            XCTFail("recovery accepted a timed-out power release")
        } catch {
            XCTAssertEqual(error.localizedDescription, "controller did not record a clean shutdown")
        }
        XCTAssertTrue(try StateJournal.load(directory: runtime).uncleanShutdown)
        let events = await platform.events
        XCTAssertEqual(events, ["acquire", "acquired", "release"])
    }

    func testPrepareRetainsAnEarlierPowerRestorationFailure() async throws {
        let platform = DelayedProtection(releaseError: .failed)
        let (service, runtime) = try await startHolding(platform)
        await service.send(.sleep)
        try await waitFor("release failure to be reported") { await service.status().state.pause == .ownership }
        // The next successful status sample cannot vouch for a failed live
        // release. Only an inherited restoration check can be retried here.
        await service.send(.tick(.init(setupReady: false)))
        await service.send(.tick(.init(setupReady: true)))

        let reply = await service.request(.init(command: .prepareUpdate))
        XCTAssertEqual(reply.error, "Unable to confirm power restoration: Power helper restore failed")
        XCTAssertTrue(try StateJournal.load(directory: runtime).uncleanShutdown)
        let events = await platform.events
        XCTAssertEqual(events, ["acquire", "acquired", "release"])
    }

    func testFailedRestorationRemainsDirtyAfterOfflineStopAndRestart() async throws {
        let original = DelayedProtection(releaseError: .timedOut)
        let (service, runtime) = try await startHolding(original)
        let first = await service.request(.init(command: .prepareUpdate))
        XCTAssertNotNil(first.error)
        try OfflineController.stop(runtimeDirectory: runtime)

        let store = SettingsStore(url: runtime.deletingLastPathComponent().appendingPathComponent("config.json"))
        for error in [SyntheticReleaseFailure.timedOut, .failed] {
            let platform = DelayedProtection(recoveryError: error)
            let replacement = try ControllerService(platform: platform, settingsStore: store, runtimeDirectory: runtime)
            try await replacement.start()
            let prepared = await replacement.request(.init(command: .prepareUpdate))
            XCTAssertNotNil(prepared.error)
            let saved = try StateJournal.load(directory: runtime)
            XCTAssertTrue(saved.uncleanShutdown)
            XCTAssertFalse(saved.desiredEnabled)
            XCTAssertEqual(saved.pause, .stopped)
            let events = await platform.events
            XCTAssertTrue(events.contains("confirm previous restoration"))
            XCTAssertFalse(events.contains("acquire"))
        }

        let platform = DelayedProtection()
        let recovered = try ControllerService(platform: platform, settingsStore: store, runtimeDirectory: runtime)
        try await recovered.start()
        let prepared = await recovered.request(.init(command: .prepareUpdate))
        XCTAssertNil(prepared.error)
        let saved = try StateJournal.load(directory: runtime)
        XCTAssertFalse(saved.uncleanShutdown)
        XCTAssertFalse(saved.desiredEnabled)
        XCTAssertEqual(saved.pause, .stopped)
        let events = await platform.events
        XCTAssertTrue(events.contains("confirm previous restoration"))
        XCTAssertFalse(events.contains("acquire"))
    }

    func testACReacquisitionRetainsRestorationEvidenceAfterControllerLoss() async throws {
        for releasing in [false, true] {
            let platform = DelayedProtection(delayRelease: releasing)
            let (service, runtime) = try await startHolding(platform)
            let low = MachineSample(onBattery: true, batteryPercent: 9)
            await platform.setSample(low)
            await service.send(.tick(low))
            if releasing {
                try await waitFor("pending cutoff release") { await platform.releaseBlocked }
            } else {
                try await waitFor("completed cutoff release") { await service.status().state.powerRestorationPending == false }
            }

            // Changing a forever-mode policy cancels network operations on the
            // AC tick. Let cleanup run while the new acquisition is suspended.
            var settings = await service.status().settings
            settings.lock.toggle()
            await service.send(.settings(settings))
            await platform.delayNextCancellation()
            await platform.delayNextAcquire()
            let ac = MachineSample(onBattery: false, batteryPercent: 9)
            await platform.setSample(ac)
            let recovering = Task { await service.send(.tick(ac)) }
            try await waitFor("AC cancellation barrier") { await platform.cancellationBlocked }
            await platform.completeRelease()
            await platform.completeCancellation()
            _ = await recovering.value
            try await waitFor("reacquisition to begin") { await platform.gate != nil }
            let pending = try await service.persistedStateForTest(directory: runtime)
            await platform.completeAcquire()
            try await waitFor("confirmed AC hold") { await service.status().holding }

            let interrupted = runtime.deletingLastPathComponent().appendingPathComponent("interrupted")
            try FileManager.default.createDirectory(at: interrupted, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            try await service.snapshotRuntimeForTest(from: runtime, to: interrupted)
            let active = try StateJournal.loadIfPresent(directory: interrupted)
            let marked = FileManager.default.fileExists(atPath: interrupted.appendingPathComponent("power.pending").path)
            let releases = await platform.events.filter { $0 == "release" }
            await service.shutdown()
            try OfflineController.stop(runtimeDirectory: interrupted)
            let store = SettingsStore(url: runtime.deletingLastPathComponent().appendingPathComponent("config.json"))
            let next = DelayedProtection(recoveryError: .timedOut)
            let replacement = try ControllerService(platform: next, settingsStore: store, runtimeDirectory: interrupted)
            try await replacement.start()
            let reply = await replacement.request(.init(command: .prepareUpdate))
            XCTAssertNotNil(reply.error, "an interrupted AC hold requires affirmative recovery")
            let events = await next.events
            XCTAssertTrue(events.contains("confirm previous restoration"))
            XCTAssertTrue(pending.requiresPowerRestoration)
            XCTAssertEqual(active?.powerRestorationPending, true)
            XCTAssertTrue(marked, "the new hold must already be recoverable before offline Stop")
            XCTAssertEqual(releases.count, 1, "AC must not repeat the battery release")
            XCTAssertThrowsError(try OfflineController.assertQuiescent(runtimeDirectory: interrupted))
        }
    }

    func testLegacyOfflineStopCannotEraseFailedReleaseEvidence() async throws {
        let (service, runtime) = try await startHolding(DelayedProtection(releaseError: .failed))
        let failed = await service.request(.init(command: .prepareUpdate))
        XCTAssertNotNil(failed.error)
        // The published offline writer sets uncleanShutdown=false and drops
        // every field not present in its older ControllerState schema.
        try StateJournal.save(ControllerState(), directory: runtime)
        XCTAssertThrowsError(try OfflineController.assertQuiescent(runtimeDirectory: runtime))
        let store = SettingsStore(url: runtime.deletingLastPathComponent().appendingPathComponent("config.json"))
        for error in [SyntheticReleaseFailure.timedOut, nil] {
            let replacement = DelayedProtection(recoveryError: error)
            let controller = try ControllerService(platform: replacement, settingsStore: store, runtimeDirectory: runtime)
            try await controller.start()
            let reply = await controller.request(.init(command: .prepareUpdate))
            XCTAssertEqual(reply.error == nil, error == nil)
            let events = await replacement.events
            XCTAssertTrue(events.contains("confirm previous restoration"))
            XCTAssertFalse(events.contains("acquire"))
        }
        try OfflineController.assertQuiescent(runtimeDirectory: runtime, requireJournal: true)
    }

    func testLegacyFirstOfflineStopRequiresRestorationBeforeCleanHandoff() async throws {
        for rewrite in [false, true] {
            let directory = URL(fileURLWithPath: "/tmp/np-" + UUID().uuidString.prefix(8))
            let runtime = directory.appendingPathComponent("run")
            let store = SettingsStore(url: directory.appendingPathComponent("config.json"))
            try FileManager.default.createDirectory(at: runtime, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            addTeardownBlock { try FileManager.default.removeItem(at: directory) }
            // Published offline Stop writes this same state after a clean
            // shutdown or an interrupted lease, without any candidate marker.
            try StateJournal.save(ControllerState(), directory: runtime)
            if rewrite { try OfflineController.stop(runtimeDirectory: runtime) }
            XCTAssertThrowsError(try OfflineController.assertQuiescent(runtimeDirectory: runtime))
            XCTAssertThrowsError(try OfflineController.assertQuiescent(runtimeDirectory: runtime, requireJournal: true))
            for error in [SyntheticReleaseFailure.timedOut, nil] {
                let platform = DelayedProtection(recoveryError: error)
                let service = try ControllerService(platform: platform, settingsStore: store, runtimeDirectory: runtime)
                try await service.start()
                let prepared = await service.request(.init(command: .prepareUpdate))
                XCTAssertEqual(prepared.error == nil, error == nil)
                XCTAssertEqual(prepared.status?.state.desiredEnabled, false)
                let events = await platform.events
                XCTAssertTrue(events.contains("confirm previous restoration"))
                XCTAssertFalse(events.contains("acquire"))
                if error != nil { XCTAssertThrowsError(try OfflineController.assertQuiescent(runtimeDirectory: runtime)) }
            }
            try OfflineController.assertQuiescent(runtimeDirectory: runtime, requireJournal: true)
        }
    }

    func testManagedReopenCannotReportReadyWhenLegacyStopRecoveryFails() async throws {
        let directory = URL(fileURLWithPath: "/tmp/np-" + UUID().uuidString.prefix(8))
        let runtime = directory.appendingPathComponent("run")
        try FileManager.default.createDirectory(at: runtime, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let store = SettingsStore(url: directory.appendingPathComponent("config.json"))
        let platform = DelayedProtection(recoveryError: .timedOut)
        let service = try ControllerService(platform: platform, settingsStore: store, runtimeDirectory: runtime)
        addTeardownBlock { await service.shutdown(); try FileManager.default.removeItem(at: directory) }
        try StateJournal.save(ControllerState(), directory: runtime)
        do {
            try await ControllerStartup.ensure(afterUpdate: true, runtimeDirectory: runtime) { _ in
                try await service.start(afterUpdate: true)
            }
            XCTFail("a failed legacy restoration check must not report readiness")
        } catch SyntheticReleaseFailure.timedOut {}
        let events = await platform.events
        XCTAssertEqual(events, ["confirm previous restoration"])
        let stopped = try StateJournal.load(directory: runtime)
        XCTAssertFalse(stopped.desiredEnabled)
        XCTAssertTrue(stopped.requiresPowerRestoration)
        XCTAssertThrowsError(try OfflineController.assertQuiescent(runtimeDirectory: runtime))
    }

    func testManagedHelperRefusalInvalidatesConsumedStartForCurrentAndLegacyJournals() async throws {
        for legacy in [false, true] {
            let (original, runtime) = try await startHolding(DelayedProtection())
            let client = ControllerClient(runtimeDirectory: runtime)
            let store = SettingsStore(url: runtime.deletingLastPathComponent().appendingPathComponent("config.json"))
            let reset = UUID()
            await original.send(.sample(.init(powerOwnershipLoss: reset)))
            let consumed = try client.startIntent()
            XCTAssertEqual(consumed.lastPowerOwnershipLoss, reset)
            XCTAssertNil(try client.request(.init(command: .start, startIntent: consumed)).error)
            try await waitFor("acknowledged hold") { await original.status().holding }
            let prepared = await original.request(.init(command: .prepareUpdate))
            XCTAssertNil(prepared.error)
            var clean = try StateJournal.loadForUpdate(directory: runtime, requireJournal: true)
            XCTAssertEqual(clean.powerRestorationPending, false)
            XCTAssertNil(clean.powerOwnershipResetRequired)
            if legacy {
                clean.powerRestorationPending = nil
                try StateJournal.save(clean, directory: runtime)
            }

            let unavailable = DelayedProtection(recoveryError: legacy ? .timedOut : nil)
            await unavailable.setSample(.init(setupReady: false))
            await unavailable.completeAcquire()
            let replacement = try ControllerService(platform: unavailable, settingsStore: store, runtimeDirectory: runtime)
            let approved = DelayedProtection(recoveryError: legacy ? .timedOut : nil)
            await approved.setSample(.init(setupReady: false, powerOwnershipLoss: reset))
            await approved.completeAcquire()
            let visible = try ControllerService(platform: approved, settingsStore: store, runtimeDirectory: runtime)
            addTeardownBlock { await replacement.shutdown(); await visible.shutdown() }
            var opened = 0
            do {
                try await ControllerStartup.ensure(afterUpdate: true, runtimeDirectory: runtime, recoverDesktop: {
                    opened += 1
                    try await visible.start()
                }) { _ in
                    try await replacement.start(afterUpdate: true)
                }
                XCTFail("finish-update reported ready with an unavailable helper (legacy: \(legacy))")
                return
            } catch {}
            XCTAssertEqual(opened, 1)
            if legacy {
                try await waitFor("initial legacy restoration refusal") { await visible.status().message != nil }
            }
            for approvedHelper in [false, true] {
                if approvedHelper {
                    await approved.restoreHelper()
                    await visible.send(.tick(await approved.sample()))
                }
                do {
                    try await ControllerStartup.ensure(afterUpdate: true, runtimeDirectory: runtime) { _ in
                        XCTFail("a duplicate finish-update must not launch another owner")
                    }
                    XCTFail("a duplicate finish-update acknowledged Start (helper approved: \(approvedHelper))")
                } catch {
                    XCTAssertTrue(error.localizedDescription.contains("choose Start"))
                }
            }
            try await waitFor("helper approval without a new hold") { await !visible.status().state.requiresPowerRestoration }
            let paused = await visible.status()
            XCTAssertTrue(paused.state.desiredEnabled)
            XCTAssertEqual(paused.state.pause, .ownership)
            XCTAssertEqual(paused.state.powerOwnershipResetRequired, true)
            XCTAssertEqual(paused.state.lastPowerOwnershipLoss, reset, "preserve the helper-issued reset")
            XCTAssertFalse(paused.holding)
            let fresh = try client.startIntent()
            XCTAssertNotEqual(fresh, consumed)
            for command in [ControllerCommand.start, .beginForce] {
                XCTAssertNotNil(try client.request(.init(command: command, startIntent: consumed)).error)
            }
            XCTAssertNotNil(try client.request(.init(command: .beginForce, startIntent: fresh)).error)
            let before = await approved.events
            XCTAssertFalse(before.contains("acquire"))
            XCTAssertEqual(try client.startIntent(), fresh)
            XCTAssertNil(try client.request(.init(command: .start, startIntent: fresh)).error)
            try await waitFor("newly authorized hold") { await visible.status().holding }
            try await ControllerStartup.ensure(afterUpdate: true, runtimeDirectory: runtime) { _ in
                XCTFail("a recovered owner must not be replaced")
            }
            XCTAssertNil(try client.request(.init(command: .beginForce, startIntent: client.startIntent())).error)
        }
    }

    func testManagedFinishChecksInitialReadyAndWaitedStatus() async throws {
        for alreadyListening in [false, true] {
            let runtime = URL(fileURLWithPath: "/tmp/np-" + UUID().uuidString.prefix(8))
            try FileManager.default.createDirectory(at: runtime, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            addTeardownBlock { try FileManager.default.removeItem(at: runtime) }
            var saved = ControllerState()
            saved.desiredEnabled = true
            saved.pause = .setup
            saved.powerRestorationPending = false
            try StateJournal.save(saved, directory: runtime)
            let platform = DelayedProtection()
            await platform.setSample(.init(setupReady: false))
            let service = try ControllerService(platform: platform, settingsStore: SettingsStore(url: runtime.appendingPathComponent("config.json")),
                                                runtimeDirectory: runtime)
            addTeardownBlock { await service.shutdown() }
            if alreadyListening { try await service.start() }
            do {
                try await ControllerStartup.ensure(afterUpdate: true, runtimeDirectory: runtime,
                                                   pause: { XCTFail("an unready helper cannot confirm managed resume") }) { _ in
                    XCTAssertFalse(alreadyListening, "a live owner must not be replaced")
                    // Model an ordinary owner winning the race after launch.
                    try await service.start()
                }
                XCTFail("a successful status reply concealed a failed managed resume")
            } catch {}
            try await ControllerStartup.ensure(afterUpdate: false, runtimeDirectory: runtime) { _ in
                XCTFail("the ordinary endpoint should remain usable")
            }
            let status = await service.status()
            XCTAssertFalse(status.holding)
        }
    }

    func testStopDuringUnavailableManagedSampleLeavesCleanOffIntent() async throws {
        let (original, runtime) = try await startHolding(DelayedProtection())
        let prepared = await original.request(.init(command: .prepareUpdate))
        XCTAssertNil(prepared.error)
        let platform = DelayedProtection(recoveryError: .timedOut)
        await platform.setSample(.init(setupReady: false))
        await platform.delayNextSample()
        let store = SettingsStore(url: runtime.deletingLastPathComponent().appendingPathComponent("config.json"))
        let replacement = try ControllerService(platform: platform, settingsStore: store, runtimeDirectory: runtime)
        let startup = Task { try await replacement.start(afterUpdate: true) }
        addTeardownBlock {
            await platform.completeSample()
            _ = await startup.result
            await replacement.shutdown()
        }
        try await waitFor("managed helper sample to block") { await platform.sampleBlocked }
        let stopped = try await StopRecovery.stop(runtimeDirectory: runtime)
        let stopID = try XCTUnwrap(stopped?.state.lastStopID)
        await platform.completeSample()
        try await startup.value

        let status = await replacement.status()
        XCTAssertFalse(status.state.desiredEnabled)
        XCTAssertFalse(status.holding)
        XCTAssertNil(status.state.powerOwnershipResetRequired)
        let events = await platform.events
        XCTAssertTrue(events.isEmpty)
        let preparedOff = await replacement.request(.init(command: .prepareUpdate))
        XCTAssertNil(preparedOff.error)
        let cleanOff = try StateJournal.loadForUpdate(directory: runtime, requireJournal: true)
        XCTAssertEqual(cleanOff.lastStopID, stopID)
        XCTAssertEqual(cleanOff.pause, .stopped)
    }

    func testManagedFinishAllowsOffAndNeverStartedWithoutHelper() async throws {
        for hasJournal in [false, true] {
            let runtime = URL(fileURLWithPath: "/tmp/np-" + UUID().uuidString.prefix(8))
            try FileManager.default.createDirectory(at: runtime, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            let client = ControllerClient(runtimeDirectory: runtime)
            if hasJournal {
                var stopped = ControllerState()
                stopped.recordStop()
                stopped.powerRestorationPending = false
                try StateJournal.save(stopped, directory: runtime)
            }
            let before = try client.startIntent()
            let missing = DelayedProtection(recoveryError: .timedOut)
            await missing.setSample(.init(setupReady: false))
            let service = try ControllerService(platform: missing, settingsStore: SettingsStore(url: runtime.appendingPathComponent("config.json")),
                                                runtimeDirectory: runtime)
            addTeardownBlock { await service.shutdown(); try FileManager.default.removeItem(at: runtime) }
            try await ControllerStartup.ensure(afterUpdate: true, runtimeDirectory: runtime) { _ in
                try await service.start(afterUpdate: true)
            }
            let status = await service.status()
            XCTAssertFalse(status.state.desiredEnabled)
            XCTAssertEqual(status.state.pause, .stopped)
            XCTAssertEqual(try client.startIntent(), before)
            XCTAssertFalse(status.holding)
            XCTAssertFalse(status.state.requiresPowerRestoration)
            let events = await missing.events
            XCTAssertTrue(events.isEmpty)
        }
    }

    func testRefusedSettingsResumeRecoversVisiblyWithoutAcknowledgingStart() async throws {
        for enabled in [true, false] {
            let runtime = URL(fileURLWithPath: "/tmp/np-" + UUID().uuidString.prefix(8))
            try FileManager.default.createDirectory(at: runtime, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            let store = SettingsStore(url: runtime.appendingPathComponent("config.json"))
            var settings = Settings()
            settings.forever = true
            settings.launchAtLogin = true
            try store.save(settings, expected: nil)
            var state = ControllerState()
            if enabled { state.desiredEnabled = true; state.pause = nil }
            try StateJournal.save(state, directory: runtime)
            let client = ControllerClient(runtimeDirectory: runtime)
            let earlier = try client.startIntent()
            let missing = DelayedProtection(recoveryError: .timedOut)
            let service = try ControllerService(platform: missing, settingsStore: store, runtimeDirectory: runtime)
            let restored = DelayedProtection()
            await restored.completeAcquire()
            let visible = try ControllerService(platform: restored, settingsStore: store, runtimeDirectory: runtime)
            addTeardownBlock {
                await visible.shutdown()
                await service.shutdown()
                try FileManager.default.removeItem(at: runtime)
            }
            var opened = 0
            do {
                try await ControllerStartup.ensure(afterUpdate: true, runtimeDirectory: runtime, recoverDesktop: {
                    opened += 1
                    // Even if registration has already repaired the helper by
                    // the time the visible app opens, approval is not Start.
                    try await visible.start()
                }) { arguments in
                    XCTAssertEqual(arguments, ["--controller-only", "--after-update"])
                    try await service.start(afterUpdate: true)
                }
                XCTFail("visible recovery must not report a successful managed resume")
            } catch SyntheticReleaseFailure.timedOut {}
            XCTAssertEqual(opened, 1)
            try await waitFor("affirmative restoration while paused") {
                await !visible.status().state.requiresPowerRestoration
            }
            let status = try XCTUnwrap(client.request(.init(command: .status)).status)
            XCTAssertFalse(status.holding)
            XCTAssertEqual(status.state.desiredEnabled, enabled)
            XCTAssertEqual(status.state.pause, enabled ? .ownership : .stopped)
            let before = await restored.events
            XCTAssertTrue(before.contains("confirm previous restoration"))
            XCTAssertFalse(before.contains("acquire"))
            if enabled {
                XCTAssertNotNil(try client.request(.init(command: .start, startIntent: earlier)).error)
                XCTAssertNotNil(try client.request(.init(command: .beginForce, startIntent: client.startIntent())).error)
                XCTAssertNil(try client.request(.init(command: .start, startIntent: client.startIntent())).error)
                try await waitFor("explicit Start after helper recovery") { await visible.status().holding }
            }
            XCTAssertNil(try client.request(.init(command: .prepareUpdate)).error)
            try OfflineController.assertQuiescent(runtimeDirectory: runtime, requireJournal: true)
        }
    }

    func testFailedVisibleRecoveryPreservesRefusalAndDoesNotReplaceANewOwner() async throws {
        for replaced in [false, true] {
            let runtime = URL(fileURLWithPath: "/tmp/np-" + UUID().uuidString.prefix(8))
            try FileManager.default.createDirectory(at: runtime, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            let store = SettingsStore(url: runtime.appendingPathComponent("config.json"))
            try StateJournal.save(ControllerState(), directory: runtime)
            let failed = try ControllerService(platform: DelayedProtection(recoveryError: .timedOut),
                                               settingsStore: store, runtimeDirectory: runtime)
            let winner = try ControllerService(platform: DelayedProtection(recoveryError: .timedOut),
                                               settingsStore: store, runtimeDirectory: runtime)
            addTeardownBlock {
                await winner.shutdown()
                await failed.shutdown()
                try FileManager.default.removeItem(at: runtime)
            }
            var attempts = 0
            do {
                try await ControllerStartup.ensure(afterUpdate: true, runtimeDirectory: runtime, recoverDesktop: {
                    attempts += 1
                    throw IPCError.invalid("synthetic desktop open failure")
                }) { _ in
                    do { try await failed.start(afterUpdate: true) }
                    catch {
                        if replaced { try await winner.start() }
                        throw error
                    }
                }
                XCTFail("failed restoration reported ready")
            } catch SyntheticReleaseFailure.timedOut {}
            XCTAssertEqual(attempts, replaced ? 0 : 1)
            let running = await winner.isRunning()
            XCTAssertEqual(running, replaced)
            let state = try StateJournal.load(directory: runtime)
            XCTAssertTrue(state.requiresPowerRestoration)
            XCTAssertFalse(state.desiredEnabled)
        }
    }

    func testApprovingHelperWhileStoppedRetriesLegacyRestorationWithoutAStart() async throws {
        let runtime = URL(fileURLWithPath: "/tmp/np-" + UUID().uuidString.prefix(8))
        try FileManager.default.createDirectory(at: runtime, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let store = SettingsStore(url: runtime.appendingPathComponent("config.json"))
        try StateJournal.save(ControllerState(), directory: runtime)
        let platform = DelayedProtection(recoveryError: .timedOut)
        await platform.setSample(.init(setupReady: false))
        let service = try ControllerService(platform: platform, settingsStore: store, runtimeDirectory: runtime)
        addTeardownBlock { await service.shutdown(); try FileManager.default.removeItem(at: runtime) }
        try await service.start()
        try await waitFor("failed helper check") { await service.status().message != nil }
        let paused = await service.status()
        XCTAssertTrue(paused.state.requiresPowerRestoration)
        await platform.restoreHelper()
        await service.send(.tick(await platform.sample()))
        try await waitFor("restoration after helper approval") { await !service.status().state.requiresPowerRestoration }
        let settled = await service.status()
        XCTAssertNil(settled.message)
        XCTAssertFalse(settled.holding)
        let result = await service.request(.init(command: .prepareUpdate))
        XCTAssertNil(result.error)
        XCTAssertEqual(result.status?.state.pause, .stopped)
        let events = await platform.events
        XCTAssertEqual(events.filter { $0 == "confirm previous restoration" }.count, 2)
        XCTAssertFalse(events.contains("acquire"))
        try OfflineController.assertQuiescent(runtimeDirectory: runtime, requireJournal: true)
    }

    func testLegacyEnabledShutdownRequiresConfirmationBeforeReadinessOrRearm() async throws {
        for mode in ["managed", "ordinary", "offlineStop", "restored"] {
            let directory = URL(fileURLWithPath: "/tmp/np-" + UUID().uuidString.prefix(8))
            let runtime = directory.appendingPathComponent("run")
            try FileManager.default.createDirectory(at: runtime, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            let store = SettingsStore(url: directory.appendingPathComponent("config.json"))
            var settings = Settings()
            settings.forever = true
            settings.launchAtLogin = mode == "ordinary"
            try store.save(settings, expected: nil)
            // 0.1.5 committed lifecycleStopped before calling helper.release.
            // An interrupted release left an enabled, apparently clean journal.
            var legacy = ControllerState()
            legacy.desiredEnabled = true
            legacy.pause = nil
            try StateJournal.save(legacy, directory: runtime)
            if mode == "offlineStop" { try OfflineController.stop(runtimeDirectory: runtime) }
            let platform = DelayedProtection(recoveryError: mode == "restored" ? nil : .timedOut)
            await platform.completeAcquire()
            let service = try ControllerService(platform: platform, settingsStore: store, runtimeDirectory: runtime)
            addTeardownBlock { await service.shutdown(); try FileManager.default.removeItem(at: directory) }
            XCTAssertThrowsError(try OfflineController.assertQuiescent(runtimeDirectory: runtime))
            XCTAssertTrue(try StateJournal.load(directory: runtime).requiresPowerRestoration)
            if mode == "ordinary" || mode == "offlineStop" {
                try await service.start()
                let prepared = await service.request(.init(command: .prepareUpdate))
                XCTAssertNotNil(prepared.error)
                XCTAssertEqual(prepared.status?.state.desiredEnabled, mode != "offlineStop")
            } else {
                do {
                    try await ControllerStartup.ensure(afterUpdate: true, runtimeDirectory: runtime) { _ in
                        try await service.start(afterUpdate: true)
                    }
                    XCTAssertEqual(mode, "restored")
                    try await waitFor("restored legacy hold") { await service.status().holding }
                    let prepared = await service.request(.init(command: .prepareUpdate))
                    XCTAssertNil(prepared.error)
                } catch SyntheticReleaseFailure.timedOut { XCTAssertEqual(mode, "managed") }
            }
            let events = await platform.events
            XCTAssertTrue(events.contains("confirm previous restoration"))
            if mode == "restored" {
                XCTAssertEqual(events, ["confirm previous restoration", "acquire", "acquired", "release"])
                try OfflineController.assertQuiescent(runtimeDirectory: runtime, requireJournal: true)
            } else {
                XCTAssertFalse(events.contains("acquire"))
                XCTAssertThrowsError(try OfflineController.assertQuiescent(runtimeDirectory: runtime))
            }
        }
    }

    func testLegacyDirtyJournalRequiresConfirmationBeforeRearming() async throws {
        let directory = URL(fileURLWithPath: "/tmp/np-" + UUID().uuidString.prefix(8))
        let runtime = directory.appendingPathComponent("run")
        let store = SettingsStore(url: directory.appendingPathComponent("config.json"))
        var settings = Settings()
        settings.forever = true
        settings.launchAtLogin = true
        try store.save(settings, expected: nil)
        var state = ControllerState()
        state.desiredEnabled = true
        state.pause = nil
        state.uncleanShutdown = true
        do {
            let owner = try RuntimeOwnership(directory: runtime, globalLockDirectory: nil)
            try withExtendedLifetime(owner) { try StateJournal.save(state, directory: runtime) }
        }
        try await checkLegacyRestart(runtime: runtime, store: store)
    }

    private func checkLegacyRestart(runtime: URL, store: SettingsStore) async throws {
        let platform = DelayedProtection(recoveryError: .timedOut)
        await platform.completeAcquire()
        let service = try ControllerService(platform: platform, settingsStore: store, runtimeDirectory: runtime)
        addTeardownBlock {
            await service.shutdown()
            try FileManager.default.removeItem(at: runtime.deletingLastPathComponent())
        }
        try await service.start()
        try await waitFor("previous restoration to be checked") {
            await platform.events.contains("confirm previous restoration")
        }
        let reply = await service.request(.init(command: .prepareUpdate))
        XCTAssertNotNil(reply.error)
        XCTAssertTrue(try StateJournal.load(directory: runtime).uncleanShutdown)
        let events = await platform.events
        XCTAssertFalse(events.contains("acquire"))
    }

    func testNeverArmedControllerMayPrepareWithAnUnavailableHelper() async throws {
        let directory = URL(fileURLWithPath: "/tmp/np-" + UUID().uuidString.prefix(8))
        let runtime = directory.appendingPathComponent("run")
        let platform = DelayedProtection(recoveryError: .timedOut)
        let store = SettingsStore(url: directory.appendingPathComponent("config.json"))
        let service = try ControllerService(platform: platform, settingsStore: store, runtimeDirectory: runtime)
        addTeardownBlock {
            await service.shutdown()
            try FileManager.default.removeItem(at: directory)
        }
        try await service.start()
        let prepared = await service.request(.init(command: .prepareUpdate))
        XCTAssertNil(prepared.error)
        XCTAssertFalse(try StateJournal.load(directory: runtime).uncleanShutdown)
        let events = await platform.events
        XCTAssertFalse(events.contains("confirm previous restoration"))
    }

    private func startHolding(_ platform: DelayedProtection) async throws -> (ControllerService, URL) {
        let directory = URL(fileURLWithPath: "/tmp/np-" + UUID().uuidString.prefix(8))
        let runtime = directory.appendingPathComponent("run")
        let store = SettingsStore(url: directory.appendingPathComponent("config.json"))
        var settings = Settings()
        settings.forever = true
        try store.save(settings, expected: nil)
        let service = try ControllerService(platform: platform, settingsStore: store, runtimeDirectory: runtime)
        addTeardownBlock {
            await platform.completeAcquire()
            await platform.completeRelease()
            await platform.completeCancellation()
            await service.shutdown()
            try FileManager.default.removeItem(at: directory)
        }
        try await service.start()
        await service.send(.start)
        try await waitFor("protection acquire to begin") { await platform.events.contains("acquire") }
        await platform.completeAcquire()
        try await waitFor("protection to be confirmed") { await service.status().holding }
        return (service, runtime)
    }

    private func waitFor(_ description: String, _ condition: () async -> Bool) async throws {
        for _ in 0..<100 {
            if await condition() { return }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        throw IPCError.invalid("Timed out waiting for \(description)")
    }
}
