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

@_silgen_name("flock") private func testGlobalFlock(_ fd: Int32, _ operation: Int32) -> Int32
final class GlobalUpdateGuardTests: XCTestCase {
    private func fixture() throws -> URL {
        let directory = URL(fileURLWithPath: "/tmp/ng-" + UUID().uuidString.prefix(8))
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o755])
        for name in ["update.lock", "controller.lock"] {
            let file = directory.appendingPathComponent(name)
            try Data().write(to: file)
            try FileManager.default.setAttributes([.posixPermissions: 0o666], ofItemAtPath: file.path)
        }
        return directory
    }
    private func record(_ type: Int16) -> flock {
        var value = flock(); value.l_type = type; value.l_whence = Int16(SEEK_SET); value.l_start = 0; value.l_len = 0
        return value
    }
    func testControllerFlockLivesUntilGuardReleaseAndRejectsSymlinks() throws {
        let directory = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        var controller: GlobalControllerGuard? = try GlobalControllerGuard(directory: directory, expectedUID: getuid())
        let controllerFD = open(directory.appendingPathComponent("controller.lock").path, O_RDONLY)
        let updateFD = open(directory.appendingPathComponent("update.lock").path, O_RDWR)
        defer { close(controllerFD); close(updateFD) }
        XCTAssertNotEqual(testGlobalFlock(controllerFD, LOCK_EX | LOCK_NB), 0)
        // Startup releases its short record lock after retaining the controller flock.
        var exclusive = record(Int16(F_WRLCK))
        XCTAssertEqual(fcntl(updateFD, F_SETLK, &exclusive), 0)
        var unlock = record(Int16(F_UNLCK)); XCTAssertEqual(fcntl(updateFD, F_SETLK, &unlock), 0)
        controller = nil; _ = controller
        XCTAssertEqual(testGlobalFlock(controllerFD, LOCK_EX | LOCK_NB), 0)
        _ = testGlobalFlock(controllerFD, LOCK_UN)
        try FileManager.default.removeItem(at: directory.appendingPathComponent("controller.lock"))
        try FileManager.default.createSymbolicLink(at: directory.appendingPathComponent("controller.lock"), withDestinationURL: directory.appendingPathComponent("update.lock"))
        XCTAssertThrowsError(try GlobalControllerGuard(directory: directory, expectedUID: getuid()))
    }
    func testAnyMarkerAndLookupFailureBlockStartup() throws {
        let directory = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let marker = directory.appendingPathComponent("install-transaction.json")
        for data in [Data(), Data("not JSON".utf8), Data("{\"stage\":\"interrupted\"}".utf8)] {
            try data.write(to: marker)
            try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: marker.path)
            XCTAssertThrowsError(try GlobalControllerGuard(directory: directory, expectedUID: getuid()))
            try FileManager.default.removeItem(at: marker)
        }
        try FileManager.default.createSymbolicLink(at: marker, withDestinationURL: directory.appendingPathComponent("missing"))
        XCTAssertThrowsError(try GlobalControllerGuard(directory: directory, expectedUID: getuid()))
        try FileManager.default.removeItem(at: marker)
        XCTAssertThrowsError(try GlobalControllerGuard(directory: directory, expectedUID: getuid(), markerCheck: { _ in
            throw CocoaError(.fileReadNoPermission)
        }))
    }
    func testLateMarkerIsCheckedAndControllerLockIsReleasedOnFailure() throws {
        for name in ["install-transaction.json", "uninstall-transaction.json", "uninstall-completed.json"] {
            let directory = try fixture()
            defer { try? FileManager.default.removeItem(at: directory) }
            var checks = 0
            XCTAssertThrowsError(try GlobalControllerGuard(directory: directory, expectedUID: getuid(), markerCheck: { marker in
                if marker.lastPathComponent == name {
                    checks += 1
                    if checks == 2 { try Data("interrupted".utf8).write(to: marker) }
                }
                try GlobalControllerGuard.requireNoTransaction(marker)
            }))
            XCTAssertEqual(checks, 2)
            let fd = open(directory.appendingPathComponent("controller.lock").path, O_RDONLY)
            defer { close(fd) }
            XCTAssertEqual(testGlobalFlock(fd, LOCK_EX | LOCK_NB), 0)
            _ = testGlobalFlock(fd, LOCK_UN)
        }
    }
    func testRemovalMarkerBlocksControllerStartupRegardlessOfContents() throws {
        let directory = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let marker = directory.appendingPathComponent("uninstall-transaction.json")
        for data in [Data(), Data("malformed".utf8), Data("{\"payloadRemoved\":true}".utf8)] {
            try data.write(to: marker)
            XCTAssertThrowsError(try GlobalControllerGuard(directory: directory, expectedUID: getuid()))
            try FileManager.default.removeItem(at: marker)
        }
        try FileManager.default.createSymbolicLink(at: marker, withDestinationURL: directory.appendingPathComponent("missing"))
        XCTAssertThrowsError(try GlobalControllerGuard(directory: directory, expectedUID: getuid()))
    }
    func testServiceRemovalLockExcludesStartupAfterCoordinatorReleasesMachineLocks() throws {
        let directory = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let authorization = directory.appendingPathComponent("uninstall-services.json")
        try Data().write(to: authorization)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: authorization.path)
        let fd = open(authorization.path, O_RDONLY)
        guard fd >= 0 else { throw CocoaError(.fileReadUnknown) }
        defer { close(fd) }
        XCTAssertEqual(testGlobalFlock(fd, LOCK_EX | LOCK_NB), 0)
        XCTAssertThrowsError(try GlobalControllerGuard(directory: directory, expectedUID: getuid()))
        XCTAssertEqual(testGlobalFlock(fd, LOCK_UN), 0)
        let restarted = try GlobalControllerGuard(directory: directory, expectedUID: getuid())
        withExtendedLifetime(restarted) {}
    }
    func testPOSIXUpdaterLockExcludesStartupAndReportsOwningPID() throws {
        try checkPOSIXGate("update.lock")
    }
    @MainActor func testRegistrationAndControllerStartupCannotDropEachOthersProcessLock() async throws {
        let directory = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let gate = DesktopRegistrationGate(directory: directory, expectedUID: getuid(), now: { 0 })
        // A presentation window can save while the same app is starting the
        // controller. A second open/close would discard the first POSIX lock.
        try gate.withLoginRegistration([], enabled: true) { _ in
            XCTAssertThrowsError(try GlobalControllerGuard(directory: directory, expectedUID: getuid()))
            XCTAssertThrowsError(try gate.withLock {})
        }
        var passes = 0
        let owner = try GlobalControllerGuard(directory: directory, expectedUID: getuid()) { marker in
            if marker.lastPathComponent == "install-transaction.json" {
                passes += 1
                if passes == 2 {
                    XCTAssertThrowsError(try gate.withLoginRegistration([], enabled: false) { _ in })
                }
            }
        }
        XCTAssertEqual(passes, 2)
        // Only startup, not the controller's lifetime, excludes registration.
        try withExtendedLifetime(owner) { try gate.withLock {} }
    }

    @MainActor func testRefreshHoldsMachineAndUserLocksAcrossSuspension() async throws {
        let directory = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let gate = DesktopRegistrationGate(directory: directory, expectedUID: getuid(), now: { 0 })
        let runtime = directory.appendingPathComponent("runtime")
        let update = open(directory.appendingPathComponent("update.lock").path, O_RDWR | O_CLOEXEC)
        guard update >= 0 else { throw CocoaError(.fileReadUnknown) }
        // Close this inspection descriptor only after the maintenance lock is
        // released. Closing it earlier would itself discard our POSIX lock.
        defer { close(update) }
        let controller = open(directory.appendingPathComponent("controller.lock").path, O_RDWR | O_CLOEXEC)
        guard controller >= 0 else { throw CocoaError(.fileReadUnknown) }
        defer { close(controller) }

        try await gate.withRefreshLocks {
            let user = try RuntimeOwnership(directory: runtime, globalLockDirectory: nil)
            defer { withExtendedLifetime(user) {} }
            await Task.yield()
            XCTAssertThrowsError(try gate.withLock {})
            XCTAssertThrowsError(try GlobalControllerGuard(directory: directory, expectedUID: getuid()))
            XCTAssertThrowsError(try RuntimeOwnership(directory: runtime, globalLockDirectory: nil)) {
                XCTAssertTrue($0 is RuntimeOwnershipBusyError)
            }
            XCTAssertNotEqual(testGlobalFlock(controller, LOCK_SH | LOCK_NB), 0)
            try await withChildRecordLock(update) { XCTAssertFalse($0) }
            #if os(macOS)
            try await withChildRecordLock(controller) { XCTAssertFalse($0) }
            #endif
        }

        try await withChildRecordLock(update) { XCTAssertTrue($0) }
        XCTAssertEqual(testGlobalFlock(controller, LOCK_SH | LOCK_NB), 0)
        XCTAssertEqual(testGlobalFlock(controller, LOCK_UN), 0)
        let user = try RuntimeOwnership(directory: runtime, globalLockDirectory: nil)
        withExtendedLifetime(user) {}
    }

    @MainActor func testRefreshRejectsACompetingPackageOrControllerOwner() async throws {
        let directory = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let gate = DesktopRegistrationGate(directory: directory, expectedUID: getuid(), now: { 0 })
        let update = open(directory.appendingPathComponent("update.lock").path, O_RDWR | O_CLOEXEC)
        guard update >= 0 else { throw CocoaError(.fileReadUnknown) }
        defer { close(update) }

        try await withChildRecordLock(update) { acquired in
            XCTAssertTrue(acquired)
            do {
                try await gate.withRefreshLocks { XCTFail("A package owner must exclude maintenance") }
                XCTFail("Expected package contention")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains("package operation is in progress"))
            }
        }

        let controller = try GlobalControllerGuard(directory: directory, expectedUID: getuid())
        defer { withExtendedLifetime(controller) {} }
        do {
            try await gate.withRefreshLocks { XCTFail("A controller owner must exclude maintenance") }
            XCTFail("Expected controller contention")
        } catch {
            XCTAssertTrue(error is DesktopServiceRefreshBusyError)
        }
        try await withChildRecordLock(update) { XCTAssertTrue($0, "A failed controller lock must release update.lock") }
    }

    @MainActor func testRefreshRejectsUnsafeMachineGuardAndPackageTransaction() async throws {
        let directory = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let gate = DesktopRegistrationGate(directory: directory, expectedUID: getuid(), now: { 0 })
        let controller = directory.appendingPathComponent("controller.lock")
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: controller.path)
        do {
            try await gate.withRefreshLocks { XCTFail("Unsafe guard must prevent all work") }
            XCTFail("Expected unsafe guard")
        } catch { XCTAssertTrue(error.localizedDescription.contains("unsafe")) }

        try FileManager.default.setAttributes([.posixPermissions: 0o666], ofItemAtPath: controller.path)
        let marker = directory.appendingPathComponent("install-transaction.json")
        try Data().write(to: marker)
        do {
            try await gate.withRefreshLocks { XCTFail("Package markers must prevent all work") }
            XCTFail("Expected unfinished package transaction")
        } catch { XCTAssertTrue(error.localizedDescription.contains("Finish or repair")) }
        try FileManager.default.removeItem(at: marker)

        let failure = DesktopServiceError("Synthetic maintenance failure")
        do {
            try await gate.withRefreshLocks { throw failure }
            XCTFail("Expected the maintenance failure")
        } catch { XCTAssertEqual(error.localizedDescription, failure.localizedDescription) }
        try await gate.withRefreshLocks {}
    }

    func testRefreshJournalAllowsCleanLegacyEvidenceWithoutConsumingObligations() throws {
        let directory = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let runtime = directory.appendingPathComponent("runtime")
        let user = try RuntimeOwnership(directory: runtime, globalLockDirectory: nil)
        var legacy = ControllerState()
        legacy.desiredEnabled = true
        legacy.pause = .ownership
        try StateJournal.save(legacy, directory: runtime)
        try StateJournal.writePrivateFile(Data(), to: "wake.pending", directory: runtime)
        let saved = runtime.appendingPathComponent("state.json")
        let bytes = try Data(contentsOf: saved)

        try ServiceRefreshJournal.requireQuiescence(holding: user)
        XCTAssertEqual(try Data(contentsOf: saved), bytes)
        let reopened = try StateJournal.loadForReopen(directory: runtime)
        XCTAssertTrue(reopened.requiresPowerRestoration, "A subsequent owner still owes legacy restoration")
        XCTAssertTrue(reopened.requiresNormalWake)
        XCTAssertEqual(reopened.pause, .ownership)
        XCTAssertEqual(reopened.powerOwnershipResetRequired, true)
        XCTAssertNotNil(reopened.lastPowerOwnershipLoss)

        for marker in ["power.pending", "controller.pending"] {
            try StateJournal.writePrivateFile(Data(), to: marker, directory: runtime)
            XCTAssertThrowsError(try ServiceRefreshJournal.requireQuiescence(holding: user))
            try FileManager.default.removeItem(at: runtime.appendingPathComponent(marker))
        }
        try DisplayRestorationStore.save(.init(displayID: UUID(), brightness: 0.5), directory: runtime)
        XCTAssertThrowsError(try ServiceRefreshJournal.requireQuiescence(holding: user))
        try DisplayRestorationStore.clear(directory: runtime)
        legacy.uncleanShutdown = true
        try StateJournal.save(legacy, directory: runtime)
        XCTAssertThrowsError(try ServiceRefreshJournal.requireQuiescence(holding: user))
    }

    @MainActor private func withChildRecordLock(
        _ fd: Int32, _ operation: @MainActor (Bool) async throws -> Void
    ) async throws {
        var ready: [Int32] = [0, 0]
        guard pipe(&ready) == 0 else { throw CocoaError(.fileReadUnknown) }
        defer { close(ready[0]); close(ready[1]) }
        var release: [Int32] = [0, 0]
        guard pipe(&release) == 0 else { throw CocoaError(.fileReadUnknown) }
        defer { close(release[0]); close(release[1]) }
        let child = nightr_test_spawn_lock_owner(fd, ready[1], release[0], release[1])
        guard child > 0 else { throw CocoaError(.fileReadUnknown) }
        var reaped = false
        var status: Int32 = 0
        defer {
            if !reaped {
                _ = kill(child, SIGKILL)
                _ = waitpid(child, &status, 0)
            }
        }
        var input = pollfd(fd: ready[0], events: Int16(POLLIN), revents: 0)
        var value: UInt8 = 0
        guard poll(&input, 1, 2_000) == 1, read(ready[0], &value, 1) == 1 else {
            throw CocoaError(.fileReadUnknown)
        }
        try await operation(value == 1)
        var signal: UInt8 = 1
        guard write(release[1], &signal, 1) == 1, waitpid(child, &status, 0) == child else {
            throw CocoaError(.fileReadUnknown)
        }
        reaped = true
        XCTAssertEqual(status, value == 1 ? 0 : 1 << 8)
    }

    #if os(macOS)
    func testIdentifiedRemovalLockConflictsWithControllerFlockOnDarwin() throws {
        try checkPOSIXGate("controller.lock")
    }
    #endif
    private func checkPOSIXGate(_ name: String) throws {
        let directory = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let updateFD = open(directory.appendingPathComponent(name).path, O_RDWR)
        guard updateFD >= 0 else { throw CocoaError(.fileReadUnknown) }
        defer { close(updateFD) }
        var ready: [Int32] = [0, 0]; var release: [Int32] = [0, 0]
        guard pipe(&ready) == 0, pipe(&release) == 0 else { throw CocoaError(.fileReadUnknown) }
        defer { close(ready[0]); close(ready[1]); close(release[0]); close(release[1]) }
        let child = nightr_test_spawn_lock_owner(updateFD, ready[1], release[0], release[1])
        guard child >= 0 else { throw CocoaError(.fileReadUnknown) }
        var reaped = false
        defer { if !reaped { _ = kill(child, SIGKILL); var status: Int32 = 0; _ = waitpid(child, &status, 0) } }
        var observation = pollfd(fd: ready[0], events: Int16(POLLIN), revents: 0)
        guard poll(&observation, 1, 2_000) == 1 else { throw CocoaError(.fileReadUnknown) }
        var result: UInt8 = 0; XCTAssertEqual(read(ready[0], &result, 1), 1); XCTAssertEqual(result, 1)
        var query = record(Int16(F_RDLCK))
        XCTAssertEqual(fcntl(updateFD, F_GETLK, &query), 0)
        XCTAssertEqual(query.l_type, Int16(F_WRLCK)); XCTAssertEqual(query.l_pid, child)
        XCTAssertThrowsError(try GlobalControllerGuard(directory: directory, expectedUID: getuid()))
        var signal: UInt8 = 1; XCTAssertEqual(write(release[1], &signal, 1), 1)
        var status: Int32 = 0; XCTAssertEqual(waitpid(child, &status, 0), child); reaped = true; XCTAssertEqual(status, 0)
        let guardAfterUpdate = try GlobalControllerGuard(directory: directory, expectedUID: getuid())
        withExtendedLifetime(guardAfterUpdate) {}
    }
}
