#if os(macOS)
import XCTest
import Darwin
@testable import NightrPowerProtocol
final class JournalTests: XCTestCase {
    func temporary() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }
    func testDurableJournalRoundTripAndExclusiveLock() throws {
        let path = try temporary()
        let first = try SecureJournal(directoryPath: path.path, expectedOwner: getuid())
        let lock = try first.lock(); defer { close(lock) }
        let second = try SecureJournal(directoryPath: path.path, expectedOwner: getuid())
        XCTAssertThrowsError(try second.lock())
        let record = PowerJournal(generation: UUID())
        try first.save(record); XCTAssertEqual(try first.load(), record)
        let attributes = try FileManager.default.attributesOfItem(atPath: path.appendingPathComponent("lease.json").path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        try first.clear(); XCTAssertNil(try first.load())
    }
    func testVerifiedRestorationSurvivesReplacementBeforeJournalCleanup() throws {
        for phase in ["release", "battery", "pending", "active"] {
            let backend = Backend(), journal = Journal()
            let first = PowerLeaseEngine(backend: backend, journal: journal, now: { 0 })
            journal.failClear = true
            if phase == "release" || phase == "battery" {
                let token = try first.acquire(uid: 501, connection: UUID(), batteryThreshold: 20)
                if phase == "release" { XCTAssertThrowsError(try first.release(token)) }
                else { backend.safe = false; XCTAssertThrowsError(try first.tick()) }
            } else {
                // A legacy record with no uid may already be at the original value.
                journal.record = PowerJournal(generation: UUID(), phase: phase)
                XCTAssertThrowsError(try first.recover())
            }
            XCTAssertEqual(backend.value, 0)
            let writes = backend.writes
            let path = try temporary()
            try SecureJournal(directoryPath: path.path, expectedOwner: getuid()).save(try XCTUnwrap(journal.record))
            backend.value = 1
            let disk = try SecureJournal(directoryPath: path.path, expectedOwner: getuid())
            let next = PowerLeaseEngine(backend: backend, journal: disk, now: { 0 })
            try next.recover()
            XCTAssertEqual(backend.value, 1, phase)
            XCTAssertEqual(backend.writes, writes, phase)
            XCTAssertNil(next.status(uid: 501).ownershipReset)
            XCTAssertNil(try disk.load())
            XCTAssertFalse(next.restorationBlocked)
        }
    }
    func testRejectDirectorySymlinkWrongOwnerAndPermissiveMode() throws {
        let path = try temporary(), link = path.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: path)
        XCTAssertThrowsError(try SecureJournal(directoryPath: link.path, expectedOwner: getuid()))
        XCTAssertThrowsError(try SecureJournal(directoryPath: path.path, expectedOwner: getuid() + 1))
        chmod(path.path, 0o755)
        XCTAssertThrowsError(try SecureJournal(directoryPath: path.path, expectedOwner: getuid()))
    }
    func testRejectJournalSymlinkAndHardlink() throws {
        let path = try temporary(), name = path.appendingPathComponent("lease.json"), target = path.appendingPathComponent("target")
        try Data("private".utf8).write(to: target)
        let journal = try SecureJournal(directoryPath: path.path, expectedOwner: getuid())
        try FileManager.default.createSymbolicLink(at: name, withDestinationURL: target)
        XCTAssertThrowsError(try journal.load()); XCTAssertThrowsError(try journal.save(PowerJournal(generation: UUID())))
        XCTAssertEqual(try String(contentsOf: target), "private")
        try FileManager.default.removeItem(at: name)
        try FileManager.default.linkItem(at: target, to: name)
        XCTAssertThrowsError(try journal.load())
    }

    func testOwnershipResetSlotIsPrivateAndSurvivesLeaseJournalClear() throws {
        let path = try temporary()
        let journal = try SecureJournal(directoryPath: path.path, expectedOwner: getuid())
        let observation = UUID()
        try journal.save(PowerJournal(generation: UUID()))
        try journal.saveOwnershipReset(observation, uid: 501)
        try journal.clear()

        let reopened = try SecureJournal(directoryPath: path.path, expectedOwner: getuid())
        XCTAssertNil(try reopened.load())
        XCTAssertEqual(try reopened.loadOwnershipReset(uid: 501), observation)
        XCTAssertNil(try reopened.loadOwnershipReset(uid: 502))
        let slot = path.appendingPathComponent("reset-501.json")
        let attributes = try FileManager.default.attributesOfItem(atPath: slot.path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        try reopened.clearOwnershipReset(uid: 501)
        XCTAssertNil(try journal.loadOwnershipReset(uid: 501))

        let leaseFile = path.appendingPathComponent("lease.json")
        try journal.save(PowerJournal(generation: UUID()))
        try FileManager.default.createSymbolicLink(at: slot, withDestinationURL: leaseFile)
        XCTAssertThrowsError(try reopened.saveOwnershipReset(observation, uid: 501))
        XCTAssertThrowsError(try reopened.clearOwnershipReset(uid: 501))
        XCTAssertNotNil(try journal.load())
    }

    func testPublishedInitialSaveFailureCannotReleaseLaterHoldOnDisk() throws {
        // Use the actual files across engine replacement. Simulate the caller
        // seeing a sync error after each rename, including the cleanup save.
        struct InterruptedStore: JournalStore {
            let disk: SecureJournal
            let blockRemoval: Bool
            func load() throws -> PowerJournal? { try disk.load() }
            func save(_ record: PowerJournal) throws {
                try disk.save(record)
                throw PowerError.invalidJournal
            }
            func clear() throws {
                if blockRemoval { throw PowerError.invalidJournal }
                try disk.clear()
            }
            func loadOwnershipReset(uid: UInt32) throws -> UUID? { try disk.loadOwnershipReset(uid: uid) }
            func saveOwnershipReset(_ observation: UUID, uid: UInt32) throws {
                try disk.saveOwnershipReset(observation, uid: uid)
            }
            func clearOwnershipReset(uid: UInt32) throws { try disk.clearOwnershipReset(uid: uid) }
        }
        for blocked in [false, true] {
            let path = try temporary()
            let disk = try SecureJournal(directoryPath: path.path, expectedOwner: getuid())
            let backend = Backend(), prior = UUID()
            try disk.saveOwnershipReset(prior, uid: 501)
            let interrupted = InterruptedStore(disk: disk, blockRemoval: blocked)
            let first = PowerLeaseEngine(backend: backend, journal: interrupted, now: { 0 })
            XCTAssertThrowsError(try first.acquire(uid: 501, connection: UUID(), batteryThreshold: 20,
                                                   acknowledgingReset: prior))
            let reads = backend.reads
            backend.value = 1
            let reopened = try SecureJournal(directoryPath: path.path, expectedOwner: getuid())
            let next = PowerLeaseEngine(backend: backend, journal: reopened, now: { 0 })
            try next.recover()
            XCTAssertEqual(backend.value, 1)
            XCTAssertTrue(backend.writes.isEmpty)
            XCTAssertEqual(backend.reads, reads)
            XCTAssertEqual(first.status(uid: 501).restorationBlocked, blocked)
            XCTAssertEqual(next.status(uid: 501).ownershipReset, prior)
            XCTAssertNil(try reopened.load())
        }
    }

    func testExternalResetSurvivesReplacementWhenDiskResetSlotIsUnwritable() throws {
        for startup in [false, true] {
            let path = try temporary()
            let journal = try SecureJournal(directoryPath: path.path, expectedOwner: getuid())
            let backend = Backend()
            let engine = PowerLeaseEngine(backend: backend, journal: journal, now: { 0 })
            let lease = try engine.acquire(uid: 501, connection: UUID(), batteryThreshold: 20)
            let slot = path.appendingPathComponent("reset-501.json")
            let target = path.appendingPathComponent("unrelated")
            try Data("untouched".utf8).write(to: target)
            try FileManager.default.createSymbolicLink(at: slot, withDestinationURL: target)

            backend.value = 0
            if startup {
                let recovering = PowerLeaseEngine(backend: backend, journal: journal, now: { 0 })
                XCTAssertThrowsError(try recovering.recover())
                XCTAssertTrue(recovering.status(uid: 502).restorationBlocked)
            } else {
                XCTAssertThrowsError(try engine.release(lease))
                XCTAssertTrue(engine.status(uid: 502).restorationBlocked)
            }
            XCTAssertEqual(try journal.load()?.generation, lease.generation)
            XCTAssertEqual(try String(contentsOf: target), "untouched")

            backend.value = 1
            let reads = backend.reads
            let reopened = try SecureJournal(directoryPath: path.path, expectedOwner: getuid())
            let replacement = PowerLeaseEngine(backend: backend, journal: reopened, now: { 0 })
            XCTAssertThrowsError(try replacement.recover())
            XCTAssertTrue(replacement.status(uid: 502).restorationBlocked)
            try FileManager.default.removeItem(at: slot)
            try replacement.recover()

            XCTAssertEqual(backend.reads, reads)
            XCTAssertEqual(backend.writes, [true])
            XCTAssertEqual(backend.value, 1)
            XCTAssertNotNil(replacement.status(uid: 501).ownershipReset)
            XCTAssertNil(replacement.status(uid: 502).ownershipReset)
            XCTAssertFalse(replacement.restorationBlocked)
            XCTAssertNil(try reopened.load())
        }
    }
}
#endif
