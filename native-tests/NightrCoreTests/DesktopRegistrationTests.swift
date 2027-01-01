import XCTest
import Foundation
import NightrTestProcess
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
@testable import NightrController
@testable import NightrCore

private let syntheticServiceManagementDomain = "SMAppServiceErrorDomain"
private let syntheticJobNotFoundCode = 6

private func syntheticJobNotFoundError(
    domain: String = syntheticServiceManagementDomain, code: Int = syntheticJobNotFoundCode
) -> NSError {
    NSError(domain: domain, code: code, userInfo: [NSLocalizedDescriptionKey: "Synthetic ServiceManagement failure"])
}

final class DesktopRegistrationTests: XCTestCase {
    @MainActor func testEnabledAndPendingAreIdempotent() async throws {
        let enabled = FakeDesktopService("main", .enabled), pending = FakeDesktopService("agent", .requiresApproval)
        let receipt = try DesktopRegistrationReceipt.enable([enabled, pending])
        XCTAssertEqual(receipt.pending, ["agent"])
        XCTAssertEqual(enabled.actions + pending.actions, [])
        try receipt.rollback()
        XCTAssertEqual(enabled.status, .enabled); XCTAssertEqual(pending.status, .requiresApproval)
    }
    @MainActor func testPartialFailureOnlyUndoesNewEnabledRegistration() async {
        let main = FakeDesktopService("main", .notRegistered), agent = FakeDesktopService("agent", .notRegistered)
        agent.registerFailure = true
        XCTAssertThrowsError(try DesktopRegistrationReceipt.enable([main, agent]))
        XCTAssertEqual(main.actions, ["register", "unregister"])
        XCTAssertEqual(main.status, .notRegistered)
        let existing = FakeDesktopService("existing", .enabled)
        XCTAssertThrowsError(try DesktopRegistrationReceipt.enable([existing, agent]))
        XCTAssertEqual(existing.actions, [])
    }
    @MainActor func testThrownRegisterWithPendingPostStatusIsNotFailureOrRollback() async throws {
        let pending = FakeDesktopService("main", .notRegistered), agent = FakeDesktopService("agent", .notRegistered)
        pending.registerFailure = true; pending.afterRegister = .requiresApproval
        let receipt = try DesktopRegistrationReceipt.enable([pending, agent])
        XCTAssertEqual(receipt.pending, ["main"])
        try receipt.rollback()
        XCTAssertEqual(pending.actions, ["register"])
        XCTAssertEqual(pending.status, .requiresApproval)
        XCTAssertEqual(agent.actions, ["register", "unregister"])
    }
    @MainActor func testNewPendingApprovalSurvivesLaterFailure() async {
        let pending = FakeDesktopService("main", .notRegistered), failed = FakeDesktopService("agent", .unavailable)
        pending.afterRegister = .requiresApproval
        XCTAssertThrowsError(try DesktopRegistrationReceipt.enable([pending, failed]))
        XCTAssertEqual(pending.status, .requiresApproval)
        XCTAssertEqual(pending.actions, ["register"])
    }
    @MainActor func testRollbackFailureIsReported() async {
        let main = FakeDesktopService("main", .notRegistered), failed = FakeDesktopService("agent", .unavailable)
        main.unregisterFailure = true
        XCTAssertThrowsError(try DesktopRegistrationReceipt.enable([main, failed])) {
            XCTAssertTrue($0.localizedDescription.contains("Could not undo"))
        }
    }
    @MainActor func testUnavailableStatusDoesNotClaimInstallationIsDamaged() async {
        let service = FakeDesktopService("Nightr menu bar app", .unavailable)
        XCTAssertThrowsError(try DesktopRegistrationReceipt.enable([service])) {
            XCTAssertTrue($0.localizedDescription.contains("System Settings → General → Login Items"))
            XCTAssertFalse($0.localizedDescription.contains("Reinstall"))
            XCTAssertFalse($0.localizedDescription.contains("Repair"))
        }
        XCTAssertEqual(service.actions, [])
    }
    @MainActor func testMissingBundleFilesGivesInstallationGuidance() async {
        let service = FakeDesktopService("Power helper", .missingBundleFiles)
        XCTAssertThrowsError(try DesktopRegistrationReceipt.enable([service])) {
            XCTAssertTrue($0.localizedDescription.contains("missing required files"))
            XCTAssertTrue($0.localizedDescription.contains("Reinstall Nightr"))
        }
        XCTAssertEqual(service.actions, [])
    }
    @MainActor func testEnableFailureNamesServiceAndActionWhileRollingBack() async {
        let main = FakeDesktopService("menu bar app", .notRegistered), agent = FakeDesktopService("background controller", .notRegistered)
        agent.registerFailure = true
        XCTAssertThrowsError(try DesktopRegistrationReceipt.enable([main, agent])) {
            XCTAssertTrue($0.localizedDescription.contains("Could not enable background controller"))
            XCTAssertTrue($0.localizedDescription.contains("Synthetic register failure"))
            XCTAssertTrue($0.localizedDescription.contains("Login Items, then retry"))
        }
        XCTAssertEqual(main.status, .notRegistered)
        XCTAssertEqual(agent.actions, ["register"])
    }
    @MainActor func testRegistrationMustBecomeEnabledOrPending() async {
        let service = FakeDesktopService("menu bar app", .notRegistered)
        service.afterRegister = .notRegistered
        XCTAssertThrowsError(try DesktopRegistrationReceipt.enable([service])) {
            XCTAssertTrue($0.localizedDescription.contains("macOS did not confirm registration"))
        }
    }
    @MainActor func testDisableFailureNamesServiceAndActionAndStopsBeforeController() async {
        let main = FakeDesktopService("menu bar app", .enabled), agent = FakeDesktopService("background controller", .enabled)
        main.unregisterFailure = true
        XCTAssertThrowsError(try DesktopRegistrationReceipt.disable([main, agent])) {
            XCTAssertTrue($0.localizedDescription.contains("Could not disable menu bar app"))
            XCTAssertTrue($0.localizedDescription.contains("Synthetic unregister failure"))
            XCTAssertTrue($0.localizedDescription.contains("System Settings → General → Login Items"))
        }
        XCTAssertEqual(agent.actions, [])
    }
    @MainActor func testDisableMustConfirmRemoval() async {
        let main = FakeDesktopService("menu bar app", .enabled)
        main.afterUnregister = .enabled
        XCTAssertThrowsError(try DesktopRegistrationReceipt.disable([main])) {
            XCTAssertTrue($0.localizedDescription.contains("macOS did not confirm removal"))
        }
    }
    @MainActor func testRollbackReportsUnconfirmedRemoval() async throws {
        let main = FakeDesktopService("menu bar app", .notRegistered)
        let receipt = try DesktopRegistrationReceipt.enable([main])
        main.afterUnregister = .enabled
        XCTAssertThrowsError(try receipt.rollback()) {
            XCTAssertTrue($0.localizedDescription.contains("Could not undo new registrations: menu bar app"))
        }
    }
    @MainActor func testNotFoundAttemptsRegistrationButNeverClaimsReadyWithoutConfirmation() async {
        let service = FakeDesktopService("menu bar app", .notFound)
        service.afterRegister = .notFound
        XCTAssertThrowsError(try DesktopRegistrationReceipt.enable([service])) {
            XCTAssertTrue($0.localizedDescription.contains("macOS did not confirm registration"))
            XCTAssertFalse($0.localizedDescription.contains("Reinstall"))
        }
        XCTAssertEqual(service.actions, ["register"])
    }
    @MainActor func testNotFoundDisableRequiresSuccessfulRemoval() async throws {
        let service = FakeDesktopService("menu bar app", .notFound)
        service.unregisterFailure = true
        XCTAssertThrowsError(try DesktopRegistrationReceipt.disable([service]))
        XCTAssertEqual(service.actions, ["unregister"])
        service.unregisterFailure = false; service.afterUnregister = .notFound
        try DesktopRegistrationReceipt.disable([service])
        XCTAssertEqual(service.actions, ["unregister", "unregister"])
    }

    @MainActor func testDisableNotFoundAcceptsJobNotFoundAfterConfirmingAbsence() async throws {
        for finalStatus in [DesktopServiceStatus.notFound, .notRegistered] {
            let service = FakeDesktopService("menu bar app", .notFound)
            service.unregisterError = syntheticJobNotFoundError()
            service.statusBeforeUnregisterFailure = finalStatus
            try DesktopRegistrationReceipt.disable([service])
            XCTAssertEqual(service.actions, ["unregister"])
            XCTAssertEqual(service.status, finalStatus)
        }
    }

    @MainActor func testDisableNotFoundRejectsUnrelatedFailuresEvenWhenStatusIsAbsent() async {
        let failures: [(String, Error)] = [
            ("wrong domain", syntheticJobNotFoundError(domain: "Wrong.ServiceManagement")),
            ("wrong code", syntheticJobNotFoundError(code: syntheticJobNotFoundCode + 1)),
            ("real failure", DesktopServiceError("Synthetic unregister failure"))
        ]
        for (label, failure) in failures {
            let service = FakeDesktopService("menu bar app", .notFound)
            service.unregisterError = failure
            service.statusBeforeUnregisterFailure = .notRegistered
            XCTAssertThrowsError(try DesktopRegistrationReceipt.disable([service]), label) { error in
                XCTAssertTrue(error.localizedDescription.contains("Could not disable menu bar app"), label)
            }
            XCTAssertEqual(service.actions, ["unregister"], label)
            XCTAssertEqual(service.status, .notRegistered, label)
        }
    }

    @MainActor func testDisableJobNotFoundRejectsContradictoryFinalStatus() async {
        for finalStatus in [DesktopServiceStatus.enabled, .requiresApproval, .unavailable, .missingBundleFiles] {
            let service = FakeDesktopService("menu bar app", .notFound)
            service.unregisterError = syntheticJobNotFoundError()
            service.statusBeforeUnregisterFailure = finalStatus
            XCTAssertThrowsError(try DesktopRegistrationReceipt.disable([service])) { error in
                XCTAssertTrue(error.localizedDescription.contains("Could not disable menu bar app"), error.localizedDescription)
            }
            XCTAssertEqual(service.actions, ["unregister"])
            XCTAssertEqual(service.status, finalStatus)
        }
    }

    @MainActor func testRemovalNotFoundAcceptsJobNotFoundAfterConfirmingAbsence() async throws {
        for finalStatus in [DesktopServiceStatus.notFound, .notRegistered] {
            let helper = FakeDesktopService("helper", .notRegistered)
            let login = FakeDesktopService("login", .notFound)
            login.unregisterError = syntheticJobNotFoundError()
            login.statusBeforeUnregisterFailure = finalStatus
            try await DesktopServiceRemoval.remove(helper: helper, login: [login], authorizeChanges: {}) { _ in (false, false) }
            XCTAssertEqual(login.actions, ["unregister"])
            XCTAssertEqual(login.status, finalStatus)
            XCTAssertEqual(helper.actions, [])
        }
    }

    @MainActor func testRemovalInventorySkipsOnlyServicesStillReportedMissing() async throws {
        let helper = FakeDesktopService("helper", .notFound)
        let main = FakeDesktopService("menu bar", .notFound)
        let agent = FakeDesktopService("login agent", .requiresApproval)
        var inventoryReads: [String] = []
        var authorizationCount = 0
        try await DesktopServiceRemoval.remove(helper: helper, login: [main, agent], authorizeChanges: {
            authorizationCount += 1
        }, inventoryConfirmsAbsence: { service in
            inventoryReads.append(service.name)
            return true
        }, unregister: { service in
            XCTAssertTrue(service === agent)
            try service.unregister()
        }, observePower: { status in
            XCTAssertEqual(status, .notFound)
            return (false, false)
        })
        XCTAssertEqual(inventoryReads, [main.name, helper.name])
        XCTAssertEqual(authorizationCount, 3)
        XCTAssertEqual(main.actions + helper.actions, [])
        XCTAssertEqual(agent.actions, ["unregister"])
        XCTAssertEqual(agent.status, .notRegistered)
    }

    @MainActor func testRemovalInventoryDoesNotAcceptAPermissionError() async throws {
        let helper = FakeDesktopService("helper", .enabled)
        let main = FakeDesktopService("menu bar", .requiresApproval)
        let agent = FakeDesktopService("login agent", .enabled)
        main.unregisterError = syntheticJobNotFoundError(code: 1)
        main.statusBeforeUnregisterFailure = .notFound
        do {
            try await DesktopServiceRemoval.remove(helper: helper, login: [main, agent], authorizeChanges: {},
                inventoryConfirmsAbsence: { _ in true }, observePower: { _ in (false, false) })
            XCTFail("An attempted unregister must not convert a permission error into absence")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("Could not disable menu bar"))
        }
        XCTAssertEqual(main.actions, ["unregister"])
        XCTAssertEqual(agent.actions + helper.actions, [])
    }

    @MainActor func testRollbackAcceptsJobNotFoundAfterConfirmingAbsence() async throws {
        for finalStatus in [DesktopServiceStatus.notFound, .notRegistered] {
            let service = FakeDesktopService("menu bar app", .notRegistered)
            let receipt = try DesktopRegistrationReceipt.enable([service])
            service.status = .notFound
            service.unregisterError = syntheticJobNotFoundError()
            service.statusBeforeUnregisterFailure = finalStatus
            try receipt.rollback()
            XCTAssertEqual(service.actions, ["register", "unregister"])
            XCTAssertEqual(service.status, finalStatus)
        }
    }

    @MainActor func testRollbackJobNotFoundRejectsContradictoryFinalStatus() async throws {
        for finalStatus in [DesktopServiceStatus.enabled, .requiresApproval, .unavailable, .missingBundleFiles] {
            let service = FakeDesktopService("menu bar app", .notRegistered)
            let receipt = try DesktopRegistrationReceipt.enable([service])
            service.status = .notFound
            service.unregisterError = syntheticJobNotFoundError()
            service.statusBeforeUnregisterFailure = finalStatus
            XCTAssertThrowsError(try receipt.rollback()) { error in
                XCTAssertTrue(error.localizedDescription.contains("Could not undo new registrations: menu bar app"))
            }
            XCTAssertEqual(service.actions, ["register", "unregister"])
            XCTAssertEqual(service.status, finalStatus)
        }
    }

    @MainActor func testRollbackDoesNotSwallowRealFailureWhenStatusBecomesAbsent() async throws {
        let service = FakeDesktopService("menu bar app", .notRegistered)
        let receipt = try DesktopRegistrationReceipt.enable([service])
        service.status = .notFound
        service.unregisterError = DesktopServiceError("Synthetic rollback failure")
        service.statusBeforeUnregisterFailure = .notRegistered
        XCTAssertThrowsError(try receipt.rollback()) { error in
            XCTAssertTrue(error.localizedDescription.contains("Could not undo new registrations: menu bar app"))
        }
        XCTAssertEqual(service.actions, ["register", "unregister"])
        XCTAssertEqual(service.status, .notRegistered)
    }
    @MainActor func testThrownRegisterThatEnabledServiceIsRolledBack() async {
        let service = FakeDesktopService("menu bar app", .notRegistered)
        service.registerFailure = true; service.mutateBeforeRegisterFailure = true
        XCTAssertThrowsError(try DesktopRegistrationReceipt.enable([service]))
        XCTAssertEqual(service.actions, ["register", "unregister"])
        XCTAssertEqual(service.status, .notRegistered)
    }
    @MainActor func testRollbackDoesNotTreatLookupFailureAsRemoval() async throws {
        let service = FakeDesktopService("menu bar app", .notRegistered)
        let receipt = try DesktopRegistrationReceipt.enable([service])
        service.status = .notFound; service.unregisterFailure = true
        XCTAssertThrowsError(try receipt.rollback())
        XCTAssertEqual(service.actions, ["register", "unregister"])
    }
    @MainActor func testDisableIsOrderedAndSkipsAbsentServices() async throws {
        var order: [String] = []
        let main = FakeDesktopService("main", .enabled), agent = FakeDesktopService("agent", .requiresApproval)
        main.onUnregister = { order.append("main") }; agent.onUnregister = { order.append("agent") }
        try DesktopRegistrationReceipt.disable([main, agent])
        XCTAssertEqual(order, ["main", "agent"])
        try DesktopRegistrationReceipt.disable([main, agent])
        XCTAssertEqual(order, ["main", "agent"])
    }

    @MainActor func testDelayedLoginDisableRespectsNewerEnableInBothCompletionOrders() async throws {
        for enableBeforeReply in [true, false] {
            let directory = try registrationDirectory()
            let disableGate = DesktopRegistrationGate(directory: directory, expectedUID: getuid(), now: { 0 })
            let enableGate = DesktopRegistrationGate(directory: directory, expectedUID: getuid(), now: { 0 })
            let firstWindow = SettingsStore(url: directory.appendingPathComponent("config.json"))
            let secondWindow = SettingsStore(url: firstWindow.url)
            let owner = try await registrationController(in: directory, store: firstWindow)
            let main = FakeDesktopService("main", .enabled)
            let agent = FakeDesktopService("agent", .enabled)
            let login = [main, agent]
            agent.onUnregister = {
                do { try enableGate.withLock {}; XCTFail("Removal must hold the registration gate") }
                catch { XCTAssertTrue(error.localizedDescription.contains("starting or changing setup")) }
            }
            var disabled = try firstWindow.load()
            disabled.launchAtLogin = false
            let commit = try firstWindow.commit(disabled, expected: nil)

            func saveEnabled() throws {
                var enabled = try secondWindow.load()
                enabled.launchAtLogin = true
                _ = try enableGate.enableLoginAndSave(login) {
                    try secondWindow.commit(enabled, expected: commit.bytes)
                }
            }

            if enableBeforeReply { try saveEnabled() }
            var finished = false
            do {
                try await finishLoginSave(commit, in: firstWindow, gate: disableGate, services: login, apply: { saved in
                    try await applyLoginSave(saved, to: owner)
                }, finished: { finished = true })
                XCTAssertFalse(enableBeforeReply, "The delayed controller request should be superseded")
            } catch {
                XCTAssertTrue(enableBeforeReply)
                XCTAssertTrue(error.localizedDescription.contains("Newer settings were saved"))
            }
            XCTAssertTrue(finished)
            if !enableBeforeReply {
                XCTAssertEqual(main.status, .notRegistered)
                XCTAssertEqual(agent.status, .notRegistered)
                try saveEnabled()
            }
            XCTAssertTrue(try secondWindow.load().launchAtLogin)
            XCTAssertEqual(main.status, .enabled)
            XCTAssertEqual(agent.status, .enabled)
            let actions = enableBeforeReply ? [] : ["unregister", "register"]
            XCTAssertEqual(main.actions, actions)
            XCTAssertEqual(agent.actions, actions)
        }
    }

    @MainActor func testFailedLoginEnableRollsBackBeforeDelayedDisable() async throws {
        let directory = try registrationDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let gate = DesktopRegistrationGate(directory: directory, expectedUID: getuid(), now: { 0 })
        let firstWindow = SettingsStore(url: directory.appendingPathComponent("config.json"))
        let secondWindow = SettingsStore(url: firstWindow.url)
        let main = FakeDesktopService("main", .enabled)
        let agent = FakeDesktopService("agent", .notRegistered)
        let login = [main, agent]
        var disabled = try firstWindow.load()
        disabled.launchAtLogin = false
        let commit = try firstWindow.commit(disabled, expected: nil)

        // The second window encounters a save conflict after registering.
        // Its rollback runs inside the same gate and leaves prior registrations alone.
        agent.onUnregister = {
            do { try gate.withLock { XCTFail("Rollback must still hold the registration gate") } }
            catch { XCTAssertTrue(error.localizedDescription.contains("starting or changing setup")) }
        }
        var enabled = disabled
        enabled.launchAtLogin = true
        XCTAssertThrowsError(try gate.enableLoginAndSave(login) {
            try secondWindow.commit(enabled, expected: nil)
        }) { XCTAssertTrue($0.localizedDescription.contains("config changed")) }
        XCTAssertEqual(main.actions, [])
        XCTAssertEqual(agent.actions, ["register", "unregister"])

        // Another save can update an unrelated setting without cancelling
        // the still-requested removal.
        disabled.batteryBelow = 30
        _ = try secondWindow.commit(disabled, expected: commit.bytes)
        try gate.disableLoginIfSavedDisabled(login) { try firstWindow.load().launchAtLogin }
        XCTAssertEqual(try firstWindow.load(), disabled)
        XCTAssertEqual(main.actions, ["unregister"])
        XCTAssertEqual(agent.actions, ["register", "unregister"])
        XCTAssertEqual(main.status, .notRegistered)
        XCTAssertEqual(agent.status, .notRegistered)
    }

    @MainActor func testSupersededLoginDisableReconcilesLatestSavedFalse() async throws {
        let directory = try registrationDirectory()
        let store = SettingsStore(url: directory.appendingPathComponent("config.json"))
        let otherWindow = SettingsStore(url: store.url)
        let owner = try await registrationController(in: directory, store: store)
        let gate = DesktopRegistrationGate(directory: directory, expectedUID: getuid(), now: { 0 })
        let main = FakeDesktopService("main", .enabled), agent = FakeDesktopService("agent", .enabled)
        var disabled = try store.load()
        disabled.launchAtLogin = false
        let first = try store.commit(disabled, expected: nil)
        var updated = try otherWindow.load()
        updated.batteryBelow = 30
        var latestID: UUID?
        var accepted: [UUID] = []
        var finished = false
        var order: [String] = []
        main.onUnregister = { order.append("main") }
        agent.onUnregister = {
            XCTAssertEqual(accepted.first, latestID)
            XCTAssertEqual(accepted.count, 1)
            order.append("agent")
        }

        do {
            try await finishLoginSave(first, in: store, gate: gate, services: [main, agent], apply: { saving in
                if saving.request.desktopSaveID == first.request.desktopSaveID {
                    // B opens from the saved false and commits an unrelated
                    // edit while A's controller delivery is still delayed.
                    latestID = try otherWindow.commit(updated, expected: first.bytes).request.desktopSaveID
                }
                try await applyLoginSave(saving, to: owner)
                accepted.append(try XCTUnwrap(saving.request.desktopSaveID))
            }, finished: { finished = true })
            XCTFail("The original superseded Save error should still be reported")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("Newer settings were saved"))
        }
        XCTAssertTrue(finished)
        XCTAssertEqual(order, ["main", "agent"])
        XCTAssertEqual(try store.load(), updated)
        await owner.send(.tick(.init()))
        let status = await owner.status()
        XCTAssertEqual(status.settings, updated)
    }

    @MainActor func testFailedLoginReconciliationKeepsRegistrationAndCanRetry() async throws {
        let directory = try registrationDirectory()
        let store = SettingsStore(url: directory.appendingPathComponent("config.json"))
        let owner = try await registrationController(in: directory, store: store)
        let gate = DesktopRegistrationGate(directory: directory, expectedUID: getuid(), now: { 0 })
        let main = FakeDesktopService("main", .enabled), agent = FakeDesktopService("agent", .requiresApproval)
        var disabled = try store.load()
        disabled.launchAtLogin = false
        let first = try store.commit(disabled, expected: nil)
        // Two saves can have identical bytes but only one controller receipt.
        let second = try store.commit(disabled, expected: first.bytes)
        XCTAssertEqual(first.bytes, second.bytes)
        XCTAssertNotEqual(first.request.desktopSaveID, second.request.desktopSaveID)
        var finished = false

        func attempt(rejectNewer: Bool = false, saveAgain: Bool = false, expecting detail: String? = nil) async {
            do {
                try await finishLoginSave(first, in: store, gate: gate, services: [main, agent], apply: { saved in
                    if rejectNewer, saved.id == second.id { throw IPCError.invalid("Synthetic controller write failed") }
                    try await applyLoginSave(saved, to: owner)
                    if saveAgain, saved.id == second.id {
                        _ = try store.commit(disabled, expected: second.bytes)
                    }
                }, finished: { finished = true })
                XCTFail("The original superseded Save error should still be reported")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains("Newer settings were saved"))
                if let detail { XCTAssertTrue(error.localizedDescription.contains(detail)) }
            }
        }

        await attempt(rejectNewer: true, expecting: "Synthetic controller write failed")
        XCTAssertFalse(finished)
        XCTAssertEqual(main.actions + agent.actions, [])
        let marker = directory.appendingPathComponent("uninstall-transaction.json")
        try Data().write(to: marker)
        await attempt(expecting: "Finish or repair")
        XCTAssertFalse(finished)
        XCTAssertEqual(main.actions + agent.actions, [])
        try FileManager.default.removeItem(at: marker)

        await attempt(saveAgain: true, expecting: "Settings changed again")
        XCTAssertFalse(finished)
        XCTAssertEqual(main.actions + agent.actions, [])
        await attempt()
        XCTAssertTrue(finished)
        XCTAssertEqual(main.actions, ["unregister"])
        XCTAssertEqual(agent.actions, ["unregister"])
        XCTAssertEqual(try store.load(), disabled)
    }

    @MainActor func testUnchangedLoginOptOutDoesNotRemoveRegistrations() async throws {
        let directory = try registrationDirectory()
        let store = SettingsStore(url: directory.appendingPathComponent("config.json"))
        var disabled = Settings()
        disabled.launchAtLogin = false
        let defaults = try JSONEncoder().encode(disabled)
        try defaults.write(to: store.url)
        let legacyReceipt = directory.appendingPathComponent(".config.json.nightr-battery")
        try Data("{\"committed\":{\"id\":\"\(UUID())\",\"cutoff\":20}}".utf8).write(to: legacyReceipt)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: legacyReceipt.path)
        let owner = try await registrationController(in: directory, store: store)
        let gate = DesktopRegistrationGate(directory: directory, expectedUID: getuid(), now: { 0 })
        let main = FakeDesktopService("main", .enabled), agent = FakeDesktopService("agent", .requiresApproval)
        XCTAssertNil(try store.loadForEditing().pendingLoginRemoval)
        disabled.batteryBelow = 30
        let unrelated = try store.commit(disabled, expected: defaults)
        try await finishLoginSave(unrelated, in: store, gate: gate, services: [main, agent], apply: { commit in
            try await applyLoginSave(commit, to: owner)
        }, finished: { XCTFail("An unchanged login preference cannot authorize removal") })
        XCTAssertNil(try SettingsStore(url: store.url).loadForEditing().pendingLoginRemoval)
        XCTAssertEqual(main.actions + agent.actions, [])
        await owner.send(.tick(.init()))
        let status = await owner.status()
        XCTAssertEqual(status.settings, disabled)
    }

    @MainActor func testUnchangedGuidedLoginPreservesLaterSettingsChoiceInBothDirections() async throws {
        for original in [false, true] {
            let directory = try registrationDirectory()
            let store = SettingsStore(url: directory.appendingPathComponent("config.json"))
            let gate = DesktopRegistrationGate(directory: directory, expectedUID: getuid(), now: { 0 })
            let services = [FakeDesktopService("main", .notRegistered), FakeDesktopService("agent", .notRegistered)]
            var initial = Settings()
            initial.launchAtLogin = original
            let baseline = try JSONEncoder().encode(initial)
            try baseline.write(to: store.url)
            var guide = SettingsStore.GuidedLoginChoice(enabled: try store.load().launchAtLogin)
            var newer = initial
            newer.launchAtLogin = !original
            newer.batteryBelow = 32
            let saved = try store.commit(newer, expected: baseline)
            let owner = try await registrationController(in: directory, store: store)
            try await finishLoginSave(saved, in: store, gate: gate, services: services, apply: {
                try await applyLoginSave($0, to: owner)
            })

            let result = try store.prepareGuidedLogin(&guide, gate: { gate }, services: { services })
            XCTAssertNil(result.commit)
            XCTAssertFalse(result.approvalPending)
            XCTAssertEqual(services.flatMap(\.actions), [])
            XCTAssertEqual(try Data(contentsOf: store.url), saved.bytes)
            XCTAssertEqual(try store.desktopPolicy()?.id, saved.id)
        }
    }

    @MainActor func testGuidedLoginRechecksPreferenceInsideRegistrationGate() async throws {
        let directory = try registrationDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = SettingsStore(url: directory.appendingPathComponent("config.json"))
        var guide = SettingsStore.GuidedLoginChoice(enabled: true)
        var disabled = Settings()
        disabled.launchAtLogin = false
        let main = FakeDesktopService("main", .notRegistered)
        var intervening: SettingsStore.Commit?
        let gate = DesktopRegistrationGate(directory: directory, expectedUID: getuid(), now: {
            // The expired uninstall authorization invokes this after the gate
            // has been taken, before Guided Setup re-reads the preference.
            do { intervening = try store.commit(disabled, expected: nil) }
            catch { XCTFail("Synthetic Settings opt-out failed: \(error)") }
            return 120_000_000_001
        })
        let authorization = directory.appendingPathComponent("uninstall-services.json")
        try Data("{\"issuedAt\":0}".utf8).write(to: authorization)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: authorization.path)

        let result = try store.prepareGuidedLogin(&guide, gate: { gate }, services: { [main] })
        XCTAssertEqual(main.actions, [])
        XCTAssertEqual(result.commit?.id, try XCTUnwrap(intervening).id)
        XCTAssertEqual(try store.load(), disabled)
    }

    @MainActor func testGuidedLoginStillEnabledCanCompleteFirstTimeRegistration() async throws {
        let directory = try registrationDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = SettingsStore(url: directory.appendingPathComponent("config.json"))
        let gate = DesktopRegistrationGate(directory: directory, expectedUID: getuid(), now: { 0 })
        let main = FakeDesktopService("main", .notRegistered), agent = FakeDesktopService("agent", .notRegistered)
        agent.afterRegister = .requiresApproval
        var guide = SettingsStore.GuidedLoginChoice(enabled: try store.load().launchAtLogin)

        let result = try store.prepareGuidedLogin(&guide, gate: { gate }, services: { [main, agent] })
        XCTAssertNil(result.commit)
        XCTAssertTrue(result.approvalPending)
        XCTAssertEqual(main.actions, ["register"])
        XCTAssertEqual(agent.status, .requiresApproval)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.url.path))
    }

    @MainActor func testFirstRunLoginOptOutCompletesInGuideAndSettingsWithAbsentJobs() async throws {
        for guided in [true, false] {
            let directory = try registrationDirectory()
            let store = SettingsStore(url: directory.appendingPathComponent("config.json"))
            let gate = DesktopRegistrationGate(directory: directory, expectedUID: getuid(), now: { 0 })
            let owner = try await registrationController(in: directory, store: store)
            let main = FakeDesktopService("main", .notRegistered)
            let agent = FakeDesktopService("agent", .notFound)
            agent.unregisterError = syntheticJobNotFoundError()
            let services = [main, agent]
            let initial = try store.loadForEditing()
            XCTAssertNil(initial.bytes)
            XCTAssertTrue(initial.settings.launchAtLogin)
            let saved: SettingsStore.Commit
            if guided {
                var guide = SettingsStore.GuidedLoginChoice(enabled: initial.settings.launchAtLogin)
                guide.enabled = false
                saved = try XCTUnwrap(store.prepareGuidedLogin(&guide, gate: { gate }, services: { services }).commit)
            } else {
                var draft = initial.settings
                draft.launchAtLogin = false
                saved = try store.commit(draft, expected: initial.bytes)
            }
            XCTAssertEqual(try store.loadForEditing().pendingLoginRemoval?.id, saved.id)
            var finished = false
            try await finishLoginSave(saved, in: store, gate: gate, services: services, apply: {
                try await applyLoginSave($0, to: owner)
            }, finished: { finished = true })
            let reopened = try SettingsStore(url: store.url).loadForEditing()
            // The controller consumes a delivered Save on its next sample.
            await owner.send(.tick(.init()))
            let status = await owner.status()
            XCTAssertTrue(finished)
            XCTAssertFalse(status.settings.launchAtLogin)
            XCTAssertFalse(reopened.settings.launchAtLogin)
            XCTAssertNil(reopened.pendingLoginRemoval)
            XCTAssertEqual(main.actions, [])
            XCTAssertEqual(agent.actions, ["unregister"])
            await owner.shutdown()
        }
    }

    @MainActor func testFirstRunNotFoundPermissionFailurePersistsPendingRemovalAndRetries() async throws {
        let directory = try registrationDirectory()
        let store = SettingsStore(url: directory.appendingPathComponent("config.json"))
        let gate = DesktopRegistrationGate(directory: directory, expectedUID: getuid(), now: { 0 })
        let owner = try await registrationController(in: directory, store: store)
        let main = FakeDesktopService("main", .notFound)
        let agent = FakeDesktopService("agent", .notFound)
        for service in [main, agent] {
            // Code 1 is not the exact job-not-found result. Even a final
            // notFound status must leave this removal unresolved.
            service.unregisterError = syntheticJobNotFoundError(code: 1)
            service.statusBeforeUnregisterFailure = .notFound
            service.afterUnregister = .notFound
        }
        let services = [main, agent]
        var disabled = Settings()
        disabled.launchAtLogin = false
        let saved = try store.commit(disabled, expected: nil)
        let savedBytes = try Data(contentsOf: store.url)
        var finished = false
        do {
            try await finishLoginSave(saved, in: store, gate: gate, services: services, apply: {
                try await applyLoginSave($0, to: owner)
            }, finished: { finished = true })
            XCTFail("A generic permission error must not confirm login removal")
        } catch let pending as SettingsStore.LoginRemovalPendingError {
            XCTAssertEqual(pending.commitID, saved.id)
            XCTAssertTrue(pending.localizedDescription.contains("Synthetic ServiceManagement failure"))
            XCTAssertTrue(store.canFinishSaveWithPendingRemoval(saved, error: pending))
        }
        XCTAssertFalse(finished)
        XCTAssertEqual(try Data(contentsOf: store.url), savedBytes)
        XCTAssertFalse(try store.load().launchAtLogin)
        XCTAssertEqual(main.actions, ["unregister"])
        XCTAssertEqual(agent.actions, [])

        let reopened = SettingsStore(url: store.url)
        let retry = try XCTUnwrap(reopened.loadForEditing().pendingLoginRemoval)
        XCTAssertEqual(retry.id, saved.id)
        XCTAssertTrue(try reopened.isCurrentPendingLoginRemoval(saved.id))
        do {
            // A subsequent Guided Continue may re-deliver the same receipt,
            // but another ambiguous removal still cannot be called success.
            try await finishLoginSave(retry, in: reopened, gate: gate, services: services, apply: {
                try await applyLoginSave($0, to: owner)
            }, finished: { finished = true })
            XCTFail("The repeated same-receipt removal must remain pending")
        } catch let pending as SettingsStore.LoginRemovalPendingError {
            XCTAssertEqual(pending.commitID, saved.id)
        }
        XCTAssertFalse(finished)
        XCTAssertTrue(try reopened.isCurrentPendingLoginRemoval(saved.id))
        XCTAssertEqual(try Data(contentsOf: store.url), savedBytes)
        XCTAssertEqual(main.actions, ["unregister", "unregister"])
        XCTAssertEqual(agent.actions, [])

        main.unregisterError = nil
        agent.unregisterError = nil
        try await finishLoginSave(retry, in: reopened, gate: gate, services: services, apply: {
            try await applyLoginSave($0, to: owner)
        }, finished: { finished = true })
        XCTAssertTrue(finished)
        XCTAssertNil(try reopened.loadForEditing().pendingLoginRemoval)
        XCTAssertFalse(try reopened.isCurrentPendingLoginRemoval(saved.id))
        XCTAssertEqual(main.actions, ["unregister", "unregister", "unregister"])
        XCTAssertEqual(agent.actions, ["unregister"])
        XCTAssertEqual(main.status, .notFound)
        XCTAssertEqual(agent.status, .notFound)
    }

    @MainActor func testLoginRemovalPendingErrorTracksAcknowledgedUnrelatedReceipt() async throws {
        let directory = try registrationDirectory()
        let store = SettingsStore(url: directory.appendingPathComponent("config.json"))
        let gate = DesktopRegistrationGate(directory: directory, expectedUID: getuid(), now: { 0 })
        let owner = try await registrationController(in: directory, store: store)
        let main = FakeDesktopService("main", .enabled)
        main.unregisterFailure = true
        var disabled = Settings()
        disabled.launchAtLogin = false
        let first = try store.commit(disabled, expected: nil)
        var unrelated = disabled
        unrelated.batteryBelow = 30
        var currentCommit: SettingsStore.Commit?
        var delivered: [UUID] = []
        var finished = false
        do {
            try await finishLoginSave(first, in: store, gate: gate, services: [main], apply: {
                delivered.append($0.id)
                try await applyLoginSave($0, to: owner)
                if $0.id == first.id {
                    // Acknowledge A first, then save B while A's delivery is
                    // still in progress. The controller accepts B next.
                    currentCommit = try store.commit(unrelated, expected: first.bytes)
                }
            }, finished: { finished = true })
            XCTFail("The synthetic unregister failure must remain pending")
        } catch let pending as SettingsStore.LoginRemovalPendingError {
            XCTAssertEqual(pending.commitID, currentCommit?.id)
            XCTAssertNotEqual(pending.commitID, first.id)
            XCTAssertFalse(store.canFinishSaveWithPendingRemoval(first, error: pending))
            XCTAssertTrue(store.canFinishSaveWithPendingRemoval(try XCTUnwrap(currentCommit), error: pending))
        }
        let current = try XCTUnwrap(currentCommit)
        XCTAssertEqual(delivered, [first.id, current.id])
        XCTAssertFalse(finished)
        XCTAssertEqual(try Data(contentsOf: store.url), current.bytes)
        XCTAssertEqual(try store.loadForEditing().pendingLoginRemoval?.id, current.id)
        XCTAssertFalse(try store.isCurrentPendingLoginRemoval(first.id))
        XCTAssertTrue(try store.isCurrentPendingLoginRemoval(current.id))
        XCTAssertEqual(main.actions, ["unregister"])

        main.unregisterFailure = false
        let retry = try XCTUnwrap(store.loadForEditing().pendingLoginRemoval)
        try await finishLoginSave(retry, in: store, gate: gate, services: [main], apply: {
            try await applyLoginSave($0, to: owner)
        }, finished: { finished = true })
        XCTAssertTrue(finished)
        XCTAssertNil(try store.loadForEditing().pendingLoginRemoval)
        XCTAssertEqual(main.actions, ["unregister", "unregister"])
        XCTAssertEqual(try store.load(), unrelated)
    }

    @MainActor func testLoginRemovalPendingErrorIsErasedByControllerDeliveryFailure() async throws {
        let directory = try registrationDirectory()
        let store = SettingsStore(url: directory.appendingPathComponent("config.json"))
        let gate = DesktopRegistrationGate(directory: directory, expectedUID: getuid(), now: { 0 })
        let owner = try await registrationController(in: directory, store: store)
        let main = FakeDesktopService("main", .enabled)
        main.unregisterFailure = true
        var disabled = Settings()
        disabled.launchAtLogin = false
        let first = try store.commit(disabled, expected: nil)
        var unrelated = disabled
        unrelated.batteryBelow = 30
        let current = try store.commit(unrelated, expected: first.bytes)
        var finished = false
        do {
            try await finishLoginSave(first, in: store, gate: gate, services: [main], apply: {
                if $0.id == first.id { throw IPCError.invalid("Synthetic controller delivery failure") }
                try await applyLoginSave($0, to: owner)
            }, finished: { finished = true })
            XCTFail("A controller failure must remain a delivery failure")
        } catch {
            XCTAssertFalse(error is SettingsStore.LoginRemovalPendingError)
            XCTAssertTrue(error.localizedDescription.contains("Synthetic controller delivery failure"))
            XCTAssertTrue(error.localizedDescription.contains("Synthetic unregister failure"))
            XCTAssertFalse(store.canFinishSaveWithPendingRemoval(current, error: error))
        }
        XCTAssertFalse(finished)
        XCTAssertEqual(try Data(contentsOf: store.url), current.bytes)
        XCTAssertEqual(try store.loadForEditing().pendingLoginRemoval?.id, current.id)
        XCTAssertEqual(main.actions, ["unregister"])
    }

    @MainActor func testOfflineSettingsSaveKeepsLoginRemovalPending() async throws {
        let directory = try registrationDirectory()
        let store = SettingsStore(url: directory.appendingPathComponent("config.json"))
        let gate = DesktopRegistrationGate(directory: directory, expectedUID: getuid(), now: { 0 })
        let main = FakeDesktopService("main", .enabled)
        var disabled = Settings()
        disabled.launchAtLogin = false
        let saved = try store.commit(disabled, expected: nil)
        do {
            try await finishLoginSave(saved, in: store, gate: gate, services: [main], apply: { _ in
                throw ControllerUnavailableError()
            })
            XCTFail("An absent controller cannot confirm delivery for removal")
        } catch let unavailable as ControllerUnavailableError {
            XCTAssertTrue(store.canFinishSaveWithPendingRemoval(saved, error: unavailable))
        }
        XCTAssertEqual(try store.load(), disabled)
        XCTAssertEqual(try store.loadForEditing().pendingLoginRemoval?.id, saved.id)
        XCTAssertEqual(main.actions, [])
        XCTAssertEqual(main.status, .enabled)
    }

    @MainActor func testGuidedPendingRemovalContinuationRequiresSameReceiptAndHonorsNewerEnable() throws {
        let directory = try registrationDirectory()
        let store = SettingsStore(url: directory.appendingPathComponent("config.json"))
        let gate = DesktopRegistrationGate(directory: directory, expectedUID: getuid(), now: { 0 })
        let main = FakeDesktopService("main", .enabled)
        var guide = SettingsStore.GuidedLoginChoice(enabled: true)
        guide.enabled = false
        let first = try XCTUnwrap(store.prepareGuidedLogin(&guide, gate: { gate }, services: { [main] }).commit)
        let firstBytes = try Data(contentsOf: store.url)

        // Guided Setup's second Continue uses this exact predicate. Reading it
        // must not rewrite the saved preferences or consume the receipt.
        XCTAssertTrue(try store.isCurrentPendingLoginRemoval(first.id))
        XCTAssertEqual(try Data(contentsOf: store.url), firstBytes)

        let unchanged = try store.load()
        let newerOptOut = try store.commit(unchanged, expected: first.bytes)
        XCTAssertEqual(newerOptOut.bytes, first.bytes)
        XCTAssertNotEqual(newerOptOut.id, first.id)
        XCTAssertFalse(try store.isCurrentPendingLoginRemoval(first.id))
        XCTAssertTrue(try store.isCurrentPendingLoginRemoval(newerOptOut.id))

        // A Settings or another window's enable supersedes the delivered
        // opt-out; the old pending choice cannot authorize a guided advance.
        _ = try gate.enableLoginAndSave([main]) {
            try store.commit(Settings(), expected: newerOptOut.bytes)
        }
        XCTAssertFalse(try store.isCurrentPendingLoginRemoval(newerOptOut.id))
        XCTAssertTrue(try store.load().launchAtLogin)
        XCTAssertEqual(main.actions, [])
    }

    @MainActor func testGuidedLoginRetryDoesNotReassertSupersededEnable() async throws {
        let directory = try registrationDirectory()
        let store = SettingsStore(url: directory.appendingPathComponent("config.json"))
        let gate = DesktopRegistrationGate(directory: directory, expectedUID: getuid(), now: { 0 })
        let owner = try await registrationController(in: directory, store: store)
        let main = FakeDesktopService("main", .notRegistered)
        var disabled = Settings()
        disabled.launchAtLogin = false
        try JSONEncoder().encode(disabled).write(to: store.url)
        var guide = SettingsStore.GuidedLoginChoice(enabled: try store.load().launchAtLogin)
        guide.enabled = true
        let enable = try XCTUnwrap(store.prepareGuidedLogin(&guide, gate: { gate }, services: { [main] }).commit)
        XCTAssertEqual(main.actions, ["register"])
        do {
            try await finishLoginSave(enable, in: store, gate: gate, services: [main], apply: { _ in
                throw IPCError.invalid("Synthetic controller delivery failure")
            })
            XCTFail("Expected the first Continue to fail after saving the enable")
        } catch { XCTAssertTrue(error.localizedDescription.contains("Synthetic controller delivery failure")) }
        let optOut = try SettingsStore(url: store.url).commit(disabled, expected: enable.bytes)
        try await finishLoginSave(optOut, in: store, gate: gate, services: [main], apply: {
            try await applyLoginSave($0, to: owner)
        })

        let retry = try store.prepareGuidedLogin(&guide, gate: { gate }, services: { [main] })
        XCTAssertNil(retry.commit)
        XCTAssertEqual(main.actions, ["register", "unregister"])
        XCTAssertEqual(try Data(contentsOf: store.url), optOut.bytes)
        XCTAssertEqual(try store.desktopPolicy()?.id, optOut.id)
    }

    @MainActor func testReopenedSettingsRetriesLoginRemovalAfterControllerDeliveryFailure() async throws {
        let directory = try registrationDirectory()
        let firstWindow = SettingsStore(url: directory.appendingPathComponent("config.json"))
        let gate = DesktopRegistrationGate(directory: directory, expectedUID: getuid(), now: { 0 })
        let owner = try await registrationController(in: directory, store: firstWindow)
        let main = FakeDesktopService("main", .enabled), agent = FakeDesktopService("agent", .requiresApproval)
        var disabled = Settings()
        disabled.launchAtLogin = false
        let saved = try firstWindow.commit(disabled, expected: nil)
        do {
            try await finishLoginSave(saved, in: firstWindow, gate: gate, services: [main, agent], apply: { _ in
                throw IPCError.invalid("Synthetic controller delivery failure")
            })
            XCTFail("A failed delivery must leave the removal unfinished")
        } catch { XCTAssertTrue(error.localizedDescription.contains("Synthetic controller delivery failure")) }
        XCTAssertEqual(main.actions + agent.actions, [])
        await owner.shutdown()

        let reopened = SettingsStore(url: firstWindow.url)
        let replacement = try ControllerService(platform: RegistrationTestPlatform(), settingsStore: reopened, runtimeDirectory: directory)
        try await replacement.start()
        addTeardownBlock { await replacement.shutdown() }
        let retry = try XCTUnwrap(reopened.loadForEditing().pendingLoginRemoval)
        XCTAssertEqual(retry.id, saved.id)
        try await finishLoginSave(retry, in: reopened, gate: gate, services: [main, agent], apply: {
            try await applyLoginSave($0, to: replacement)
        })
        XCTAssertEqual(main.actions, ["unregister"])
        XCTAssertEqual(agent.actions, ["unregister"])
        XCTAssertNil(try reopened.loadForEditing().pendingLoginRemoval)
        XCTAssertEqual(try reopened.desktopPolicy()?.id, saved.id)
        XCTAssertEqual(try Data(contentsOf: reopened.url), saved.bytes)
    }

    @MainActor func testReopenedGuideRetriesInterruptedLoginRemovalWithoutRewritingDefaults() async throws {
        let directory = try registrationDirectory()
        let store = SettingsStore(url: directory.appendingPathComponent("config.json"))
        let gate = DesktopRegistrationGate(directory: directory, expectedUID: getuid(), now: { 0 })
        let owner = try await registrationController(in: directory, store: store)
        let main = FakeDesktopService("main", .enabled), agent = FakeDesktopService("agent", .requiresApproval)
        let services = [main, agent]
        agent.unregisterFailure = true
        var firstGuide = SettingsStore.GuidedLoginChoice(enabled: true)
        firstGuide.enabled = false
        let saved = try XCTUnwrap(store.prepareGuidedLogin(&firstGuide, gate: { gate }, services: { services }).commit)
        do {
            try await finishLoginSave(saved, in: store, gate: gate, services: services, apply: {
                try await applyLoginSave($0, to: owner)
            })
            XCTFail("Expected partial login removal to fail")
        } catch { XCTAssertTrue(error.localizedDescription.contains("Synthetic unregister failure")) }
        XCTAssertEqual(main.status, .notRegistered)
        XCTAssertEqual(agent.status, .requiresApproval)

        let reopened = SettingsStore(url: store.url)
        var nextRun = try reopened.load()
        nextRun.batteryBelow = 39
        let nextRunBytes = try JSONEncoder().encode(nextRun)
        try nextRunBytes.write(to: reopened.url, options: .atomic)
        var reopenedGuide = SettingsStore.GuidedLoginChoice(enabled: try reopened.load().launchAtLogin)
        let retry = try XCTUnwrap(reopened.prepareGuidedLogin(&reopenedGuide, gate: { gate }, services: { services }).commit)
        XCTAssertEqual(retry.id, saved.id)
        XCTAssertNotEqual(retry.bytes, nextRunBytes)
        agent.unregisterFailure = false
        agent.onUnregister = {
            do {
                _ = try reopened.commit(nextRun, expected: nextRunBytes)
                XCTFail("Removal must exclude another Settings save")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains("Another Settings save is in progress"))
            }
        }
        try await finishLoginSave(retry, in: reopened, gate: gate, services: services, apply: {
            try await applyLoginSave($0, to: owner)
        })
        XCTAssertEqual(main.actions, ["unregister"])
        XCTAssertEqual(agent.actions, ["unregister", "unregister"])
        XCTAssertNil(try reopened.loadForEditing().pendingLoginRemoval)
        XCTAssertEqual(try reopened.desktopPolicy()?.id, saved.id)
        XCTAssertEqual(try Data(contentsOf: reopened.url), nextRunBytes)
        try await applyLoginSave(saved, to: owner)
    }

    @MainActor func testReopenedLoginRemovalCannotUndoSupersedingEnable() async throws {
        let directory = try registrationDirectory()
        let store = SettingsStore(url: directory.appendingPathComponent("config.json"))
        let owner = try await registrationController(in: directory, store: store)
        let main = FakeDesktopService("main", .enabled)
        var disabled = Settings()
        disabled.launchAtLogin = false
        _ = try store.commit(disabled, expected: nil)
        let reopened = SettingsStore(url: store.url)
        let retry = try XCTUnwrap(reopened.loadForEditing().pendingLoginRemoval)
        var newer: SettingsStore.Commit?
        let gate = DesktopRegistrationGate(directory: directory, expectedUID: getuid(), now: {
            // The enable crosses the initial pending check, before removal has
            // acquired the settings lock. Recheck the receipt under both locks.
            do { newer = try store.commit(Settings(), expected: retry.bytes) }
            catch { XCTFail("Synthetic superseding enable failed: \(error)") }
            return 120_000_000_001
        })
        let authorization = directory.appendingPathComponent("uninstall-services.json")
        try Data("{\"issuedAt\":0}".utf8).write(to: authorization)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: authorization.path)
        try await finishLoginSave(retry, in: reopened, gate: gate, services: [main], apply: { saved in
            try await applyLoginSave(saved, to: owner)
        })
        XCTAssertEqual(main.actions, [])
        XCTAssertTrue(try reopened.load().launchAtLogin)
        XCTAssertEqual(try reopened.desktopPolicy()?.id, try XCTUnwrap(newer).id)
        XCTAssertNil(try reopened.loadForEditing().pendingLoginRemoval)
        // An untagged next-run default cannot resurrect the superseded removal.
        try JSONEncoder().encode(disabled).write(to: reopened.url, options: .atomic)
        XCTAssertNil(try reopened.loadForEditing().pendingLoginRemoval)
    }

    func testLoginRemovalIntentCommitsWithTheConfigRename() throws {
        let directory = try registrationDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = SettingsStore(url: directory.appendingPathComponent("config.json"))
        let reopened = SettingsStore(url: store.url)
        let baseline = try store.commit(Settings(), expected: nil)
        var disabled = Settings()
        disabled.launchAtLogin = false
        XCTAssertThrowsError(try store.save(disabled, expected: baseline.bytes) { _, _ in
            XCTAssertNil(try reopened.loadForEditing().pendingLoginRemoval)
            throw CocoaError(.fileWriteUnknown)
        })
        XCTAssertEqual(try reopened.desktopPolicy()?.id, baseline.id)
        XCTAssertNil(try reopened.loadForEditing().pendingLoginRemoval)

        let id = UUID()
        try store.save(disabled, expected: baseline.bytes, id: id) { draft, target in
            XCTAssertNil(try reopened.loadForEditing().pendingLoginRemoval)
            guard rename(draft.path, target.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
            XCTAssertEqual(try reopened.loadForEditing().pendingLoginRemoval?.id, id)
        }
        XCTAssertEqual(try reopened.loadForEditing().pendingLoginRemoval?.id, id)
    }

    private func registrationController(in directory: URL, store: SettingsStore) async throws -> ControllerService {
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        let owner = try ControllerService(platform: RegistrationTestPlatform(), settingsStore: store, runtimeDirectory: directory)
        try await owner.start()
        addTeardownBlock { await owner.shutdown() }
        return owner
    }

    private func applyLoginSave(_ saved: SettingsStore.Commit, to owner: ControllerService) async throws {
        let response = await owner.request(saved.request)
        if let error = response.error { throw IPCError.invalid(error) }
        XCTAssertNotNil(response.status)
    }

    @MainActor private func finishLoginSave(
        _ saved: SettingsStore.Commit, in store: SettingsStore, gate: DesktopRegistrationGate,
        services: [any DesktopServiceRegistration],
        apply: (SettingsStore.Commit) async throws -> Void, finished: () -> Void = {}
    ) async throws {
        try await store.finishDesktopSave(saved, gate: { gate }, services: { services }, apply: apply, loginRemovalFinished: finished)
    }

    private func registrationDirectory() throws -> URL {
        let files = FileManager.default
        let directory = files.temporaryDirectory.appendingPathComponent("n2-login-\(UUID().uuidString.prefix(12))")
        try files.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let updateLock = directory.appendingPathComponent("update.lock")
        try Data().write(to: updateLock)
        try files.setAttributes([.posixPermissions: 0o666], ofItemAtPath: updateLock.path)
        return directory
    }

    @MainActor func testLoginRegistrationCannotRacePackageRemovalHandoff() async throws {
        let files = FileManager.default
        let directory = try registrationDirectory()
        defer { try? files.removeItem(at: directory) }
        let updateLock = directory.appendingPathComponent("update.lock")
        let authorization = directory.appendingPathComponent("uninstall-services.json")
        let issuedAt: UInt64 = 1_000
        var now = issuedAt
        let helper = FakeDesktopService("helper", .enabled)
        let main = FakeDesktopService("main", .enabled)
        let agent = FakeDesktopService("agent", .requiresApproval)
        let login = [main, agent]
        let gate = DesktopRegistrationGate(directory: directory, expectedUID: getuid(), now: { now })

        func updateLogin(enabled: Bool, _ finish: (DesktopRegistrationReceipt) throws -> Void = { _ in }) throws {
            try gate.withLoginRegistration(login, enabled: enabled, finish)
        }
        func assertLoginBlocked(_ reason: String, enabled: Bool = true, file: StaticString = #filePath, line: UInt = #line) {
            XCTAssertThrowsError(try updateLogin(enabled: enabled), file: file, line: line) { error in
                XCTAssertTrue(error.localizedDescription.contains(reason), error.localizedDescription, file: file, line: line)
            }
        }

        try await withPackageLockOwner(of: updateLock) {
            try Data("{\"issuedAt\":\(issuedAt)}".utf8).write(to: authorization)
            try files.setAttributes([.posixPermissions: 0o644], ofItemAtPath: authorization.path)
            assertLoginBlocked("package operation is in progress", enabled: false)
            XCTAssertThrowsError(try gate.disableLoginIfSavedDisabled(login) {
                XCTFail("The package owner must exclude login revalidation as well as removal")
                return false
            }) { XCTAssertTrue($0.localizedDescription.contains("package operation is in progress")) }
            XCTAssertEqual(main.actions + agent.actions, [])

            try await DesktopServiceRemoval.remove(helper: helper, login: login, authorizeChanges: {}) { _ in (false, false) }
            // A presentation-only relaunch attempts Save after services are gone
            // but before the package guard publishes the payload-removal marker.
            assertLoginBlocked("package operation is in progress")
            XCTAssertEqual(main.actions, ["unregister"])
            XCTAssertEqual(agent.actions, ["unregister"])
        }

        // If the package coordinator exits, the authorization still covers
        // the handoff until expiry, even without a service lock or marker.
        assertLoginBlocked("Finish or repair")
        XCTAssertThrowsError(try gate.disableLoginIfSavedDisabled(login) { false }) {
            XCTAssertTrue($0.localizedDescription.contains("Finish or repair"))
        }
        XCTAssertEqual(main.status, .notRegistered)
        XCTAssertEqual(agent.status, .notRegistered)

        now += 120_000_000_001
        let marker = directory.appendingPathComponent("uninstall-transaction.json")
        try Data().write(to: marker)
        assertLoginBlocked("Finish or repair")
        try files.removeItem(at: marker)

        // An aborted removal permits retry. A failed preference save can
        // still undo the new registrations before the next attempt.
        let saveError = DesktopServiceError("Synthetic preference save failed")
        XCTAssertThrowsError(try gate.enableLoginAndSave(login) { throw saveError }) {
            XCTAssertEqual($0.localizedDescription, saveError.localizedDescription)
        }
        XCTAssertEqual(main.status, .notRegistered)
        XCTAssertEqual(agent.status, .notRegistered)

        try updateLogin(enabled: true)
        try updateLogin(enabled: false)
        XCTAssertEqual(main.actions, ["unregister", "register", "unregister", "register", "unregister"])
        XCTAssertEqual(agent.actions, ["unregister", "register", "unregister", "register", "unregister"])
        XCTAssertEqual(helper.actions, ["unregister"])
    }

    @MainActor private func withPackageLockOwner(of lock: URL, _ operation: @MainActor () async throws -> Void) async throws {
        let fd = open(lock.path, O_RDWR | O_CLOEXEC)
        guard fd >= 0 else { throw CocoaError(.fileReadUnknown) }
        defer { close(fd) }
        var ready: [Int32] = [0, 0]
        guard pipe(&ready) == 0 else { throw CocoaError(.fileReadUnknown) }
        defer { close(ready[0]); close(ready[1]) }
        var release: [Int32] = [0, 0]
        guard pipe(&release) == 0 else { throw CocoaError(.fileReadUnknown) }
        defer { close(release[0]); close(release[1]) }
        let owner = nightr_test_spawn_lock_owner(fd, ready[1], release[0], release[1])
        guard owner > 0 else { throw CocoaError(.fileReadUnknown) }
        var status: Int32 = 0
        var reaped = false
        defer {
            if !reaped {
                _ = kill(owner, SIGKILL)
                _ = waitpid(owner, &status, 0)
            }
        }
        var readable = pollfd(fd: ready[0], events: Int16(POLLIN), revents: 0)
        var signal: UInt8 = 0
        guard poll(&readable, 1, 2_000) == 1, read(ready[0], &signal, 1) == 1, signal == 1 else {
            throw DesktopServiceError("Synthetic package owner did not acquire update.lock.")
        }
        try await operation()
        guard write(release[1], &signal, 1) == 1, waitpid(owner, &status, 0) == owner else {
            throw DesktopServiceError("Synthetic package owner did not release update.lock.")
        }
        reaped = true
        XCTAssertEqual(status, 0)
    }

    @MainActor func testRemovalRequiresRestoredPowerBeforeChangingAnyService() async {
        for power in [(true, false), (false, true)] {
            let helper = FakeDesktopService("helper", .enabled)
            let login = FakeDesktopService("login", .enabled)
            do {
                try await DesktopServiceRemoval.remove(helper: helper, login: [login], authorizeChanges: {}) { _ in power }
                XCTFail("Unsafe power must block service removal")
            } catch {}
            XCTAssertEqual(helper.actions + login.actions, [])
        }
    }

    @MainActor func testInactiveRegistrationStillRequiresAuthoritativePowerProof() async throws {
        for status in [DesktopServiceStatus.notRegistered, .requiresApproval, .notFound] {
            let helper = FakeDesktopService("helper", status)
            let login = FakeDesktopService("login", .enabled)
            do {
                try await DesktopServiceRemoval.remove(helper: helper, login: [login], authorizeChanges: {}) { observed in
                    XCTAssertEqual(observed, status)
                    throw DesktopServiceError("No root proof of inactive power")
                }
                XCTFail("Registration status alone cannot prove restoration")
            } catch {}
            XCTAssertEqual(helper.actions + login.actions, [])
            try await DesktopServiceRemoval.remove(helper: helper, login: [login], authorizeChanges: {}) { observed in
                XCTAssertEqual(observed, status)
                return (false, false)
            }
            XCTAssertEqual(login.actions, ["unregister"])
            XCTAssertEqual(helper.actions, status == .notRegistered ? [] : ["unregister"])
        }
    }

    @MainActor func testRemovalRejectsUnknownHelperOrLoginStatus() async {
        for status in [DesktopServiceStatus.unavailable, .missingBundleFiles] {
            let helper = FakeDesktopService("helper", status)
            let login = FakeDesktopService("login", .enabled)
            do {
                try await DesktopServiceRemoval.remove(helper: helper, login: [login], authorizeChanges: {}) { _ in
                    XCTFail("Unresolved helper ownership cannot authorize removal")
                    return (false, false)
                }
                XCTFail("Expected unknown helper status to be rejected")
            } catch {}
            XCTAssertEqual(helper.actions + login.actions, [])

            helper.status = .enabled
            let other = FakeDesktopService("other", status)
            do {
                try await DesktopServiceRemoval.remove(helper: helper, login: [login, other], authorizeChanges: {}) { _ in (false, false) }
                XCTFail("Expected unknown login status to be rejected")
            } catch {}
            XCTAssertEqual(helper.actions + login.actions + other.actions, [])
        }
    }

    @MainActor func testRemovalNeedsUnregisterAcknowledgementForNotFoundServices() async throws {
        // An unloaded job can still have a registration awaiting approval.
        // A lookup error on either service must not stand in for unregister.
        let helper = FakeDesktopService("helper", .notFound)
        let login = FakeDesktopService("login", .notFound)
        login.afterUnregister = .notFound
        helper.afterUnregister = .notFound
        func remove() async throws {
            try await DesktopServiceRemoval.remove(helper: helper, login: [login], authorizeChanges: {}) { _ in (false, false) }
        }
        login.unregisterFailure = true
        do { try await remove(); XCTFail("Failed login removal cannot allow helper removal") } catch {}
        XCTAssertEqual(login.actions, ["unregister"])
        XCTAssertEqual(helper.actions, [])

        login.unregisterFailure = false
        helper.unregisterFailure = true
        do { try await remove(); XCTFail("Failed helper removal cannot allow payload removal") } catch {}
        XCTAssertEqual(helper.actions, ["unregister"])

        helper.unregisterFailure = false
        try await remove()
        XCTAssertEqual(login.actions.count, 3)
        XCTAssertEqual(helper.actions.count, 2)
    }

    @MainActor func testRemovalRefusesExpiredAuthorizationAndChangedHelperStatus() async {
        let helper = FakeDesktopService("helper", .enabled)
        let login = FakeDesktopService("login", .enabled)
        do {
            try await DesktopServiceRemoval.remove(helper: helper, login: [login],
                authorizeChanges: { throw DesktopServiceError("Authorization expired") }) { _ in (false, false) }
            XCTFail("Expired guard authorization must stop service removal")
        } catch {}
        XCTAssertEqual(helper.actions + login.actions, [])

        do {
            try await DesktopServiceRemoval.remove(helper: helper, login: [login], authorizeChanges: {}) { _ in
                helper.status = .requiresApproval
                return (false, false)
            }
            XCTFail("The clean reply cannot certify a different registration status")
        } catch {}
        XCTAssertEqual(helper.actions + login.actions, [])
    }

    @MainActor func testRemovalRetriesPartialLoginCleanupBeforeUnregisteringHelper() async throws {
        let helper = FakeDesktopService("helper", .enabled)
        let main = FakeDesktopService("main", .enabled)
        let agent = FakeDesktopService("agent", .requiresApproval)
        agent.unregisterFailure = true
        do {
            try await DesktopServiceRemoval.remove(helper: helper, login: [main, agent], authorizeChanges: {}) { _ in (false, false) }
            XCTFail("Failed login removal cannot allow helper removal")
        } catch {}
        XCTAssertEqual(main.actions, ["unregister"])
        XCTAssertEqual(agent.actions, ["unregister"])
        XCTAssertTrue(helper.actions.isEmpty)

        var order: [String] = []
        agent.onUnregister = { order.append("agent") }
        helper.onUnregister = { order.append("helper") }
        agent.unregisterFailure = false
        try await DesktopServiceRemoval.remove(helper: helper, login: [main, agent], authorizeChanges: {}) { _ in (false, false) }
        XCTAssertEqual(main.actions, ["unregister"])
        XCTAssertEqual(order, ["agent", "helper"])
    }

    @MainActor func testRemovalRejectsUnconfirmedUnregistration() async {
        for status in [DesktopServiceStatus.enabled, .requiresApproval, .unavailable, .missingBundleFiles] {
            let helper = FakeDesktopService("helper", .enabled)
            let login = FakeDesktopService("login", .enabled)
            login.afterUnregister = status
            do {
                try await DesktopServiceRemoval.remove(helper: helper, login: [login], authorizeChanges: {}) { _ in (false, false) }
                XCTFail("An unverified login service must keep the helper installed")
            } catch {}
            XCTAssertEqual(login.actions, ["unregister"])
            XCTAssertTrue(helper.actions.isEmpty)

            helper.afterUnregister = status
            do {
                try await DesktopServiceRemoval.remove(helper: helper, login: [], authorizeChanges: {}) { _ in (false, false) }
                XCTFail("An unverified helper must keep the package installed")
            } catch {}
            XCTAssertEqual(helper.actions, ["unregister"])
        }
    }

    @MainActor func testRefreshReplacesStaleServicesAndRecordsOnlyConfirmedLoginRegistration() async throws {
        let directory = try registrationDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let helper = FakeDesktopService("helper", .enabled)
        let agent = FakeDesktopService("agent", .enabled)
        var events: [String] = []
        let login = Refresh.Login(service: agent, savedEnabled: { true }, isCurrent: {
            try ServiceRefreshJournal.loginBuild(in: directory) == "current"
        }, finishRegistration: { register in
            XCTAssertNil(try ServiceRefreshJournal.loginBuild(in: directory))
            if try register() {
                XCTAssertEqual(agent.status, .enabled)
                try ServiceRefreshJournal.recordLoginBuild("current", in: directory)
            }
        })
        let refresh = Refresh(helper: helper, login: login, observePower: {
            let current = helper.actions == ["unregister", "register"]
            events.append(current ? "current reply" : "stale reply")
            return .init(current: current)
        }, unregister: { service in
            events.append(service.name)
            // The state machine must wait for the callback before registering.
            await Task.yield()
            try service.unregister()
        })

        let stale = try await refresh.preflight()
        XCTAssertEqual(stale, .helperAndLogin)
        try await refresh.reconcile(stale, authorizeChanges: {})
        XCTAssertEqual(events, ["stale reply", "helper", "current reply", "agent", "current reply"])
        XCTAssertEqual(helper.actions, ["unregister", "register"])
        XCTAssertEqual(agent.actions, ["unregister", "register"])
        XCTAssertEqual(try ServiceRefreshJournal.loginBuild(in: directory), "current")

        let repeatRefresh = try await refresh.preflight()
        XCTAssertEqual(repeatRefresh, .none)
        XCTAssertEqual(events.last, "current reply")
        XCTAssertEqual(helper.actions.count + agent.actions.count, 4)
    }

    @MainActor func testCurrentHelperPreflightAllowsAnExistingHoldAndIgnoresOptedOutLogin() async throws {
        let helper = FakeDesktopService("helper", .enabled)
        let agent = FakeDesktopService("agent", .enabled)
        let login = Refresh.Login(service: agent, savedEnabled: { false }, isCurrent: {
            XCTFail("An opt-out must not read or update the login generation")
            return false
        }, finishRegistration: { _ in XCTFail("An opt-out must not be re-registered") })
        let refresh = Refresh(helper: helper, login: login,
                              observePower: { .init(current: true, active: true) },
                              unregister: { XCTFail("Unexpected unregister of \($0.name)") })
        let needed = try await refresh.preflight()
        XCTAssertEqual(needed, .none)
        XCTAssertEqual(helper.actions + agent.actions, [])
    }

    @MainActor func testRefreshNeverTakesOverAbsentOrPendingRegistration() async throws {
        for status in [DesktopServiceStatus.notRegistered, .requiresApproval] {
            let helper = FakeDesktopService("helper", status)
            let agent = FakeDesktopService("agent", status)
            let login = Refresh.Login(service: agent, savedEnabled: { true }, isCurrent: {
                XCTFail("A registration that isn't enabled has no refresh generation")
                return false
            }, finishRegistration: { _ in XCTFail("Only enabled registrations may be refreshed") })
            let refresh = Refresh(helper: helper, login: login, observePower: {
                XCTFail("An unapproved helper cannot prove restoration")
                return .init(current: false)
            }, unregister: { XCTFail("Unexpected unregister of \($0.name)") })
            let needed = try await refresh.preflight()
            XCTAssertEqual(needed, .none)

            helper.status = .enabled
            let staleHelper = Refresh(helper: helper, login: login, observePower: {
                .init(current: helper.actions.contains("register"))
            }, unregister: { try $0.unregister() })
            let work = try await staleHelper.preflight()
            XCTAssertEqual(work, .helper)
            agent.status = .enabled
            try await staleHelper.reconcile(work, authorizeChanges: {})
            XCTAssertEqual(helper.actions, ["unregister", "register"])
            XCTAssertEqual(agent.actions, [])
            XCTAssertEqual(agent.status, .enabled)
        }
    }

    @MainActor func testRefreshUpdatesApprovedHelperWhenLoginAgentIsNotFound() async throws {
        for initiallyEnabled in [false, true] {
            let helper = FakeDesktopService("helper", .enabled)
            let agent = FakeDesktopService("agent", initiallyEnabled ? .enabled : .notFound)
            let login = Refresh.Login(service: agent, savedEnabled: { Settings().launchAtLogin }, isCurrent: {
                XCTAssertEqual(agent.status, .enabled, "Only an enabled agent has a build to refresh")
                return false
            }, finishRegistration: { _ in XCTFail("A missing login lookup does not authorize registration") })
            var signedObservations: [Bool] = []
            let refresh = Refresh(helper: helper, login: login, observePower: {
                let current = helper.actions.contains("register")
                signedObservations.append(current)
                return .init(current: current)
            }, unregister: { try $0.unregister() })
            let work = try await refresh.preflight()
            XCTAssertEqual(work, initiallyEnabled ? .helperAndLogin : .helper)

            agent.status = .notFound
            try await refresh.reconcile(work, authorizeChanges: {})
            XCTAssertEqual(helper.actions, ["unregister", "register"])
            XCTAssertEqual(signedObservations, initiallyEnabled ? [false, true] : [false, false, true])
            XCTAssertEqual(agent.actions, [])
            XCTAssertEqual(agent.status, .notFound)
            let repeatRefresh = try await refresh.preflight()
            XCTAssertEqual(repeatRefresh, .none)
        }
    }

    @MainActor func testRefreshRejectsUnsafeOrStaleEvidenceBeforeUnregistering() async throws {
        for blocked in [false, true] {
            let helper = FakeDesktopService("helper", .enabled)
            var afterPreflight = false
            let refresh = Refresh(helper: helper, observePower: {
                .init(current: false, active: afterPreflight && !blocked, restorationBlocked: afterPreflight && blocked)
            }, unregister: { try $0.unregister() })
            let stale = try await refresh.preflight()
            XCTAssertEqual(stale, .helper)
            afterPreflight = true
            do {
                try await refresh.reconcile(stale, authorizeChanges: {})
                XCTFail("A delayed hold or blocked restoration must invalidate the earlier idle reply")
            } catch {}
            XCTAssertEqual(helper.actions, [])
        }

        let helper = FakeDesktopService("helper", .enabled)
        let refresh = Refresh(helper: helper, observePower: {
            throw DesktopServiceError("Synthetic XPC timeout")
        }, unregister: { try $0.unregister() })
        do {
            _ = try await refresh.preflight()
            XCTFail("Enabled registration without a signed response is not evidence")
        } catch {
            XCTAssertEqual(error.localizedDescription, "Synthetic XPC timeout")
        }
        for status in [DesktopServiceStatus.unavailable, .notFound, .missingBundleFiles] {
            helper.status = status
            do {
                _ = try await refresh.preflight()
                XCTFail("Unknown registration isn't safe to refresh")
            } catch {
                XCTAssertNotEqual(error.localizedDescription, "Synthetic XPC timeout")
            }
        }
        XCTAssertEqual(helper.actions, [])

        helper.status = .enabled
        let changedDuringStatus = Refresh(helper: helper, observePower: {
            helper.status = .requiresApproval
            return .init(current: false)
        }, unregister: { try $0.unregister() })
        do {
            try await changedDuringStatus.reconcile(.helper, authorizeChanges: {})
            XCTFail("A reply from a registration that lost approval cannot authorize a refresh")
        } catch {}
        XCTAssertEqual(helper.actions, [])
        XCTAssertEqual(helper.status, .requiresApproval)
    }

    @MainActor func testSetupChecksUnloadedProofOnlyUnderExclusionAndRequiresNewSignedReply() async throws {
        for scenario in ["idle", "running", "revoked", "late", "cancelled", "blocked", "active", "no reply"] {
            let helper = FakeDesktopService("helper", .enabled)
            let directory = try registrationDirectory()
            defer { try? FileManager.default.removeItem(at: directory) }
            let controller = directory.appendingPathComponent("controller.lock")
            try Data().write(to: controller)
            try FileManager.default.setAttributes([.posixPermissions: 0o666], ofItemAtPath: controller.path)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path)
            let gate = DesktopRegistrationGate(directory: directory, expectedUID: getuid(), now: { 0 })
            let runtime = directory.appendingPathComponent("runtime")
            var probes = 0
            var proofs = 0
            let refresh = Refresh(helper: helper, observePower: {
                probes += 1
                if probes == 2 {
                    if scenario == "late" { return .init(current: true) }
                    if scenario == "cancelled" { throw CancellationError() }
                    if scenario == "blocked" { return .init(current: false, restorationBlocked: true) }
                    if scenario == "active" { return .init(current: false, active: true) }
                }
                if helper.actions.contains("register"), scenario != "no reply" { return .init(current: true) }
                throw DesktopServiceError("Unreachable")
            }, confirmUnloaded: {
                proofs += 1
                XCTAssertThrowsError(try gate.withLock {})
                XCTAssertThrowsError(try RuntimeOwnership(directory: runtime, globalLockDirectory: nil))
                if scenario == "running" { throw DesktopServiceError("Running daemon or lease") }
                if scenario == "revoked" { helper.status = .requiresApproval }
            }, unregister: { try $0.unregister() })
            let work = try await refresh.preflight()
            XCTAssertEqual(work, .helper)
            XCTAssertEqual(proofs, 0)
            do {
                try await gate.withRefreshLocks {
                    let owner = try RuntimeOwnership(directory: runtime, globalLockDirectory: nil)
                    try await ServiceRefreshJournal.reconcile(refresh, work: work, holding: owner)
                }
                XCTAssertTrue(["idle", "late"].contains(scenario))
            } catch {
                XCTAssertFalse(["idle", "late"].contains(scenario), error.localizedDescription)
            }
            let replaced = ["idle", "no reply"].contains(scenario)
            XCTAssertEqual(helper.actions, replaced ? ["unregister", "register"] : [])
            XCTAssertEqual(probes, replaced ? 3 : 2)
            XCTAssertEqual(proofs, replaced || ["running", "revoked"].contains(scenario) ? 1 : 0)
        }
    }

    @MainActor func testSetupCanRepairUnloadedHelperAfterRefusalWithoutStartingLoginOrClearingStop() async throws {
        for scenario in ["repair", "automatic", "stale running", "new Stop", "new display"] {
            let directory = try registrationDirectory()
            defer { try? FileManager.default.removeItem(at: directory) }
            let owner = try RuntimeOwnership(directory: directory, globalLockDirectory: nil)
            var state = ControllerState()
            state.uncleanShutdown = true
            state.powerRestorationPending = true
            state.recordStop()
            try StateJournal.beginLifecycle(state, directory: directory)
            let helper = FakeDesktopService("helper", .enabled)
            let agent = FakeDesktopService("agent", .enabled)
            let login = Refresh.Login(service: agent, savedEnabled: { true }, isCurrent: { false },
                                      finishRegistration: { _ in XCTFail("Deferred login must stay untouched") })
            var proofs = 0
            let proof: @MainActor () throws -> Void = {
                proofs += 1
                if scenario == "new Stop" { _ = try StateJournal.stopOffline(directory: directory) }
            }
            let refresh = Refresh(helper: helper, login: login, observePower: {
                if helper.actions.contains("register") { return .init(current: true) }
                if scenario == "stale running" { return .init(current: false) }
                throw DesktopServiceError("Unreachable")
            }, confirmUnloaded: scenario == "automatic" ? nil : proof, unregister: {
                try $0.unregister()
                if scenario == "new display" {
                    try DisplayRestorationStore.save(.init(displayID: UUID(), brightness: 0.6), directory: directory)
                }
            })
            let work = try await refresh.preflight()
            XCTAssertEqual(work, .helperAndLogin)
            do {
                try await ServiceRefreshJournal.reconcile(refresh, work: work, holding: owner)
                XCTFail("Pending recovery cannot fall through to normal login setup")
            } catch {
                if scenario == "repair" { XCTAssertTrue(error.localizedDescription.contains("helper was updated")) }
            }
            XCTAssertEqual(proofs, ["automatic", "stale running"].contains(scenario) ? 0 : 1)
            XCTAssertEqual(agent.actions, [])
            XCTAssertEqual(helper.actions, scenario == "repair" ? ["unregister", "register"] :
                            scenario == "new display" ? ["unregister"] : [])
            let after = try StateJournal.load(directory: directory)
            XCTAssertFalse(after.desiredEnabled)
            XCTAssertTrue(after.requiresPowerRestoration)
            XCTAssertTrue(after.uncleanShutdown)
            XCTAssertEqual(after.lastStopID == state.lastStopID, scenario != "new Stop")
        }
    }

    @MainActor func testSetupLeavesNotFoundForOrdinaryRegistrationAndNeverRecyclesIt() async throws {
        let helper = FakeDesktopService("helper", .notFound)
        let agent = FakeDesktopService("agent", .notFound)
        let login = Refresh.Login(service: agent, savedEnabled: { true }, isCurrent: { false },
                                  finishRegistration: { _ in XCTFail("No refresh is authorized") })
        let refresh = Refresh(helper: helper, login: login, observePower: {
            XCTAssertEqual(helper.status, .enabled)
            return .init(current: true)
        }, confirmUnloaded: { XCTFail("No unloaded proof is appropriate") },
           unregister: { _ in XCTFail("Cannot unregister an unknown job") })
        let initial = try await refresh.preflight()
        XCTAssertEqual(initial, .none)
        _ = try DesktopRegistrationReceipt.enable([helper])
        let ready = try await refresh.preflight()
        XCTAssertEqual(ready, .none)
        _ = try DesktopRegistrationReceipt.enable([agent])
        XCTAssertEqual(helper.actions, ["register"])
        XCTAssertEqual(agent.actions, ["register"])
    }

    @MainActor func testRefreshRequiresItsOwnSuccessfulExitAndConfirmedAbsence() async throws {
        for status in [DesktopServiceStatus.enabled, .requiresApproval, .unavailable, .notFound] {
            let helper = FakeDesktopService("helper", .enabled)
            helper.afterUnregister = status
            let refresh = Refresh(helper: helper, observePower: { .init(current: false) },
                                  unregister: { try $0.unregister() })
            do {
                try await refresh.reconcile(.helper, authorizeChanges: {})
                XCTFail("A successful callback without confirmed absence cannot authorize registration")
            } catch {}
            XCTAssertEqual(helper.actions, ["unregister"])
        }

        let helper = FakeDesktopService("helper", .enabled)
        helper.unregisterError = syntheticJobNotFoundError()
        helper.statusBeforeUnregisterFailure = .notRegistered
        let refresh = Refresh(helper: helper, observePower: { .init(current: false) },
                              unregister: { try $0.unregister() })
        do {
            try await refresh.reconcile(.helper, authorizeChanges: {})
            XCTFail("Job-not-found cannot prove this refresh removed the service")
        } catch {}
        let retry = try await refresh.preflight()
        XCTAssertEqual(retry, .none, "An interrupted registration cannot be recovered by implicitly registering it")
        XCTAssertEqual(helper.actions, ["unregister"])
    }

    @MainActor func testRefreshHonorsCancellationAfterUnregister() async throws {
        let helper = FakeDesktopService("helper", .enabled)
        var task: Task<Void, Error>?
        let refresh = Refresh(helper: helper, observePower: { .init(current: false) }, unregister: {
            try $0.unregister()
            task?.cancel()
        })
        let attempt = Task { try await refresh.reconcile(.helper, authorizeChanges: {}) }
        task = attempt
        do {
            try await attempt.value
            XCTFail("Cancellation after exit must stop registration")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        XCTAssertEqual(helper.actions, ["unregister"])
        XCTAssertEqual(helper.status, .notRegistered)
    }

    @MainActor func testRefreshDoesNotRollBackOrContinueAfterAnAmbiguousHelperReplacement() async throws {
        for disposition in ["registration error", "approval", "stale reply", "no reply"] {
            let helper = FakeDesktopService("helper", .enabled)
            let agent = FakeDesktopService("agent", .enabled)
            let login = Refresh.Login(service: agent, savedEnabled: { true }, isCurrent: { false },
                                      finishRegistration: { _ in XCTFail("Helper refresh did not finish") })
            if disposition == "approval" { helper.afterRegister = .requiresApproval }
            if disposition == "registration error" {
                helper.mutateBeforeRegisterFailure = true
                helper.registerFailure = true
            }
            let refresh = Refresh(helper: helper, login: login, observePower: {
                if helper.actions.contains("register"), disposition == "no reply" {
                    throw DesktopServiceError("Synthetic XPC timeout")
                }
                return .init(current: false)
            }, unregister: { try $0.unregister() })
            do {
                try await refresh.reconcile(.helperAndLogin, authorizeChanges: {})
                XCTFail("Unconfirmed helper replacement must be reported")
            } catch {}
            XCTAssertEqual(helper.actions, ["unregister", "register"], disposition)
            XCTAssertEqual(agent.actions, [], disposition)
        }
    }

    @MainActor func testRefreshDoesNotReRegisterLoginAfterASecondOptOut() async throws {
        for duringExit in [true, false] {
            let helper = FakeDesktopService("helper", .enabled)
            let agent = FakeDesktopService("agent", .enabled)
            var saved = true
            let login = Refresh.Login(service: agent, savedEnabled: { saved }, isCurrent: { false },
                                      finishRegistration: { register in
                saved = false
                XCTAssertFalse(try register(), "Do not commit a generation after preference changed")
            })
            let refresh = Refresh(helper: helper, login: login, observePower: { .init(current: true) }, unregister: {
                try $0.unregister()
                if duringExit { saved = false }
            })
            try await refresh.reconcile(.helperAndLogin, authorizeChanges: {})
            XCTAssertEqual(helper.actions, [])
            XCTAssertEqual(agent.actions, ["unregister"])
            XCTAssertFalse(saved)
        }
    }

    @MainActor func testRefreshRechecksTheControllerJournalBeforeRegisteringAfterExit() async throws {
        let directory = try registrationDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let owner = try RuntimeOwnership(directory: directory, globalLockDirectory: nil)
        let helper = FakeDesktopService("helper", .enabled)
        let refresh = Refresh(helper: helper, observePower: { .init(current: false) }, unregister: {
            try $0.unregister()
            try StateJournal.writePrivateFile(Data(), to: "power.pending", directory: directory)
        })
        do {
            try await refresh.reconcile(.helper) {
                try ServiceRefreshJournal.requireQuiescence(holding: owner)
            }
            XCTFail("A new restoration obligation must stop registration")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("clean shutdown"))
        }
        XCTAssertEqual(helper.actions, ["unregister"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.appendingPathComponent("power.pending").path))
    }

    @MainActor func testFreshLoginReceiptNeedsConfirmedRegistrationAndPreventsUnnecessaryRetirement() async throws {
        let directory = try registrationDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let runtime = directory.appendingPathComponent("private-runtime")
        let helper = FakeDesktopService("helper", .enabled)
        let agent = FakeDesktopService("agent", .enabled)
        agent.recordEnabled = { try ServiceRefreshJournal.recordLoginBuild("current", in: runtime) }
        _ = try DesktopRegistrationReceipt.enable([agent])
        XCTAssertNil(try ServiceRefreshJournal.loginBuild(in: runtime), "An inherited registration has no build proof")
        agent.status = .notRegistered
        agent.afterRegister = .requiresApproval
        _ = try DesktopRegistrationReceipt.enable([agent])
        XCTAssertNil(try ServiceRefreshJournal.loginBuild(in: runtime))
        agent.status = .notRegistered
        agent.afterRegister = .enabled
        _ = try DesktopRegistrationReceipt.enable([agent])
        XCTAssertEqual(try ServiceRefreshJournal.loginBuild(in: runtime), "current")
        let login = Refresh.Login(service: agent, savedEnabled: { true }, isCurrent: {
            try ServiceRefreshJournal.loginBuild(in: runtime) == "current"
        }, finishRegistration: { _ in XCTFail("Current agent should remain enabled") })
        let refresh = Refresh(helper: helper, login: login, observePower: { .init(current: true, active: true) },
                              unregister: { _ in XCTFail("Active owner cannot be retired") })
        let work = try await refresh.preflight()
        XCTAssertEqual(work, .none)
        XCTAssertEqual(agent.actions, ["register", "register"])
    }

    @MainActor func testLoginRefreshWithDefaultSettingsLocksBeforeExitAndHonorsNewOptOut() async throws {
        for optOut in [false, true] {
            let directory = try registrationDirectory()
            defer { try? FileManager.default.removeItem(at: directory) }
            let store = SettingsStore(url: directory.appendingPathComponent("missing/config.json"))
            let helper = FakeDesktopService("helper", .enabled)
            let agent = FakeDesktopService("agent", .enabled)
            let login = Refresh.Login(service: agent, savedEnabled: { try store.loadForEditing().settings.launchAtLogin },
                                      isCurrent: { false }, prepareExit: {
                try store.withLoginRefreshSettings { try store.loadForEditing().settings.launchAtLogin }
            }, finishRegistration: { register in
                try store.withLoginRefreshSettings { _ = try register() }
            })
            let refresh = Refresh(helper: helper, login: login, observePower: { .init(current: true) }, unregister: {
                XCTAssertTrue(FileManager.default.fileExists(atPath: store.url.deletingLastPathComponent().path))
                try $0.unregister()
                if optOut {
                    var disabled = Settings()
                    disabled.launchAtLogin = false
                    _ = try store.commit(disabled, expected: nil)
                }
            })
            let work = try await refresh.preflight()
            XCTAssertEqual(work, .helperAndLogin)
            XCTAssertFalse(FileManager.default.fileExists(atPath: store.url.deletingLastPathComponent().path))
            try await refresh.reconcile(work, authorizeChanges: {})
            XCTAssertEqual(agent.actions, optOut ? ["unregister"] : ["unregister", "register"])
            XCTAssertEqual(try store.loadForEditing().pendingLoginRemoval != nil, optOut)
            XCTAssertEqual(FileManager.default.fileExists(atPath: store.url.path), optOut)
        }
    }

    @MainActor func testLoginRefreshSerializesItsFinalRegistrationWithPreferenceSaves() async throws {
        let directory = try registrationDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let shared = directory.appendingPathComponent("shared")
        let target = shared.appendingPathComponent("config.json")
        let writer = SettingsStore(url: target)
        let saved = try writer.commit(Settings(), expected: nil)
        let alias = directory.appendingPathComponent("config.json")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: target)
        let store = SettingsStore(url: alias)
        var disabled = try store.load()
        disabled.launchAtLogin = false

        let helper = FakeDesktopService("helper", .enabled)
        let agent = FakeDesktopService("agent", .enabled)
        agent.onRegister = {
            do {
                _ = try writer.commit(disabled, expected: saved.bytes)
                XCTFail("Another writer acquired the lock during login registration")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains("Another Settings save"))
            }
        }
        let login = Refresh.Login(service: agent, savedEnabled: { try store.loadForEditing().settings.launchAtLogin },
                                  isCurrent: { false }, finishRegistration: { register in
            try store.withLoginRefreshSettings {
                XCTAssertTrue(try register())
            }
        })
        let refresh = Refresh(helper: helper, login: login, observePower: { .init(current: true) },
                              unregister: { try $0.unregister() })
        try await refresh.reconcile(.helperAndLogin, authorizeChanges: {})
        XCTAssertEqual(agent.actions, ["unregister", "register"])
        let optOut = try writer.commit(disabled, expected: saved.bytes)
        XCTAssertEqual(try store.loadForEditing().pendingLoginRemoval?.id, optOut.id)
    }

    func testLoginRefreshRejectsAnUnsafeReceiptAndDoesNotReplaceIt() throws {
        let directory = try registrationDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let receipt = directory.appendingPathComponent("login-service-build.json")
        let target = directory.appendingPathComponent("target")
        try Data("unrelated".utf8).write(to: target)
        try FileManager.default.createSymbolicLink(at: receipt, withDestinationURL: target)
        XCTAssertThrowsError(try ServiceRefreshJournal.loginBuild(in: directory))
        XCTAssertThrowsError(try ServiceRefreshJournal.recordLoginBuild("current", in: directory))
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: receipt.path), target.path)
        XCTAssertEqual(try Data(contentsOf: target), Data("unrelated".utf8))
    }
}

private typealias Refresh = DesktopServiceRefresh<FakeDesktopService>

private struct RegistrationTestPlatform: ControllerPlatform {
    func acquireProtection(settings: Settings) async throws { XCTFail("Unexpected protection acquire in login registration test") }
    func releaseProtection() async throws {}
    func verifyInternet(timeout: TimeInterval) async -> Bool { false }
    func joinHotspot(ssid: String, timeout: TimeInterval) async -> JoinResult { .failed }
    func sample() async -> MachineSample { .init() }
}

@MainActor private final class FakeDesktopService: DesktopServiceRegistration {
    let name: String
    var status: DesktopServiceStatus
    var actions: [String] = []
    var afterRegister = DesktopServiceStatus.enabled
    var registerFailure = false
    var mutateBeforeRegisterFailure = false
    var unregisterFailure = false
    var unregisterError: Error?
    var statusBeforeUnregisterFailure: DesktopServiceStatus?
    var afterUnregister = DesktopServiceStatus.notRegistered
    var onRegister: () -> Void = {}
    var recordEnabled: () throws -> Void = {}
    func recordNewRegistration() throws { try recordEnabled() }
    var onUnregister: () -> Void = {}
    init(_ name: String, _ status: DesktopServiceStatus) { self.name = name; self.status = status }
    func register() throws {
        actions.append("register"); onRegister()
        if !registerFailure || afterRegister == .requiresApproval || mutateBeforeRegisterFailure { status = afterRegister }
        if registerFailure { throw DesktopServiceError("Synthetic register failure") }
    }
    func unregister() throws {
        actions.append("unregister"); onUnregister()
        if let statusBeforeUnregisterFailure { status = statusBeforeUnregisterFailure }
        if let unregisterError { throw unregisterError }
        if unregisterFailure { throw DesktopServiceError("Synthetic unregister failure") }
        status = afterUnregister
    }
    func isJobNotFound(_ error: Error) -> Bool {
        // Synthetic values keep this test target independent of ServiceManagement.
        let failure = error as NSError
        return failure.domain == syntheticServiceManagementDomain && failure.code == syntheticJobNotFoundCode
    }
}
