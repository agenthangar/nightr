import Foundation
import XCTest
import NightrCore
@testable import NightrController

final class UpdateRecoveryTests: XCTestCase {
    func testUnloadedHelperRepairRequiresDurableStopAndPreservesEveryRecoveryMarker() throws {
        let directory = try makeDirectory()
        func recovery() throws -> UUID {
            let user = try RuntimeOwnership(directory: directory, globalLockDirectory: nil)
            return try ServiceRefreshJournal.stoppedPowerRecovery(holding: user)
        }
        XCTAssertThrowsError(try recovery())
        var state = ControllerState()
        state.desiredEnabled = true
        state.pause = nil
        state.awaitingNormalWake = true
        state.uncleanShutdown = true
        state.powerRestorationPending = true
        try StateJournal.beginLifecycle(state, directory: directory)
        var engine = MonitorEngine(state: state)
        try ControllerStartup.requireStartAfterRefusal(&engine, directory: directory, observedLoss: UUID())
        XCTAssertThrowsError(try recovery(), "Enabled intent cannot use offline setup recovery")
        try OfflineController.stop(runtimeDirectory: directory)
        let stopped = try StateJournal.load(directory: directory)
        XCTAssertTrue(try ControllerStartup.hasManagedRefusal(stopped, directory: directory))
        func evidence() throws -> [Data] {
            try ["state.json", "stop.json", "power.pending", "controller.pending", "wake.pending", "ownership.json",
                 "update-resume-refused.json"]
                .map { try Data(contentsOf: directory.appendingPathComponent($0)) }
        }
        let before = try evidence()
        XCTAssertEqual(try recovery(), stopped.lastStopID)
        XCTAssertEqual(try evidence(), before)
        XCTAssertThrowsError(try OfflineController.assertQuiescent(runtimeDirectory: directory))
        try DisplayRestorationStore.save(.init(displayID: UUID(), brightness: 0.4), directory: directory)
        XCTAssertThrowsError(try recovery())
        try DisplayRestorationStore.clear(directory: directory)
        try OfflineController.stop(runtimeDirectory: directory)
        XCTAssertNotEqual(try recovery(), stopped.lastStopID)
        try StateJournal.writePrivateFile(Data("invalid".utf8), to: "ownership.json", directory: directory)
        XCTAssertThrowsError(try recovery())
    }

    func testServiceRemovalRequiresOffRestorationAndExclusiveOwnership() throws {
        let directory = try makeDirectory()
        var actions = 0
        func remove() throws {
            try OfflineController.withStoppedController(runtimeDirectory: directory) {
                XCTAssertThrowsError(try OfflineController.stop(runtimeDirectory: directory))
                actions += 1
            }
        }
        try remove() // A never-started installation has no controller journal.
        var state = ControllerState()
        state.powerRestorationPending = false
        state.desiredEnabled = true
        state.pause = .inactivity
        try StateJournal.save(state, directory: directory)
        XCTAssertThrowsError(try remove())
        state.recordStop()
        state.powerRestorationPending = true
        try StateJournal.saveOwned(state, directory: directory)
        try OfflineController.stop(runtimeDirectory: directory)
        XCTAssertThrowsError(try remove())
        state.powerRestorationPending = false
        try StateJournal.saveOwned(state, directory: directory, finished: true)
        let owner = try RuntimeOwnership(directory: directory, globalLockDirectory: nil)
        XCTAssertThrowsError(try withExtendedLifetime(owner) { try remove() })
        XCTAssertEqual(actions, 1)
    }

    func testOfflinePreparationDistinguishesAbsentAndDirtyEvenAfterStop() async throws {
        let directory = try makeDirectory()
        try OfflineController.assertQuiescent(runtimeDirectory: directory)
        try OfflineController.stop(runtimeDirectory: directory)
        XCTAssertNil(try StateJournal.loadIfPresent(directory: directory))
        XCTAssertThrowsError(try OfflineController.assertQuiescent(runtimeDirectory: directory, requireJournal: true))
        var state = ControllerState()
        state.desiredEnabled = true
        state.pause = nil
        state.uncleanShutdown = true
        try StateJournal.save(state, directory: directory)
        XCTAssertThrowsError(try OfflineController.assertQuiescent(runtimeDirectory: directory))
        try OfflineController.stop(runtimeDirectory: directory)
        let stopped = try StateJournal.load(directory: directory)
        XCTAssertFalse(stopped.desiredEnabled)
        XCTAssertEqual(stopped.pause, .stopped)
        XCTAssertTrue(stopped.uncleanShutdown, "offline Stop cannot confirm helper restoration")
        do {
            try await OfflineController.confirmUpdateShutdown(runtimeDirectory: directory)
            XCTFail("Stop must not turn an uncertain release into a clean handoff")
        } catch {
            XCTAssertEqual(error.localizedDescription, "controller did not record a clean shutdown")
        }
    }

    func testLegacyStopCannotClearDirtyStateInheritedByOfflineStop() throws {
        let directory = try makeDirectory()
        var inherited = ControllerState()
        inherited.desiredEnabled = true
        inherited.pause = nil
        inherited.uncleanShutdown = true
        try StateJournal.save(inherited, directory: directory)
        try OfflineController.stop(runtimeDirectory: directory)
        // A surviving 0.1.5 client drops unknown fields and resets the
        // lifecycle bit. A second offline Stop still cannot certify cleanup.
        try StateJournal.save(ControllerState(), directory: directory)
        try OfflineController.stop(runtimeDirectory: directory)
        XCTAssertThrowsError(try OfflineController.assertQuiescent(runtimeDirectory: directory))
        XCTAssertTrue(try StateJournal.load(directory: directory).requiresPowerRestoration)
        XCTAssertThrowsError(try StateJournal.loadForUpdate(directory: directory, requireJournal: true))
    }

    func testUnacknowledgedShutdownWaitsForOwnerAndPreservesStop() async throws {
        let directory = try makeDirectory()
        let owner = try RetiringOwner(directory)
        var state = ControllerState()
        state.desiredEnabled = true
        state.pause = nil
        try StateJournal.save(state, directory: directory)
        try await OfflineController.confirmUpdateShutdown(runtimeDirectory: directory) {
            try await owner.stopAndRelease()
        }
        let saved = try StateJournal.load(directory: directory)
        XCTAssertFalse(saved.desiredEnabled)
        XCTAssertEqual(saved.pause, .stopped)
        try OfflineController.assertQuiescent(runtimeDirectory: directory)
    }

    func testUnacknowledgedShutdownRejectsAbsentDirtyInvalidAndBusyState() async throws {
        let directory = try makeDirectory()
        func reject(_ reason: String) async {
            do {
                try await OfflineController.confirmUpdateShutdown(runtimeDirectory: directory, pause: {})
                XCTFail("unsafe update recovery")
            } catch {
                XCTAssertEqual(error.localizedDescription, reason)
            }
        }
        await reject("controller did not record a clean shutdown")
        var state = ControllerState()
        state.uncleanShutdown = true
        try StateJournal.save(state, directory: directory)
        await reject("controller did not record a clean shutdown")
        state.uncleanShutdown = false
        state.powerRestorationPending = true
        try StateJournal.save(state, directory: directory)
        try OfflineController.stop(runtimeDirectory: directory)
        await reject("controller did not record a clean shutdown")
        XCTAssertThrowsError(try OfflineController.assertQuiescent(runtimeDirectory: directory))
        state.powerRestorationPending = false
        state.crashRestarts = -1
        try StateJournal.saveOwned(state, directory: directory)
        await reject("invalid controller recovery counters")
        let owner = try RuntimeOwnership(directory: directory, globalLockDirectory: nil)
        await reject("controller is still running or shutting down")
        withExtendedLifetime(owner) {}
    }

    private func makeDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        return directory
    }
}

private actor RetiringOwner {
    private var ownership: RuntimeOwnership?
    init(_ directory: URL) throws {
        ownership = try RuntimeOwnership(directory: directory, globalLockDirectory: nil)
    }
    func stopAndRelease() throws {
        let directory = try XCTUnwrap(ownership?.directory)
        var stopped = ControllerState()
        stopped.recordStop()
        stopped.powerRestorationPending = false
        try StateJournal.saveOwned(stopped, directory: directory, finished: true)
        ownership = nil
    }
}
