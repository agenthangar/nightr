import Foundation
import XCTest
@testable import NightrCore
@testable import NightrController
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

final class UpdateHandoffTests: XCTestCase {
    func testAfterUpdateRequiresHeadlessControllerLaunch() {
        let handoff = GUILaunchConfiguration(arguments: ["--controller-only", "--after-update"])
        XCTAssertTrue(handoff.headless)
        XCTAssertTrue(handoff.afterUpdate)
        XCTAssertFalse(handoff.afterDesktopInstall)
        XCTAssertTrue(handoff.exitsAfterConnectingToExistingOwner)

        let desktop = GUILaunchConfiguration(arguments: ["--after-install"])
        XCTAssertTrue(desktop.afterDesktopInstall)
        XCTAssertFalse(desktop.afterUpdate)
        let mixed = GUILaunchConfiguration(arguments: ["--after-install", "--after-update"])
        XCTAssertFalse(mixed.afterDesktopInstall)
        XCTAssertFalse(mixed.afterUpdate)
        XCTAssertFalse(mixed.hasDesktopHelperHandoff)
        XCTAssertFalse(GUILaunchConfiguration(arguments: ["--after-update"]).afterUpdate)
        XCTAssertFalse(GUILaunchConfiguration(arguments: ["--controller-only"]).afterUpdate)

        for flag in ["--settings-only", "--setup-desktop", "--setup-helper-only", "--hotspot-setup", "--enable-discovery"] {
            let presentation = GUILaunchConfiguration(arguments: [flag, "--controller-only", "--after-update"])
            XCTAssertEqual(presentation.startup, .presentation)
            XCTAssertFalse(presentation.headless)
            XCTAssertFalse(presentation.afterUpdate)
        }
    }

    func testManagedUpdateRestoresProtectionWithLoginEnabledOrDisabled() async throws {
        for launchAtLogin in [true, false] {
            let client = try await prepareUpdate(launchAtLogin: launchAtLogin)
            let platform = UpdateHandoffPlatform()
            let replacement = try makeController(client, platform: platform)
            try await launch(replacement, through: client, afterUpdate: true)

            let restored = try await waitForHold(client)
            XCTAssertTrue(restored.state.desiredEnabled)
            XCTAssertNil(restored.state.pause)
            XCTAssertEqual(restored.settings.launchAtLogin, launchAtLogin)
            let events = await platform.events
            XCTAssertEqual(events, ["acquire"])
            try await ControllerStartup.ensure(afterUpdate: true, runtimeDirectory: client.runtimeDirectory,
                                               pause: { XCTFail("a ready owner needs no retries") }) { _ in
                XCTFail("a ready owner needs no replacement")
            }
        }
    }

    func testManagedConfirmationRefreshesAnEarlierNegativeLoginSample() async throws {
        for launchAtLogin in [true, false] {
            let client = try await prepareUpdate(launchAtLogin: launchAtLogin)
            let platform = UpdateHandoffPlatform(sample: .init(setupReady: false))
            let owner = try makeController(client, platform: platform)
            try await owner.start()
            let before = try client.startIntent()
            let login = try await request(.status, through: client)
            XCTAssertFalse(login.sample.setupReady)
            XCTAssertEqual(login.state.pause, launchAtLogin ? .setup : .loginOptOut)
            await platform.setManagedReadiness(true)
            await platform.setSample(.init(setupReady: true))
            try await ControllerStartup.ensure(afterUpdate: true, runtimeDirectory: client.runtimeDirectory) { _ in
                XCTFail("the ordinary owner is already running")
            }
            let resumed = try await waitForHold(client)
            XCTAssertTrue(resumed.sample.setupReady)
            XCTAssertNil(resumed.state.powerOwnershipResetRequired)
            XCTAssertEqual(try client.startIntent(), before)
            await owner.send(.tick(await platform.sample()))
            let next = try await request(.status, through: client)
            XCTAssertTrue(next.holding)
            let events = await platform.events
            XCTAssertEqual(events, ["acquire"])
            _ = try await request(.prepareUpdate, through: client)
        }
    }

    func testManagedReadinessRefreshPreservesCurrentBatteryOwnershipAndRegistration() async throws {
        for change in ["battery", "save", "reset", "unregistered"] {
            let client = try await prepareUpdate(launchAtLogin: true)
            let platform = UpdateHandoffPlatform(sample: .init(setupReady: false))
            let owner = try makeController(client, platform: platform)
            try await owner.start()
            let loss = change == "reset" ? UUID() : nil
            await platform.setManagedReadiness(true, loss: loss)
            let onBattery = change == "battery" || change == "save"
            if change == "save" {
                let store = SettingsStore(url: client.runtimeDirectory.appendingPathComponent("config.json"))
                var settings = try store.load()
                settings.batteryBelow = 30
                try store.save(settings, expected: Data(contentsOf: store.url))
            }
            await platform.setSample(.init(onBattery: onBattery, batteryPercent: change == "save" ? 25 : 5,
                                           setupReady: change != "unregistered", powerOwnershipLoss: loss))
            var confirmation = ControllerRequest(command: .status)
            confirmation.confirmManagedResume = true
            let reply = try client.request(confirmation)
            let current = try XCTUnwrap(reply.status)
            XCTAssertEqual(reply.error, change == "unregistered" ? ControllerStartup.managedResumeMessage : nil)
            XCTAssertFalse(current.holding)
            XCTAssertEqual(current.state.pause, onBattery ? .battery : .ownership)
            if let loss { XCTAssertEqual(current.state.lastPowerOwnershipLoss, loss) }
            if onBattery { XCTAssertNil(current.state.powerOwnershipResetRequired) }
            else { XCTAssertEqual(current.state.powerOwnershipResetRequired, true) }
            _ = try await request(.prepareUpdate, through: client)
            let events = await platform.events
            XCTAssertFalse(events.contains("acquire"), change)
        }
    }

    func testManagedRefreshCannotOverwriteAConcurrentStopOrNewerSample() async throws {
        for change in ["stop", "restart", "sample"] {
            let client = try await prepareUpdate(launchAtLogin: true)
            let platform = UpdateHandoffPlatform(sample: .init(setupReady: false))
            let owner = try makeController(client, platform: platform)
            try await owner.start()
            await platform.setManagedReadiness(true)
            await platform.setSample(.init(setupReady: true))
            await platform.blockNextSample()
            let check = Task.detached {
                var confirmation = ControllerRequest(command: .status)
                confirmation.confirmManagedResume = true
                return try client.request(confirmation)
            }
            addTeardownBlock { await platform.resumeSample(); _ = await check.result }
            for _ in 0..<100 {
                if await platform.sampleBlocked { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            guard await platform.sampleBlocked else { throw IPCError.invalid("missing readiness refresh") }
            if change == "sample" {
                // A second negative is a new observation even though its
                // Boolean setup value matches the original login sample.
                await owner.send(.tick(.init(onBattery: true, batteryPercent: 5, setupReady: false)))
            } else {
                _ = try await request(.stop, through: client)
                if change == "restart" { _ = try await request(.start, through: client) }
            }
            await platform.resumeSample()
            let reply = try await check.value
            let current = try await request(.status, through: client)
            XCTAssertFalse(current.holding)
            XCTAssertNil(current.state.powerOwnershipResetRequired)
            switch change {
            case "sample":
                XCTAssertEqual(reply.error, ControllerStartup.startingMessage)
                XCTAssertEqual(current.state.pause, .battery)
                XCTAssertEqual(current.sample.batteryPercent, 5)
                XCTAssertFalse(current.sample.setupReady)
            case "restart":
                XCTAssertTrue(reply.error?.contains("Protection changed") == true)
                XCTAssertEqual(current.state.pause, .setup)
            default:
                XCTAssertNil(reply.error)
                XCTAssertEqual(current.state.pause, .stopped)
            }
            _ = try await request(.prepareUpdate, through: client)
            let events = await platform.events
            XCTAssertFalse(events.contains("acquire"), change)
        }
    }

    func testManagedRefreshCannotCertifyPendingOrFailedRestoration() async throws {
        let client = try await prepareUpdate(launchAtLogin: true)
        let platform = UpdateHandoffPlatform()
        let owner = try makeController(client, platform: platform)
        try await owner.start()
        _ = try await waitForHold(client)
        await platform.blockNextRelease()
        addTeardownBlock { await platform.resumeRelease() }
        await owner.send(.tick(.init(setupReady: false)))
        for _ in 0..<100 {
            if await platform.releaseBlocked { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        guard await platform.releaseBlocked else { throw IPCError.invalid("missing release") }
        await platform.setSample(.init(onBattery: true, batteryPercent: 5))
        var confirmation = ControllerRequest(command: .status)
        confirmation.confirmManagedResume = true
        let pending = try client.request(confirmation)
        XCTAssertNil(pending.status)
        XCTAssertEqual(pending.error, ControllerStartup.startingMessage)
        let paused = try await request(.status, through: client)
        XCTAssertTrue(paused.sample.setupReady)
        XCTAssertEqual(paused.state.pause, .battery)
        XCTAssertTrue(paused.state.requiresPowerRestoration)
        await platform.failNextRelease()
        await platform.resumeRelease()
        for _ in 0..<100 {
            if await owner.status().message != nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let failed = try client.request(confirmation)
        XCTAssertTrue(failed.error?.contains("Unable to confirm power restoration") == true)
        XCTAssertEqual(failed.status?.state.requiresPowerRestoration, true)
        XCTAssertEqual(failed.status?.holding, false)
        let events = await platform.events
        XCTAssertEqual(events, ["acquire", "release"])
    }

    func testManagedConfirmationCannotCertifyAcquireQueuedDuringDisplayDeferral() async throws {
        for loss: UUID? in [nil, UUID()] {
            let platform = UpdateHandoffPlatform()
            let (client, owner) = try await startProtection(platform, launchAtLogin: true)
            let before = try client.startIntent()
            await platform.setDisplayOffline(true)
            await platform.blockNextRelease()
            addTeardownBlock { await platform.resumeRelease() }
            await owner.send(.sleep)
            for _ in 0..<100 {
                if await platform.releaseBlocked { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            guard await platform.releaseBlocked else { throw IPCError.invalid("missing release") }
            await owner.send(.normalWake)

            var confirmation = ControllerRequest(command: .status)
            confirmation.confirmManagedResume = true
            confirmation.offerDesktopHandoff = true
            let releasing = await owner.request(confirmation)
            XCTAssertEqual(releasing.error, ControllerStartup.startingMessage)
            await platform.setManagedReadiness(false, loss: loss)
            await platform.resumeRelease()
            let deferred = try await waitForStatus(owner) {
                $0.message?.contains("Open the lid") == true && $0.state.lastPowerOwnershipLoss == loss
            }
            XCTAssertFalse(deferred.holding)
            XCTAssertTrue(deferred.state.requiresPowerRestoration)
            XCTAssertEqual(deferred.state.pause, loss == nil ? nil : .ownership)
            XCTAssertEqual(deferred.state.powerOwnershipResetRequired, loss == nil ? nil : true)

            let blocked = await owner.request(confirmation)
            XCTAssertTrue(blocked.error?.contains("brightness") == true)
            XCTAssertFalse(FileManager.default.fileExists(atPath: client.runtimeDirectory.appendingPathComponent("update-resume-refused.json").path))
            if loss == nil { XCTAssertEqual(try client.startIntent(), before) }

            await platform.setManagedReadiness(true, loss: loss)
            await platform.setDisplayOffline(false)
            await owner.send(.tick(.init()))
            if let loss {
                let restored = try await waitForStatus(owner) { !$0.state.requiresPowerRestoration }
                XCTAssertEqual(restored.state.lastPowerOwnershipLoss, loss)
                XCTAssertFalse(restored.holding)
                let stale = await owner.request(.init(command: .start, startIntent: before))
                XCTAssertNotNil(stale.error)
                _ = try await request(.start, through: client)
            }
            _ = try await waitForHold(client)
            let ready = await owner.request(confirmation)
            XCTAssertNil(ready.error)
            let events = await platform.events
            XCTAssertEqual(events.filter { $0 != "display retry" }, ["acquire", "release", "acquire"])
            XCTAssertTrue(events.contains("display retry"))
        }
    }

    func testManagedNegativeDuringSupersededPolicyCleanupDoesNotRequireStart() async throws {
        let platform = UpdateHandoffPlatform()
        let (client, owner) = try await startProtection(platform)
        let before = try client.startIntent()
        let original = await owner.status().settings
        var edited = original
        edited.lock.toggle()
        await platform.setDisplayOffline(true)
        await platform.blockNextAcquire()
        await platform.blockNextRelease()
        addTeardownBlock {
            await platform.resumeAcquire()
            await platform.resumeRelease()
        }
        await owner.send(.settings(edited))
        await owner.send(.tick(.init()))
        for _ in 0..<100 {
            if await platform.acquireBlocked { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        guard await platform.acquireBlocked else { throw IPCError.invalid("missing policy update") }
        await owner.send(.settings(original))
        await owner.send(.tick(.init()))
        await platform.resumeAcquire()
        for _ in 0..<100 {
            if await platform.releaseBlocked { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        guard await platform.releaseBlocked else { throw IPCError.invalid("missing cleanup for superseded policy") }

        await platform.setManagedReadiness(false)
        var confirmation = ControllerRequest(command: .status)
        confirmation.confirmManagedResume = true
        let unconfirmed = await owner.request(confirmation)
        XCTAssertEqual(unconfirmed.error, ControllerStartup.startingMessage)
        await platform.resumeRelease()
        let deferred = try await waitForStatus(owner) { $0.message?.contains("Open the lid") == true }
        XCTAssertFalse(deferred.holding)
        XCTAssertNil(deferred.state.pause)
        XCTAssertEqual(try client.startIntent(), before)

        await platform.setManagedReadiness(true)
        await platform.setDisplayOffline(false)
        await owner.send(.tick(.init()))
        let resumed = try await waitForHold(client)
        XCTAssertEqual(resumed.settings, original)
        let events = await platform.events
        XCTAssertEqual(events.filter { $0 != "display retry" }, ["acquire", "acquire", "release", "acquire"])
    }

    func testInheritedDisplayDeferralChecksPreviousHelperBeforeLocalRetry() async throws {
        for helperFailure: String? in [nil, "simulated previous helper failure"] {
            let client = try makeClient()
            var state = ControllerState()
            state.powerRestorationPending = true
            try StateJournal.saveOwned(state, directory: client.runtimeDirectory)
            let platform = UpdateHandoffPlatform()
            await platform.setDisplayOffline(true)
            await platform.setPreviousRestorationFailure(helperFailure)
            let owner = try makeController(client, platform: platform)
            try await owner.start()
            let deferred = try await waitForStatus(owner) { $0.message != nil }
            XCTAssertEqual(deferred.state.pause, .stopped)
            XCTAssertTrue(deferred.state.requiresPowerRestoration)
            let events = await platform.events
            XCTAssertEqual(Array(events.prefix(2)), ["release", "confirm restoration"])

            await platform.setDisplayOffline(false)
            await owner.send(.tick(.init()))
            if let helperFailure {
                XCTAssertTrue(deferred.message?.contains(helperFailure) == true)
                XCTAssertFalse(deferred.message?.contains("Open the lid") == true)
                let blocked = await owner.request(.init(command: .prepareUpdate))
                XCTAssertTrue(blocked.error?.contains(helperFailure) == true)
                XCTAssertTrue(try StateJournal.load(directory: client.runtimeDirectory).requiresPowerRestoration)
                let after = await platform.events
                XCTAssertEqual(after, ["release", "confirm restoration"])
            } else {
                XCTAssertTrue(deferred.message?.contains("Open the lid") == true)
                let restored = try await waitForStatus(owner) { !$0.state.requiresPowerRestoration }
                XCTAssertEqual(restored.state.pause, .stopped)
                XCTAssertFalse(restored.holding)
                let after = await platform.events
                XCTAssertEqual(after.filter { $0 != "display retry" }, ["release", "confirm restoration"])
                XCTAssertTrue(after.contains("display retry"))
            }
        }
    }

    func testDeferredCleanupDoesNotEraseOrRepeatPolicyFailure() async throws {
        let platform = UpdateHandoffPlatform()
        let (client, owner) = try await startProtection(platform)
        let before = try client.startIntent()
        await platform.setDisplayOffline(true)
        await platform.failNextAcquire("simulated policy failure")
        var revised = await owner.status().settings
        revised.lock.toggle()
        await owner.send(.settings(revised))
        await owner.send(.tick(.init()))

        let failed = try await waitForStatus(owner) { $0.state.pause == .ownership }
        XCTAssertTrue(failed.message?.contains("simulated policy failure") == true)
        XCTAssertTrue(failed.message?.contains("Open the lid") == true)
        XCTAssertNotEqual(try client.startIntent(), before)
        let attempts = await platform.events.filter { $0 == "display retry" }.count
        _ = try await request(.start, through: client)
        await owner.send(.tick(.init()))
        for _ in 0..<100 {
            if await platform.events.filter({ $0 == "display retry" }).count > attempts { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        guard await platform.events.filter({ $0 == "display retry" }).count > attempts else {
            throw IPCError.invalid("missing display retry while offline")
        }

        await platform.setDisplayOffline(false)
        await owner.send(.tick(.init()))
        _ = try await waitForHold(client)
        let events = await platform.events
        XCTAssertEqual(events.filter { $0 != "display retry" }, ["acquire", "acquire", "release", "acquire"])
    }

    func testRefusedManagedResumeOnRacingOwnerCannotRearmAtApproval() async throws {
        // Login can win the ownership lock between the package gate opening
        // and finish-update. Its ordinary boot has no --after-update flag.
        let client = try await prepareUpdate(launchAtLogin: true)
        let platform = UpdateHandoffPlatform(sample: .init(setupReady: false))
        let login = try makeController(client, platform: platform)
        try await login.start()
        let before = try client.startIntent()
        let ordinary = try await request(.status, through: client)
        XCTAssertEqual(ordinary.state.pause, .setup)
        XCTAssertNil(ordinary.state.powerOwnershipResetRequired)
        var opened = 0
        do {
            try await ControllerStartup.ensure(afterUpdate: true, runtimeDirectory: client.runtimeDirectory, recoverDesktop: {
                opened += 1
                let connected = try await self.request(.status, through: client)
                XCTAssertEqual(connected.state.pause, .ownership)
            }) { _ in
                XCTFail("the running login owner must not be replaced")
            }
            XCTFail("the unavailable helper cannot confirm a managed restart")
        } catch {
            XCTAssertEqual(error.localizedDescription, ControllerStartup.managedResumeMessage)
        }
        XCTAssertEqual(opened, 1)
        var claim = ControllerRequest(command: .status)
        claim.claimDesktopHandoff = true
        XCTAssertNotEqual(try client.request(claim).desktopHandoff, true, "recovery opened explicitly")
        await login.send(.tick(.init(setupReady: true)))
        let approved = try await request(.status, through: client)
        XCTAssertEqual(approved.state.pause, .ownership)
        XCTAssertFalse(approved.holding)
        XCTAssertNotEqual(try client.startIntent(), before)
        XCTAssertNotNil(try client.request(.init(command: .start, startIntent: before)).error)
        XCTAssertNotNil(try client.request(.init(command: .beginForce, startIntent: client.startIntent())).error)
        _ = try await request(.prepareUpdate, through: client)
        let acquisitions = await platform.acquiredSettings
        XCTAssertTrue(acquisitions.isEmpty)
        let next = try makeController(client, platform: UpdateHandoffPlatform())
        try await next.start()
        let restarted = try await request(.status, through: client)
        XCTAssertEqual(restarted.state.powerOwnershipResetRequired, true)
        XCTAssertFalse(restarted.holding)
        _ = try await request(.start, through: client)
        _ = try await waitForHold(client)
    }

    func testManagedConfirmationRemovesOnlyTheRacingOwnersLoginPause() async throws {
        for prior: PauseReason? in [nil, .loginOptOut, .inactivity, .connectivity, .ownership, .crashLimit] {
            let client = try await prepareUpdate(launchAtLogin: false)
            let directory = client.runtimeDirectory
            if let prior {
                var state = try StateJournal.loadForUpdate(directory: directory)
                state.pause = prior
                try StateJournal.save(state, directory: directory)
                if prior == .connectivity {
                    let store = SettingsStore(url: directory.appendingPathComponent("config.json"))
                    var settings = try store.load()
                    settings.forever = false
                    settings.agent = false
                    try store.save(settings, expected: Data(contentsOf: store.url))
                }
            }
            let platform = UpdateHandoffPlatform()
            let owner = try makeController(client, platform: platform)
            try await owner.start()
            let login = try await request(.status, through: client)
            XCTAssertFalse(login.holding)
            if prior != .ownership && prior != .crashLimit { XCTAssertEqual(login.state.pause, .loginOptOut) }
            if prior == .connectivity { await owner.send(.normalWake) }
            for _ in 0..<2 {
                try await ControllerStartup.ensure(afterUpdate: true, runtimeDirectory: directory) { _ in
                    XCTFail("use the ordinary owner that won the race")
                }
                let status = try await request(.status, through: client)
                XCTAssertEqual(status.state.pause, prior)
                XCTAssertFalse(status.settings.launchAtLogin)
                XCTAssertTrue(status.state.desiredEnabled)
                if prior == nil { _ = try await waitForHold(client) }
                else { XCTAssertFalse(status.holding) }
            }
            _ = try await request(.prepareUpdate, through: client)
            let acquisitions = await platform.acquiredSettings
            XCTAssertEqual(acquisitions.count, prior == nil ? 1 : 0)
            XCTAssertEqual(try StateJournal.loadForUpdate(directory: directory).pause, prior)
        }
    }

    func testRacingLoginResumeHonorsBatterySleepStopAndNewOwnershipLoss() async throws {
        for gate in ["battery", "save", "sleep", "stop", "reset"] {
            let client = try await prepareUpdate(launchAtLogin: false)
            let platform = UpdateHandoffPlatform(sample: .init(onBattery: gate == "battery" || gate == "save",
                                                               batteryPercent: gate == "save" ? 25 : 10))
            let owner = try makeController(client, platform: platform)
            try await owner.start()
            await platform.setManagedReadiness(true, blocked: true, loss: gate == "reset" ? UUID() : nil)
            let finish = Task.detached {
                try await ControllerStartup.ensure(afterUpdate: true, runtimeDirectory: client.runtimeDirectory) { _ in
                    XCTFail("do not replace a running owner")
                }
            }
            addTeardownBlock { await platform.resumeConfirmation(); _ = await finish.result }
            for _ in 0..<100 {
                if await platform.confirmationBlocked { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            guard await platform.confirmationBlocked else { throw IPCError.invalid("missing managed check") }
            if gate == "stop" { _ = try await request(.stop, through: client) }
            if gate == "sleep" { await owner.send(.sleep) }
            if gate == "save" {
                let store = SettingsStore(url: client.runtimeDirectory.appendingPathComponent("config.json"))
                var settings = try store.load()
                settings.batteryBelow = 30
                try store.save(settings, expected: Data(contentsOf: store.url))
            }
            await platform.resumeConfirmation()
            try await finish.value
            let paused = try await request(.status, through: client)
            let expected: PauseReason
            switch gate {
            case "sleep": expected = .asleep
            case "stop": expected = .stopped
            case "reset": expected = .ownership
            default: expected = .battery
            }
            XCTAssertEqual(paused.state.pause, expected, gate)
            XCTAssertEqual(paused.state.desiredEnabled, gate != "stop")
            XCTAssertFalse(paused.holding)
            let events = await platform.events
            XCTAssertFalse(events.contains("acquire"), gate)
            if gate == "sleep" {
                await owner.send(.normalWake)
                _ = try await waitForHold(client)
            }
            _ = try await request(.prepareUpdate, through: client)
        }
    }

    func testSettingsCanOfferOneVisibleHandoffThroughARacingOwner() async throws {
        for alreadyListening in [true, false] {
            let client = try await prepareUpdate(launchAtLogin: true)
            let login = try makeController(client, platform: UpdateHandoffPlatform())
            if alreadyListening { try await login.start() }
            try await ControllerStartup.ensure(afterUpdate: true, runtimeDirectory: client.runtimeDirectory,
                                               recoverDesktop: { XCTFail("the published launcher handles success") }) { _ in
                XCTAssertFalse(alreadyListening)
                try await login.start()
            }
            var claim = ControllerRequest(command: .status)
            claim.claimDesktopHandoff = true
            _ = try await request(.status, through: client)
            XCTAssertEqual(try client.request(claim).desktopHandoff, true)
            XCTAssertNotEqual(try client.request(claim).desktopHandoff, true)
            try await ControllerStartup.ensure(afterUpdate: true, runtimeDirectory: client.runtimeDirectory) { _ in
                XCTFail("quiet update should find the same owner")
            }
            XCTAssertNotEqual(try client.request(claim).desktopHandoff, true)
            _ = try await request(.prepareUpdate, through: client)
        }
    }

    func testManagedConfirmationRejectsCachedReadinessAndRetiresAnyHold() async throws {
        for batteryPaused in [true, false] {
            let client = try await prepareUpdate(launchAtLogin: true)
            let platform = UpdateHandoffPlatform(sample: .init(onBattery: batteryPaused, batteryPercent: 5))
            let login = try makeController(client, platform: platform)
            try await login.start()
            if !batteryPaused { _ = try await waitForHold(client) }
            let earlier = try client.startIntent()
            // Ordinary sampling still returns the cached positive observation.
            let loss = batteryPaused ? nil : UUID()
            await platform.setManagedReadiness(false, loss: loss)
            let cached = try await request(.status, through: client)
            XCTAssertTrue(cached.sample.setupReady)
            XCTAssertEqual(cached.holding, !batteryPaused)
            let checks = await platform.managedChecks
            XCTAssertEqual(checks, 0)
            do {
                try await ControllerStartup.ensure(afterUpdate: true, runtimeDirectory: client.runtimeDirectory) { _ in
                    XCTFail("cannot displace the existing controller")
                }
                XCTFail("a cached sample cannot establish current managed readiness")
            } catch {
                XCTAssertEqual(error.localizedDescription, ControllerStartup.managedResumeMessage)
            }
            let confirmations = await platform.managedChecks
            XCTAssertEqual(confirmations, 1)
            let refused = try await request(.status, through: client)
            XCTAssertFalse(refused.holding)
            XCTAssertFalse(refused.sample.setupReady)
            XCTAssertEqual(refused.state.powerOwnershipResetRequired, true)
            if let loss { XCTAssertEqual(refused.state.lastPowerOwnershipLoss, loss) }
            XCTAssertNotEqual(try client.startIntent(), earlier)
            await platform.setManagedReadiness(true, loss: loss)
            await login.send(.tick(.init(setupReady: true, powerOwnershipLoss: loss)))
            do {
                try await ControllerStartup.ensure(afterUpdate: true, runtimeDirectory: client.runtimeDirectory) { _ in
                    XCTFail("a live refusal must not trigger a launch")
                }
                XCTFail("approval alone is not a successful managed restart")
            } catch {
                XCTAssertEqual(error.localizedDescription, ControllerStartup.managedResumeMessage)
            }
            let approved = try await request(.status, through: client)
            XCTAssertFalse(approved.holding)
            XCTAssertEqual(approved.state.pause, .ownership)
            _ = try await request(.prepareUpdate, through: client)
            let events = await platform.events
            XCTAssertEqual(events.filter { $0 == "acquire" }.count, batteryPaused ? 0 : 1)
            if !batteryPaused { XCTAssertTrue(events.contains("release")) }
        }
    }

    func testManagedLaunchChecksRegistrationBeforeAcquiringProtection() async throws {
        let client = try await prepareUpdate(launchAtLogin: true)
        let platform = UpdateHandoffPlatform()
        await platform.setManagedReadiness(false)
        let replacement = try makeController(client, platform: platform)
        do {
            try await replacement.start(afterUpdate: true)
            XCTFail("a healthy sample does not prove the registration is enabled")
        } catch {
            XCTAssertEqual(error.localizedDescription, ControllerStartup.managedResumeMessage)
        }
        let events = await platform.events
        XCTAssertFalse(events.contains("acquire"))
        let journal = try StateJournal.loadForUpdate(directory: client.runtimeDirectory, requireJournal: true)
        XCTAssertEqual(journal.powerOwnershipResetRequired, true)
        XCTAssertFalse(journal.requiresPowerRestoration)
        XCTAssertFalse(journal.uncleanShutdown)
    }

    func testStopDuringManagedConfirmationCannotBecomeARefusal() async throws {
        let client = try await prepareUpdate(launchAtLogin: true)
        let platform = UpdateHandoffPlatform(sample: .init(onBattery: true, batteryPercent: 5))
        let login = try makeController(client, platform: platform)
        try await login.start()
        await platform.setManagedReadiness(false, blocked: true)
        let finish = Task.detached {
            try await ControllerStartup.ensure(afterUpdate: true, runtimeDirectory: client.runtimeDirectory) { _ in
                XCTFail("cannot replace the live owner")
            }
        }
        addTeardownBlock { await platform.resumeConfirmation(); _ = await finish.result }
        for _ in 0..<100 {
            if await platform.confirmationBlocked { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let blocked = await platform.confirmationBlocked
        XCTAssertTrue(blocked)
        let stopped = try await request(.stop, through: client)
        await platform.resumeConfirmation()
        try await finish.value
        let settled = try await request(.status, through: client)
        XCTAssertEqual(settled.state.lastStopID, stopped.state.lastStopID)
        XCTAssertFalse(settled.state.desiredEnabled)
        XCTAssertNil(settled.state.powerOwnershipResetRequired)
        XCTAssertEqual(settled.state.pause, .stopped)
        _ = try await request(.prepareUpdate, through: client)
    }

    func testStopDuringManagedUpdatePreventsReacquiringProtection() async throws {
        let client = try await prepareUpdate()
        let stop = try await StopRecovery.stop(runtimeDirectory: client.runtimeDirectory)
        XCTAssertNil(stop, "Stop should use the offline journal during the gap")
        let journal = try StateJournal.load(directory: client.runtimeDirectory)
        XCTAssertFalse(journal.desiredEnabled)
        XCTAssertEqual(journal.pause, .stopped)

        let platform = UpdateHandoffPlatform()
        let replacement = try makeController(client, platform: platform)
        try await launch(replacement, through: client, afterUpdate: true)
        let stopped = try await request(.status, through: client)
        XCTAssertFalse(stopped.state.desiredEnabled)
        XCTAssertEqual(stopped.state.pause, .stopped)
        XCTAssertFalse(stopped.holding)
        let events = await platform.events
        XCTAssertTrue(events.isEmpty)
    }

    func testSleepDuringPrepareGatesReplacementUntilNormalWake() async throws {
        for maintenance in [false, true] {
            let (client, original, platform, reply) = try await startBlockedPrepare()
            await original.send(.sleep)
            if maintenance { await original.send(.maintenanceWake) }
            await platform.resumeRelease()
            let prepared = try await reply.value
            XCTAssertNil(prepared.error)
            let saved = try StateJournal.loadForUpdate(directory: client.runtimeDirectory)
            XCTAssertEqual(saved.awaitingNormalWake, true)
            XCTAssertEqual(saved.pause, maintenance ? .maintenanceWake : .asleep)
            XCTAssertTrue(saved.desiredEnabled)

            let store = SettingsStore(url: client.runtimeDirectory.appendingPathComponent("config.json"))
            var settings = try store.load()
            settings.forever = false
            settings.hotspot = true
            settings.hotspotSSID = "Synthetic"
            settings.hotspotAfter = 0
            try store.save(settings, expected: Data(contentsOf: store.url))
            var dark = MachineSample()
            dark.displayAwake = false
            let next = UpdateHandoffPlatform(sample: dark)
            let replacement = try makeController(client, platform: next)
            addTeardownBlock { await next.reapJoin() }
            try await launch(replacement, through: client, afterUpdate: true)
            await replacement.send(.tick(dark))
            let paused = await replacement.status()
            XCTAssertFalse(paused.holding)
            XCTAssertFalse(paused.verificationEligible)
            let before = await next.events
            let joining = await next.joinBlocked
            XCTAssertTrue(before.isEmpty)
            XCTAssertFalse(joining)
            await replacement.send(.normalWake)
            _ = try await waitForHold(client)
            for _ in 0..<100 {
                if await next.joinBlocked { break }
                try await Task.sleep(nanoseconds: 5_000_000)
            }
            let resumed = await next.events
            let joined = await next.joinBlocked
            await next.reapJoin()
            XCTAssertTrue(resumed.contains("verify"))
            XCTAssertTrue(joined)
        }
    }

    func testLegacyOfflineStopPreservesWakeGateForFreshStart() async throws {
        for managed in [true, false] {
            let (client, original) = try await startProtection(UpdateHandoffPlatform())
            await original.send(.sleep)
            await original.send(.maintenanceWake)
            _ = try await request(.prepareUpdate, through: client)
            // Published Stop replaces the pause and discards the newer fields.
            try StateJournal.save(ControllerState(), directory: client.runtimeDirectory)
            let store = SettingsStore(url: client.runtimeDirectory.appendingPathComponent("config.json"))
            try store.save(Settings(), expected: Data(contentsOf: store.url))
            let intent = try client.startIntent()
            var dark = MachineSample()
            dark.displayAwake = false
            let platform = UpdateHandoffPlatform(sample: dark)
            let replacement = try makeController(client, platform: platform)
            try await launch(replacement, through: client, afterUpdate: managed)
            let stopped = await replacement.status()
            XCTAssertFalse(stopped.state.desiredEnabled)
            let start = try client.request(.init(command: .start, startIntent: intent))
            XCTAssertNil(start.error)
            await replacement.send(.tick(dark))
            let paused = await replacement.status()
            XCTAssertEqual(paused.state.awaitingNormalWake, true)
            XCTAssertTrue(paused.state.desiredEnabled)
            XCTAssertFalse(paused.holding)
            XCTAssertFalse(paused.verificationEligible)
            let before = await platform.events
            XCTAssertFalse(before.contains("acquire"))
            XCTAssertFalse(before.contains("verify"))
            if managed {
                await replacement.send(.normalWake)
            } else {
                var awake = dark
                awake.displayAwake = true
                await replacement.send(.tick(awake))
            }
            _ = try await waitForHold(client)
            _ = try await request(.prepareUpdate, through: client)
            let saved = try StateJournal.loadForUpdate(directory: client.runtimeDirectory)
            XCTAssertNil(saved.awaitingNormalWake)
            let next = try makeController(client, platform: UpdateHandoffPlatform(sample: dark))
            try await next.start(afterUpdate: true)
            _ = try await waitForHold(client)
        }
    }

    func testForceDuringDarkReplacementWaitsForWakeAndRestoresPriorIntent() async throws {
        for prior in [PauseReason.stopped, .loginOptOut] {
            for interrupt: ControllerCommand? in [nil, .stop, .endForce] {
                let (client, original) = try await startProtection(UpdateHandoffPlatform())
                await original.send(.sleep)
                await original.send(.maintenanceWake)
                if prior == .stopped { _ = try await request(.stop, through: client) }
                else { await original.send(.login) }
                _ = try await request(.prepareUpdate, through: client)
                if prior == .stopped && interrupt == nil {
                    // Old offline Stop leaves only the independent wake marker.
                    try StateJournal.save(ControllerState(), directory: client.runtimeDirectory)
                }
                var dark = MachineSample()
                dark.displayAwake = false
                let platform = UpdateHandoffPlatform(sample: dark)
                let replacement = try makeController(client, platform: platform)
                try await launch(replacement, through: client, afterUpdate: true)
                let force = try client.request(.init(command: .beginForce, startIntent: client.startIntent()))
                XCTAssertNil(force.error)
                XCTAssertEqual(force.status?.forceMode, true)
                await replacement.send(.maintenanceWake)
                await replacement.send(.tick(dark))
                let waiting = await replacement.status()
                XCTAssertTrue(waiting.state.requiresNormalWake)
                XCTAssertFalse(waiting.holding)
                XCTAssertFalse(waiting.verificationEligible)
                let saved = try await replacement.persistedStateForTest(directory: client.runtimeDirectory)
                XCTAssertEqual(saved.pause, prior)
                XCTAssertEqual(saved.desiredEnabled, prior == .loginOptOut)
                let before = await platform.events
                XCTAssertFalse(before.contains("acquire"))
                if let interrupt { _ = try await request(interrupt, through: client) }
                await replacement.send(.normalWake)
                await replacement.send(.tick(.init()))
                if interrupt == nil {
                    let awake = await replacement.status()
                    XCTAssertNil(awake.state.pause, "Force remained blocked by \(prior) after normal wake")
                    let held = try await waitForHold(client)
                    XCTAssertEqual(held.forceMode, true)
                    XCTAssertFalse(held.verificationEligible)
                    _ = try await request(.endForce, through: client)
                }
                let finished = try await request(.prepareUpdate, through: client)
                XCTAssertEqual(finished.forceMode, false)
                let final = try StateJournal.loadForUpdate(directory: client.runtimeDirectory)
                XCTAssertEqual(final.pause, interrupt == .stop ? .stopped : prior)
                XCTAssertEqual(final.desiredEnabled, prior == .loginOptOut && interrupt != .stop)
                let events = await platform.events
                XCTAssertEqual(events.filter { $0 == "acquire" }.count, interrupt == nil ? 1 : 0)
                XCTAssertFalse(events.contains("verify"))
            }
        }
    }

    func testAutomaticPausesSurviveForceExitAndManagedReplacementUntilRecovery() async throws {
        for reason in [PauseReason.inactivity, .connectivity] {
            for exit in ["end", "replace", "setup", "stop", "recoverDuringForce"] {
                let client = try makeClient()
                var settings = Settings()
                settings.agent = reason == .inactivity
                settings.internet = reason == .connectivity
                // Reach a real pause without waiting for the wall-clock grace.
                let now = Date()
                var engine = MonitorEngine(settings: settings)
                _ = engine.handle(.start, now: now)
                for offset in [1000.0, 1100, 1300, 1700] {
                    _ = engine.handle(.tick(.init()), now: now.addingTimeInterval(offset))
                }
                XCTAssertEqual(engine.state.pause, reason)
                XCTAssertFalse(engine.holding)
                try StateJournal.save(engine.journalState, directory: client.runtimeDirectory)
                let store = SettingsStore(url: client.runtimeDirectory.appendingPathComponent("config.json"))
                try store.save(settings, expected: nil)
                var platform = UpdateHandoffPlatform()
                var owner = try makeController(client, platform: platform)
                try await owner.start(afterUpdate: true)
                if exit == "setup" { await owner.send(.tick(.init(setupReady: false))) }
                let force = try client.request(.init(command: .beginForce, startIntent: client.startIntent()))
                XCTAssertNil(force.error)
                if exit == "setup" {
                    XCTAssertFalse(force.status?.holding == true)
                    await owner.send(.tick(.init()))
                }
                let held = try await waitForHold(client)
                XCTAssertEqual(held.forceMode, true)
                XCTAssertFalse(held.verificationEligible)
                let saved = try await owner.persistedStateForTest(directory: client.runtimeDirectory)
                XCTAssertEqual(saved.pause, reason, "a replacement must recover the original pause")
                if exit == "stop" {
                    _ = try await request(.stop, through: client)
                    await owner.send(.normalWake)
                    let stopped = try await request(.prepareUpdate, through: client)
                    XCTAssertEqual(stopped.state.pause, .stopped)
                    continue
                }
                if exit == "recoverDuringForce" {
                    if reason == .inactivity {
                        await owner.send(.sleep)
                        await owner.send(.maintenanceWake)
                        await owner.send(.normalWake)
                    } else {
                        settings.internet = false
                        settings.forever = true
                        await owner.send(.settings(settings))
                        await owner.send(.tick(.init()))
                    }
                    _ = try await request(.endForce, through: client)
                    _ = try await waitForHold(client)
                    _ = try await request(.prepareUpdate, through: client)
                    continue
                }
                if exit == "replace" {
                    _ = try await request(.prepareUpdate, through: client)
                    platform = UpdateHandoffPlatform()
                    owner = try makeController(client, platform: platform)
                }
                if reason == .connectivity {
                    await platform.blockNextVerification()
                    addTeardownBlock { [platform] in await platform.finishVerification() }
                }
                if exit == "replace" { try await launch(owner, through: client, afterUpdate: true) }
                else { _ = try await request(.endForce, through: client) }
                await owner.send(.tick(.init(agentActive: true)))
                if reason == .connectivity {
                    for _ in 0..<100 {
                        if await platform.verificationBlocked { break }
                        try await Task.sleep(nanoseconds: 5_000_000)
                    }
                    let checking = await platform.verificationBlocked
                    XCTAssertTrue(checking)
                }
                let paused = try await request(.status, through: client)
                XCTAssertEqual(paused.state.pause, reason)
                XCTAssertFalse(paused.holding)
                XCTAssertEqual(paused.forceMode, false)
                if reason == .inactivity { await owner.send(.normalWake) }
                else { await platform.finishVerification() }
                _ = try await waitForHold(client)
                _ = try await request(.prepareUpdate, through: client)
            }
        }
    }

    private func startOfflineRun(_ client: ControllerClient, saved: Settings) async throws -> ControllerService {
        let store = SettingsStore(url: client.runtimeDirectory.appendingPathComponent("config.json"))
        try store.save(saved, expected: nil)
        var run = Settings()
        run.agent = false
        run.grace = 0
        run.retries = 0
        let owner = try makeController(client, platform: UpdateHandoffPlatform())
        try await owner.start()
        let start = try client.request(.init(command: .start, settings: run, startIntent: client.startIntent()))
        XCTAssertNil(start.error)
        _ = try await waitForHold(client)
        for _ in 0..<100 {
            if await owner.status().state.internet == .unavailable { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        // A new observation triggers evaluation after the zero grace period.
        await owner.send(.tick(.init(agentObservation: .active)))
        let paused = await owner.status()
        XCTAssertEqual(paused.state.internet, .unavailable)
        XCTAssertEqual(paused.state.pause, .connectivity)
        return owner
    }

    func testReplacementDropsObsoleteRunConnectivityPauseUnderSavedAgentPolicy() async throws {
        for safety in [PauseReason?.none, .setup, .battery] {
            let client = try makeClient()
            var saved = Settings()
            saved.internet = false
            let owner = try await startOfflineRun(client, saved: saved)
            XCTAssertNil(try client.request(.init(command: .beginForce, startIntent: client.startIntent())).error)
            _ = try await waitForHold(client)
            let sample = safety == .battery ? MachineSample(onBattery: true, batteryPercent: 5) :
                MachineSample(setupReady: safety != .setup, agentObservation: .active)
            await owner.send(.tick(sample))
            _ = try await request(.prepareUpdate, through: client)
            let journal = try StateJournal.loadForUpdate(directory: client.runtimeDirectory)
            XCTAssertEqual(journal.pause, safety ?? .connectivity)
            if safety != nil { XCTAssertEqual(journal.resumePause, .connectivity) }

            let platform = UpdateHandoffPlatform(sample: sample)
            let replacement = try makeController(client, platform: platform)
            // Only an ordinary relaunch may resume automatically after setup.
            // The managed refusal case requires an explicit Start instead.
            try await launch(replacement, through: client, afterUpdate: safety != .setup)
            let restored = await replacement.status()
            XCTAssertEqual(restored.settings, saved)
            XCTAssertEqual(restored.state.pause, safety)
            XCTAssertNil(restored.state.resumePause)
            XCTAssertFalse(restored.verificationEligible)
            if safety != nil { XCTAssertFalse(restored.holding) }
            await replacement.send(.tick(.init(agentObservation: .active)))
            _ = try await waitForHold(client)
            let events = await platform.events
            XCTAssertEqual(events, ["acquire"])
            _ = try await request(.prepareUpdate, through: client)
        }
    }

    func testInferenceCannotSpendNewGraceOverAnUnverifiedPause() async throws {
        for change in ["end", "wake", "setup", "force", "stop", "verified", "disableInternet"] {
            let client = try makeClient()
            var saved = Settings()
            saved.localInference = true
            saved.agent = false
            _ = try await startOfflineRun(client, saved: saved)
            _ = try await request(.prepareUpdate, through: client)
            let platform = UpdateHandoffPlatform()
            let owner = try makeController(client, platform: platform)
            try await launch(owner, through: client, afterUpdate: true)
            if change == "wake" || change == "verified" {
                await owner.send(.sleep)
                if change == "verified" {
                    await platform.blockNextVerification()
                    addTeardownBlock { await platform.finishVerification() }
                }
                await owner.send(.normalWake)
            }
            let paused = await owner.status()
            XCTAssertEqual(paused.settings.grace, 900)
            XCTAssertEqual(paused.state.pause, .connectivity)
            let begin = try client.request(.init(command: .inferenceBegin, inference: .init(runtime: .mlx, model: "Synthetic")))
            let token = try XCTUnwrap(begin.inferenceToken)
            let active = try await waitForHold(client)
            XCTAssertNil(active.state.pause)
            XCTAssertFalse(active.state.lastInternetVerified)
            switch change {
            case "stop":
                _ = try await request(.stop, through: client)
            case "setup":
                await owner.send(.tick(.init(setupReady: false)))
                await owner.send(.tick(.init()))
            case "force":
                XCTAssertNil(try client.request(.init(command: .beginForce, startIntent: client.startIntent())).error)
                _ = try await request(.endForce, through: client)
            default:
                if change == "verified" {
                    for _ in 0..<100 {
                        if await platform.verificationBlocked { break }
                        try await Task.sleep(for: .milliseconds(5))
                    }
                    await platform.finishVerification()
                    for _ in 0..<100 {
                        if await owner.status().state.lastInternetVerified { break }
                        try await Task.sleep(for: .milliseconds(5))
                    }
                    let verified = await owner.status()
                    XCTAssertTrue(verified.state.lastInternetVerified)
                } else if change == "disableInternet" {
                    saved.internet = false
                    saved.agent = true
                    let store = SettingsStore(url: client.runtimeDirectory.appendingPathComponent("config.json"))
                    let commit = try store.commit(saved, expected: Data(contentsOf: store.url))
                    XCTAssertNil(try client.request(commit.request).error)
                    await owner.send(.tick(.init(agentObservation: .active)))
                }
                XCTAssertNil(try client.request(.init(command: .inferenceEnd, inferenceToken: token)).error)
            }
            let ended = await owner.status()
            if change == "verified" || change == "disableInternet" {
                XCTAssertNil(ended.state.pause)
                XCTAssertNil(ended.state.resumePause)
                _ = try await waitForHold(client)
            } else {
                XCTAssertEqual(ended.state.pause, change == "stop" ? .stopped : .connectivity, change)
                XCTAssertFalse(ended.holding, change)
            }
            _ = try await request(.prepareUpdate, through: client)
        }
    }

    func testReplacementDuringInferenceRetainsUnverifiedConnectivity() async throws {
        let client = try makeClient()
        var saved = Settings()
        saved.localInference = true
        _ = try await startOfflineRun(client, saved: saved)
        let retired = try await request(.prepareUpdate, through: client)
        XCTAssertEqual(retired.state.internet, .stale)
        let outage = try XCTUnwrap(retired.state.outage)
        let owner = try makeController(client, platform: UpdateHandoffPlatform())
        try await launch(owner, through: client, afterUpdate: true)
        let begin = try client.request(.init(command: .inferenceBegin, inference: .init(runtime: .mlx, model: "Synthetic")))
        XCTAssertNotNil(begin.inferenceToken)
        _ = try await waitForHold(client)
        let journal = try await owner.persistedStateForTest(directory: client.runtimeDirectory)
        XCTAssertEqual(journal.pause, .connectivity)
        _ = try await request(.prepareUpdate, through: client)
        let platform = UpdateHandoffPlatform(sample: .init(agentObservation: .active))
        let replacement = try makeController(client, platform: platform)
        try await launch(replacement, through: client, afterUpdate: true)
        let status = await replacement.status()
        XCTAssertEqual(status.state.pause, .connectivity)
        XCTAssertEqual(status.state.outage, outage)
        XCTAssertFalse(status.holding)
        let events = await platform.events
        XCTAssertFalse(events.contains("acquire"))
    }

    func testNumericPolicyCanRecoverOfflineOnlyWithRealAgentActivity() async throws {
        for requirement in [Requirement.count(1), .count(2), .all] {
            for legacy in [false, true] {
                let client = try makeClient()
                var saved = Settings()
                saved.requirement = requirement
                _ = try await startOfflineRun(client, saved: saved)
                _ = try await request(.prepareUpdate, through: client)
                let replacement = try makeController(client, platform: UpdateHandoffPlatform())
                try await launch(replacement, through: client, afterUpdate: true)
                if !legacy {
                    await replacement.send(.tick(.init(agentActive: true, agentObservation: .checking)))
                    await replacement.send(.tick(.init(agentObservation: .idle)))
                }
                let pending = await replacement.status()
                XCTAssertEqual(pending.state.pause, .connectivity)
                XCTAssertFalse(pending.holding)
                await replacement.send(.tick(.init(agentActive: true, agentObservation: legacy ? nil : .active)))
                let observed = await replacement.status()
                XCTAssertFalse(observed.state.lastInternetVerified)
                XCTAssertNotNil(observed.state.outage)
                if requirement == .count(1) {
                    XCTAssertNil(observed.state.pause)
                    _ = try await waitForHold(client)
                } else {
                    XCTAssertEqual(observed.state.pause, .connectivity)
                    XCTAssertFalse(observed.holding)
                }
                _ = try await request(.prepareUpdate, through: client)
            }
        }
    }

    func testForceRejectionAfterStopClearsWhenStartRestoresEligibility() async throws {
        for crash in [false, true] {
            let (client, owner) = try await startProtection(UpdateHandoffPlatform())
            if crash {
                for _ in 0..<4 { await owner.send(.crashed) }
            } else {
                await owner.send(.tick(.init(powerOwnershipLoss: UUID())))
            }
            _ = try await request(.stop, through: client)
            let rejected = try client.request(.init(command: .beginForce, startIntent: client.startIntent()))
            var feedback = GUIControllerFeedback()
            feedback.complete(.beginForce, rejected)
            XCTAssertEqual(feedback.status?.forceMode, false)
            XCTAssertTrue(feedback.forceError?.contains("Choose Start") == true)
            XCTAssertEqual(feedback.forceHint, rejected.error)
            feedback.observe(.init(error: "Connection lost"))
            XCTAssertEqual(feedback.error, "Connection lost")
            XCTAssertEqual(feedback.forceError, rejected.error)
            feedback.observe(try client.request(.init(command: .status)))
            XCTAssertEqual(feedback.error, rejected.error)
            XCTAssertEqual(feedback.forceHint, rejected.error)
            if crash { await owner.send(.sleep) }
            _ = try await request(.start, through: client)
            if crash {
                feedback.observe(try client.request(.init(command: .status)))
                XCTAssertEqual(feedback.status?.holding, false)
                XCTAssertNil(feedback.forceError)
                await owner.send(.normalWake)
            }
            let active = try await waitForHold(client)
            feedback.observe(.init(status: active))
            XCTAssertNil(feedback.error, "Start has cleared the specific recovery requirement")
            XCTAssertNil(feedback.forceError)
            XCTAssertEqual(feedback.status?.forceMode, false)
            XCTAssertEqual(feedback.forceHint, "Pause automatic checks until you turn it off.")
            feedback.complete(.beginForce, try client.request(.init(command: .beginForce, startIntent: client.startIntent())))
            XCTAssertEqual(feedback.status?.forceMode, true)
            XCTAssertNil(feedback.error)
            XCTAssertEqual(feedback.forceHint, "Automatic checks are paused.")
        }
    }

    func testFreshForceReportsWhenOnlyStartCanAuthorizeProtection() async throws {
        for reason in [PauseReason.stopped, .ownership, .crashLimit] {
            let client = try makeClient()
            let owner = try makeController(client, platform: UpdateHandoffPlatform())
            try await owner.start()
            _ = try await request(.start, through: client)
            _ = try await waitForHold(client)
            if reason == .crashLimit {
                for _ in 0..<4 { await owner.send(.crashed) }
            } else {
                await owner.send(.tick(.init(powerOwnershipLoss: UUID())))
                if reason == .stopped { _ = try await request(.stop, through: client) }
            }
            _ = try await request(.prepareUpdate, through: client)
            let platform = UpdateHandoffPlatform()
            let replacement = try makeController(client, platform: platform)
            try await launch(replacement, through: client, afterUpdate: true)
            let fresh = try client.startIntent()
            let force = try client.request(.init(command: .beginForce, startIntent: fresh))
            XCTAssertTrue(force.error?.contains("Start") == true, reason.rawValue)
            XCTAssertEqual(force.status?.state.pause, reason)
            XCTAssertEqual(force.status?.forceMode, false)
            XCTAssertEqual(try client.startIntent(), fresh)
            let before = await platform.events
            XCTAssertFalse(before.contains("acquire"))
            XCTAssertNil(try client.request(.init(command: .start, startIntent: fresh)).error)
            _ = try await waitForHold(client)
            let allowed = try client.request(.init(command: .beginForce, startIntent: client.startIntent()))
            XCTAssertNil(allowed.error)
            XCTAssertEqual(allowed.status?.forceMode, true)
            _ = try await request(.prepareUpdate, through: client)
        }
    }

    func testLegacyOfflineStopCannotEraseOwnershipResetOrAcknowledgeItForForce() async throws {
        for managed in [true, false] {
            let (client, owner) = try await startProtection(UpdateHandoffPlatform())
            let directory = client.runtimeDirectory
            let loss = UUID()
            await owner.send(.tick(.init(powerOwnershipLoss: loss)))
            let prepared = try await request(.prepareUpdate, through: client)
            XCTAssertEqual(prepared.state.pause, .ownership)
            // The 0.1.5 offline writer knows neither the observation nor the
            // pending acknowledgement. A legacy helper cannot report it again.
            try StateJournal.save(ControllerState(), directory: directory)
            if !managed { try OfflineController.stop(runtimeDirectory: directory) }
            let fresh = try client.startIntent()
            let platform = UpdateHandoffPlatform()
            let replacement = try makeController(client, platform: platform)
            try await replacement.start(afterUpdate: managed)
            await replacement.send(.normalWake)
            let force = try client.request(.init(command: .beginForce, startIntent: fresh))
            XCTAssertTrue(force.error?.contains("Start") == true)
            XCTAssertEqual(force.status?.state.pause, .stopped)
            XCTAssertEqual(force.status?.state.powerOwnershipResetRequired, true)
            XCTAssertEqual(fresh.lastPowerOwnershipLoss, loss)
            let stale = ControllerStartIntent(lastStop: fresh.lastStop)
            XCTAssertNotNil(try client.request(.init(command: .start, startIntent: stale)).error)
            let events = await platform.events
            XCTAssertFalse(events.contains("acquire"))
            XCTAssertNil(try client.request(.init(command: .start, startIntent: fresh)).error)
            _ = try await waitForHold(client)
            _ = try await request(.prepareUpdate, through: client)
            // Repeating the legacy rewrite must not undo a real acknowledgement.
            try StateJournal.save(ControllerState(), directory: directory)
            let resumed = try makeController(client, platform: UpdateHandoffPlatform())
            try await resumed.start(afterUpdate: true)
            let acknowledged = try client.startIntent()
            XCTAssertEqual(acknowledged.lastPowerOwnershipLoss, loss)
            XCTAssertNil(try client.request(.init(command: .beginForce, startIntent: acknowledged)).error)
            _ = try await waitForHold(client)
        }
    }

    func testLegacyOwnershipPauseStillRequiresStartAfterStopAndReplacement() async throws {
        for stop in ["live", "offline", "legacyRewrite", "none"] {
            let client = try makeClient()
            let directory = client.runtimeDirectory
            let stale = try client.startIntent()
            // 0.1.5 could report a lost lease without recording an observation.
            var legacy = ControllerState()
            legacy.desiredEnabled = true
            legacy.pause = .ownership
            try StateJournal.save(legacy, directory: directory)
            let observed = try client.startIntent()
            if stop == "offline" { try OfflineController.stop(runtimeDirectory: directory) }
            let platform = UpdateHandoffPlatform()
            var owner = try makeController(client, platform: platform)
            try await owner.start(afterUpdate: stop != "offline")
            if stop == "live" { _ = try await request(.stop, through: client) }
            if stop == "legacyRewrite" {
                _ = try await request(.prepareUpdate, through: client)
                try StateJournal.save(ControllerState(), directory: directory)
                owner = try makeController(client, platform: platform)
                try await owner.start(afterUpdate: true)
            }
            let fresh = try client.startIntent()
            let force = try client.request(.init(command: .beginForce, startIntent: fresh))
            XCTAssertTrue(force.error?.contains("Start") == true, stop)
            XCTAssertEqual(force.status?.state.powerOwnershipResetRequired, true)
            XCTAssertEqual(force.status?.state.pause, stop == "none" ? .ownership : .stopped)
            XCTAssertNotNil(try client.request(.init(command: .start, startIntent: stale)).error)
            XCTAssertNotNil(observed.lastPowerOwnershipLoss)
            XCTAssertEqual(fresh.lastPowerOwnershipLoss, observed.lastPowerOwnershipLoss)
            if stop == "none" { XCTAssertEqual(fresh, observed) }
            let events = await platform.events
            XCTAssertFalse(events.contains("acquire"))
            XCTAssertNil(try client.request(.init(command: .start, startIntent: fresh)).error)
            _ = try await waitForHold(client)
            _ = try await request(.prepareUpdate, through: client)
        }
    }

    func testFailedReacquireCannotReuseThePreviousOwnershipConsent() async throws {
        let token = UUID()
        let sample = MachineSample(powerOwnershipLoss: token)
        let platform = UpdateHandoffPlatform(sample: sample)
        let client = try makeClient()
        var owner = try makeController(client, platform: platform)
        try await owner.start()
        let first = try client.startIntent()
        XCTAssertEqual(first.lastPowerOwnershipLoss, token)
        _ = try await request(.start, through: client)
        _ = try await waitForHold(client)
        // A failed policy update need not return a new helper reset token.
        // A cached sample, and even a later reply, can still carry the old one.
        await owner.send(.ownershipLost)
        await owner.send(.tick(sample))
        let pending = try client.startIntent()
        XCTAssertNotEqual(first, pending)
        _ = try await request(.prepareUpdate, through: client)
        owner = try makeController(client, platform: platform)
        try await owner.start(afterUpdate: true)
        XCTAssertEqual(try client.startIntent(), pending)
        XCTAssertNotNil(try client.request(.init(command: .start, startIntent: first)).error)
        _ = try await request(.stop, through: client)
        XCTAssertNotNil(try client.request(.init(command: .beginForce, startIntent: client.startIntent())).error)
        _ = try await request(.start, through: client)
        _ = try await waitForHold(client)
        _ = try await request(.prepareUpdate, through: client)
    }

    func testInterruptedOwnershipCommitCannotAcknowledgeOrForgetTheReset() throws {
        let client = try makeClient()
        let directory = client.runtimeDirectory
        var engine = MonitorEngine()
        _ = engine.handle(.start, now: Date())
        _ = engine.handle(.lifecycleStopped, now: Date())
        let enabled = engine.state
        let loss = UUID()
        XCTAssertTrue(engine.observePowerOwnershipLoss(loss))
        try StateJournal.saveOwned(engine.state, directory: directory)
        // Crash after the reset record, before state.json; then after the
        // explicit Start journal, before the matching acknowledgement.
        _ = engine.handle(.start, now: Date())
        for interrupted in [enabled, engine.state] {
            try StateJournal.save(interrupted, directory: directory)
            XCTAssertEqual(try client.startIntent().lastPowerOwnershipLoss, loss)
            let recovered = try StateJournal.load(directory: directory)
            XCTAssertEqual(recovered.pause, .ownership)
            XCTAssertEqual(recovered.powerOwnershipResetRequired, true)
            XCTAssertEqual(try StateJournal.loadForReopen(directory: directory), recovered)
        }
        try StateJournal.saveOwned(engine.state, directory: directory)
        XCTAssertEqual(try StateJournal.load(directory: directory), engine.state)
        try StateJournal.save(ControllerState(), directory: directory)
        let stopped = try StateJournal.load(directory: directory)
        XCTAssertNil(stopped.powerOwnershipResetRequired)
        XCTAssertEqual(stopped.ownershipRecoveryPending, true)
        engine.confirmOwnershipRecovery()
        try StateJournal.saveOwned(engine.state, directory: directory)
        try StateJournal.save(ControllerState(), directory: directory)
        XCTAssertNil(try StateJournal.load(directory: directory).ownershipRecoveryPending)
        let record = directory.appendingPathComponent("ownership.json")
        try Data("{}".utf8).write(to: record)
        XCTAssertThrowsError(try client.startIntent())
        XCTAssertThrowsError(try StateJournal.loadForReopen(directory: directory))
    }

    @MainActor func testOrderlyDesktopExitWaitsForStopAndDrainsOnlyItsOwnController() async throws {
        let platform = UpdateHandoffPlatform()
        let (client, owner) = try await startProtection(platform, launchAtLogin: true)
        let observer = DesktopTermination()
        let closed = try XCTUnwrap(observer.request(connecting: nil, owner: { nil }))
        await closed.value
        let active = try await request(.status, through: client)
        XCTAssertTrue(active.holding)

        let desktop = DesktopTermination()
        desktop.beginStop()
        let closing = try XCTUnwrap(desktop.request(connecting: nil, owner: { owner }))
        XCTAssertNil(desktop.request(connecting: nil, owner: { owner }))
        let stopped = try await request(.stop, through: client)
        desktop.finishStop()
        await closing.value
        let saved = try StateJournal.loadForUpdate(directory: client.runtimeDirectory)
        XCTAssertFalse(saved.desiredEnabled)
        XCTAssertEqual(saved.lastStopID, stopped.state.lastStopID)
        XCTAssertFalse(saved.uncleanShutdown)
        let events = await platform.events
        XCTAssertEqual(events.filter { $0 == "release" }.count, 1)
    }

    @MainActor func testFailedDesktopForceExitKeepsOffAndChargesPendingRestoration() async throws {
        let client = try makeClient()
        var saved = ControllerState()
        saved.recordStop()
        saved.uncleanShutdown = true
        saved.powerRestorationPending = false
        saved.crashRestarts = 3
        try StateJournal.save(saved, directory: client.runtimeDirectory)
        let platform = UpdateHandoffPlatform()
        let owner = try makeController(client, platform: platform)
        try await owner.start()
        _ = try await request(.beginForce, through: client)
        _ = try await waitForHold(client)
        await platform.failNextRelease()
        let drain = try XCTUnwrap(DesktopTermination().request(connecting: nil, owner: { owner }))
        await drain.value
        XCTAssertThrowsError(try StateJournal.loadForUpdate(directory: client.runtimeDirectory))
        let dirty = try StateJournal.load(directory: client.runtimeDirectory)
        XCTAssertTrue(dirty.uncleanShutdown)
        XCTAssertTrue(dirty.requiresPowerRestoration)
        XCTAssertFalse(dirty.desiredEnabled)
        XCTAssertEqual(dirty.lastStopID, saved.lastStopID)
        let replacement = try makeController(client, platform: platform)
        try await replacement.start()
        let restored = try await request(.prepareUpdate, through: client)
        XCTAssertEqual(restored.state.crashRestarts, 4)
        XCTAssertNotNil(restored.state.lastCrashLimit)
        let clean = try StateJournal.loadForUpdate(directory: client.runtimeDirectory)
        XCTAssertFalse(clean.desiredEnabled)
        XCTAssertEqual(clean.lastCrashLimit, restored.state.lastCrashLimit)
        let events = await platform.events
        XCTAssertEqual(events.filter { $0 == "acquire" }.count, 1)
        XCTAssertTrue(events.contains("confirm restoration"))
    }

    @MainActor func testDesktopExitDuringBootPreservesIntentWithoutAcquiringOrCertifyingEarly() async throws {
        let client = try makeClient()
        var saved = ControllerState()
        saved.desiredEnabled = true
        saved.pause = nil
        saved.powerRestorationPending = true
        try StateJournal.save(saved, directory: client.runtimeDirectory)
        let platform = UpdateHandoffPlatform()
        let owner = try makeController(client, platform: platform)
        let desktop = DesktopTermination()
        await platform.blockNextSample()
        await platform.blockNextRelease()
        let connecting = Task { @MainActor () -> ControllerResponse in
            do { try await owner.start(desktopIsExiting: { desktop.requested }) }
            catch { return .init(error: error.localizedDescription) }
            return .init(status: await owner.status())
        }
        addTeardownBlock {
            await platform.resumeSample()
            await platform.resumeRelease()
            _ = await connecting.value
        }
        for _ in 0..<200 {
            if await platform.sampleBlocked { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        guard await platform.sampleBlocked else { throw IPCError.invalid("startup did not reach the first sample") }
        let drain = try XCTUnwrap(desktop.request(connecting: connecting, owner: { owner }))
        await platform.resumeSample()
        for _ in 0..<200 {
            if await platform.releaseBlocked { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        guard await platform.releaseBlocked else { throw IPCError.invalid("exit did not wait for restoration") }
        XCTAssertThrowsError(try StateJournal.loadForUpdate(directory: client.runtimeDirectory))
        let dirty = try StateJournal.load(directory: client.runtimeDirectory)
        XCTAssertTrue(dirty.uncleanShutdown)
        XCTAssertTrue(dirty.requiresPowerRestoration)
        await platform.resumeRelease()
        await drain.value
        let result = await connecting.value
        XCTAssertNil(result.error)
        let clean = try StateJournal.loadForUpdate(directory: client.runtimeDirectory)
        XCTAssertTrue(clean.desiredEnabled)
        XCTAssertFalse(clean.uncleanShutdown)
        XCTAssertFalse(clean.requiresPowerRestoration)
        let events = await platform.events
        XCTAssertFalse(events.contains("acquire"))
        XCTAssertTrue(events.contains("confirm restoration"))
    }

    private func interruptAtInitialSample(_ client: ControllerClient, platform: UpdateHandoffPlatform) async throws -> ControllerState {
        let owner = try makeController(client, platform: platform)
        await platform.blockNextSample()
        let starting = Task { try await owner.start() }
        for _ in 0..<200 {
            if await platform.sampleBlocked { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        let blocked = await platform.sampleBlocked
        let pending = Result { try StateJournal.load(directory: client.runtimeDirectory) }
        starting.cancel()
        await platform.resumeSample()
        do { try await starting.value; XCTFail("interrupted startup succeeded") }
        catch is CancellationError {}
        XCTAssertTrue(blocked)
        return try pending.get()
    }

    func testIdleOffStartupCannotExhaustProtectionRestartsOrBlockForce() async throws {
        let client = try makeClient()
        var state = ControllerState()
        state.recordStop()
        state.crashRestarts = 3
        state.uncleanShutdown = true
        state.powerRestorationPending = false
        try StateJournal.save(state, directory: client.runtimeDirectory)
        let platform = UpdateHandoffPlatform()
        for _ in 0..<5 {
            let pending = try await interruptAtInitialSample(client, platform: platform)
            XCTAssertTrue(pending.uncleanShutdown)
            XCTAssertEqual(pending.lastStopID, state.lastStopID)
            XCTAssertFalse(pending.desiredEnabled)
            XCTAssertNil(pending.lastCrashLimit)
        }
        let next = try makeController(client, platform: platform)
        try await next.start()
        let events = await platform.events
        XCTAssertFalse(events.contains("acquire"))
        let forced = try await request(.beginForce, through: client)
        XCTAssertEqual(forced.forceMode, true)
        _ = try await waitForHold(client)
        await next.shutdown(preserveIntent: true)
        let saved = try StateJournal.loadForUpdate(directory: client.runtimeDirectory)
        XCTAssertFalse(saved.desiredEnabled)
        XCTAssertEqual(saved.lastStopID, state.lastStopID)
    }

    func testInterruptedStartupConsumesRestartBeforeSampling() async throws {
        let client = try makeClient()
        var saved = ControllerState()
        saved.desiredEnabled = true
        saved.pause = nil
        saved.powerRestorationPending = false
        try StateJournal.save(saved, directory: client.runtimeDirectory)
        let stale = try client.startIntent()
        let platform = UpdateHandoffPlatform()
        var attempts: [Int] = []
        for _ in 0...4 {
            let pending = try await interruptAtInitialSample(client, platform: platform)
            XCTAssertTrue(pending.uncleanShutdown)
            XCTAssertFalse(pending.requiresPowerRestoration)
            attempts.append(pending.crashRestarts)
        }
        let exhausted = try client.startIntent()
        let next = try makeController(client, platform: platform)
        try await next.start()
        let status = try await request(.status, through: client)
        XCTAssertEqual(attempts, [0, 1, 2, 3, 4])
        XCTAssertNotEqual(exhausted, stale)
        XCTAssertEqual(status.state.lastCrashLimit, exhausted.lastCrashLimit)
        XCTAssertEqual(status.state.pause, .crashLimit)
        let events = await platform.events
        XCTAssertTrue(events.isEmpty)
        XCTAssertNotNil(try client.request(.init(command: .start, startIntent: stale)).error)
        _ = try await request(.start, through: client)
        let active = try await waitForHold(client)
        XCTAssertEqual(active.state.crashRestarts, 0)
    }

    func testStartupChargesOnceAndPreservesStopAndRestoration() async throws {
        let client = try makeClient()
        var saved = ControllerState()
        saved.desiredEnabled = true
        saved.pause = nil
        saved.uncleanShutdown = true
        saved.powerRestorationPending = true
        try StateJournal.save(saved, directory: client.runtimeDirectory)
        let platform = UpdateHandoffPlatform()
        let owner = try makeController(client, platform: platform)
        await platform.blockNextSample()
        let starting = Task { try await owner.start() }
        addTeardownBlock { await platform.resumeSample(); _ = await starting.result }
        for _ in 0..<200 {
            if await platform.sampleBlocked { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        guard await platform.sampleBlocked else { throw IPCError.invalid("startup did not reach initial sample") }
        let stopped = try await request(.stop, through: client)
        let pending = try StateJournal.load(directory: client.runtimeDirectory)
        XCTAssertEqual(pending.crashRestarts, 1)
        XCTAssertTrue(pending.requiresPowerRestoration)
        XCTAssertEqual(pending.lastStopID, stopped.state.lastStopID)
        await platform.resumeSample()
        try await starting.value
        let ready = try await request(.status, through: client)
        XCTAssertEqual(ready.state.crashRestarts, 1)
        _ = try await request(.prepareUpdate, through: client)
        let clean = try StateJournal.loadForUpdate(directory: client.runtimeDirectory)
        XCTAssertFalse(clean.desiredEnabled)
        XCTAssertEqual(clean.lastStopID, stopped.state.lastStopID)
        let next = try makeController(client, platform: platform)
        try await next.start(afterUpdate: true)
        let reopened = try await request(.status, through: client)
        XCTAssertEqual(reopened.state.crashRestarts, 0)
        XCTAssertFalse(reopened.state.desiredEnabled)
        let events = await platform.events
        XCTAssertTrue(events.contains("confirm restoration"))
        XCTAssertFalse(events.contains("acquire"))
    }

    func testDelayedStartCannotAcknowledgeANewerCrashLimit() async throws {
        let client = try makeClient()
        var saved = ControllerState()
        saved.desiredEnabled = true
        saved.pause = nil
        saved.crashRestarts = 3
        saved.uncleanShutdown = true
        saved.powerRestorationPending = false
        try StateJournal.save(saved, directory: client.runtimeDirectory)
        var delayed = try client.startIntent()
        let platform = UpdateHandoffPlatform()
        var owner = try makeController(client, platform: platform)
        try await owner.start()
        for episode in 1...2 {
            if episode == 2 {
                for _ in 0..<4 { await owner.send(.crashed) }
                _ = try await request(.prepareUpdate, through: client)
                owner = try makeController(client, platform: platform)
                try await owner.start(afterUpdate: true)
            }
            let exhausted = try await request(.status, through: client)
            XCTAssertEqual(exhausted.state.pause, .crashLimit)
            for command in [ControllerCommand.start, .beginForce] {
                let rejected = try client.request(.init(command: command, startIntent: delayed))
                XCTAssertTrue(rejected.error?.contains("Start") == true)
                XCTAssertEqual(rejected.status?.state.crashRestarts, 4)
                XCTAssertEqual(rejected.status?.state.pause, .crashLimit)
                XCTAssertEqual(rejected.status?.holding, false)
            }
            let fresh = try client.startIntent()
            XCTAssertNotEqual(fresh, delayed)
            XCTAssertTrue(try client.request(.init(command: .beginForce, startIntent: fresh)).error?.contains("Start") == true)
            let events = await platform.events
            XCTAssertEqual(events.filter { $0 == "acquire" }.count, episode - 1)
            XCTAssertNil(try client.request(.init(command: .start, startIntent: fresh)).error)
            let active = try await waitForHold(client)
            XCTAssertEqual(active.state.crashRestarts, 0)
            delayed = fresh
        }
    }

    func testStopCannotLetForceBypassExhaustedCrashRecovery() async throws {
        for stop in ["live", "replace", "offline", "legacyLimit"] {
            let client = try makeClient()
            var saved = ControllerState()
            saved.desiredEnabled = true
            saved.pause = stop == "legacyLimit" ? .crashLimit : nil
            saved.crashRestarts = stop == "legacyLimit" ? 0 : 3
            saved.uncleanShutdown = stop != "legacyLimit"
            saved.powerRestorationPending = false
            try StateJournal.save(saved, directory: client.runtimeDirectory)
            let platform = UpdateHandoffPlatform()
            var owner = try makeController(client, platform: platform)
            try await owner.start()
            let exhausted = try await request(.status, through: client)
            XCTAssertEqual(exhausted.state.pause, .crashLimit)
            if stop != "offline" { _ = try await request(.stop, through: client) }
            if stop != "live" {
                _ = try await request(.prepareUpdate, through: client)
                if stop == "offline" { try OfflineController.stop(runtimeDirectory: client.runtimeDirectory) }
                owner = try makeController(client, platform: platform)
                try await launch(owner, through: client, afterUpdate: true)
            }
            let force = try client.request(.init(command: .beginForce, startIntent: client.startIntent()))
            XCTAssertTrue(force.error?.contains("Start") == true, stop)
            XCTAssertEqual(force.status?.state.pause, .stopped)
            XCTAssertEqual(force.status?.forceMode, false)
            let events = await platform.events
            XCTAssertFalse(events.contains("acquire"))
            _ = try await request(.start, through: client)
            let active = try await waitForHold(client)
            XCTAssertEqual(active.state.crashRestarts, 0)
            XCTAssertNil(try client.request(.init(command: .beginForce, startIntent: client.startIntent())).error)
            _ = try await request(.prepareUpdate, through: client)
        }
    }

    func testUnpairedNormalWakeRequiresFreshVerificationBeforeRecovery() async throws {
        let client = try makeClient()
        var settings = Settings()
        settings.agent = false
        settings.hotspot = true
        settings.hotspotSSID = "Synthetic"
        settings.hotspotAttempts = 1
        settings.hotspotAfter = 0
        let store = SettingsStore(url: client.runtimeDirectory.appendingPathComponent("config.json"))
        try store.save(settings, expected: nil)
        var saved = ControllerState()
        saved.desiredEnabled = true
        saved.pause = .connectivity
        saved.powerRestorationPending = false
        saved.outage = OutageLedger(now: Date(), settings: settings)
        saved.outage?.consumed = 1
        saved.outage?.prompted = true
        try StateJournal.save(saved, directory: client.runtimeDirectory)
        let platform = UpdateHandoffPlatform()
        let owner = try makeController(client, platform: platform)
        addTeardownBlock { await platform.finishVerification(); await platform.reapJoin() }
        await platform.blockNextVerification()
        try await owner.start(afterUpdate: true)
        for _ in 0..<100 {
            if await platform.verificationBlocked { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        guard await platform.verificationBlocked else { return XCTFail("missing pre-wake check") }
        let before = await owner.status()
        XCTAssertEqual(before.state.pause, .connectivity)
        // This replacement received didWake but did not receive willSleep.
        // A late success from the old worker must not consume the outage.
        await owner.send(.normalWake)
        let pending = await platform.events
        XCTAssertEqual(pending, ["verify"], "checks may not overlap")
        await platform.finishVerification()
        for _ in 0..<100 {
            if await owner.status().state.internet == .unavailable { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        let failed = try await request(.status, through: client)
        XCTAssertEqual(failed.state.internet, .unavailable)
        XCTAssertEqual(failed.state.pause, .connectivity)
        XCTAssertFalse(failed.holding)
        XCTAssertNil(failed.state.verifiedAt)
        XCTAssertEqual(failed.state.outage, before.state.outage)
        let attempts = await platform.events
        XCTAssertEqual(attempts, ["verify", "verify"])
        let prompts = await platform.notifications
        XCTAssertEqual(prompts, 0)

        await platform.blockNextVerification()
        owner.receiveSystemEvent(.normalWake)
        for _ in 0..<100 {
            if await platform.verificationBlocked { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        guard await platform.verificationBlocked else { return XCTFail("missing fresh check") }
        await platform.finishVerification()
        let recovered = try await waitForHold(client)
        XCTAssertTrue(recovered.state.lastInternetVerified)
        XCTAssertNil(recovered.state.outage)
    }

    func testUnpairedWakeDrainsHotspotBeforeTheNextCheck() async throws {
        let platform = UpdateHandoffPlatform()
        let (client, owner) = try await startHotspotRecovery(platform)
        for _ in 0..<100 {
            if await platform.joinBlocked { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        guard await platform.joinBlocked else { return XCTFail("missing pre-wake join") }
        let before = try await request(.status, through: client)
        XCTAssertEqual(before.state.outage?.consumed, 1)
        owner.receiveSystemEvent(.normalWake)
        for _ in 0..<100 {
            if await platform.joinCancelled { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        guard await platform.joinCancelled else { return XCTFail("didWake did not retire the join") }
        let blocked = await platform.events
        XCTAssertEqual(blocked.filter { $0 == "verify" }.count, 1)
        await platform.reapJoin()
        for _ in 0..<100 {
            if await owner.status().state.internet == .unavailable { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let after = try await request(.status, through: client)
        let finished = await platform.events
        let prompts = await platform.notifications
        XCTAssertEqual(finished.filter { $0 == "verify" }.count, 2)
        XCTAssertEqual(after.state.internet, .unavailable)
        XCTAssertEqual(after.state.outage, before.state.outage, "late join must not change the budget or retry deadline")
        XCTAssertEqual(prompts, 1)
    }

    func testWakeDuringForceCannotSubstituteForVerifiedConnectivity() async throws {
        for exit in ["end", "replaceAsleep", "replaceAfterEnd"] {
            let client = try makeClient()
            var state = ControllerState()
            state.desiredEnabled = true
            state.pause = .connectivity
            try StateJournal.save(state, directory: client.runtimeDirectory)
            var platform = UpdateHandoffPlatform()
            var owner = try makeController(client, platform: platform)
            try await owner.start()
            XCTAssertNil(try client.request(.init(command: .beginForce, startIntent: client.startIntent())).error)
            _ = try await waitForHold(client)
            if exit == "replaceAfterEnd" { _ = try await request(.endForce, through: client) }
            await owner.send(.sleep)
            await owner.send(.maintenanceWake)
            if exit != "end" {
                _ = try await request(.prepareUpdate, through: client)
                platform = UpdateHandoffPlatform()
                owner = try makeController(client, platform: platform)
                try await launch(owner, through: client, afterUpdate: true)
            }
            await platform.blockNextVerification()
            addTeardownBlock { [platform] in await platform.finishVerification() }
            await owner.send(.normalWake)
            if exit == "end" {
                _ = try await waitForHold(client)
                _ = try await request(.endForce, through: client)
            }
            for _ in 0..<100 {
                if await platform.verificationBlocked { break }
                try await Task.sleep(for: .milliseconds(5))
            }
            let checking = await platform.verificationBlocked
            XCTAssertTrue(checking, exit)
            let paused = await owner.status()
            XCTAssertEqual(paused.state.pause, .connectivity, exit)
            XCTAssertFalse(paused.holding, exit)
            await platform.finishVerification()
            _ = try await waitForHold(client)
            _ = try await request(.prepareUpdate, through: client)
        }
    }

    func testInferenceOnlyReplacementStillRequiresWakeAfterInactivity() async throws {
        let client = try makeClient()
        var state = ControllerState()
        state.desiredEnabled = true
        state.pause = .inactivity
        try StateJournal.save(state, directory: client.runtimeDirectory)
        let owner = try makeController(client, platform: UpdateHandoffPlatform())
        try await owner.start()
        XCTAssertNil(try client.request(.init(command: .beginForce, startIntent: client.startIntent())).error)
        _ = try await waitForHold(client)
        _ = try await request(.prepareUpdate, through: client)
        var saved = Settings()
        saved.agent = false
        saved.internet = false
        saved.localInference = true
        let store = SettingsStore(url: client.runtimeDirectory.appendingPathComponent("config.json"))
        try store.save(saved, expected: nil)
        let replacement = try makeController(client, platform: UpdateHandoffPlatform())
        try await launch(replacement, through: client, afterUpdate: true)
        let begin = ControllerRequest(command: .inferenceBegin, inference: .init(runtime: .mlx, model: "Synthetic"))
        let rejected = try client.request(begin)
        XCTAssertNil(rejected.inferenceToken)
        XCTAssertNotNil(rejected.error)
        let paused = try await request(.status, through: client)
        XCTAssertEqual(paused.state.pause, .inactivity)
        XCTAssertFalse(paused.holding)
        await replacement.send(.normalWake)
        XCTAssertNotNil(try client.request(begin).inferenceToken)
        _ = try await waitForHold(client)
    }

    func testNormalWakeDuringPrepareClearsOnlyTheSleepGate() async throws {
        for stop in [false, true] {
            let (client, original, platform, reply) = try await startBlockedPrepare()
            await original.send(.sleep)
            await original.send(.maintenanceWake)
            if stop { _ = try await request(.stop, through: client) }
            await original.send(.normalWake)
            await platform.resumeRelease()
            let prepared = try await reply.value
            XCTAssertNil(prepared.error)
            let saved = try StateJournal.loadForUpdate(directory: client.runtimeDirectory)
            XCTAssertNil(saved.awaitingNormalWake)
            XCTAssertEqual(saved.desiredEnabled, !stop)
            XCTAssertEqual(saved.pause, stop ? .stopped : nil)
            let events = await platform.events
            XCTAssertEqual(events, ["acquire", "release"])
        }
    }

    func testSleepDuringInitialSampleGatesBootstrapAndNextOwnerUntilWake() async throws {
        for maintenance in [false, true] {
            let client = try await prepareUpdate()
            let store = SettingsStore(url: client.runtimeDirectory.appendingPathComponent("config.json"))
            var settings = try store.load()
            settings.forever = false
            settings.hotspot = true
            settings.hotspotSSID = "Synthetic"
            settings.hotspotAfter = 0
            try store.save(settings, expected: Data(contentsOf: store.url))
            var initial = MachineSample()
            initial.displayAwake = !maintenance // even a stale awake sample cannot cancel live sleep
            let platform = UpdateHandoffPlatform(sample: initial)
            await platform.blockNextSample()
            let owner = try makeController(client, platform: platform)
            let starting = Task { try await owner.start(afterUpdate: true) }
            addTeardownBlock {
                await platform.resumeSample()
                _ = await starting.result
                await platform.reapJoin()
            }
            for _ in 0..<100 {
                if await platform.sampleBlocked { break }
                try await Task.sleep(nanoseconds: 5_000_000)
            }
            guard await platform.sampleBlocked else { throw IPCError.invalid("startup did not reach initial sample") }
            if maintenance {
                owner.receiveSystemEvent(.sleep)
                owner.receiveSystemEvent(.maintenanceWake)
            } else {
                await owner.send(.sleep)
            }
            await platform.resumeSample()
            try await starting.value
            await owner.send(.tick(initial))
            let paused = await owner.status()
            XCTAssertEqual(paused.state.pause, maintenance ? .maintenanceWake : .asleep)
            XCTAssertFalse(paused.verificationEligible)
            XCTAssertFalse(paused.holding)
            let events = await platform.events
            let joining = await platform.joinBlocked
            XCTAssertTrue(events.isEmpty)
            XCTAssertFalse(joining)
            _ = try await request(.prepareUpdate, through: client)
            var dark = MachineSample()
            dark.displayAwake = false
            let next = UpdateHandoffPlatform(sample: dark)
            let replacement = try makeController(client, platform: next)
            addTeardownBlock { await next.reapJoin() }
            try await replacement.start(afterUpdate: true)
            let waiting = await replacement.status()
            XCTAssertEqual(waiting.state.awaitingNormalWake, true)
            XCTAssertFalse(waiting.verificationEligible)
            let beforeWake = await next.events
            XCTAssertTrue(beforeWake.isEmpty)
            await replacement.send(.normalWake)
            _ = try await waitForHold(client)
            for _ in 0..<100 {
                if await next.joinBlocked { break }
                try await Task.sleep(nanoseconds: 5_000_000)
            }
            let resumed = await next.events
            let joined = await next.joinBlocked
            await next.reapJoin()
            XCTAssertTrue(resumed.contains("verify"))
            XCTAssertTrue(joined)
        }
    }

    func testNormalWakeDuringStartupRecoversInactivityWithoutASleepMarker() async throws {
        for reason in [PauseReason.inactivity, .connectivity, .stopped, .ownership, .crashLimit, .loginOptOut, .battery, .setup] {
            for notify in [false, true] {
                let client = try makeClient()
                var saved = ControllerState()
                saved.desiredEnabled = reason != .stopped
                saved.pause = reason
                if reason == .battery || reason == .setup { saved.resumePause = .inactivity }
                try StateJournal.save(saved, directory: client.runtimeDirectory)
                var initial = MachineSample(onBattery: reason == .battery, batteryPercent: 9,
                                            setupReady: reason != .setup, agentObservation: .active)
                initial.displayAwake = true
                let platform = UpdateHandoffPlatform(sample: initial)
                await platform.blockNextSample()
                let owner = try makeController(client, platform: platform)
                let starting = Task { try await owner.start(afterUpdate: reason != .setup) }
                addTeardownBlock {
                    await platform.resumeSample()
                    _ = await starting.result
                }
                for _ in 0..<100 {
                    if await platform.sampleBlocked { break }
                    try await Task.sleep(for: .milliseconds(5))
                }
                guard await platform.sampleBlocked else { throw IPCError.invalid("startup did not reach initial sample") }
                if notify { owner.receiveSystemEvent(.normalWake) }
                await platform.resumeSample()
                try await starting.value
                let restored = try await request(.status, through: client)
                XCTAssertNil(restored.state.awaitingNormalWake)
                if notify && reason == .inactivity {
                    XCTAssertNil(restored.state.pause)
                    _ = try await waitForHold(client)
                } else {
                    XCTAssertEqual(restored.state.pause, reason)
                    XCTAssertFalse(restored.holding)
                    let events = await platform.events
                    XCTAssertFalse(events.contains("acquire"))
                    if reason == .setup || reason == .battery {
                        XCTAssertEqual(restored.state.resumePause, notify ? nil : .inactivity)
                    }
                }
                _ = try await request(.prepareUpdate, through: client)
            }
        }
    }

    func testNotificationsBeforeStartupPreserveOrderAndStop() async throws {
        for stop in [false, true] {
            let client = try await prepareUpdate()
            let platform = UpdateHandoffPlatform()
            let owner = try makeController(client, platform: platform)
            owner.receiveSystemEvent(.sleep)
            owner.receiveSystemEvent(.maintenanceWake)
            if stop { try OfflineController.stop(runtimeDirectory: client.runtimeDirectory) }
            owner.receiveSystemEvent(.normalWake)
            try await owner.start(afterUpdate: true)
            let status = await owner.status()
            XCTAssertNil(status.state.awaitingNormalWake)
            XCTAssertEqual(status.state.desiredEnabled, !stop)
            if stop {
                let events = await platform.events
                XCTAssertTrue(events.isEmpty)
            } else {
                _ = try await waitForHold(client)
            }
        }
    }

    func testEnabledBootstrapUsesDesktopSaveBeforeFirstAcquire() async throws {
        for scenario in ["delivered", "delayed", "superseded", "nextRun", "stop", "sleep"] {
            let client = try await prepareUpdate(launchAtLogin: true)
            let store = SettingsStore(url: client.runtimeDirectory.appendingPathComponent("config.json"))
            let platform = UpdateHandoffPlatform(sample: .init(onBattery: true, batteryPercent: 25))
            await platform.blockNextSample()
            let owner = try makeController(client, platform: platform)
            let startup = Task { try await owner.start(afterUpdate: scenario != "delivered") }
            addTeardownBlock { await platform.resumeSample(); _ = await startup.result }
            for _ in 0..<100 {
                if await platform.sampleBlocked { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            guard await platform.sampleBlocked else { throw IPCError.invalid("missing bootstrap sample") }
            var updated = try store.load()
            XCTAssertEqual(updated.batteryBelow, 20)
            let first = try store.commit(updated, expected: Data(contentsOf: store.url))
            if scenario == "superseded" { XCTAssertNil(try client.request(first.request).error) }
            updated.batteryBelow = 30
            updated.lock = false
            let save = try store.commit(updated, expected: first.bytes)
            if scenario == "superseded" {
                XCTAssertNotNil(try client.request(first.request).error)
            } else if scenario != "delayed" && scenario != "nextRun" {
                XCTAssertNil(try client.request(save.request).error)
            }
            if scenario == "nextRun" {
                // The editor replaces config.json but publishes no live Save.
                var next = updated
                next.batteryBelow = 10
                next.lock = true
                try JSONEncoder().encode(next).write(to: store.url, options: .atomic)
            }
            if scenario == "stop" { _ = try await request(.stop, through: client) }
            if scenario == "sleep" { await owner.send(.sleep) }
            XCTAssertNil(try client.request(.init(command: .status)).status)
            await platform.resumeSample()
            try await startup.value
            let status = try await request(.status, through: client)
            XCTAssertEqual(status.settings, updated, scenario)
            XCTAssertEqual(status.state.pause, scenario == "stop" ? .stopped : scenario == "sleep" ? .asleep : .battery)
            XCTAssertEqual(status.state.desiredEnabled, scenario != "stop")
            XCTAssertFalse(status.holding)
            XCTAssertNil(try client.request(save.request).error)
            if scenario == "delivered" {
                let start = try client.request(.init(command: .start, settings: updated, startIntent: client.startIntent(), runOptions: []))
                XCTAssertNil(start.error)
                XCTAssertEqual(start.status?.state.pause, .battery)
            }
            _ = try await request(.prepareUpdate, through: client)
            let events = await platform.events
            // Retirement can submit an unconditional cleanup even without a hold.
            XCTAssertTrue(events.allSatisfy { $0 == "release" }, "\(scenario): \(events)")
        }
    }

    func testStopDuringReplacementSamplePreventsFirstAcquire() async throws {
        for desktop in [false, true] {
            let client = try await prepareUpdate()
            let platform = UpdateHandoffPlatform()
            await platform.blockNextSample()
            let replacement = try makeController(client, platform: platform)
            let starting = Task { try await replacement.start(afterUpdate: true) }
            addTeardownBlock {
                await platform.resumeSample()
                _ = await starting.result
            }
            for _ in 0..<100 {
                if await platform.sampleBlocked { break }
                try await Task.sleep(nanoseconds: 20_000_000)
            }
            guard await platform.sampleBlocked else { throw IPCError.invalid("startup did not reach initial sample") }
            let commands = GUIControllerCommands { try client.request($0) }
            let stopped = try await StopRecovery.stop(runtimeDirectory: client.runtimeDirectory,
                                                       through: desktop ? commands : nil)
            XCTAssertEqual(stopped?.state.desiredEnabled, false)
            XCTAssertEqual(try StateJournal.load(directory: client.runtimeDirectory).pause, .stopped)
            let sampling = await platform.sampleBlocked
            XCTAssertTrue(sampling, "Stop should complete before the sample returns")
            let response = try client.request(.init(command: .status))
            XCTAssertNotNil(response.error, "a starting owner is not yet ready")
            XCTAssertNil(response.status)
            try await ControllerStartup.ensure(afterUpdate: true, runtimeDirectory: client.runtimeDirectory, pause: {
                await platform.resumeSample()
                try await starting.value
            }) { _ in XCTFail("never replace an owner that is still starting") }
            let ready = try await request(.status, through: client)
            XCTAssertFalse(ready.state.desiredEnabled)
            XCTAssertFalse(ready.holding)
            let events = await platform.events
            XCTAssertTrue(events.isEmpty, "the replacement must never submit an acquire")
        }
    }

    func testStopSupersedesWaitingStartAndForceAcrossOwners() async throws {
        let client = try makeClient()
        let early = try client.startIntent()
        try OfflineController.stop(runtimeDirectory: client.runtimeDirectory)
        XCTAssertNil(try StateJournal.loadIfPresent(directory: client.runtimeDirectory))
        let afterOfflineStop = try client.startIntent()
        XCTAssertNotEqual(early, afterOfflineStop)
        let platform = UpdateHandoffPlatform()
        let first = try makeController(client, platform: platform)
        try await first.start()
        let stale = try client.request(.init(command: .start, startIntent: early))
        XCTAssertNotNil(stale.error)
        _ = try await StopRecovery.stop(runtimeDirectory: client.runtimeDirectory)
        _ = try await request(.prepareUpdate, through: client)

        let replacement = try makeController(client, platform: platform)
        try await launch(replacement, through: client, afterUpdate: true)
        let signal = ForegroundStopSignal()
        defer { signal.finish() }
        let pending = try signal.startIfPending {
            try client.request(.init(command: .start, startIntent: afterOfflineStop))
        }
        XCTAssertNotNil(pending?.error)
        XCTAssertFalse(signal.requiresStopOnFailure)
        let commands = GUIControllerCommands { try client.request($0) }
        let force = try await commands.request(.init(command: .beginForce, startIntent: afterOfflineStop))
        XCTAssertNotNil(force?.error)
        // An older process still alive across an upgrade sends no observation.
        for command in [ControllerCommand.start, .beginForce] {
            let legacy = try client.request(.init(command: command))
            XCTAssertNotNil(legacy.error)
            XCTAssertEqual(legacy.status?.state.desiredEnabled, false)
        }
        XCTAssertFalse(try StateJournal.load(directory: client.runtimeDirectory).desiredEnabled)
        let events = await platform.events
        XCTAssertFalse(events.contains("acquire"))

        // A new explicit action made after the acknowledged Stop is valid.
        let fresh = try client.request(.init(command: .start, startIntent: client.startIntent()))
        XCTAssertNil(fresh.error)
        _ = try await waitForHold(client)
    }

    func testLegacyStoppedJournalDoesNotResurrectAnInterruptedInternetCheck() async throws {
        for afterUpdate in [false, true] {
            for verified in [false, true] {
                let client = try makeClient()
                var stopped = ControllerState()
                // The 0.1.5 offline writer only reset enabled, pause and
                // uncleanShutdown. No verification task survives its owner.
                stopped.internet = .checking
                stopped.lastVerificationStarted = Date()
                if verified { stopped.verifiedAt = Date().addingTimeInterval(-5) }
                try StateJournal.save(stopped, directory: client.runtimeDirectory)
                let platform = UpdateHandoffPlatform()
                let controller = try makeController(client, platform: platform)
                try await controller.start(afterUpdate: afterUpdate)
                let status = try await request(.status, through: client)
                XCTAssertEqual(status.state.pause, .stopped)
                XCTAssertFalse(status.state.desiredEnabled)
                XCTAssertEqual(status.state.internet, verified ? .stale : .unknown)
                XCTAssertEqual(GUIProtectionSummary(status: status).internet, verified ? "Stale observation" : "Not checked")
                XCTAssertFalse(ForegroundStatus.lines(status).contains { $0.contains("Internet: checking") })
                let prepared = try await request(.prepareUpdate, through: client)
                XCTAssertEqual(prepared.state.internet, status.state.internet)
                let events = await platform.events
                XCTAssertFalse(events.contains("verify"))
                XCTAssertFalse(events.contains("acquire"))
            }
        }
    }

    func testReplacementDoesNotReportThePreviousOwnersInternetResult() async throws {
        for managed in [false, true] {
            for pause in [PauseReason.stopped, .loginOptOut] {
                let client = try makeClient()
                let store = SettingsStore(url: client.runtimeDirectory.appendingPathComponent("config.json"))
                var settings = Settings()
                settings.launchAtLogin = false
                try store.save(settings, expected: nil)
                let first = UpdateHandoffPlatform()
                let original = try makeController(client, platform: first)
                try await original.start()
                let verified = try await startAndVerify(client, platform: first)
                let timestamp = try XCTUnwrap(verified.state.verifiedAt)
                if pause == .stopped { _ = try await request(.stop, through: client) }
                else { await original.send(.login) }
                if managed { _ = try await request(.prepareUpdate, through: client) }
                else { await original.shutdown(preserveIntent: true) }
                var saved = try StateJournal.loadForUpdate(directory: client.runtimeDirectory)
                XCTAssertEqual(saved.pause, pause)
                XCTAssertEqual(saved.internet, .stale)
                XCTAssertFalse(saved.lastInternetVerified)
                if managed {
                    // A surviving 0.1.5 journal can still contain the completed
                    // check, even if the new writer invalidates it on shutdown.
                    saved.internet = .verified
                    saved.lastInternetVerified = true
                    try StateJournal.save(saved, directory: client.runtimeDirectory)
                }

                let next = UpdateHandoffPlatform()
                await next.blockNextSample()
                let replacement = try makeController(client, platform: next)
                let startup = Task { try await replacement.start(afterUpdate: managed) }
                addTeardownBlock { await next.resumeSample(); _ = await startup.result }
                for _ in 0..<100 {
                    if await next.sampleBlocked { break }
                    try await Task.sleep(for: .milliseconds(5))
                }
                guard await next.sampleBlocked else { throw IPCError.invalid("startup did not reach initial sample") }
                replacement.receiveSystemEvent(.pathChanged)
                await next.resumeSample()
                try await startup.value
                let paused = try await request(.status, through: client)
                XCTAssertEqual(paused.state.pause, pause)
                XCTAssertEqual(paused.state.internet, .stale)
                XCTAssertFalse(paused.state.lastInternetVerified)
                XCTAssertEqual(paused.state.verifiedAt, timestamp)
                XCTAssertEqual(paused.state.lastVerificationStarted, verified.state.lastVerificationStarted)
                XCTAssertEqual(GUIProtectionSummary(status: paused).internet, "Stale observation")
                XCTAssertTrue(ForegroundStatus.lines(paused).contains { $0.contains("Internet: stale") })
                let events = await next.events
                XCTAssertTrue(events.isEmpty)
                // Normal wake allows a fresh check without waiting a full
                // interval, but neither wake nor path change authorizes Start.
                await replacement.send(.normalWake)
                let awake = try await request(.status, through: client)
                XCTAssertEqual(awake.state.pause, pause)
                XCTAssertFalse(awake.verificationEligible)
                let current = try await startAndVerify(client, platform: next)
                XCTAssertGreaterThan(try XCTUnwrap(current.state.verifiedAt), timestamp)
            }
        }
    }

    private func startAndVerify(_ client: ControllerClient, platform: UpdateHandoffPlatform) async throws -> ControllerStatus {
        await platform.blockNextVerification()
        addTeardownBlock { await platform.finishVerification() }
        let starting = try await request(.start, through: client)
        XCTAssertEqual(starting.state.internet, .checking)
        XCTAssertFalse(starting.state.lastInternetVerified)
        for _ in 0..<100 {
            if await platform.verificationBlocked { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        guard await platform.verificationBlocked else { throw IPCError.invalid("missing verification") }
        await platform.finishVerification()
        for _ in 0..<100 {
            let status = try await request(.status, through: client)
            if status.state.internet == .verified && status.holding {
                XCTAssertTrue(status.state.lastInternetVerified)
                XCTAssertEqual(GUIProtectionSummary(status: status).internet, "Verified")
                return status
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        throw IPCError.invalid("verification did not commit")
    }

    func testStartJournalReplacementRetriesOnlyDetachedDescriptors() throws {
        let client = try makeClient()
        let directory = client.runtimeDirectory
        let journal = directory.appendingPathComponent("state.json")
        var stopped = ControllerState()
        stopped.recordStop()
        try StateJournal.save(stopped, directory: directory)
        let oldIntent = try client.startIntent()
        let flags = O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC
        let old = open(journal.path, flags)
        XCTAssertGreaterThanOrEqual(old, 0)
        defer { close(old) }
        // Interpose a real atomic commit between open and fstat, exactly
        // where an independent writer can replace the reader's descriptor.
        stopped.recordStop()
        try StateJournal.save(stopped, directory: directory)
        var previous = stat()
        XCTAssertEqual(fstat(old, &previous), 0)
        XCTAssertEqual(previous.st_nlink, 0)
        var attempts = 0
        var accepted = stat()
        let data = try StateJournal.readPrivateFile(metadata: { accepted = $0 }) {
            attempts += 1
            return attempts == 1 ? dup(old) : open(journal.path, flags)
        }
        let current = try JSONDecoder().decode(ControllerState.self, from: XCTUnwrap(data))
        XCTAssertEqual(attempts, 2)
        XCTAssertEqual(accepted.st_nlink, 1)
        XCTAssertNotEqual(accepted.st_ino, previous.st_ino)
        XCTAssertEqual(current.lastStopID, stopped.lastStopID)
        XCTAssertNotEqual(try client.startIntent(), oldIntent)

        attempts = 0
        XCTAssertThrowsError(try StateJournal.readPrivateFile {
            attempts += 1
            return attempts <= 5 ? dup(old) : -1
        })
        XCTAssertLessThanOrEqual(attempts, 4)
        let secondName = directory.appendingPathComponent("not-private")
        try FileManager.default.linkItem(at: journal, to: secondName)
        XCTAssertThrowsError(try client.startIntent())
        try FileManager.default.removeItem(at: secondName)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: journal.path)
        XCTAssertThrowsError(try client.startIntent())
        try FileManager.default.removeItem(at: journal)
        attempts = 0
        XCTAssertThrowsError(try StateJournal.readPrivateFile {
            attempts += 1
            return attempts == 1 ? dup(old) : open(journal.path, flags)
        }, "disappearance after an observed journal does not prove an empty history")
    }

    func testNewRunSettingsPreserveLiveMaintenanceWakeWhileStopped() async throws {
        for cli in [false, true] {
            let client = try makeClient()
            let platform = UpdateHandoffPlatform()
            let owner = try makeController(client, platform: platform)
            try await owner.start()
            await owner.send(.sleep)
            await owner.send(.maintenanceWake)
            var run = Settings()
            run.forever = true
            let response = try client.request(.init(command: .start, settings: cli ? run : nil, startIntent: client.startIntent()))
            XCTAssertNil(response.error)
            XCTAssertEqual(response.status?.state.pause, .maintenanceWake)
            var awake = MachineSample()
            awake.displayAwake = true
            await owner.send(.tick(awake))
            let resting = try await request(.status, through: client)
            XCTAssertEqual(resting.state.pause, .maintenanceWake)
            XCTAssertEqual(resting.state.awaitingNormalWake, true)
            let events = await platform.events
            XCTAssertTrue(events.isEmpty)
            await owner.send(.normalWake)
            let resumed = try await waitForHold(client)
            XCTAssertNil(resumed.state.awaitingNormalWake)
            XCTAssertEqual(resumed.settings.forever, cli)
        }
    }

    func testDesktopStartAfterCLIStopReloadsCurrentSavedDefaultsOnSameOwner() async throws {
        let client = try makeClient()
        let store = SettingsStore(url: client.runtimeDirectory.appendingPathComponent("config.json"))
        var saved = Settings()
        saved.hotspot = true
        saved.hotspotSSID = "Synthetic Hotspot"
        var bytes = try store.save(saved, expected: nil)
        let platform = UpdateHandoffPlatform()
        let owner = try makeController(client, platform: platform)
        try await owner.start()
        let run = try CLIOptions.applying(["--forever", "--hotspot", "off"], to: store.load())
        let started = try client.request(.init(command: .start, settings: run, startIntent: client.startIntent()))
        XCTAssertNil(started.error)
        let holding = try await waitForHold(client)
        XCTAssertEqual(holding.settings, run)
        let conflict = try client.request(.init(command: .start, settings: saved, startIntent: client.startIntent()))
        XCTAssertNotNil(conflict.error)
        let stale = try client.startIntent()
        _ = try await request(.stop, through: client)
        saved.batteryBelow = 30
        bytes = try store.save(saved, expected: bytes)
        XCTAssertNotNil(try client.request(.init(command: .start, startIntent: stale)).error)
        let desktop = try await request(.start, through: client)
        XCTAssertEqual(desktop.settings, saved)
        XCTAssertTrue(desktop.verificationEligible)
        let confirmed = try await waitForHold(client)
        XCTAssertEqual(confirmed.settings, saved)
        _ = try await request(.stop, through: client)

        // A malformed edit must leave the owner Off, without falling back
        // to the last run. A corrected file can then start normally.
        try Data(#"{"battery_below":0}"#.utf8).write(to: store.url)
        let invalid = try client.request(.init(command: .start, startIntent: client.startIntent()))
        XCTAssertNotNil(invalid.error)
        let off = try await request(.status, through: client)
        XCTAssertFalse(off.state.desiredEnabled)
        try bytes.write(to: store.url)
        // An edit queued while Off must not replace the next run's explicit
        // CLI options, even when they match the previous effective settings.
        var queued = saved
        queued.forever = true
        queued.hotspot = false
        let commit = try store.commit(queued, expected: bytes)
        XCTAssertNil(try client.request(commit.request).error)
        let options = try CLIOptions.applying(["--no-forever", "--hotspot", "on"], to: store.load())
        XCTAssertEqual(options, saved)
        let explicit = try client.request(.init(command: .start, settings: options, startIntent: client.startIntent()))
        XCTAssertNil(explicit.error)
        await owner.send(.tick(.init()))
        let next = try await request(.status, through: client)
        XCTAssertEqual(next.settings, saved)
        XCTAssertEqual(try store.load(), queued)
    }

    func testStartRejectsDifferentConfigurationSourcesWhileStopped() async throws {
        let client = try makeClient()
        let ownerStore = SettingsStore(url: client.runtimeDirectory.appendingPathComponent("config.json"))
        let callerStore = SettingsStore(url: client.runtimeDirectory.appendingPathComponent("other/nosleep/config.json"))
        var defaults = Settings()
        defaults.forever = true
        try ownerStore.save(defaults, expected: nil)
        let platform = UpdateHandoffPlatform(sample: .init(onBattery: true, batteryPercent: 25))
        let owner = try makeController(client, platform: platform)
        try await owner.start()
        let stopped = try await request(.stop, through: client)
        let intent = try client.startIntent()
        var callerBytes: Data?

        for (cutoff, enabled) in [(30, true), (20, false), (20, true)] {
            var alternate = defaults
            alternate.batteryBelow = cutoff
            alternate.batteryProtection = enabled
            callerBytes = try callerStore.save(alternate, expected: callerBytes)
            let saved = try callerStore.loadForStart()
            let options = ["--forever"]
            let response = try client.request(.init(command: .start, settings: CLIOptions.applying(options, to: saved.settings),
                                                    startIntent: intent, runOptions: options, configSource: saved.configSource))
            XCTAssertEqual(response.version, 1)
            XCTAssertEqual(response.error, IPCError.configSourceMismatchMessage)
            XCTAssertNil(response.status)

            let current = try await request(.status, through: client)
            XCTAssertEqual(current.settings, defaults)
            XCTAssertFalse(current.state.desiredEnabled)
            XCTAssertEqual(current.state.pause, .stopped)
            XCTAssertEqual(current.state.lastStopID, stopped.state.lastStopID)
            XCTAssertFalse(current.holding)
            XCTAssertEqual(try client.startIntent(), intent)
        }
        let acquired = await platform.acquiredSettings
        XCTAssertTrue(acquired.isEmpty)
        let legacyStop = try client.request(.init(command: .stop))
        XCTAssertNil(legacyStop.error)
        XCTAssertEqual(legacyStop.status?.state.pause, .stopped)
    }

    func testStartUsesLatestDefaultsAndExplicitFlagsThroughConfigurationAlias() async throws {
        for hasSavedDefaults in [true, false] {
            let client = try makeClient()
            let directory = client.runtimeDirectory
            let store = SettingsStore(url: directory.appendingPathComponent("config.json"))
            if hasSavedDefaults { try store.save(Settings(), expected: nil) }
            let alias = directory.appendingPathComponent("alias")
            try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: directory)
            try FileManager.default.createSymbolicLink(atPath: alias.appendingPathComponent("linked.json").path,
                                                       withDestinationPath: "config.json")
            let caller = SettingsStore(url: alias.appendingPathComponent("linked.json"))
            let saved = try caller.loadForStart()
            XCTAssertEqual(saved.settings.batteryBelow, 20)
            let platform = UpdateHandoffPlatform(sample: .init(onBattery: true, batteryPercent: 25))
            let owner = try makeController(client, platform: platform)
            try await owner.start()
            let intent = try client.startIntent()
            var latest = Settings()
            latest.batteryBelow = 30
            // CLI config replaces the file without a desktop policy receipt.
            try JSONEncoder().encode(latest).write(to: store.url, options: .atomic)
            let options = ["-fL"]
            let response = try client.request(.init(command: .start, settings: CLIOptions.applying(options, to: saved.settings),
                                                    startIntent: intent, runOptions: options, configSource: saved.configSource))
            XCTAssertNil(response.error)
            let status = try XCTUnwrap(response.status)
            XCTAssertEqual(status.settings.batteryBelow, 30)
            XCTAssertTrue(status.settings.forever)
            XCTAssertFalse(status.settings.lock)
            XCTAssertTrue(status.state.desiredEnabled)
            XCTAssertEqual(status.state.pause, .battery)
            XCTAssertFalse(status.holding)
            let acquired = await platform.acquiredSettings
            XCTAssertTrue(acquired.isEmpty)
        }
    }

    func testDelayedDesktopSaveCannotChangeANewerRun() async throws {
        let sample = MachineSample(onBattery: true, batteryPercent: 25)
        for change in ["desktop", "cli", "disabled", "explicit", "legacyDesktop", "legacyCLI"] {
            let client = try makeClient()
            let store = SettingsStore(url: client.runtimeDirectory.appendingPathComponent("config.json"))
            let owner = try makeController(client, platform: UpdateHandoffPlatform(sample: sample))
            try await owner.start()
            _ = try await request(.stop, through: client)
            var prior = Settings()
            prior.batteryBelow = change == "disabled" ? 30 : 10
            let delayed: ControllerRequest
            let bytes: Data
            let legacy = change.hasPrefix("legacy")
            if legacy {
                // A still-open 0.1.5 Settings window wrote just the JSON,
                // then sent an untagged applySettings over protocol v1.
                bytes = try JSONEncoder().encode(prior)
                try bytes.write(to: store.url, options: .atomic)
                delayed = .init(command: .applySettings, settings: prior)
            } else {
                let commit = try store.commit(prior, expected: nil)
                bytes = commit.bytes
                delayed = commit.request
            }
            var defaults = prior
            if change != "explicit" {
                defaults.batteryProtection = change != "disabled"
                defaults.batteryBelow = 30
                if change == "desktop" || change == "legacyDesktop" { try store.save(defaults, expected: bytes) }
                else { try JSONEncoder().encode(defaults).write(to: store.url, options: .atomic) }
            }
            let run = try CLIOptions.applying(["--forever"], to: defaults)
            let started = try client.request(.init(command: .start, settings: run, startIntent: client.startIntent(),
                                                   runOptions: ["--forever"]))
            XCTAssertNil(started.error)
            XCTAssertEqual(started.status?.settings, run)
            // Deliver only after Start has consumed the defaults. Tick past
            // the apply boundary so a queued stale edit cannot hide in status.
            let delivery = try client.request(delayed)
            await owner.send(.tick(sample))
            let active = try await request(.status, through: client)
            XCTAssertEqual(active.state.pause, run.batteryProtection && run.batteryBelow == 30 ? .battery : nil, change)
            XCTAssertEqual(active.settings, run, change)
            XCTAssertEqual(delivery.error != nil, legacy || change == "desktop", change)

            var live = defaults
            live.batteryProtection = true
            live.batteryBelow = 15
            let saved = try store.commit(live, expected: Data(contentsOf: store.url))
            XCTAssertNil(try client.request(saved.request).error)
            await owner.send(.tick(sample))
            let restored = try await waitForHold(client)
            XCTAssertEqual(restored.settings, live, change)
        }
    }

    func testForceUsesSavedSafetySettingsOnlyWhenStartingANewRun() async throws {
        for prior in [PauseReason.stopped, .loginOptOut] {
            let client = try makeClient()
            let store = SettingsStore(url: client.runtimeDirectory.appendingPathComponent("config.json"))
            var saved = Settings()
            saved.launchAtLogin = false
            var bytes = try store.save(saved, expected: nil)
            let platform = UpdateHandoffPlatform(sample: .init(onBattery: true, batteryPercent: 25))
            let owner = try makeController(client, platform: platform)
            try await owner.start()
            let run = try CLIOptions.applying(["--no-lock"], to: store.load())
            let start = try client.request(.init(command: .start, settings: run, startIntent: client.startIntent()))
            XCTAssertNil(start.error)
            _ = try await waitForHold(client)
            // Force over a live CLI run must retain that run's options.
            let override = try await request(.beginForce, through: client)
            XCTAssertEqual(override.settings, run)
            XCTAssertTrue(override.holding)
            let active = try await request(.endForce, through: client)
            XCTAssertEqual(active.settings, run)
            XCTAssertTrue(active.holding)

            if prior == .stopped { _ = try await request(.stop, through: client) }
            else { await owner.send(.login) }
            saved.batteryBelow = 30
            bytes = try store.save(saved, expected: bytes)
            let forced = try await request(.beginForce, through: client)
            XCTAssertEqual(forced.state.pause, .battery)
            XCTAssertEqual(forced.settings, saved)
            XCTAssertEqual(forced.forceMode, true)
            XCTAssertFalse(forced.holding)
            XCTAssertFalse(forced.verificationEligible)
            let ended = try await request(.endForce, through: client)
            XCTAssertEqual(ended.state.pause, prior)
            XCTAssertEqual(ended.state.desiredEnabled, prior == .loginOptOut)

            try Data(#"{"battery_below":0}"#.utf8).write(to: store.url)
            let rejected = try client.request(.init(command: .beginForce, startIntent: client.startIntent()))
            XCTAssertNotNil(rejected.error)
            let paused = try await request(.status, through: client)
            XCTAssertEqual(paused.state.pause, prior)
            XCTAssertEqual(paused.forceMode, false)
            try bytes.write(to: store.url)
            saved.batteryBelow = 24
            try store.save(saved, expected: bytes)
            _ = try await request(.beginForce, through: client)
            let holding = try await waitForHold(client)
            XCTAssertEqual(holding.settings, saved)
            let acquired = await platform.acquiredSettings
            XCTAssertEqual(acquired, [run, saved])
            let events = await platform.events
            XCTAssertFalse(events.contains("sleep"))
        }
    }

    func testFreshStartStraddlingLegacyStopMigrationKeepsTheObservedIdentifier() async throws {
        for olderMarker in [false, true] {
            let client = try makeClient()
            let directory = client.runtimeDirectory
            if olderMarker { try OfflineController.stop(runtimeDirectory: directory) }
            let stale = try client.startIntent()
            try StateJournal.save(ControllerState(), directory: directory)
            let before = try client.startIntent()
            let crossing = try StateJournal.startIntent(directory: directory) {
                // The replacement preserves the old Stop identity before it
                // commits the first journal containing restoration evidence.
                _ = try StateJournal.startIntent(directory: directory, migrateLegacyStop: true)
                var current = ControllerState()
                current.powerRestorationPending = false
                try StateJournal.saveOwned(current, directory: directory)
            }
            XCTAssertNotEqual(before, stale)
            XCTAssertEqual(crossing, before)
            XCTAssertEqual(crossing, try client.startIntent())
            let service = try makeController(client, platform: UpdateHandoffPlatform())
            try await service.start(afterUpdate: true)
            XCTAssertNotNil(try client.request(.init(command: .start, startIntent: stale)).error)
            XCTAssertNil(try client.request(.init(command: .start, startIntent: crossing)).error)
            _ = try await waitForHold(client)
            _ = try await request(.stop, through: client)
            XCTAssertNotNil(try client.request(.init(command: .start, startIntent: crossing)).error)
        }
    }

    func testLegacyStoppedJournalFencesUnobservedAndPendingStarts() async throws {
        let client = try makeClient()
        let pending = try client.startIntent()
        // 0.1.5 persists Off in state.json only. It has no stop.json.
        try StateJournal.save(ControllerState(), directory: client.runtimeDirectory)
        let fresh = try client.startIntent()
        let platform = UpdateHandoffPlatform()
        let service = try makeController(client, platform: platform)
        try await service.start(afterUpdate: true)
        for command in [ControllerCommand.start, .beginForce] {
            for intent in [nil, pending] {
                let reply = try client.request(.init(command: command, startIntent: intent))
                XCTAssertNotNil(reply.error)
                XCTAssertEqual(reply.status?.state.desiredEnabled, false)
            }
        }
        let events = await platform.events
        XCTAssertEqual(events, ["confirm restoration"])
        let started = try client.request(.init(command: .start, startIntent: fresh))
        XCTAssertNil(started.error)
        _ = try await waitForHold(client)
    }

    func testDesktopStartRejectionClearsOnlyAfterConfirmedRecoveryFromAnotherClient() async throws {
        let (client, owner) = try await startProtection(UpdateHandoffPlatform())
        let stale = try client.startIntent()
        _ = try await request(.stop, through: client)
        let rejected = try client.request(.init(command: .start, startIntent: stale))
        XCTAssertNotNil(rejected.error)
        var desktop = GUIControllerFeedback()
        desktop.complete(.start, rejected)
        var attached = desktop
        await owner.send(.sleep)
        _ = try await request(.start, through: client)
        desktop.observe(.init(status: await owner.status()))
        attached.observe(try client.request(.init(command: .status)))
        for view in [desktop, attached] {
            XCTAssertEqual(view.error, rejected.error)
            XCTAssertEqual(GUIProtectionSummary(status: view.status, error: view.error).label, "Error")
        }
        await owner.send(.normalWake)
        _ = try await waitForHold(client)
        desktop.observe(.init(status: await owner.status()))
        attached.observe(try client.request(.init(command: .status)))
        for var view in [desktop, attached] {
            XCTAssertNil(view.error)
            XCTAssertEqual(GUIProtectionSummary(status: view.status, error: view.error).label, "On")
            view.complete(.stop, .init(error: "Stop was not saved"))
            XCTAssertNil(view.forceError)
            view.observe(.init(error: "Connection lost"))
            XCTAssertEqual(view.error, "Connection lost")
            view.observe(.init(status: await owner.status()))
            XCTAssertEqual(view.error, "Stop was not saved")
            view.complete(.beginForce, rejected)
            view.observe(.init(status: await owner.status()))
            XCTAssertEqual(view.error, rejected.error, "an ordinary hold does not restore Force mode")
        }
    }

    func testStopCannotConfirmOffWhenPendingStartsCannotBeInvalidated() async throws {
        let client = try makeClient()
        let service = try makeController(client, platform: UpdateHandoffPlatform())
        try await service.start()
        let waiting = try client.startIntent()
        _ = try await request(.start, through: client)
        _ = try await waitForHold(client)
        // Only the Stop identifier is unwritable. A successful state.json
        // write alone must not report that earlier clients are fenced out.
        let blocked = client.runtimeDirectory.appendingPathComponent("stop.json")
        try FileManager.default.createDirectory(at: blocked, withIntermediateDirectories: false)
        do {
            _ = try await StopRecovery.stop(runtimeDirectory: client.runtimeDirectory)
            XCTFail("Stop was acknowledged without invalidating pending starts")
        } catch { XCTAssertTrue(error.localizedDescription.contains("persist")) }
        let saved = try await service.persistedStateForTest(directory: client.runtimeDirectory)
        XCTAssertFalse(saved.desiredEnabled)
        XCTAssertThrowsError(try client.startIntent())
        let stale = try client.request(.init(command: .start, startIntent: waiting))
        XCTAssertNotNil(stale.error)
        try FileManager.default.removeItem(at: blocked)
        _ = try await StopRecovery.stop(runtimeDirectory: client.runtimeDirectory)
        XCTAssertNotEqual(try client.startIntent(), waiting)
    }

    func testInterruptedStopRejectsDelayedStartAndForceAcrossReplacement() async throws {
        for offline in [true, false] {
            let client = try await prepareUpdate()
            let runtime = client.runtimeDirectory
            // Begin with a real, older Stop identifier and enabled intent.
            try OfflineController.stop(runtimeDirectory: runtime)
            let original = try makeController(client, platform: UpdateHandoffPlatform())
            try await original.start(afterUpdate: true)
            _ = try await request(.start, through: client)
            _ = try await waitForHold(client)
            if offline { _ = try await request(.prepareUpdate, through: client) }
            let pending = try client.startIntent()
            let marker = runtime.appendingPathComponent("stop.json")
            let previous = runtime.appendingPathComponent("previous-stop")
            try FileManager.default.moveItem(at: marker, to: previous)
            try FileManager.default.createDirectory(at: marker, withIntermediateDirectories: false)
            // Fail the marker rename after state.json commits. Recreate the
            // exact crash image without leaving a live controller in the test.
            if offline {
                XCTAssertThrowsError(try OfflineController.stop(runtimeDirectory: runtime))
            } else {
                let stopped = try client.request(.init(command: .stop))
                XCTAssertNotNil(stopped.error)
            }
            let interrupted = try await original.persistedStateForTest(directory: runtime)
            XCTAssertFalse(interrupted.desiredEnabled)
            await original.shutdown(preserveIntent: true)
            try StateJournal.save(interrupted, directory: runtime)
            try FileManager.default.removeItem(at: marker)
            try FileManager.default.moveItem(at: previous, to: marker)
            let fresh = try client.startIntent()
            let replacement = try makeController(client, platform: UpdateHandoffPlatform())
            try await replacement.start()
            for command in [ControllerCommand.start, .beginForce] {
                let delayed = try client.request(.init(command: command, startIntent: pending))
                XCTAssertNotNil(delayed.error, "offline: \(offline), \(command)")
                XCTAssertEqual(delayed.status?.state.desiredEnabled, false)
            }
            XCTAssertNotEqual(fresh, pending)
            XCTAssertNil(try client.request(.init(command: .start, startIntent: fresh)).error)
            _ = try await waitForHold(client)
        }
    }

    func testStopFrameAcceptedBeforeRetirementRetriesTheCurrentOwner() async throws {
        try await stopAcrossRetirement(legacy: false, replace: true)
    }

    func testLegacyStopAcceptedBeforeRetirementNeedsNoClientRetry() async throws {
        for replace in [true, false] {
            try await stopAcrossRetirement(legacy: true, replace: replace)
        }
    }

    private func stopAcrossRetirement(legacy: Bool, replace: Bool) async throws {
        let (client, original) = try await startProtection(UpdateHandoffPlatform())
        let path = client.runtimeDirectory.appendingPathComponent("controller.sock").path
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8) + [0]
        guard bytes.count <= MemoryLayout.size(ofValue: address.sun_path) else { throw IPCError.invalid("test path too long") }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        #if canImport(Darwin)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        #else
        let fd = socket(AF_UNIX, Int32(SOCK_STREAM.rawValue), 0)
        #endif
        guard fd >= 0 else { throw IPCError.invalid("socket failed") }
        defer { close(fd) }
        let result = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard result == 0 else { throw IPCError.invalid("connect failed") }
        let frame = try FrameCodec.encode(legacy ? ControllerRequest(command: .stop) : StopRecovery.retryableStop)
        // An answered subsequent request proves accept() picked up the partial
        // frame. Only dispatch Stop once the old service has relinquished ownership.
        XCTAssertEqual(frame.withUnsafeBytes { write(fd, $0.baseAddress!, 4) }, 4)
        _ = try await request(.prepareUpdate, through: client)
        let mayExit = await original.hasFinishedShutdown()
        XCTAssertFalse(mayExit, "the old app must stay alive for the accepted frame")
        let replacement = try makeController(client, platform: UpdateHandoffPlatform())
        if replace { try await replacement.start(afterUpdate: true) }
        let sent = frame.withUnsafeBytes { send(fd, $0.baseAddress!.advanced(by: 4), frame.count - 4, Int32(MSG_NOSIGNAL)) }
        XCTAssertEqual(sent, frame.count - 4)
        let retired = try ControllerClient.readResponse(from: fd, command: .stop)
        if legacy {
            // A published client treats an error or dropped reply as terminal.
            XCTAssertNil(retired.error)
            XCTAssertEqual(retired.status?.state.desiredEnabled, false)
            if !replace { try await replacement.start(afterUpdate: true) }
            let saved = try await replacement.persistedStateForTest(directory: client.runtimeDirectory)
            XCTAssertFalse(saved.desiredEnabled)
            XCTAssertEqual(saved.lastStopID, retired.status?.state.lastStopID)
            let current = try await request(.status, through: client)
            XCTAssertFalse(current.holding)
            withExtendedLifetime(original) {}
            return
        }
        XCTAssertEqual(retired.error, "controller stopping")
        let replies = FirstHandoffReply(retired)
        let stopped = try await StopRecovery.confirm(send: {
            if let first = await replies.take() { return first }
            return try client.request(.init(command: .stop))
        }, offline: { XCTFail("the replacement is listening"); return nil }, pause: {})
        XCTAssertEqual(stopped?.state.desiredEnabled, false)
        let saved = try await replacement.persistedStateForTest(directory: client.runtimeDirectory)
        XCTAssertFalse(saved.desiredEnabled)
        withExtendedLifetime(original) {}
    }

    private func startHotspotRecovery(_ platform: UpdateHandoffPlatform) async throws -> (ControllerClient, ControllerService) {
        let client = try makeClient()
        var settings = Settings()
        settings.hotspot = true
        settings.hotspotSSID = "Synthetic"
        settings.hotspotAfter = 0
        let store = SettingsStore(url: client.runtimeDirectory.appendingPathComponent("config.json"))
        try store.save(settings, expected: nil)
        let service = try makeController(client, platform: platform)
        try await service.start()
        addTeardownBlock {
            await platform.answerNotificationSettings()
            await platform.reapJoin()
        }
        _ = try await request(.start, through: client)
        _ = try await waitForHold(client)
        return (client, service)
    }

    func testLegacyStopCannotHideAnInterruptedWorkerDrain() async throws {
        let platform = UpdateHandoffPlatform()
        let (client, service) = try await startHotspotRecovery(platform)
        for _ in 0..<100 {
            if await platform.joinBlocked { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        guard await platform.joinBlocked else { throw IPCError.invalid("no synthetic join started") }
        _ = try await request(.stop, through: client)
        for _ in 0..<100 {
            if await service.status().state.powerRestorationPending == false { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let preparation = Task { await service.request(.init(command: .prepareUpdate)) }
        for _ in 0..<100 {
            if !(await service.isRunning()) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let state = try await service.persistedStateForTest(directory: client.runtimeDirectory)
        XCTAssertTrue(state.uncleanShutdown)
        XCTAssertEqual(state.powerRestorationPending, false)
        XCTAssertFalse(FileManager.default.fileExists(atPath: client.runtimeDirectory.appendingPathComponent("power.pending").path))
        // Snapshot the files a crash would leave behind, without the process
        // lock or socket. The legacy writer then replaces all of state.json.
        let interrupted = try makeClient()
        try await service.snapshotRuntimeForTest(from: client.runtimeDirectory, to: interrupted.runtimeDirectory)
        try StateJournal.save(ControllerState(), directory: interrupted.runtimeDirectory)
        XCTAssertThrowsError(try OfflineController.assertQuiescent(runtimeDirectory: interrupted.runtimeDirectory))
        XCTAssertThrowsError(try StateJournal.loadForUpdate(directory: interrupted.runtimeDirectory, requireJournal: true))
        await platform.reapJoin()
        let prepared = await preparation.value
        XCTAssertNil(prepared.error)
        try OfflineController.assertQuiescent(runtimeDirectory: client.runtimeDirectory, requireJournal: true)
        let next = UpdateHandoffPlatform()
        let recovery = try makeController(interrupted, platform: next)
        try await recovery.start()
        _ = try await request(.prepareUpdate, through: interrupted)
        try OfflineController.assertQuiescent(runtimeDirectory: interrupted.runtimeDirectory, requireJournal: true)
        let events = await next.events
        XCTAssertFalse(events.contains("confirm restoration"), "a worker drain is not an unresolved power lease")
    }

    func testDelayedHotspotNotificationRequiresCurrentRecovery() async throws {
        for action in ["stop", "prepare", "skip", "allow"] {
            let platform = UpdateHandoffPlatform()
            await platform.delayNotificationSettings()
            let (client, service) = try await startHotspotRecovery(platform)
            for _ in 0..<100 {
                if await platform.notificationBlocked { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            guard await platform.notificationBlocked else { throw IPCError.invalid("prompt was never requested") }
            var preparation: Task<ControllerResponse, Never>?
            switch action {
            case "stop": _ = try await request(.stop, through: client)
            case "skip": _ = try await request(.skipFallback, through: client)
            case "prepare":
                preparation = Task { await service.request(.init(command: .prepareUpdate)) }
                for _ in 0..<100 {
                    if !(await service.isRunning()) { break }
                    try await Task.sleep(for: .milliseconds(10))
                }
                let retired = await service.hasFinishedShutdown()
                XCTAssertFalse(retired)
            default: break
            }
            await platform.answerNotificationSettings()
            for _ in 0..<100 {
                if await platform.notificationFinished { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            let finished = await platform.notificationFinished
            let prompts = await platform.notifications
            XCTAssertTrue(finished)
            XCTAssertEqual(prompts, action == "allow" ? 1 : 0, action)
            if action == "allow" { _ = try await request(.stop, through: client) }
            await platform.reapJoin()
            if let preparation {
                let result = await preparation.value
                XCTAssertNil(result.error)
            }
        }
    }

    func testPrepareJoinsCancelledHotspotWorkerBeforeReleasingOwnership() async throws {
        for stopFirst in [false, true] {
            let platform = UpdateHandoffPlatform()
            let (client, service) = try await startHotspotRecovery(platform)
            for _ in 0..<100 {
                if await platform.joinBlocked { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            guard await platform.joinBlocked else { throw IPCError.invalid("no synthetic join started") }
            if stopFirst { _ = try await request(.stop, through: client) }
            let prepared = Task { await service.request(.init(command: .prepareUpdate)) }
            for _ in 0..<100 {
                if await platform.joinCancelled, !(await service.isRunning()) { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            guard await platform.joinCancelled else { throw IPCError.invalid("worker was not cancelled") }
            // The synthetic worker, like a child ignoring SIGTERM, still needs
            // escalation and reaping after cancellation returns.
            try await Task.sleep(for: .milliseconds(100))
            XCTAssertTrue(try StateJournal.load(directory: client.runtimeDirectory).uncleanShutdown)
            XCTAssertThrowsError(try OfflineController.assertQuiescent(runtimeDirectory: client.runtimeDirectory)) {
                XCTAssertTrue($0 is RuntimeOwnershipBusyError)
            }
            await platform.reapJoin()
            let reply = await prepared.value
            XCTAssertNil(reply.error)
            XCTAssertEqual(reply.status?.state.desiredEnabled, !stopFirst)
            try OfflineController.assertQuiescent(runtimeDirectory: client.runtimeDirectory)
        }
    }

    func testPrepareReleasesPowerButJoinsSampleAndBackgroundProbesBeforeHandoff() async throws {
        let platform = UpdateHandoffPlatform()
        let (client, service) = try await startProtection(platform)
        await platform.blockNextSample()
        await platform.blockProbeDrain()
        addTeardownBlock { await platform.resumeSample(); await platform.finishProbes() }
        for _ in 0..<200 {
            if await platform.sampleBlocked { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        guard await platform.sampleBlocked else { throw IPCError.invalid("no periodic sample began") }
        let prepare = Task { await service.request(.init(command: .prepareUpdate)) }
        for _ in 0..<100 {
            if await platform.events.contains("release") { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let events = await platform.events
        XCTAssertEqual(events, ["acquire", "release"])
        func assertOwned() async throws {
            let saved = try await service.persistedStateForTest(directory: client.runtimeDirectory)
            XCTAssertTrue(saved.uncleanShutdown)
            XCTAssertThrowsError(try OfflineController.assertQuiescent(runtimeDirectory: client.runtimeDirectory)) {
                XCTAssertTrue($0 is RuntimeOwnershipBusyError)
            }
        }
        try await assertOwned()
        await platform.resumeSample()
        for _ in 0..<100 {
            if await platform.drainingProbes { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        guard await platform.drainingProbes else { throw IPCError.invalid("background probes not joined") }
        try await assertOwned()
        await platform.finishProbes()
        let response = await prepare.value
        XCTAssertNil(response.error)
        try OfflineController.assertQuiescent(runtimeDirectory: client.runtimeDirectory, requireJournal: true)
    }

    func testStartupAllowsHelperDeadlinePlusLaunchAndSampling() async throws {
        let client = try await prepareUpdate()
        let platform = UpdateHandoffPlatform()
        await platform.blockNextSample()
        let replacement = try makeController(client, platform: platform)
        let start = Task { try await replacement.start(afterUpdate: true) }
        addTeardownBlock { await platform.resumeSample(); _ = await start.result }
        for _ in 0..<100 {
            if await platform.sampleBlocked { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        guard await platform.sampleBlocked else { throw IPCError.invalid("replacement did not start") }
        let sample = Task {
            try await Task.sleep(for: .milliseconds(5_300))
            await platform.resumeSample()
        }
        defer { sample.cancel() }
        try await ControllerStartup.ensure(afterUpdate: true, runtimeDirectory: client.runtimeDirectory) { _ in
            XCTFail("a slow owner must not trigger a duplicate launch")
        }
        try await start.value
        _ = try await waitForHold(client)
    }

    func testManagedLaunchDoesNotRestoreDirtyEnabledIntent() async throws {
        let client = try await prepareUpdate()
        var state = try StateJournal.load(directory: client.runtimeDirectory)
        state.uncleanShutdown = true
        try StateJournal.save(state, directory: client.runtimeDirectory)
        let platform = UpdateHandoffPlatform()
        let controller = try makeController(client, platform: platform)
        do {
            try await controller.start(afterUpdate: true)
            XCTFail("an unclean journal cannot authorize managed restoration")
        } catch {
            XCTAssertEqual(error.localizedDescription, "controller did not record a clean shutdown")
        }
        let events = await platform.events
        XCTAssertTrue(events.isEmpty)
        XCTAssertEqual(try StateJournal.load(directory: client.runtimeDirectory), state)
    }

    func testStopDuringBlockedPreparePersistsBeforeRelease() async throws {
        let (client, _, platform, reply) = try await startBlockedPrepare()
        let beforeStop = try StateJournal.load(directory: client.runtimeDirectory)
        XCTAssertTrue(beforeStop.desiredEnabled)
        XCTAssertTrue(beforeStop.uncleanShutdown)

        let stopped = try await StopRecovery.stop(runtimeDirectory: client.runtimeDirectory)
        XCTAssertEqual(stopped?.state.desiredEnabled, false, "the live owner should acknowledge Stop")
        XCTAssertEqual(stopped?.state.pause, .stopped)
        let journal = try StateJournal.load(directory: client.runtimeDirectory)
        XCTAssertFalse(journal.desiredEnabled)
        XCTAssertEqual(journal.pause, .stopped)
        XCTAssertTrue(journal.uncleanShutdown)
        let blocked = await platform.releaseBlocked
        XCTAssertTrue(blocked)
        XCTAssertThrowsError(try OfflineController.assertQuiescent(runtimeDirectory: client.runtimeDirectory)) { error in
            XCTAssertTrue(error is RuntimeOwnershipBusyError)
        }

        await platform.resumeRelease()
        let prepared = try await reply.value
        XCTAssertNil(prepared.error)
        XCTAssertEqual(prepared.status?.state.desiredEnabled, false)
        XCTAssertEqual(prepared.status?.state.uncleanShutdown, false)
        let events = await platform.events
        XCTAssertEqual(events, ["acquire", "release"])

        let replacementPlatform = UpdateHandoffPlatform()
        let replacement = try makeController(client, platform: replacementPlatform)
        try await launch(replacement, through: client, afterUpdate: true)
        let replacementStatus = try await request(.status, through: client)
        XCTAssertFalse(replacementStatus.state.desiredEnabled)
        XCTAssertEqual(replacementStatus.state.pause, .stopped)
        XCTAssertFalse(replacementStatus.holding)
        let replacementEvents = await replacementPlatform.events
        XCTAssertTrue(replacementEvents.isEmpty)
    }

    func testSlowPrepareReplyWaitsForCleanupBeforeOwnerCanExit() async throws {
        let (client, original, platform, reply) = try await startBlockedPrepare()
        let localShutdown = Task {
            await original.shutdown(preserveIntent: true)
            return await original.hasFinishedShutdown()
        }

        // Keep the accepted request open past both the old two-second client
        // receive budget and the old five-second server handler budget.
        try await Task.sleep(nanoseconds: 5_500_000_000)
        let running = await original.isRunning()
        let canExit = await original.hasFinishedShutdown()
        XCTAssertFalse(running)
        XCTAssertFalse(canExit)
        XCTAssertThrowsError(try OfflineController.assertQuiescent(runtimeDirectory: client.runtimeDirectory)) { error in
            XCTAssertTrue(error is RuntimeOwnershipBusyError)
        }
        do {
            try await ControllerStartup.ensure(afterUpdate: true, runtimeDirectory: client.runtimeDirectory,
                                               pause: { XCTFail("a retiring controller must not be retried") }) { _ in
                XCTFail("a retiring controller must not trigger launch")
            }
            XCTFail("a retiring controller must not signal readiness")
        } catch {
            XCTAssertEqual(error.localizedDescription, "controller stopping")
        }

        await platform.resumeRelease()
        let prepared = try await reply.value
        XCTAssertNil(prepared.error)
        XCTAssertEqual(prepared.status?.state.desiredEnabled, true)
        XCTAssertEqual(prepared.status?.holding, false)
        try OfflineController.assertQuiescent(runtimeDirectory: client.runtimeDirectory)
        let finished = await localShutdown.value
        XCTAssertTrue(finished)

        let rejectedStop = await original.request(.init(command: .stop))
        XCTAssertEqual(rejectedStop.error, "controller stopping")
        let journal = try StateJournal.load(directory: client.runtimeDirectory)
        XCTAssertTrue(journal.desiredEnabled, "a retired controller must not change the journal")
        XCTAssertFalse(journal.uncleanShutdown)
    }

    func testClosedPeerDeliversCompletePrepareReplyButNotTruncatedFrame() throws {
        let frame = try FrameCodec.encode(ControllerResponse(status: .init(engine: MonitorEngine())))
        for complete in [true, false] {
            var pair: [Int32] = [-1, -1]
            #if canImport(Darwin)
            let kind = SOCK_STREAM
            #else
            let kind = Int32(SOCK_STREAM.rawValue)
            #endif
            guard socketpair(AF_UNIX, kind, 0, &pair) == 0 else { throw IPCError.invalid("socketpair failed") }
            defer { close(pair[0]) }
            let bytes = complete ? frame.count : frame.count - 1
            let sent = frame.withUnsafeBytes { write(pair[1], $0.baseAddress!, bytes) }
            close(pair[1])
            XCTAssertEqual(sent, bytes)
            if complete {
                let reply = try ControllerClient.readResponse(from: pair[0], command: .prepareUpdate)
                XCTAssertNotNil(reply.status)
            } else {
                XCTAssertThrowsError(try ControllerClient.readResponse(from: pair[0], command: .prepareUpdate))
            }
        }
    }

    func testPrepareReplyRemainsPendingAfterListenerCloses() async throws {
        let client = try makeClient()
        var continuation: AsyncStream<Void>.Continuation?
        let allowReply = AsyncStream<Void> { continuation = $0 }
        let finishGate = try XCTUnwrap(continuation)
        let socket = try ControllerSocket(directory: client.runtimeDirectory) { request, _ in
            XCTAssertEqual(request.command, .prepareUpdate)
            for await _ in allowReply {}
            return ControllerResponse(status: .init(engine: MonitorEngine()))
        }
        defer {
            finishGate.finish()
            socket.stop()
        }
        let reply = Task.detached { try client.request(.init(command: .prepareUpdate)) }
        for _ in 0..<100 {
            if socket.hasPendingReplies { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        guard socket.hasPendingReplies else {
            throw IPCError.invalid("the prepare socket did not accept the request")
        }
        socket.stop()
        XCTAssertTrue(socket.hasPendingReplies)
        XCTAssertThrowsError(try client.request(.init(command: .status))) { error in
            XCTAssertTrue(error is ControllerUnavailableError)
        }

        finishGate.finish()
        let prepared = try await reply.value
        XCTAssertNotNil(prepared.status)
        XCTAssertNil(prepared.error)
        await socket.waitForReplies()
        XCTAssertFalse(socket.hasPendingReplies)
    }

    func testManagedUpdatePreservesSavedLoginOptOut() async throws {
        let client = try await prepareUpdate()
        let login = try makeController(client, platform: UpdateHandoffPlatform())
        try await launch(login, through: client, afterUpdate: false)
        let paused = try await request(.status, through: client)
        XCTAssertTrue(paused.state.desiredEnabled)
        XCTAssertEqual(paused.state.pause, .loginOptOut)
        XCTAssertFalse(paused.holding)
        _ = try await request(.prepareUpdate, through: client)
        XCTAssertEqual(try StateJournal.load(directory: client.runtimeDirectory).pause, .loginOptOut)

        let platform = UpdateHandoffPlatform()
        let replacement = try makeController(client, platform: platform)
        try await launch(replacement, through: client, afterUpdate: true)
        let restored = try await request(.status, through: client)
        XCTAssertTrue(restored.state.desiredEnabled)
        XCTAssertEqual(restored.state.pause, .loginOptOut)
        XCTAssertFalse(restored.holding)
        let events = await platform.events
        XCTAssertTrue(events.isEmpty)
    }

    func testManagedUpdateRespectsBatterySafety() async throws {
        let client = try await prepareUpdate()
        let platform = UpdateHandoffPlatform(sample: MachineSample(onBattery: true, batteryPercent: 5))
        let replacement = try makeController(client, platform: platform)
        try await launch(replacement, through: client, afterUpdate: true)
        let paused = try await request(.status, through: client)
        XCTAssertTrue(paused.state.desiredEnabled)
        XCTAssertEqual(paused.state.pause, .battery)
        XCTAssertFalse(paused.holding)
        let events = await platform.events
        XCTAssertTrue(events.isEmpty)
    }

    func testSetupRetiresOnlyAnOffOwnerAndPreservesStopAcrossRefresh() async throws {
        let platform = UpdateHandoffPlatform()
        let (client, owner) = try await startProtection(platform)
        func retire() async throws {
            try await Task.detached { try client.retireStoppedOwnerForSetup() }.value
        }
        do { try await retire(); XCTFail("Setup must not stop active protection") }
        catch { XCTAssertTrue(error.localizedDescription.contains("nightr stop")) }
        let active = try await request(.status, through: client)
        XCTAssertTrue(active.holding)
        let stopped = try await request(.stop, through: client)
        let stop = try XCTUnwrap(stopped.state.lastStopID)
        let before = try client.startIntent()
        try await retire()
        let running = await owner.isRunning()
        XCTAssertFalse(running)
        try OfflineController.assertQuiescent(runtimeDirectory: client.runtimeDirectory, requireJournal: true)
        try await retire() // Already retired; setup must still acquire its own locks.
        XCTAssertEqual(try client.startIntent(), before)
        let replacement = try makeController(client, platform: platform)
        try await replacement.start(afterUpdate: true)
        let reopened = try await request(.status, through: client)
        XCTAssertFalse(reopened.state.desiredEnabled)
        XCTAssertEqual(reopened.state.lastStopID, stop)
        let events = await platform.events
        XCTAssertEqual(events, ["acquire", "release"])
    }

    func testSetupRetirementReportsDirtyStopThenAllowsAnOfflineRecoveryCheck() async throws {
        let client = try makeClient()
        var state = ControllerState()
        state.powerRestorationPending = true
        state.recordStop()
        try StateJournal.saveOwned(state, directory: client.runtimeDirectory)
        let platform = UpdateHandoffPlatform(sample: .init(setupReady: false))
        await platform.setPreviousRestorationFailure("unreachable helper")
        let owner = try makeController(client, platform: platform)
        try await owner.start()
        _ = try await waitForStatus(owner) { $0.message?.contains("unreachable helper") == true }
        do {
            try await Task.detached { try client.retireStoppedOwnerForSetup() }.value
            XCTFail("Retirement did not restore power")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("unreachable helper"))
            XCTAssertTrue(error.localizedDescription.contains("Retry the same setup command"))
        }
        let running = await owner.isRunning()
        XCTAssertFalse(running)
        try await Task.detached { try client.retireStoppedOwnerForSetup() }.value
        let user = try RuntimeOwnership(directory: client.runtimeDirectory, globalLockDirectory: nil)
        XCTAssertThrowsError(try ServiceRefreshJournal.requireQuiescence(holding: user))
        XCTAssertEqual(try ServiceRefreshJournal.stoppedPowerRecovery(holding: user), state.lastStopID)
        let events = await platform.events
        XCTAssertFalse(events.contains("acquire"))
    }

    func testSetupCannotRetireAnEnabledOwnerPausedForHelperApproval() async throws {
        let client = try await prepareUpdate(launchAtLogin: true)
        let platform = UpdateHandoffPlatform(sample: .init(setupReady: false))
        let owner = try makeController(client, platform: platform)
        try await owner.start()
        do {
            try await Task.detached { try client.retireStoppedOwnerForSetup() }.value
            XCTFail("An unprotected but enabled owner has not consented to shutdown")
        } catch { XCTAssertTrue(error.localizedDescription.contains("nightr stop")) }
        let waiting = try await request(.status, through: client)
        XCTAssertTrue(waiting.state.desiredEnabled)
        XCTAssertEqual(waiting.state.pause, .setup)
        XCTAssertFalse(waiting.holding)
    }

    func testManagedUpdateCannotDisplaceAnotherOwner() async throws {
        let client = try await prepareUpdate()
        let otherOwner = try RuntimeOwnership(directory: client.runtimeDirectory, globalLockDirectory: nil)
        let journal = try StateJournal.load(directory: client.runtimeDirectory)
        do {
            try await ControllerStartup.ensure(afterUpdate: true, runtimeDirectory: client.runtimeDirectory, pause: {}) { _ in
                XCTFail("a locked runtime must not trigger a launch")
            }
            XCTFail("a held ownership lock must reject the replacement")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("did not become ready"))
        }
        XCTAssertEqual(try StateJournal.load(directory: client.runtimeDirectory), journal)
        // The owner's lock precedes socket publication. A racing login can
        // publish during the wait and must receive the package readiness probe.
        let endpoint = StartupReplySocket(directory: client.runtimeDirectory)
        addTeardownBlock { await endpoint.stop() }
        let unready = ControllerStatus(engine: MonitorEngine(state: journal, sample: .init(setupReady: false)))
        do {
            try await ControllerStartup.ensure(afterUpdate: true, runtimeDirectory: client.runtimeDirectory, pause: {
                try await endpoint.listen(replying: .init(status: unready))
            }) { _ in
                XCTFail("a starting owner must not be replaced")
            }
            XCTFail("a late unready owner cannot confirm managed restart")
        } catch {
            XCTAssertEqual(error.localizedDescription, ControllerStartup.managedResumeMessage)
        }
        withExtendedLifetime(otherOwner) {}
    }

    func testStartupRejectsErrorsAndMalformedStatusBeforeAndAfterLaunch() async throws {
        let status = ControllerStatus(engine: MonitorEngine())
        var invalidSettings = Settings()
        invalidSettings.batteryBelow = 0
        let malformed = ControllerStatus(engine: MonitorEngine(settings: invalidSettings))
        let replies: [(ControllerResponse, String)] = [
            (.init(status: status, error: "journal failed"), "journal failed"),
            (.init(), "controller returned no status"),
            (.init(status: malformed), "battery_below must be an integer 1...100")
        ]
        for (reply, expectedError) in replies {
            try await assertRejectsReadiness(reply, error: expectedError)
        }
    }

    func testStartupRejectsMalformedJournalStateBeforeAndAfterLaunch() async throws {
        var invalidVersion = ControllerState()
        invalidVersion.schemaVersion += 1
        try await assertRejectsReadiness(.init(status: .init(engine: MonitorEngine(state: invalidVersion))),
                                         error: "incompatible controller state version")

        let invalidCounters: [(WritableKeyPath<ControllerState, Int>, Int)] = [
            (\.crashRestarts, 5), (\.conditionRetries, 11), (\.agentSamples, -1)
        ]
        for (counter, value) in invalidCounters {
            var state = ControllerState()
            state[keyPath: counter] = value
            try await assertRejectsReadiness(.init(status: .init(engine: MonitorEngine(state: state))),
                                             error: "invalid controller recovery counters")
        }

        for (limit, used) in [(0, 0), (11, 0), (3, -1), (3, 4)] {
            var state = ControllerState()
            var outage = OutageLedger(now: Date(), settings: Settings())
            outage.capturedLimit = limit
            outage.consumed = used
            state.outage = outage
            try await assertRejectsReadiness(.init(status: .init(engine: MonitorEngine(state: state))),
                                             error: "invalid captured hotspot attempt budget")
        }
    }

    func testStartupRejectsUnsafeEndpointWithoutLaunching() async throws {
        let client = try makeClient()
        try Data().write(to: client.runtimeDirectory.appendingPathComponent("controller.sock"))
        do {
            try await ControllerStartup.ensure(afterUpdate: true, runtimeDirectory: client.runtimeDirectory,
                                               pause: { XCTFail("an unsafe endpoint must not be retried") }) { _ in
                XCTFail("an unsafe endpoint must not trigger launch")
            }
            XCTFail("an unsafe endpoint must fail readiness")
        } catch {
            XCTAssertEqual(error.localizedDescription, "private controller socket is unavailable or unsafe")
        }
    }

    func testStartupWaitsForAnAbsentEndpointAfterLaunch() async throws {
        let client = try makeClient()
        let endpoint = StartupReplySocket(directory: client.runtimeDirectory)
        addTeardownBlock { await endpoint.stop() }
        let launched = expectation(description: "launch once for an absent endpoint")
        launched.assertForOverFulfill = true
        let reply = ControllerResponse(status: .init(engine: MonitorEngine()))
        try await ControllerStartup.ensure(afterUpdate: false, runtimeDirectory: client.runtimeDirectory,
                                           pause: { try await endpoint.listen(replying: reply) }) { arguments in
            XCTAssertEqual(arguments, ["--controller-only"])
            launched.fulfill()
        }
        await fulfillment(of: [launched], timeout: 1)
        let status = try await request(.status, through: client)
        XCTAssertFalse(status.state.desiredEnabled)
    }

    private func makeClient() throws -> ControllerClient {
        let directory = URL(fileURLWithPath: "/tmp/nh-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        return ControllerClient(runtimeDirectory: directory)
    }

    private func makeController(_ client: ControllerClient, platform: UpdateHandoffPlatform) throws -> ControllerService {
        let store = SettingsStore(url: client.runtimeDirectory.appendingPathComponent("config.json"))
        let controller = try ControllerService(platform: platform, settingsStore: store, runtimeDirectory: client.runtimeDirectory)
        addTeardownBlock { await controller.shutdown(preserveIntent: true) }
        return controller
    }

    private func startProtection(_ platform: UpdateHandoffPlatform, launchAtLogin: Bool = false) async throws -> (ControllerClient, ControllerService) {
        let client = try makeClient()
        var settings = Settings()
        settings.forever = true
        settings.launchAtLogin = launchAtLogin
        let store = SettingsStore(url: client.runtimeDirectory.appendingPathComponent("config.json"))
        try store.save(settings, expected: nil)

        let original = try makeController(client, platform: platform)
        try await original.start()
        let started = try await request(.start, through: client)
        XCTAssertTrue(started.state.desiredEnabled)
        _ = try await waitForHold(client)
        XCTAssertThrowsError(try OfflineController.assertQuiescent(runtimeDirectory: client.runtimeDirectory)) { error in
            XCTAssertTrue(error is RuntimeOwnershipBusyError)
        }
        return (client, original)
    }

    private func prepareUpdate(launchAtLogin: Bool = false) async throws -> ControllerClient {
        let platform = UpdateHandoffPlatform()
        let (client, original) = try await startProtection(platform, launchAtLogin: launchAtLogin)
        let prepared = try await request(.prepareUpdate, through: client)
        XCTAssertTrue(prepared.state.desiredEnabled)
        XCTAssertFalse(prepared.holding)
        let running = await original.isRunning()
        XCTAssertFalse(running)
        let events = await platform.events
        XCTAssertEqual(events, ["acquire", "release"])
        XCTAssertThrowsError(try client.request(.init(command: .status))) { error in
            XCTAssertTrue(error is ControllerUnavailableError)
        }
        try OfflineController.assertQuiescent(runtimeDirectory: client.runtimeDirectory)
        let journal = try StateJournal.load(directory: client.runtimeDirectory)
        XCTAssertTrue(journal.desiredEnabled)
        XCTAssertNil(journal.pause)
        XCTAssertFalse(journal.uncleanShutdown)
        return client
    }

    private func startBlockedPrepare() async throws -> (ControllerClient, ControllerService, UpdateHandoffPlatform, Task<ControllerResponse, Error>) {
        let platform = UpdateHandoffPlatform()
        let (client, original) = try await startProtection(platform)
        await platform.blockNextRelease()
        let reply = Task.detached { try client.request(.init(command: .prepareUpdate)) }
        addTeardownBlock {
            await platform.resumeRelease()
            _ = await reply.result
        }
        for _ in 0..<100 {
            if await platform.releaseBlocked { return (client, original, platform, reply) }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        throw IPCError.invalid("prepare-update did not reach the release gate")
    }

    private func assertRejectsReadiness(_ reply: ControllerResponse, error expectedError: String) async throws {
        for alreadyListening in [true, false] {
            let client = try makeClient()
            let endpoint = StartupReplySocket(directory: client.runtimeDirectory)
            addTeardownBlock { await endpoint.stop() }
            if alreadyListening { try await endpoint.listen(replying: reply) }
            do {
                try await ControllerStartup.ensure(afterUpdate: true, runtimeDirectory: client.runtimeDirectory,
                                                   pause: { XCTFail("an invalid status must not be retried") }) { _ in
                    XCTAssertFalse(alreadyListening, "an invalid status must not trigger launch")
                    try await endpoint.listen(replying: reply)
                }
                XCTFail("an invalid status must not signal readiness")
            } catch {
                XCTAssertEqual(error.localizedDescription, expectedError)
            }
            await endpoint.stop()
        }
    }

    private func launch(_ controller: ControllerService, through client: ControllerClient, afterUpdate: Bool) async throws {
        try await ControllerStartup.ensure(afterUpdate: afterUpdate, runtimeDirectory: client.runtimeDirectory,
                                           pause: { XCTFail("the launch fixture starts the controller before returning") }) { arguments in
            let launch = GUILaunchConfiguration(arguments: arguments)
            XCTAssertTrue(launch.headless)
            XCTAssertFalse(launch.afterDesktopInstall)
            XCTAssertEqual(launch.afterUpdate, afterUpdate)
            try await controller.start(afterDesktopInstall: launch.afterDesktopInstall, afterUpdate: launch.afterUpdate)
        }
    }

    private func request(_ command: ControllerCommand, through client: ControllerClient) async throws -> ControllerStatus {
        let intent = try (command == .start || command == .beginForce) ? client.startIntent() : nil
        let response = try await Task.detached { try client.request(.init(command: command, startIntent: intent)) }.value
        if let error = response.error { throw IPCError.invalid(error) }
        return try XCTUnwrap(response.status)
    }

    private func waitForHold(_ client: ControllerClient) async throws -> ControllerStatus {
        for _ in 0..<100 {
            let status = try await request(.status, through: client)
            if status.holding { return status }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        throw IPCError.invalid("protection was not confirmed by the controller")
    }

    private func waitForStatus(_ owner: ControllerService, satisfying condition: (ControllerStatus) -> Bool) async throws -> ControllerStatus {
        for _ in 0..<100 {
            let status = await owner.status()
            if condition(status) { return status }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw IPCError.invalid("controller did not reach the expected status")
    }
}

private actor FirstHandoffReply {
    private var first: ControllerResponse?
    init(_ first: ControllerResponse) { self.first = first }
    func take() -> ControllerResponse? { defer { first = nil }; return first }
}

private actor UpdateHandoffPlatform: ControllerPlatform {
    private var machine: MachineSample
    private(set) var events: [String] = []
    private var currentReadiness: Bool?
    private var helperLoss: UUID?
    private var blockConfirmation = false
    private var confirmationGate: CheckedContinuation<Void, Never>?
    private(set) var managedChecks = 0
    var confirmationBlocked: Bool { confirmationGate != nil }
    func powerOwnershipLoss() async -> UUID? { helperLoss }
    func setManagedReadiness(_ ready: Bool, blocked: Bool = false, loss: UUID? = nil) {
        currentReadiness = ready
        blockConfirmation = blocked
        helperLoss = loss
    }
    func managedHelperReady() async -> Bool {
        managedChecks += 1
        if blockConfirmation { await withCheckedContinuation { confirmationGate = $0 } }
        return currentReadiness ?? machine.setupReady
    }
    func resumeConfirmation() {
        blockConfirmation = false
        confirmationGate?.resume()
        confirmationGate = nil
    }
    private var blockRelease = false
    private var releaseGate: CheckedContinuation<Void, Never>?
    var releaseBlocked: Bool { releaseGate != nil }
    private var blockSample = false
    private var sampleGate: CheckedContinuation<Void, Never>?
    var sampleBlocked: Bool { sampleGate != nil }
    init(sample: MachineSample = MachineSample()) { machine = sample }
    func setSample(_ sample: MachineSample) { machine = sample }
    func blockNextSample() { blockSample = true }
    func sample() async -> MachineSample {
        if blockSample {
            blockSample = false
            await withCheckedContinuation { sampleGate = $0 }
        }
        return machine
    }
    func resumeSample() { sampleGate?.resume(); sampleGate = nil }
    private var blockProbes = false
    private var probeGate: CheckedContinuation<Void, Never>?
    var drainingProbes: Bool { probeGate != nil }
    func blockProbeDrain() { blockProbes = true }
    func drainSampling() async {
        if blockProbes { await withCheckedContinuation { probeGate = $0 } }
    }
    func finishProbes() { blockProbes = false; probeGate?.resume(); probeGate = nil }
    private(set) var acquiredSettings: [Settings] = []
    private var blockAcquire = false
    private var acquireGate: CheckedContinuation<Void, Never>?
    var acquireBlocked: Bool { acquireGate != nil }
    func blockNextAcquire() { blockAcquire = true }
    func resumeAcquire() {
        blockAcquire = false
        acquireGate?.resume()
        acquireGate = nil
    }
    func acquireProtection(settings: Settings, authorization: ProtectionAuthorization) async throws {
        try authorization.check()
        try await acquireProtection(settings: settings)
        if blockAcquire {
            blockAcquire = false
            await withCheckedContinuation { acquireGate = $0 }
            try authorization.check()
        }
    }
    private var acquireFailure: String?
    func failNextAcquire(_ message: String) { acquireFailure = message }
    func acquireProtection(settings: Settings) async throws {
        acquiredSettings.append(settings)
        events.append("acquire")
        if let acquireFailure {
            self.acquireFailure = nil
            throw IPCError.invalid(acquireFailure)
        }
    }
    private var displayOffline = false
    private var displayRetryPending = false
    private var previousRestorationFailure: String?
    func setDisplayOffline(_ offline: Bool) { displayOffline = offline }
    func setPreviousRestorationFailure(_ message: String?) { previousRestorationFailure = message }
    func confirmPreviousPowerRestoration() async throws {
        events.append("confirm restoration")
        if let previousRestorationFailure { throw IPCError.invalid(previousRestorationFailure) }
        try restoreDisplay()
    }
    private func restoreDisplay() throws {
        displayRetryPending = displayOffline
        if displayOffline { throw DisplayRestorationDeferred() }
    }
    func blockNextRelease() { blockRelease = true }
    private var releaseWillFail = false
    func failNextRelease() { releaseWillFail = true }
    func releaseProtection() async throws {
        if displayRetryPending {
            events.append("display retry")
            try restoreDisplay()
            return
        }
        events.append("release")
        if blockRelease {
            blockRelease = false
            await withCheckedContinuation { releaseGate = $0 }
        }
        if releaseWillFail {
            releaseWillFail = false
            throw IPCError.invalid("simulated missing release confirmation")
        }
        try restoreDisplay()
    }
    func resumeRelease() {
        blockRelease = false
        releaseGate?.resume()
        releaseGate = nil
    }
    func requestBatterySleep(cutoff: @Sendable () async -> Int?) async {
        if await cutoff() != nil { events.append("sleep") }
    }
    private var blockVerification = false
    private var verificationGate: CheckedContinuation<Bool, Never>?
    var verificationBlocked: Bool { verificationGate != nil }
    func blockNextVerification() { blockVerification = true }
    func finishVerification() {
        blockVerification = false
        verificationGate?.resume(returning: true)
        verificationGate = nil
    }
    func verifyInternet(timeout: TimeInterval) async -> Bool {
        events.append("verify")
        guard blockVerification else { return false }
        blockVerification = false
        return await withCheckedContinuation { verificationGate = $0 }
    }
    private var delayNotification = false
    private var notificationGate: CheckedContinuation<Void, Never>?
    private(set) var notificationFinished = false
    private(set) var notifications = 0
    var notificationBlocked: Bool { notificationGate != nil }
    func delayNotificationSettings() { delayNotification = true }
    func answerNotificationSettings() { notificationGate?.resume(); notificationGate = nil }
    func notifyHotspot(commit: HotspotNotificationCommit) async {
        if delayNotification { await withCheckedContinuation { notificationGate = $0 } }
        if await commit({}) { notifications += 1 }
        notificationFinished = true
    }
    private var joinGate: CheckedContinuation<Void, Never>?
    var joinBlocked: Bool { joinGate != nil }
    private(set) var joinCancelled = false
    func joinHotspot(ssid: String, timeout: TimeInterval) async -> JoinResult {
        await withCheckedContinuation { joinGate = $0 }
        return .failed
    }
    func cancelOperations() async { if joinBlocked { joinCancelled = true } }
    func reapJoin() { joinGate?.resume(); joinGate = nil }
}

private actor StartupReplySocket {
    let directory: URL
    private var socket: ControllerSocket?
    init(directory: URL) { self.directory = directory }
    func listen(replying response: ControllerResponse) throws {
        guard socket == nil else { throw IPCError.invalid("unexpected second readiness listen") }
        socket = try ControllerSocket(directory: directory) { request, _ in
            XCTAssertEqual(request.command, .status)
            return response
        }
    }
    func stop() { socket?.stop() }
}
