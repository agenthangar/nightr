import XCTest
import Foundation
@testable import NightrCore
@testable import NightrController

final class GUIRoutingTests: XCTestCase {
    func testOnlyTwoFixedPresentationRequestsAreAccepted() {
        for route in GUISettingsRoute.allCases {
            let request = GUISettingsRequest(route: route)
            XCTAssertEqual(GUISettingsRequest(userInfo: request.userInfo), request)
        }
        let id = "AAAAAAAA-BBBB-4CCC-8DDD-EEEEEEEEEEEE"
        let invalid: [[AnyHashable: Any]] = [[:], ["requestID": id], ["requestID": "bad", "section": "general"],
            ["requestID": id.lowercased(), "section": "general"], ["requestID": id, "section": "General"],
            ["requestID": id, "section": "start"], ["requestID": id, "section": "connectivity", "start": true],
            ["requestID": id, "section": "general?start=true"], ["requestID": 42, "section": "general"]]
        for payload in invalid {
            XCTAssertNil(GUISettingsRequest(userInfo: payload))
        }
        XCTAssertTrue(GUISettingsRequest.acceptsReceiver(bundleID: "ai.nightr.app", bundlePath: "/Applications/Nightr.app"))
        XCTAssertFalse(GUISettingsRequest.acceptsReceiver(bundleID: "ai.nightr.app", bundlePath: "/tmp/Nightr.app"))
        XCTAssertFalse(GUISettingsRequest.acceptsReceiver(bundleID: "other.app", bundlePath: "/Applications/Nightr.app"))
    }
    func testColdSettingsLaunchIsPresentationOnlyAndWarmDeliveryKeepsState() {
        XCTAssertEqual(GUIStartupMode(arguments: GUIStartupMode.settingsArguments), .presentation)
        XCTAssertEqual(GUIStartupMode(arguments: []), .controller)
        XCTAssertEqual(GUIStartupMode(arguments: ["--controller-only"]), .controller)
        var presentation = GUIPresentationState(headless: true)
        var draft = Settings(); draft.every = 47; draft.hotspotSSID = "Unsaved exact SSID"
        let original = draft
        let desiredEnabled = false
        presentation.receive(.connectivity)
        presentation.section = .advanced
        presentation.receive(.general)
        XCTAssertEqual(draft, original)
        XCTAssertFalse(desiredEnabled)
        XCTAssertEqual(presentation.section, .general)
    }
    func testDesktopAndHeadlessOwnerLaunchMatrix() {
        for arguments in [[String]()] {
            let launch = GUILaunchConfiguration(arguments: arguments)
            XCTAssertEqual(launch.startup, .controller)
            XCTAssertFalse(launch.headless)
            XCTAssertFalse(launch.exitsAfterConnectingToExistingOwner)
            XCTAssertTrue(GUIPresentationState(headless: launch.headless).menuVisible)
        }
        let owner = GUILaunchConfiguration(arguments: ["--controller-only"])
        XCTAssertEqual(owner.startup, .controller)
        XCTAssertTrue(owner.headless)
        XCTAssertTrue(owner.exitsAfterConnectingToExistingOwner)
        for flag in ["--settings-only", "--setup-desktop", "--setup-helper-only", "--hotspot-setup", "--enable-discovery"] {
            let settings = GUILaunchConfiguration(arguments: [flag])
            XCTAssertEqual(settings.startup, .presentation)
            XCTAssertFalse(settings.headless)
            XCTAssertFalse(settings.exitsAfterConnectingToExistingOwner)
        }
    }
    func testDesktopInstallLaunchUsesVisibleControllerOnly() {
        let desktop = GUILaunchConfiguration(arguments: ["--after-install"])
        XCTAssertEqual(desktop.startup, .controller)
        XCTAssertFalse(desktop.headless)
        XCTAssertTrue(desktop.afterDesktopInstall)
        for arguments in [[], ["--controller-only", "--after-install"], ["--settings-only", "--after-install"]] {
            XCTAssertFalse(GUILaunchConfiguration(arguments: arguments).afterDesktopInstall)
        }
    }
    @MainActor func testAutomaticHelperSetupRequiresAVisibleTrustedDesktopHandoff() async {
        let install = ["--after-install"]
        let update = GUILaunchConfiguration.setupHelperAfterUpdateArguments
        let headlessUpdate = GUILaunchConfiguration.controllerArguments(afterUpdate: true)
        XCTAssertTrue(GUILaunchConfiguration(arguments: headlessUpdate).afterUpdate)
        var quiet: [[String]] = [[], ["--after-update"], headlessUpdate, headlessUpdate + install + update]
        for handoff in [install, update] {
            quiet.append(["--controller-only"] + handoff)
            quiet.append(install + handoff)
            quiet.append(update + handoff)
        }
        for extra in ["--settings-only", "--setup-desktop", "--setup-helper-only", "--hotspot-setup",
                      "--enable-discovery", "--after-update", "--unknown", "NightrApp"] {
            for handoff in [install, update] {
                quiet.append([extra] + handoff)
                quiet.append(handoff + [extra])
            }
            quiet.append(headlessUpdate + [extra])
        }
        let service = GUIHelperServiceFixture(status: .notRegistered)
        for arguments in quiet {
            let launch = GUILaunchConfiguration(arguments: arguments)
            XCTAssertFalse(launch.hasDesktopHelperHandoff, "\(arguments)")
            XCTAssertEqual(launch.afterUpdate, arguments == headlessUpdate, "\(arguments)")
            var setup = GUIHelperSetup()
            XCTAssertFalse(setup.useDesktopHandoff(launch, launchedAtLogin: false, trustedInstallation: {
                XCTFail("A quiet launch must not look for a trusted installation")
                return true
            }, service: service, within: { try $0() }))
        }
        for arguments in [install, update] {
            let launch = GUILaunchConfiguration(arguments: arguments)
            XCTAssertTrue(launch.hasDesktopHelperHandoff)
            XCTAssertFalse(launch.afterUpdate, "A visible handoff is not the controller recovery launch")
            var login = GUIHelperSetup()
            XCTAssertFalse(login.useDesktopHandoff(launch, launchedAtLogin: true,
                                                   trustedInstallation: { true }, service: service, within: { try $0() }))
            var untrusted = GUIHelperSetup()
            XCTAssertFalse(untrusted.useDesktopHandoff(launch, launchedAtLogin: false,
                                                       trustedInstallation: { false }, service: service, within: { try $0() }))
        }
        XCTAssertTrue(service.mutations.isEmpty)
    }
    @MainActor func testLegacySettingsOfferRequiresAnActualVisibleNonLoginOpen() async {
        let ordinary = GUILaunchConfiguration(arguments: [])
        let absent = await ordinary.helperLaunch(openApplication: true, launchedAtLogin: false) { false }
        XCTAssertFalse(absent.hasDesktopHelperHandoff)
        for (arguments, opened, login) in [([], false, false), ([], true, true),
                                           (["--controller-only", "--after-update"], true, false),
                                           (["--settings-only"], true, false), (["--unknown"], true, false)] {
            let quiet = await GUILaunchConfiguration(arguments: arguments)
                .helperLaunch(openApplication: opened, launchedAtLogin: login) {
                    XCTFail("unexpected handoff claim by \(arguments)")
                    return true
                }
            XCTAssertFalse(quiet.hasDesktopHelperHandoff)
        }
        let legacy = await ordinary.helperLaunch(openApplication: true, launchedAtLogin: false) { true }
        XCTAssertEqual(legacy, GUILaunchConfiguration(arguments: GUILaunchConfiguration.setupHelperAfterUpdateArguments))
        let service = GUIHelperServiceFixture(status: .notRegistered)
        service.statusAfterRegistration = .requiresApproval
        var setup = GUIHelperSetup()
        XCTAssertTrue(setup.useDesktopHandoff(legacy, launchedAtLogin: false, trustedInstallation: { true },
                                              service: service, within: { try $0() }))
        XCTAssertEqual(service.mutations, ["register"])
        XCTAssertEqual(setup.state, .requiresApproval)
    }
    func testHelperSetupRefusesEveryUnfinishedPackagePhase() {
        XCTAssertTrue(GUIHelperSetup.packageMarkersAreAbsent { _ in true })
        for marker in ["install-transaction.json", "uninstall-transaction.json", "uninstall-completed.json"] {
            XCTAssertFalse(GUIHelperSetup.packageMarkersAreAbsent { $0 != marker })
        }
    }
    @MainActor func testDesktopHelperHandoffRegistersOnceAndKeepsConsentPending() async {
        let service = GUIHelperServiceFixture(status: .notRegistered)
        service.statusAfterRegistration = .requiresApproval
        service.registerError = "macOS requires approval"
        let launch = GUILaunchConfiguration(arguments: ["--after-install"])
        var setup = GUIHelperSetup()
        XCTAssertTrue(setup.useDesktopHandoff(launch, launchedAtLogin: false, trustedInstallation: { true },
                                              service: service, within: { try $0() }))
        XCTAssertEqual(service.mutations, ["register"])
        XCTAssertEqual(setup.state, .requiresApproval)
        XCTAssertNil(setup.verificationGeneration)
        // Reopening the pane or returning without a grant must not register again.
        setup.retryRegistration(service, within: { _ in XCTFail("Pending consent cannot be registered again") })
        service.status = .notRegistered
        setup.observe(service.status)
        XCTAssertFalse(setup.useDesktopHandoff(launch, launchedAtLogin: false, trustedInstallation: { true },
                                               service: service, within: { try $0() }))
        XCTAssertEqual(service.mutations, ["register"])
    }
    func testHelperReadinessRequiresEnabledServiceAndCurrentUnblockedSignedReply() throws {
        var setup = GUIHelperSetup()
        setup.observe(.requiresApproval)
        XCTAssertEqual(setup.state, .requiresApproval)
        XCTAssertFalse(setup.state.allows(.start))
        XCTAssertFalse(setup.state.allows(.beginForce))
        XCTAssertTrue(setup.state.allows(.stop))
        XCTAssertTrue(setup.state.allows(.endForce))

        setup.observe(.enabled)
        let first = try XCTUnwrap(setup.verificationGeneration)
        XCTAssertEqual(setup.state, .checking)
        setup.finishVerification(.unavailable, generation: first)
        XCTAssertEqual(setup.state, .verificationFailed)
        setup.finishVerification(.untrustedInstallation, generation: first)
        XCTAssertEqual(setup.state, .untrustedInstallation)
        setup.finishVerification(.outdated, generation: first)
        XCTAssertEqual(setup.state, .outdated)
        XCTAssertFalse(setup.state.allows(.start))
        XCTAssertTrue(setup.state.allows(.stop))
        setup.finishVerification(.restorationBlocked, generation: first)
        XCTAssertEqual(setup.state, .restorationBlocked)
        XCTAssertFalse(setup.state.allows(.beginForce))

        setup.observe(.requiresApproval)
        setup.finishVerification(.verified, generation: first)
        XCTAssertEqual(setup.state, .requiresApproval)
        setup.observe(.enabled)
        setup.finishVerification(.verified, generation: first)
        XCTAssertEqual(setup.state, .checking, "A reply from before revocation cannot confirm a new grant")
        setup.finishVerification(.verified, generation: try XCTUnwrap(setup.verificationGeneration))
        XCTAssertEqual(setup.state, .enabled)
        XCTAssertTrue(setup.state.allows(.start))
        XCTAssertTrue(setup.state.allows(.beginForce))
        setup.observe(.notRegistered)
        XCTAssertEqual(setup.state, .needsRegistration)
        XCTAssertTrue(setup.state.allows(.stop))
    }
    @MainActor func testHelperRegistrationFailureCanBeRetriedAndMissingFilesNeverRegister() async {
        let service = GUIHelperServiceFixture(status: .notRegistered)
        var setup = GUIHelperSetup()
        let launch = GUILaunchConfiguration(arguments: GUILaunchConfiguration.setupHelperAfterUpdateArguments)
        XCTAssertTrue(setup.useDesktopHandoff(launch, launchedAtLogin: false, trustedInstallation: { true }, service: service,
                                              within: { _ in throw DesktopServiceError("Package operation is in progress") }))
        setup.observe(service.status)
        XCTAssertEqual(setup.state, .registrationFailed("Package operation is in progress"))
        XCTAssertTrue(service.mutations.isEmpty)
        XCTAssertFalse(setup.useDesktopHandoff(launch, launchedAtLogin: false, trustedInstallation: { true },
                                               service: service, within: { try $0() }))

        service.registerError = "Synthetic Service Management failure"
        service.statusAfterRegistration = .notRegistered
        setup.retryRegistration(service, within: { try $0() })
        guard case .registrationFailed(let detail) = setup.state else { return XCTFail("Expected a retryable registration failure") }
        XCTAssertTrue(detail.contains("Synthetic Service Management failure"))

        service.status = .missingBundleFiles
        setup.retryRegistration(service, within: { _ in XCTFail("Missing helper files cannot be registered") })
        XCTAssertEqual(setup.state, .missingFiles)
        service.status = .unavailable
        setup.retryRegistration(service, within: { _ in XCTFail("Indeterminate status cannot confirm registration") })
        guard case .registrationFailed = setup.state else { return XCTFail("Expected unavailable status to require retry") }

        service.status = .notFound
        service.statusAfterRegistration = .enabled
        service.registerError = nil
        setup.retryRegistration(service, within: { try $0() })
        XCTAssertEqual(service.mutations, ["register", "register"])
        XCTAssertEqual(setup.state, .checking, "Registration must not authorize protection")
    }
    @MainActor func testHelperHandoffPreservesExistingSelectionsAndExplicitStop() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("nightr-helper-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = SettingsStore(url: directory.appendingPathComponent("config.json"))
        var saved = Settings()
        saved.launchAtLogin = false
        saved.hotspot = true
        saved.hotspotSSID = "Exact Sample Hotspot"
        let settingsBytes = try store.save(saved, expected: nil)
        let choicesFile = directory.appendingPathComponent("setup-choices.json")
        let choices = Data(#"{"guidedSetupCompleted":true,"guidedSetupHotspotNotifications":false,"guidedSetupNearbyWiFi":true}"#.utf8)
        try choices.write(to: choicesFile)
        let existing = try JSONDecoder().decode([String: Bool].self, from: Data(contentsOf: choicesFile))
        XCTAssertEqual(GUISetupEntry.resumeHelper(guideCompleted: existing["guidedSetupCompleted"] == true), .helperOnly)
        XCTAssertEqual(GUISetupEntry.resumeHelper(guideCompleted: false), .helper)
        let service = GUIHelperServiceFixture(status: .enabled)
        let launch = GUILaunchConfiguration(arguments: GUILaunchConfiguration.setupHelperAfterUpdateArguments)
        var setup = GUIHelperSetup()
        var state = ControllerState()
        state.desiredEnabled = true
        var engine = MonitorEngine(settings: saved, state: state)

        XCTAssertTrue(setup.useDesktopHandoff(launch, launchedAtLogin: false, trustedInstallation: { true },
                                              service: service, within: { _ in XCTFail("An enabled helper needs only verification") }))
        setup.finishVerification(.verified, generation: try XCTUnwrap(setup.verificationGeneration))
        XCTAssertTrue(engine.state.desiredEnabled)
        setup.observe(.requiresApproval)
        XCTAssertTrue(setup.state.allows(.stop))
        _ = engine.handle(.stop, now: Date())
        setup.observe(.enabled)
        setup.finishVerification(.verified, generation: try XCTUnwrap(setup.verificationGeneration))
        XCTAssertFalse(engine.state.desiredEnabled)
        XCTAssertTrue(service.mutations.isEmpty)
        XCTAssertEqual(try Data(contentsOf: store.url), settingsBytes)
        XCTAssertEqual(try Data(contentsOf: choicesFile), choices)
    }
    func testRecoveryPaneKeepsStopAndOffersStartUntilConfirmedRecovery() {
        for reason in [PauseReason.ownership, .crashLimit, .battery, .maintenanceWake, .loginOptOut] {
            var state = ControllerState()
            state.desiredEnabled = true
            state.pause = reason
            if reason == .battery { state.powerOwnershipResetRequired = true }
            if reason == .maintenanceWake { state.crashRestarts = 4 }
            var engine = MonitorEngine(state: state)
            let status = ControllerStatus(engine: engine)
            XCTAssertEqual(GUIProtectionSummary(status: status).detail, reason == .loginOptOut
                ? "Login resume is disabled. Start to enable protection."
                : "Choose Start to restore protection before using Force mode.")
            var feedback = GUIControllerFeedback()
            feedback.observe(.init(status: status))
            for response in [ControllerResponse(status: status), .init(error: "Owner unavailable")] {
                feedback.complete(.start, response)
                feedback.observe(.init(error: "Status unavailable"))
                for helper in [GUIHelperSetupState.enabled, .checking, .restorationBlocked] {
                    let actions = GUIProtectionActions(status: feedback.status, error: feedback.error, helper: helper)
                    XCTAssertEqual(actions.leading.command, .stop)
                    XCTAssertTrue(actions.leading.isEnabled)
                    XCTAssertFalse(actions.leading.isPrimary)
                    XCTAssertEqual(actions.trailing.command, .start)
                    XCTAssertEqual(actions.trailing.title, "Start protection")
                    XCTAssertTrue(actions.trailing.isPrimary)
                    XCTAssertEqual(actions.trailing.isEnabled, helper == .enabled)
                }
            }
            var stopped = feedback
            stopped.complete(.stop, .init())
            XCTAssertEqual(GUIProtectionActions(status: stopped.status, helper: .enabled).leading.command, .start)
            _ = engine.handle(.start, now: Date())
            if reason == .ownership || reason == .battery {
                feedback.observe(.init(status: ControllerStatus(engine: engine, holding: false)))
                let pending = GUIProtectionActions(status: feedback.status, helper: .enabled)
                XCTAssertEqual(pending.leading.command, .stop)
                XCTAssertEqual(pending.trailing.command, .start, "a submitted acquire is not a confirmed hold")
                engine.confirmOwnershipRecovery()
            }
            feedback.observe(.init(status: ControllerStatus(engine: engine)))
            let restored = GUIProtectionActions(status: feedback.status, helper: .enabled)
            XCTAssertEqual(restored.leading.command, .stop)
            XCTAssertEqual(restored.trailing.command, .beginForce)
            XCTAssertTrue(restored.trailing.isEnabled)
        }
    }
    func testObservedProtectionStatesHaveDistinctTextAndGlyphs() {
        var labels: Set<String> = [], symbols: Set<String> = []
        for (enabled, holding, internet, pause): (Bool, Bool, InternetState, PauseReason?) in [
            (false, false, .unknown, .stopped), (true, true, .verified, nil),
            (true, false, .unavailable, .connectivity), (true, false, .checking, .connectivity),
            (true, false, .unknown, .setup)] {
            var state = ControllerState(); state.desiredEnabled = enabled; state.internet = internet; state.pause = pause
            let summary = GUIProtectionSummary(status: ControllerStatus(engine: MonitorEngine(state: state), holding: holding))
            XCTAssertEqual(summary.activelyProtecting, holding)
            labels.insert(summary.label); symbols.insert(summary.symbol)
        }
        XCTAssertEqual(labels, ["Off", "On", "Paused", "Recovering", "Error"])
        XCTAssertEqual(symbols.count, 5)
        XCTAssertEqual(GUIProtectionSummary(status: nil).label, "Checking…")
        XCTAssertEqual(GUIProtectionSummary(status: nil, error: "Connection failed").label, "Error")
    }
    func testRestartRequiredKeepsStopAvailableEvenWhileOffAndSetupIsReady() throws {
        var status = ControllerStatus(engine: MonitorEngine(), message: "Choose Stop and Quit.", controllerRestartRequired: true)
        let observed = try JSONDecoder().decode(ControllerStatus.self, from: JSONEncoder().encode(status))
        XCTAssertEqual(observed.controllerRestartRequired, true)
        XCTAssertEqual(GUIProtectionSummary(status: observed).label, "Error")
        let actions = GUIProtectionActions(status: observed, helper: .enabled)
        XCTAssertEqual(actions.leading.command, .stop)
        XCTAssertTrue(actions.leading.isEnabled)
        XCTAssertEqual(actions.trailing.command, .start)
        XCTAssertFalse(actions.trailing.isEnabled)
        XCTAssertEqual(actions.trailing.help, observed.message)
        var feedback = GUIControllerFeedback()
        feedback.complete(.start, .init(error: "Stale Start error"))
        feedback.observe(.init(status: observed))
        XCTAssertEqual(feedback.error, observed.message)
        XCTAssertFalse(feedback.canToggleForce)
        XCTAssertTrue(feedback.forceHint.contains("Stop and Quit"))

        status.controllerRestartRequired = nil
        status.message = nil
        let legacy = try JSONDecoder().decode(ControllerStatus.self, from: JSONEncoder().encode(status))
        XCTAssertNil(legacy.controllerRestartRequired)
        feedback.complete(.stop, .init(status: legacy))
        XCTAssertTrue(feedback.canToggleForce)
        XCTAssertNil(feedback.forceError)
        let ordinary = GUIProtectionActions(status: legacy, helper: .enabled)
        XCTAssertEqual(ordinary.leading.command, .start)
        XCTAssertTrue(ordinary.leading.isEnabled)
        XCTAssertEqual(ordinary.trailing.command, .beginForce)
        XCTAssertTrue(ordinary.trailing.isEnabled)
    }
    func testAgentRowRequiresAnActiveObservationOutsideForceMode() {
        XCTAssertFalse(GUIProtectionSummary(status: nil).showsActiveAgent)
        let now = Date()
        for observation in [AgentObservation.checking, .idle, .active] {
            let sample = MachineSample(agentActive: true, agentObservation: observation)
            var engine = MonitorEngine(sample: sample)
            let status = ControllerStatus(engine: engine)
            XCTAssertEqual(GUIProtectionSummary(status: status).showsActiveAgent, observation == .active)
            XCTAssertFalse(GUIProtectionSummary(status: status, error: "Unavailable").showsActiveAgent)
            _ = engine.handle(.beginForce, now: now)
            let forcedStatus = ControllerStatus(engine: engine)
            XCTAssertFalse(GUIProtectionSummary(status: forcedStatus).showsActiveAgent)
            XCTAssertEqual(GUIProtectionSummary(status: forcedStatus).internet, "Checks paused")
        }
    }
    func testPendingDiagnosticsDoNotClaimAnActiveAgentOrVerifiedInternet() {
        let initial = GUIProtectionSummary(status: nil)
        XCTAssertEqual(initial.label, "Checking…")
        XCTAssertEqual(initial.internet, "Checking…")
        XCTAssertFalse(initial.showsActiveAgent)

        var state = ControllerState()
        state.desiredEnabled = true
        state.pause = nil
        state.internet = .checking
        let sample = MachineSample(agentObservation: .checking)
        let pending = GUIProtectionSummary(status: ControllerStatus(engine: MonitorEngine(state: state, sample: sample)))
        XCTAssertEqual(pending.internet, "Checking…")
        XCTAssertFalse(pending.showsActiveAgent)
        XCTAssertEqual(pending.detail, "Checking internet and agent activity.")

        state.internet = .verified
        let previous = ControllerStatus(engine: MonitorEngine(state: state, sample: sample))
        XCTAssertEqual(GUIProtectionSummary(status: previous).detail, "Checking for agent activity.")
        XCTAssertEqual(GUIProtectionSummary(status: previous, error: "Controller status unavailable").internet, "Not checked")

        state.pause = .asleep
        let asleep = ControllerStatus(engine: MonitorEngine(state: state, sample: sample))
        XCTAssertEqual(GUIProtectionSummary(status: asleep).internet, "Checks paused")
    }
    func testCommittedSettingsBytesRemainAnExactConflictBaseline() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("nightr-save-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = SettingsStore(url: directory.appendingPathComponent("config.json"))
        var saved = Settings(); saved.launchAtLogin = false
        let committed = try store.save(saved, expected: nil)
        XCTAssertEqual(try Data(contentsOf: store.url), committed)
        var external = saved; external.every = 47
        _ = try store.save(external, expected: committed)
        XCTAssertThrowsError(try store.save(saved, expected: committed))
        XCTAssertEqual(try store.load(), external)
    }
    func testLostAcknowledgementHasFixedRetryAndDeadlineBudget() {
        let request = GUISettingsRequest(route: .connectivity)
        var delivery = GUISettingsDelivery(request: request, now: 10)
        var posts = 0
        for step in 0..<300 {
            if delivery.next(now: 10 + Double(step) / 100) == .post { posts += 1 }
        }
        XCTAssertEqual(posts, 6)
        XCTAssertEqual(delivery.next(now: 13), .expired)
        XCTAssertEqual(delivery.next(now: 100), .expired)
    }
    func testAcknowledgementMustMatchUUIDAndSectionAndStopsRetries() {
        let request = GUISettingsRequest(route: .general)
        var delivery = GUISettingsDelivery(request: request, now: 0)
        XCTAssertEqual(delivery.next(now: 0), .post)
        delivery.acknowledge(GUISettingsRequest(route: .general))
        delivery.acknowledge(GUISettingsRequest(id: request.id, route: .connectivity))
        XCTAssertEqual(delivery.next(now: 0.1), .wait)
        delivery.acknowledge(request)
        XCTAssertEqual(delivery.next(now: 0.2), .acknowledged)
        XCTAssertEqual(delivery.next(now: 4), .acknowledged)
    }
    func testSettingsRoutePromotesHeadlessPresentationAndEveryRequestSelectsItsSection() {
        var state = GUIPresentationState(headless: true)
        XCTAssertFalse(state.menuVisible)
        state.receive(.connectivity)
        XCTAssertTrue(state.menuVisible); XCTAssertEqual(state.section, .connectivity)
        state.section = .protection
        state.receive(.connectivity)
        XCTAssertEqual(state.section, .connectivity)
        state.section = .advanced
        state.receive(.general)
        XCTAssertEqual(state.section, .general)
    }
    func testReopenOnlyPromotesPresentationAndKeepsSelectedSection() {
        var state = GUIPresentationState(headless: true); state.section = .advanced
        state.reopen()
        XCTAssertTrue(state.menuVisible); XCTAssertEqual(state.section, .advanced)
    }
    func testLaterStopQuitOrNewStartInvalidatesPendingStart() {
        let intent = GUIStartIntent()
        let first = intent.begin(); XCTAssertTrue(intent.isCurrent(first))
        intent.cancel(); XCTAssertFalse(intent.isCurrent(first))
        let second = intent.begin(); XCTAssertTrue(intent.isCurrent(second))
        let third = intent.begin(); XCTAssertFalse(intent.isCurrent(second)); XCTAssertTrue(intent.isCurrent(third))
        intent.cancel(); XCTAssertFalse(intent.isCurrent(third))
    }
    func testEarlySettingsEventsWaitForReadinessAndCoalesceToLatestSection() {
        var queue = GUIEventQueue()
        queue.receive(.general); queue.reopen(); queue.receive(.connectivity)
        XCTAssertEqual(queue.drain(ready: false), [])
        XCTAssertEqual(queue.drain(ready: true), [.settings(.connectivity)])
        XCTAssertEqual(queue.drain(ready: true), [])
        queue.reopen()
        XCTAssertEqual(queue.drain(ready: true), [.reopen])
    }

    func testCancelledQueuedStartDoesNotReachTransport() async throws {
        let record = GUICommandRecord()
        let commands = GUIControllerCommands { request in record.append(request.command); return ControllerResponse() }
        let intent = GUIStartIntent(), token = intent.begin()
        intent.cancel()
        let stale = try await commands.request(.init(command: .start), intent: intent, token: token)
        XCTAssertNil(stale)
        _ = try await commands.request(.init(command: .stop))
        XCTAssertEqual(record.commands, [.stop])
    }
    func testApplicationRejectionRemainsAResponse() async throws {
        let record = GUICommandRecord()
        let commands = GUIControllerCommands { request in record.append(request.command); return ControllerResponse(error: "setup is required") }
        let response = try await commands.request(.init(command: .start))
        XCTAssertEqual(response?.error, "setup is required")
        XCTAssertEqual(record.commands, [.start])
    }
    @MainActor func testColdSettingsForceShowsActionableBootstrapFailureAndClearsAfterSuccessfulRetry() async throws {
        XCTAssertEqual(GUILaunchConfiguration(arguments: GUIStartupMode.settingsArguments).startup, .presentation)
        let intent = GUIStartIntent()
        let stopped = ControllerStatus(engine: MonitorEngine())
        let failure = "Nightr installation is incomplete or being updated; finish or repair the installation"
        var feedback = GUIControllerFeedback()
        do {
            _ = try await intent.retryAfterBootstrap(intent.begin(), bootstrap: { .init(error: failure) }, resend: {
                XCTFail("Do not resend Force after a failed bootstrap")
                return nil
            })
            XCTFail("Current Force request silently ignored a failed bootstrap")
        } catch { feedback.complete(.beginForce, .init(status: stopped, error: error.localizedDescription)) }
        XCTAssertEqual(feedback.forceHint, failure)
        XCTAssertFalse(feedback.status?.forceMode == true)
        feedback.observe(.init(status: stopped))
        XCTAssertEqual(feedback.forceError, failure, "A status poll does not confirm that Force took effect")

        var engine = MonitorEngine()
        _ = engine.handle(.beginForce, now: Date())
        let forced = ControllerStatus(engine: engine)
        let commands = GUIControllerCommands { request in
            XCTAssertEqual(request.command, .beginForce)
            return .init(status: forced)
        }
        let token = intent.begin()
        let reply = try await intent.retryAfterBootstrap(token, bootstrap: { .init(status: stopped) }, resend: {
            try await commands.request(.init(command: .beginForce), intent: intent, token: token)
        })
        feedback.complete(.beginForce, try XCTUnwrap(reply))
        XCTAssertNil(feedback.forceError)
        XCTAssertTrue(feedback.status?.forceMode == true)
    }
    @MainActor func testCurrentForceWithoutBootstrapOrCommandStatusHasRetryGuidance() async throws {
        let intent = GUIStartIntent()
        let stopped = ControllerStatus(engine: MonitorEngine())
        do {
            _ = try await intent.retryAfterBootstrap(intent.begin(), bootstrap: { .init() }, resend: {
                XCTFail("Cannot resend without a connected controller")
                return nil
            })
            XCTFail("Missing bootstrap status must fail")
        } catch { XCTAssertEqual(error.localizedDescription, "Could not start the Nightr controller. Try again.") }

        let missingReplies: [ControllerResponse?] = [nil, ControllerResponse()]
        for missing in missingReplies {
            do {
                _ = try await intent.retryAfterBootstrap(intent.begin(), bootstrap: { .init(status: stopped) }, resend: { missing })
                XCTFail("Missing Force response must fail")
            } catch { XCTAssertEqual(error.localizedDescription, "Nightr did not return a protection command response. Try again.") }
        }
    }
    @MainActor func testSupersededForceBootstrapAndResendStayQuiet() async throws {
        let intent = GUIStartIntent()
        let stopped = ControllerStatus(engine: MonitorEngine())
        let abandoned = try await intent.retryAfterBootstrap(intent.begin(), bootstrap: {
            intent.cancel()
            return .init(error: "replaced by Stop")
        }, resend: {
            XCTFail("Stop invalidates the pending Force request")
            return nil
        })
        XCTAssertNil(abandoned)
        let superseded = try await intent.retryAfterBootstrap(intent.begin(), bootstrap: { .init(status: stopped) }, resend: {
            _ = intent.begin()
            throw ControllerUnavailableError(message: "obsolete request")
        })
        XCTAssertNil(superseded)
    }
    func testStopCannotBeOvertakenByAnInFlightStart() async throws {
        let record = GUICommandRecord(), release = DispatchSemaphore(value: 0)
        let started = expectation(description: "Start entered transport")
        let stopQueued = expectation(description: "Stop queued")
        let commands = GUIControllerCommands { request in
            record.append(request.command)
            if request.command == .start {
                started.fulfill()
                _ = release.wait(timeout: .now() + 3)
            }
            return ControllerResponse()
        }
        let intent = GUIStartIntent(), token = intent.begin()
        let first = Task { try await commands.request(.init(command: .start), intent: intent, token: token) }
        await fulfillment(of: [started], timeout: 2)
        intent.cancel()
        let stop = Task { stopQueued.fulfill(); return try await commands.request(.init(command: .stop)) }
        await fulfillment(of: [stopQueued], timeout: 2)
        XCTAssertEqual(record.commands, [.start])
        release.signal()
        _ = try await first.value; _ = try await stop.value
        XCTAssertEqual(record.commands, [.start, .stop])
    }
    func testMissingAndUnsafeControllerEndpointsHaveDifferentErrorTypes() throws {
        let directory = URL(fileURLWithPath: "/tmp/nightr-routing-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let client = ControllerClient(runtimeDirectory: directory)
        XCTAssertThrowsError(try client.request(.init(command: .status))) { XCTAssertTrue($0 is ControllerUnavailableError) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        XCTAssertThrowsError(try client.request(.init(command: .status))) { XCTAssertTrue($0 is ControllerUnavailableError) }
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path)
        XCTAssertThrowsError(try client.request(.init(command: .status))) { XCTAssertFalse($0 is ControllerUnavailableError) }
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        let fakeSocket = directory.appendingPathComponent("controller.sock")
        try Data().write(to: fakeSocket)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fakeSocket.path)
        XCTAssertThrowsError(try client.request(.init(command: .status))) { XCTAssertFalse($0 is ControllerUnavailableError) }
    }

}

@MainActor private final class GUIHelperServiceFixture: DesktopServiceRegistration {
    let name = "Synthetic service"
    var status: DesktopServiceStatus
    var statusAfterRegistration: DesktopServiceStatus = .enabled
    var registerError: String?
    private(set) var mutations: [String] = []

    init(status: DesktopServiceStatus) { self.status = status }
    func register() throws {
        mutations.append("register")
        status = statusAfterRegistration
        if let registerError { throw DesktopServiceError(registerError) }
    }
    func unregister() throws {
        mutations.append("unregister")
        status = .notRegistered
    }
}

private final class GUICommandRecord: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [ControllerCommand] = []
    func append(_ command: ControllerCommand) { lock.lock(); values.append(command); lock.unlock() }
    var commands: [ControllerCommand] { lock.lock(); defer { lock.unlock() }; return values }
}
