import XCTest
@testable import NightrPowerProtocol
import NightrPowerClient
#if os(macOS)
import IOKit.ps
#endif
final class Backend: PowerBackend {
    var value = 0; var safe = true; var receivedThresholds: [Int] = []; var failRead = false; var failBattery = false; var failWrite = false; var writes: [Bool] = []
    var scriptedReads: [Int] = []
    var reads = 0
    var failNextRead = false
    var failAfterSettingHold = false
    func readDisabledSleep() throws -> Int {
        reads += 1
        if failNextRead { failNextRead = false; throw PowerError.externalChange }
        if failRead { throw PowerError.externalChange }
        return scriptedReads.isEmpty ? value : scriptedReads.removeFirst()
    }
    func setDisabledSleep(_ disabled: Bool) throws {
        writes.append(disabled)
        if failWrite { throw PowerError.restoreFailed }
        value = disabled ? 1 : 0
        if disabled, failAfterSettingHold { throw PowerError.externalChange }
    }
    var batteryCheck: ((Int) throws -> Bool)?
    func batteryIsSafe(threshold: Int) throws -> Bool {
        receivedThresholds.append(threshold)
        if let batteryCheck { return try batteryCheck(threshold) }
        if failBattery { throw PowerError.unsafeBattery }
        return safe
    }
}

enum PublicationFault: CaseIterable, Equatable {
    case before, after

    static func perform(_ fault: Self?, _ publish: () -> Void) throws {
        if fault == .before { throw PowerError.invalidJournal }
        publish()
        if fault == .after { throw PowerError.invalidJournal }
    }
}

final class Journal: JournalStore {
    var record: PowerJournal?; var failSave = false; var failActive = false
    var failClear = false
    var failLoad = false
    var failResetRead = false
    var faultOnSave: ((PowerJournal) -> PublicationFault?)?
    var clearFault: PublicationFault?
    var resetSaveFault: PublicationFault?
    var failResetClear = false
    var lastResetSave: UUID?
    var clearAttempts = 0
    private var resets: [UInt32: UUID] = [:]
    func load() throws -> PowerJournal? {
        if failLoad { throw PowerError.invalidJournal }
        return record
    }
    func save(_ journal: PowerJournal) throws {
        if failSave || (failActive && journal.phase == "active") { throw PowerError.invalidJournal }
        try PublicationFault.perform(faultOnSave?(journal)) { record = journal }
    }
    func clear() throws {
        clearAttempts += 1
        if failClear { throw PowerError.invalidJournal }
        try PublicationFault.perform(clearFault) { record = nil }
    }
    func loadOwnershipReset(uid: UInt32) throws -> UUID? {
        if failResetRead { throw PowerError.invalidJournal }
        return resets[uid]
    }
    func saveOwnershipReset(_ observation: UUID, uid: UInt32) throws {
        lastResetSave = observation
        _ = try loadOwnershipReset(uid: uid)
        try PublicationFault.perform(resetSaveFault) { resets[uid] = observation }
    }
    func clearOwnershipReset(uid: UInt32) throws {
        _ = try loadOwnershipReset(uid: uid)
        if failResetClear { throw PowerError.invalidJournal }
        resets[uid] = nil
    }
}
final class LeaseEngineTests: XCTestCase {
    func testSigningFailsClosedWithoutProductionTeamAndPinsIdentifiers() throws {
        for team in ["", "unsigned", "TEAM; true", "A\" or true"] {
            XCTAssertThrowsError(try SigningPolicy.requirement(teamID: team, identifiers: ["ai.nightr.app"]))
        }
        XCTAssertThrowsError(try SigningPolicy.requirement(teamID: "ABCDE12345", identifiers: ["app\" or true"]))
        let requirement = try SigningPolicy.requirement(teamID: "ABCDE12345", identifiers: ["ai.nightr.app", "ai.nightr.controller"])
        XCTAssertTrue(requirement.contains("anchor apple generic")); XCTAssertTrue(requirement.contains("ABCDE12345"))
        XCTAssertTrue(requirement.contains("ai.nightr.controller"))
    }
    func testActiveJournalFailureRestoresAndUnsafeLivePolicyReleases() throws {
        let b = Backend(), j = Journal(); j.failActive = true
        let e = PowerLeaseEngine(backend: b, journal: j, now: {0})
        XCTAssertThrowsError(try e.acquire(uid: 1, connection: UUID(), batteryThreshold: 20))
        XCTAssertEqual(b.value, 0); XCTAssertNil(j.record)
        j.failActive = false
        let token = try e.acquire(uid: 1, connection: UUID(), batteryThreshold: 0)
        try e.renew(token, batteryThreshold: 30)
        XCTAssertEqual(b.receivedThresholds.last, 30)
        b.safe = false
        XCTAssertThrowsError(try e.renew(token, batteryThreshold: 80))
        XCTAssertEqual(b.value, 0); XCTAssertNil(e.activeLease)
    }
    func testInvalidJournalAndDisconnect() throws {
        let b = Backend(), j = Journal(); j.record = PowerJournal(generation: UUID(), original: 1)
        let e = PowerLeaseEngine(backend: b, journal: j, now: {0})
        XCTAssertThrowsError(try e.recover()); XCTAssertTrue(e.restorationBlocked)
        j.record = nil; try e.recover()
        let connection = UUID()
        _ = try e.acquire(uid: 1, connection: connection, batteryThreshold: 20)
        try e.disconnected(UUID()); XCTAssertEqual(b.value, 1)
        try e.disconnected(connection); XCTAssertEqual(b.value, 0)
    }
    func testOneGlobalOwnerAndAuthenticatedIdentity() throws {
        let b = Backend(), j = Journal(); let e = PowerLeaseEngine(backend: b, journal: j, now: {0})
        let t = try e.acquire(uid: 501, connection: UUID(), batteryThreshold: 20)
        XCTAssertThrowsError(try e.acquire(uid: 502, connection: UUID(), batteryThreshold: 20)) {
            XCTAssertEqual($0 as? PowerError, .busy)
        }
        XCTAssertEqual(e.activeLease, t)
        XCTAssertEqual(j.record?.generation, t.generation)
        XCTAssertEqual(b.value, 1)
        XCTAssertThrowsError(try e.release(LeaseIdentity(uid: 502, connection: t.connection, generation: t.generation)))
        XCTAssertThrowsError(try e.renew(LeaseIdentity(uid: t.uid, connection: t.connection)))
        try e.release(t); XCTAssertEqual(b.value, 0); XCTAssertNil(j.record)
    }
    func testExpiryIncludesSuspendAndNoRenewAfterExpiry() throws {
        let b = Backend(), j = Journal(); var time = 0.0; let e = PowerLeaseEngine(backend: b, journal: j, now: {time})
        let t = try e.acquire(uid: 1, connection: UUID(), batteryThreshold: 20)
        time = 300; XCTAssertThrowsError(try e.renew(t)); XCTAssertEqual(b.value, 0)
    }
    func testJournalBeforeMutationAndRecoveryAtEveryCrashPhase() throws {
        for phase in ["pending", "active"] { for current in [0, 1] {
            let b = Backend(), j = Journal(); b.value = current; j.record = PowerJournal(generation: UUID(), phase: phase)
            let e = PowerLeaseEngine(backend: b, journal: j, now: {0}); try e.recover()
            XCTAssertEqual(b.value, 0); XCTAssertNil(j.record)
        }}
        let b = Backend(), j = Journal(); j.failSave = true
        let e = PowerLeaseEngine(backend: b, journal: j, now: {0})
        XCTAssertThrowsError(try e.acquire(uid: 1, connection: UUID(), batteryThreshold: 20)); XCTAssertTrue(b.writes.isEmpty)
    }
    func testExternalResetNeverRearmsAndPreexistingHoldIsRejected() throws {
        let b = Backend(), j = Journal(); let e = PowerLeaseEngine(backend: b, journal: j, now: {0})
        b.value = 1; XCTAssertThrowsError(try e.acquire(uid: 1, connection: UUID(), batteryThreshold: 20)); XCTAssertTrue(b.writes.isEmpty)
        b.value = 0; _ = try e.acquire(uid: 1, connection: UUID(), batteryThreshold: 20)
        b.value = 0; XCTAssertThrowsError(try e.tick()); XCTAssertNil(e.activeLease); XCTAssertEqual(b.writes, [true])
    }
    func testSensorFailureRetainsBatteryCauseForTimerRenewalAndPolicyUpdate() throws {
        for operation in ["timer", "renew", "update"] {
            let backend = Backend(), journal = Journal()
            let engine = PowerLeaseEngine(backend: backend, journal: journal, now: { 0 })
            let token = try engine.acquire(uid: 501, connection: UUID(), batteryThreshold: 20)
            backend.batteryCheck = { threshold in
                if operation == "update" && threshold == 20 { return true }
                throw PowerError.unsafeBattery
            }
            if operation == "timer" {
                XCTAssertThrowsError(try engine.tick()) { XCTAssertEqual($0 as? PowerError, .unsafeBattery) }
            } else {
                XCTAssertThrowsError(try engine.renew(token, batteryThreshold: operation == "update" ? 25 : nil)) {
                    XCTAssertEqual($0 as? PowerError, .unsafeBattery, operation)
                }
            }
            backend.batteryCheck = nil // AC returns before the next client call.
            XCTAssertEqual(backend.writes, [true, false])
            XCTAssertNil(journal.record)
            XCTAssertNil(engine.status(uid: 501).ownershipReset)
            XCTAssertFalse(engine.restorationBlocked)
            XCTAssertThrowsError(try engine.renew(token)) { XCTAssertEqual($0 as? PowerError, .unsafeBattery, operation) }
            XCTAssertThrowsError(try engine.release(token)) { XCTAssertEqual($0 as? PowerError, .unsafeBattery, operation) }
            let next = try engine.acquire(uid: 501, connection: UUID(), batteryThreshold: 20)
            try engine.release(next)
        }
    }

    func testSourceFailuresCannotAcquireOrRenewProtectedHelperLease() throws {
        #if os(macOS)
        let internalBattery = [kIOPSTypeKey: kIOPSInternalBatteryType]
        func source(_ state: String, _ charge: Int) -> [String: Any] {
            [kIOPSTypeKey: kIOPSInternalBatteryType, kIOPSPowerSourceStateKey: state,
             kIOPSCurrentCapacityKey: charge, kIOPSMaxCapacityKey: 100]
        }
        let desktop = MacPowerSource(descriptions: [], provider: kIOPMACPowerKey)
        var malformed = source(kIOPSBatteryPowerValue, 1)
        malformed[kIOPSMaxCapacityKey] = true
        let cases: [([[String: Any]?], String?)] = [
            ([], nil), ([], kIOPMBatteryPowerKey), ([nil], kIOPMACPowerKey), ([[:]], kIOPMACPowerKey),
            ([internalBattery], nil), ([source(kIOPSOffLineValue, 80)], kIOPMACPowerKey),
            ([source("Unrecognized", 80)], nil), ([source(kIOPSBatteryPowerValue, 101)], nil),
            ([malformed], kIOPMBatteryPowerKey), ([source(kIOPSACPowerValue, 80)], kIOPMBatteryPowerKey),
            ([source(kIOPSBatteryPowerValue, 80)], kIOPMACPowerKey),
            ([source(kIOPSBatteryPowerValue, 19)], kIOPMBatteryPowerKey),
        ]
        for (descriptions, provider) in cases {
            let reading = MacPowerSource(descriptions: descriptions, provider: provider)
            let backend = Backend(), journal = Journal()
            let engine = PowerLeaseEngine(backend: backend, journal: journal, now: { 0 })
            backend.batteryCheck = { try reading.isSafe(threshold: $0) }
            XCTAssertThrowsError(try engine.acquire(uid: 501, connection: UUID(), batteryThreshold: 20)) {
                XCTAssertEqual($0 as? PowerError, .unsafeBattery)
            }
            XCTAssertTrue(backend.writes.isEmpty)
            XCTAssertNil(journal.record)
            backend.batteryCheck = { try desktop.isSafe(threshold: $0) }
            let token = try engine.acquire(uid: 501, connection: UUID(), batteryThreshold: 20)
            backend.batteryCheck = { try reading.isSafe(threshold: $0) }
            XCTAssertThrowsError(try engine.renew(token)) { XCTAssertEqual($0 as? PowerError, .unsafeBattery) }
            XCTAssertNil(engine.activeLease)
            XCTAssertNil(engine.status(uid: 501).ownershipReset)
            XCTAssertEqual(backend.writes, [true, false])
            let optedOut = try engine.acquire(uid: 501, connection: UUID(), batteryThreshold: 0)
            try engine.renew(optedOut)
            try engine.release(optedOut)
        }
        for reading in [desktop, MacPowerSource(descriptions: [[kIOPSTypeKey: kIOPSUPSType]], provider: kIOPMUPSPowerKey),
                        MacPowerSource(descriptions: [source(kIOPSACPowerValue, 1)], provider: kIOPMACPowerKey),
                        MacPowerSource(descriptions: [source(kIOPSBatteryPowerValue, 20)], provider: kIOPMBatteryPowerKey)] {
            XCTAssertTrue(try reading.isSafe(threshold: 20))
        }
        #endif
    }

    func testTimerRevocationPreservesCauseOnlyForTheExactLease() throws {
        for reset in [true, false] {
            let backend = Backend(), journal = Journal()
            let engine = PowerLeaseEngine(backend: backend, journal: journal, now: { 0 })
            let token = try engine.acquire(uid: 501, connection: UUID(), batteryThreshold: 20)
            backend.safe = false
            if reset {
                backend.value = 0
                XCTAssertThrowsError(try engine.tick()) { XCTAssertEqual($0 as? PowerError, .externalChange) }
            } else {
                try engine.tick()
            }
            // The helper timer can revoke a lease long before the controller
            // renews it. By then power may already be safe again.
            backend.safe = true
            let cause: PowerError = reset ? .externalChange : .unsafeBattery
            XCTAssertNil(engine.activeLease)
            XCTAssertFalse(engine.restorationBlocked)
            XCTAssertThrowsError(try engine.renew(token)) { XCTAssertEqual($0 as? PowerError, cause) }
            XCTAssertThrowsError(try engine.release(token)) { XCTAssertEqual($0 as? PowerError, cause) }
            for other in [LeaseIdentity(uid: 502, connection: token.connection, generation: token.generation),
                          LeaseIdentity(uid: token.uid, connection: UUID(), generation: token.generation),
                          LeaseIdentity(uid: token.uid, connection: token.connection)] {
                XCTAssertThrowsError(try engine.renew(other)) { XCTAssertEqual($0 as? PowerError, .staleLease) }
            }
            let replacement = try engine.acquire(uid: 502, connection: UUID(), batteryThreshold: 20)
            XCTAssertThrowsError(try engine.release(token)) { XCTAssertEqual($0 as? PowerError, cause) }
            XCTAssertEqual(engine.activeLease, replacement)
            // Two users can each have a connected client. Even if a second
            // revocation wins the race, the first must get its own reason.
            if reset { backend.safe = false } else { backend.value = 0 }
            _ = try? engine.tick()
            XCTAssertThrowsError(try engine.release(replacement)) {
                XCTAssertEqual($0 as? PowerError, reset ? .unsafeBattery : .externalChange)
            }
            XCTAssertThrowsError(try engine.renew(token)) { XCTAssertEqual($0 as? PowerError, cause) }
            try engine.disconnected(token.connection)
            XCTAssertThrowsError(try engine.renew(token)) { XCTAssertEqual($0 as? PowerError, .staleLease) }
        }
    }
    func testReleaseDetectsExternalResetBeforeNextTimerTick() throws {
        let backend = Backend(), journal = Journal()
        let engine = PowerLeaseEngine(backend: backend, journal: journal, now: { 0 })
        let token = try engine.acquire(uid: 501, connection: UUID(), batteryThreshold: 20)
        backend.value = 0
        XCTAssertThrowsError(try engine.release(token)) { XCTAssertEqual($0 as? PowerError, .externalChange) }
        XCTAssertEqual(backend.writes, [true])
        XCTAssertNil(engine.activeLease)
        XCTAssertFalse(engine.restorationBlocked)
        XCTAssertNil(journal.record)
    }
    func testTimerResetSurvivesDisconnectOtherUsersAndHelperRecovery() throws {
        let backend = Backend(), journal = Journal()
        let engine = PowerLeaseEngine(backend: backend, journal: journal, now: { 0 })
        let original = try engine.acquire(uid: 501, connection: UUID(), batteryThreshold: 20)
        backend.value = 0
        XCTAssertThrowsError(try engine.tick()) { XCTAssertEqual($0 as? PowerError, .externalChange) }
        XCTAssertNil(journal.record)
        // Disconnect occurs before the first renewal. Exact queries now expire.
        try engine.disconnected(original.connection)
        XCTAssertThrowsError(try engine.renew(original)) { XCTAssertEqual($0 as? PowerError, .staleLease) }
        let reset = try XCTUnwrap(engine.status(uid: 501).ownershipReset)
        XCTAssertNotEqual(reset, original.generation)
        XCTAssertNil(engine.status(uid: 501).lease)

        let other = try engine.acquire(uid: 502, connection: UUID(), batteryThreshold: 20)
        XCTAssertNil(engine.status(uid: other.uid).ownershipReset)
        XCTAssertNil(engine.status(uid: other.uid).lease)
        XCTAssertEqual(engine.status(uid: 501).ownershipReset, reset)
        try engine.release(other)

        let replacement = PowerLeaseEngine(backend: backend, journal: journal, now: { 0 })
        try replacement.recover()
        XCTAssertEqual(replacement.status(uid: 501).ownershipReset, reset)
        XCTAssertThrowsError(try replacement.acquire(uid: 502, connection: UUID(), batteryThreshold: 20, acknowledgingReset: reset)) {
            XCTAssertEqual($0 as? PowerError, .ownershipResetRequired)
        }
        XCTAssertThrowsError(try replacement.acquire(uid: 501, connection: UUID(), batteryThreshold: 20)) {
            XCTAssertEqual($0 as? PowerError, .ownershipResetRequired)
        }
        XCTAssertNil(replacement.activeLease)
        let rearmed = try replacement.acquire(uid: 501, connection: UUID(), batteryThreshold: 20, acknowledgingReset: reset)
        XCTAssertEqual(replacement.activeLease, rearmed)
        XCTAssertNil(replacement.status(uid: 501).ownershipReset)
    }

    func testAcquireCanRetireAnotherUsersExternalResetWithoutBlocking() throws {
        let backend = Backend(), journal = Journal()
        let engine = PowerLeaseEngine(backend: backend, journal: journal, now: { 0 })
        let first = try engine.acquire(uid: 501, connection: UUID(), batteryThreshold: 20)
        backend.value = 0
        let second = try engine.acquire(uid: 502, connection: UUID(), batteryThreshold: 20)
        XCTAssertEqual(engine.activeLease, second)
        XCTAssertThrowsError(try engine.release(first)) { XCTAssertEqual($0 as? PowerError, .externalChange) }
        XCTAssertNotNil(engine.status(uid: 501).ownershipReset)
        XCTAssertNil(engine.status(uid: 502).ownershipReset)
    }

    func testStaleOrRejectedAcknowledgementCannotConsumeCurrentReset() throws {
        let backend = Backend(), journal = Journal()
        let engine = PowerLeaseEngine(backend: backend, journal: journal, now: { 0 })
        _ = try engine.acquire(uid: 501, connection: UUID(), batteryThreshold: 20)
        backend.value = 0
        XCTAssertThrowsError(try engine.tick())
        let firstReset = try XCTUnwrap(engine.status(uid: 501).ownershipReset)
        _ = try engine.acquire(uid: 501, connection: UUID(), batteryThreshold: 20, acknowledgingReset: firstReset)
        backend.value = 0
        XCTAssertThrowsError(try engine.tick())
        let newerReset = try XCTUnwrap(engine.status(uid: 501).ownershipReset)
        XCTAssertNotEqual(newerReset, firstReset)

        XCTAssertThrowsError(try engine.acquire(uid: 501, connection: UUID(), batteryThreshold: 20, acknowledgingReset: firstReset)) {
            XCTAssertEqual($0 as? PowerError, .ownershipResetRequired)
        }
        backend.safe = false
        XCTAssertThrowsError(try engine.acquire(uid: 501, connection: UUID(), batteryThreshold: 20, acknowledgingReset: newerReset)) {
            XCTAssertEqual($0 as? PowerError, .unsafeBattery)
        }
        XCTAssertEqual(engine.status(uid: 501).ownershipReset, newerReset)
        XCTAssertEqual(backend.writes, [true, true])
        backend.safe = true
        _ = try engine.acquire(uid: 501, connection: UUID(), batteryThreshold: 20, acknowledgingReset: newerReset)
        XCTAssertNil(engine.status(uid: 501).ownershipReset)
    }

    func testRecoveryRecordsVerifiedExternalResetAndDoesNotUndoLaterExternalHold() throws {
        let backend = Backend(), journal = Journal()
        let engine = PowerLeaseEngine(backend: backend, journal: journal, now: { 0 })
        let original = try engine.acquire(uid: 501, connection: UUID(), batteryThreshold: 20)
        backend.value = 0

        let recovering = PowerLeaseEngine(backend: backend, journal: journal, now: { 0 })
        journal.failClear = true
        XCTAssertThrowsError(try recovering.recover())
        let reset = try XCTUnwrap(recovering.status(uid: 501).ownershipReset)
        XCTAssertNotEqual(reset, original.generation)
        XCTAssertNil(recovering.status(uid: 502).ownershipReset)

        backend.value = 1 // A different utility now owns disablesleep.
        journal.failClear = false
        // An unreadable observation must not be mistaken for an absent one.
        journal.failResetRead = true
        let uncertain = PowerLeaseEngine(backend: backend, journal: journal, now: { 0 })
        XCTAssertThrowsError(try uncertain.recover())
        // A terminal checkpoint permits a storage retry even while the UID slot is unreadable.
        _ = try? uncertain.tick()
        XCTAssertTrue(uncertain.restorationBlocked)
        XCTAssertEqual(backend.writes, [true])
        XCTAssertNotNil(journal.record)
        journal.failResetRead = false
        let replacement = PowerLeaseEngine(backend: backend, journal: journal, now: { 0 })
        try replacement.recover()
        XCTAssertEqual(replacement.status(uid: 501).ownershipReset, reset)
        XCTAssertEqual(backend.value, 1)
        XCTAssertEqual(backend.writes, [true])
        XCTAssertFalse(replacement.restorationBlocked)
        XCTAssertNil(journal.record)
    }

    func testRecoveryAfterInterruptedBatteryRestorationDoesNotRecordExternalReset() throws {
        let backend = Backend(), journal = Journal()
        let engine = PowerLeaseEngine(backend: backend, journal: journal, now: { 0 })
        _ = try engine.acquire(uid: 501, connection: UUID(), batteryThreshold: 20)
        backend.safe = false
        journal.failClear = true
        XCTAssertThrowsError(try engine.tick())
        XCTAssertEqual(backend.value, 0)

        journal.failClear = false
        let replacement = PowerLeaseEngine(backend: backend, journal: journal, now: { 0 })
        try replacement.recover()
        XCTAssertNil(replacement.status(uid: 501).ownershipReset)
        backend.safe = true
        _ = try replacement.acquire(uid: 501, connection: UUID(), batteryThreshold: 20)
        XCTAssertEqual(backend.writes, [true, false, true])
    }

    func testVerifiedBatteryRestorationCleanupCannotReleaseALaterHold() throws {
        let backend = Backend(), journal = Journal()
        let engine = PowerLeaseEngine(backend: backend, journal: journal, now: { 0 })
        let retired = try engine.acquire(uid: 501, connection: UUID(), batteryThreshold: 20)
        backend.safe = false
        journal.failClear = true
        XCTAssertThrowsError(try engine.tick())
        XCTAssertEqual(backend.value, 0)
        XCTAssertTrue(engine.restorationBlocked)
        XCTAssertNil(engine.activeLease)

        backend.value = 1 // Another utility acquired after verified restoration.
        backend.safe = true
        XCTAssertThrowsError(try engine.tick())
        XCTAssertEqual(backend.writes, [true, false])
        XCTAssertTrue(engine.status(uid: 501).restorationBlocked)
        journal.failClear = false
        XCTAssertThrowsError(try engine.acquire(uid: 502, connection: UUID(), batteryThreshold: 20)) {
            XCTAssertEqual($0 as? PowerError, .preexistingHold)
        }
        XCTAssertEqual(backend.value, 1)
        XCTAssertEqual(backend.writes, [true, false])
        XCTAssertFalse(engine.restorationBlocked)
        XCTAssertNil(journal.record)
        XCTAssertNil(engine.status(uid: 501).ownershipReset)
        XCTAssertThrowsError(try engine.renew(retired)) { XCTAssertEqual($0 as? PowerError, .unsafeBattery) }
    }

    func testResetDuringAcquireVerificationCannotReleaseALaterHold() throws {
        for interrupted in [false, true] {
            let backend = Backend(), journal = Journal()
            let engine = PowerLeaseEngine(backend: backend, journal: journal, now: { 0 })
            // No hold on entry. The post-write read sees a reset to zero.
            // From the next read onward another utility owns the one.
            backend.scriptedReads = [0, 0]
            journal.failClear = interrupted
            XCTAssertThrowsError(try engine.acquire(uid: 501, connection: UUID(), batteryThreshold: 20)) {
                XCTAssertEqual($0 as? PowerError, interrupted ? .restoreFailed : .externalChange)
            }
            XCTAssertNil(engine.activeLease)
            XCTAssertEqual(backend.writes, [true])
            journal.failClear = false
            let next = PowerLeaseEngine(backend: backend, journal: journal, now: { 0 })
            try next.recover()
            XCTAssertEqual(backend.value, 1)
            XCTAssertEqual(backend.writes, [true])
            XCTAssertNil(journal.record)
            let reset = try XCTUnwrap(next.status(uid: 501).ownershipReset)
            backend.value = 0
            XCTAssertThrowsError(try next.acquire(uid: 501, connection: UUID(), batteryThreshold: 20)) {
                XCTAssertEqual($0 as? PowerError, .ownershipResetRequired)
            }
            _ = try next.acquire(uid: 501, connection: UUID(), batteryThreshold: 20, acknowledgingReset: reset)
            XCTAssertNil(next.status(uid: 501).ownershipReset)
        }
    }

    func testRestorationCheckpointFailureRetriesOnlyJournalWork() throws {
        let backend = Backend(), journal = Journal()
        let engine = PowerLeaseEngine(backend: backend, journal: journal, now: { 0 })
        let token = try engine.acquire(uid: 501, connection: UUID(), batteryThreshold: 20)
        journal.failSave = true
        journal.failClear = true
        XCTAssertThrowsError(try engine.release(token))
        XCTAssertEqual(backend.value, 0)
        XCTAssertTrue(engine.restorationBlocked)

        // Storage becomes writable before removal is possible. Even an
        // unavailable power read must not cause another restore attempt.
        backend.value = 1
        backend.failRead = true
        XCTAssertThrowsError(try engine.recover())
        XCTAssertEqual(backend.writes, [true, false])
        journal.failSave = false
        XCTAssertThrowsError(try engine.tick())
        XCTAssertEqual(backend.writes, [true, false])
        journal.failClear = false
        let replacement = PowerLeaseEngine(backend: backend, journal: journal, now: { 0 })
        try replacement.recover()
        XCTAssertEqual(backend.value, 1)
        XCTAssertEqual(backend.writes, [true, false])
        XCTAssertNil(replacement.status(uid: 501).ownershipReset)
        XCTAssertNil(journal.record)
    }

    func testInitialJournalFailureBeforePublicationLeavesEarlierResetIntact() throws {
        let backend = Backend(), journal = Journal()
        let engine = PowerLeaseEngine(backend: backend, journal: journal, now: { 0 })
        let previous = UUID()
        try journal.saveOwnershipReset(previous, uid: 501)
        journal.faultOnSave = { _ in .before }
        journal.failClear = true

        XCTAssertThrowsError(try engine.acquire(uid: 501, connection: UUID(), batteryThreshold: 20,
                                               acknowledgingReset: previous))
        XCTAssertFalse(engine.status(uid: 501).restorationBlocked)
        XCTAssertEqual(engine.status(uid: 501).ownershipReset, previous)
        XCTAssertNil(journal.record)
        XCTAssertEqual(journal.clearAttempts, 0)
        XCTAssertTrue(backend.writes.isEmpty)
    }

    func testPublishedUnattemptedAcquireCannotReleaseLaterHoldAfterReplacement() throws {
        let backend = Backend(), journal = Journal()
        let engine = PowerLeaseEngine(backend: backend, journal: journal, now: { 0 })
        let previous = UUID(), otherUser = UUID()
        try journal.saveOwnershipReset(previous, uid: 501)
        try journal.saveOwnershipReset(otherUser, uid: 502)
        journal.faultOnSave = { $0.phase == "pending" ? .after : nil }
        journal.failClear = true

        XCTAssertThrowsError(try engine.acquire(uid: 501, connection: UUID(), batteryThreshold: 20,
                                               acknowledgingReset: previous))
        XCTAssertNil(engine.activeLease)
        XCTAssertTrue(engine.status(uid: 501).restorationBlocked)
        XCTAssertTrue(backend.writes.isEmpty)

        backend.value = 1 // Another utility acquired after our aborted save.
        let reads = backend.reads
        journal.failClear = false
        let replacement = PowerLeaseEngine(backend: backend, journal: journal, now: { 0 })
        try replacement.recover()
        XCTAssertEqual(backend.value, 1)
        XCTAssertEqual(backend.reads, reads)
        XCTAssertTrue(backend.writes.isEmpty)
        XCTAssertNil(journal.record)
        XCTAssertFalse(replacement.status(uid: 501).restorationBlocked)
        XCTAssertEqual(replacement.status(uid: 501).ownershipReset, previous)
        XCTAssertEqual(replacement.status(uid: 502).ownershipReset, otherUser)
    }

    func testUnattemptedAcquireStaysBlockedThroughReadWriteAndUnlinkFailures() throws {
        let backend = Backend(), journal = Journal()
        let engine = PowerLeaseEngine(backend: backend, journal: journal, now: { 0 })
        journal.faultOnSave = { $0.phase == "pending" ? .after : .before }
        journal.clearFault = .before
        XCTAssertThrowsError(try engine.acquire(uid: 501, connection: UUID(), batteryThreshold: 20))
        let generation = try XCTUnwrap(journal.record?.generation)
        XCTAssertTrue(engine.status(uid: 501).restorationBlocked)

        backend.value = 1
        let reads = backend.reads
        journal.failLoad = true
        XCTAssertThrowsError(try engine.tick())
        journal.failLoad = false
        XCTAssertThrowsError(try engine.recover())
        XCTAssertEqual(journal.record?.generation, generation)

        journal.faultOnSave = nil
        journal.clearFault = .after
        XCTAssertThrowsError(try engine.tick())
        XCTAssertNil(journal.record) // Unlink is visible, but its sync failed.
        XCTAssertThrowsError(try engine.tick())
        XCTAssertTrue(engine.status(uid: 501).restorationBlocked)
        journal.clearFault = nil
        try engine.tick()
        XCTAssertFalse(engine.status(uid: 501).restorationBlocked)
        XCTAssertEqual(backend.reads, reads)
        XCTAssertTrue(backend.writes.isEmpty)
        XCTAssertEqual(backend.value, 1)
    }

    func testUnattemptedAcquireWillNotReconcileAnUnrelatedGeneration() throws {
        let backend = Backend(), journal = Journal()
        let engine = PowerLeaseEngine(backend: backend, journal: journal, now: { 0 })
        let unrelated = PowerJournal(generation: UUID(), phase: "active")
        journal.faultOnSave = { [unowned journal] _ in
            journal.record = unrelated // A mismatch discovered after the failed save.
            return .before
        }
        XCTAssertThrowsError(try engine.acquire(uid: 501, connection: UUID(), batteryThreshold: 20))
        backend.value = 1
        let reads = backend.reads
        journal.faultOnSave = nil
        XCTAssertThrowsError(try engine.recover())
        XCTAssertThrowsError(try engine.tick())
        XCTAssertTrue(engine.status(uid: 501).restorationBlocked)
        XCTAssertEqual(journal.record, unrelated)
        XCTAssertEqual(journal.clearAttempts, 0)
        XCTAssertEqual(backend.reads, reads)
        XCTAssertTrue(backend.writes.isEmpty)
        XCTAssertEqual(backend.value, 1)
    }

    func testFailedAcquiresThatAttemptedPowerStillRestoreAndPreserveEarlierReset() throws {
        let failures: [(power: Bool, activeSave: PublicationFault?, resetClear: Bool)] = [
            (true, nil, false), (false, .before, false), (false, .after, false), (false, nil, true),
        ]
        for failure in failures {
            let backend = Backend(), journal = Journal()
            let engine = PowerLeaseEngine(backend: backend, journal: journal, now: { 0 })
            let previous = UUID()
            try journal.saveOwnershipReset(previous, uid: 501)
            backend.failAfterSettingHold = failure.power
            journal.faultOnSave = { $0.phase == "active" ? failure.activeSave : nil }
            journal.failResetClear = failure.resetClear

            XCTAssertThrowsError(try engine.acquire(uid: 501, connection: UUID(), batteryThreshold: 20,
                                                   acknowledgingReset: previous))
            XCTAssertEqual(backend.writes, [true, false])
            XCTAssertEqual(backend.value, 0)
            XCTAssertNil(engine.activeLease)
            XCTAssertNil(journal.record)
            XCTAssertEqual(engine.status(uid: 501).ownershipReset, previous)
        }
    }

    func testResetSlotPublicationFailuresDuringVerificationAndStartupSurviveReplacement() throws {
        for startup in [false, true] {
            for fault in PublicationFault.allCases {
                let scenario = "\(startup ? "startup" : "verification"), \(fault) publication"
                let backend = Backend(), journal = Journal()
                let first = PowerLeaseEngine(backend: backend, journal: journal, now: { 0 })
                let observing: PowerLeaseEngine
                if startup {
                    _ = try first.acquire(uid: 501, connection: UUID(), batteryThreshold: 20)
                    backend.value = 0
                    observing = PowerLeaseEngine(backend: backend, journal: journal, now: { 0 })
                } else {
                    backend.scriptedReads = [0, 0]
                    observing = first
                }
                let otherUser = UUID()
                try journal.saveOwnershipReset(otherUser, uid: 502)
                journal.resetSaveFault = fault
                if fault == .after {
                    journal.faultOnSave = { $0.phase == "resetPending" ? .after : nil }
                }
                if startup {
                    XCTAssertThrowsError(try observing.recover())
                } else {
                    XCTAssertThrowsError(try observing.acquire(uid: 501, connection: UUID(), batteryThreshold: 20))
                }
                let reset = try XCTUnwrap(journal.lastResetSave)
                XCTAssertTrue(observing.status(uid: 501).restorationBlocked)
                XCTAssertNotNil(journal.record)

                backend.value = 1
                let reads = backend.reads
                XCTAssertThrowsError(try observing.recover())
                let replacement = PowerLeaseEngine(backend: backend, journal: journal, now: { 0 })
                XCTAssertThrowsError(try replacement.recover(), scenario)
                XCTAssertTrue(replacement.status(uid: 501).restorationBlocked, scenario)
                XCTAssertThrowsError(try replacement.acquire(uid: 502, connection: UUID(), batteryThreshold: 20,
                                                             acknowledgingReset: otherUser))

                journal.resetSaveFault = nil
                try replacement.recover()
                XCTAssertEqual(backend.reads, reads, scenario)
                XCTAssertEqual(backend.writes, [true], scenario)
                XCTAssertEqual(backend.value, 1)
                XCTAssertFalse(replacement.status(uid: 501).restorationBlocked)
                XCTAssertEqual(replacement.status(uid: 501).ownershipReset, reset)
                XCTAssertEqual(replacement.status(uid: 502).ownershipReset, otherUser)
                XCTAssertNil(journal.record)

                backend.value = 0
                XCTAssertThrowsError(try replacement.acquire(uid: 501, connection: UUID(), batteryThreshold: 20)) {
                    XCTAssertEqual($0 as? PowerError, .ownershipResetRequired)
                }
                _ = try replacement.acquire(uid: 501, connection: UUID(), batteryThreshold: 20, acknowledgingReset: reset)
                XCTAssertNil(replacement.status(uid: 501).ownershipReset)
                XCTAssertEqual(replacement.status(uid: 502).ownershipReset, otherUser)
            }
        }
    }

    func testResetRetriesAfterBothWitnessesFailWithoutPowerOrPrematureClear() throws {
        for release in [false, true] {
            let backend = Backend(), journal = Journal()
            let engine = PowerLeaseEngine(backend: backend, journal: journal, now: { 0 })
            let lease = try engine.acquire(uid: 501, connection: UUID(), batteryThreshold: 20)
            backend.value = 0
            journal.failSave = true
            journal.resetSaveFault = .before
            if release {
                XCTAssertThrowsError(try engine.release(lease))
            } else {
                XCTAssertThrowsError(try engine.tick())
            }
            let reset = try XCTUnwrap(journal.lastResetSave)
            XCTAssertEqual(journal.record?.generation, lease.generation)
            XCTAssertEqual(journal.clearAttempts, 0)
            XCTAssertNil(engine.activeLease)
            XCTAssertTrue(engine.status(uid: 501).restorationBlocked)
            XCTAssertThrowsError(try engine.renew(lease)) { XCTAssertEqual($0 as? PowerError, .externalChange) }

            backend.value = 1
            let reads = backend.reads
            XCTAssertThrowsError(try engine.recover())
            journal.failSave = false // Only the lease checkpoint can be written.
            XCTAssertThrowsError(try engine.tick())
            XCTAssertEqual(journal.clearAttempts, 0)
            let replacement = PowerLeaseEngine(backend: backend, journal: journal, now: { 0 })
            XCTAssertThrowsError(try replacement.recover())
            XCTAssertTrue(replacement.status(uid: 501).restorationBlocked)

            journal.resetSaveFault = nil
            journal.failClear = true
            XCTAssertThrowsError(try replacement.recover())
            XCTAssertEqual(replacement.status(uid: 501).ownershipReset, reset)
            XCTAssertTrue(replacement.status(uid: 501).restorationBlocked)
            journal.failClear = false
            try replacement.recover()
            XCTAssertFalse(replacement.status(uid: 501).restorationBlocked)
            XCTAssertEqual(replacement.status(uid: 501).ownershipReset, reset)
            XCTAssertNil(journal.record)
            XCTAssertEqual(backend.reads, reads)
            XCTAssertEqual(backend.writes, [true])
            XCTAssertEqual(backend.value, 1)
        }
    }

    func testResetSlotIsAttemptedWhenLeaseCheckpointCannotBePublished() throws {
        let backend = Backend(), journal = Journal()
        let engine = PowerLeaseEngine(backend: backend, journal: journal, now: { 0 })
        _ = try engine.acquire(uid: 501, connection: UUID(), batteryThreshold: 20)
        backend.value = 0
        journal.failSave = true
        journal.failClear = true
        XCTAssertThrowsError(try engine.tick())
        let reset = try XCTUnwrap(engine.status(uid: 501).ownershipReset)

        backend.value = 1
        journal.failClear = false
        let replacement = PowerLeaseEngine(backend: backend, journal: journal, now: { 0 })
        try replacement.recover()
        XCTAssertEqual(replacement.status(uid: 501).ownershipReset, reset)
        XCTAssertNil(journal.record)
        XCTAssertEqual(backend.writes, [true])
        XCTAssertEqual(backend.value, 1)
    }

    func testResetCheckpointWithoutAnOwnerCannotAuthorizeRecovery() {
        let backend = Backend(), journal = Journal()
        backend.value = 1
        journal.record = PowerJournal(generation: UUID(), phase: "resetPending")
        let engine = PowerLeaseEngine(backend: backend, journal: journal, now: { 0 })
        XCTAssertThrowsError(try engine.recover()) { XCTAssertEqual($0 as? PowerError, .invalidJournal) }
        XCTAssertTrue(engine.status(uid: 501).restorationBlocked)
        XCTAssertNotNil(journal.record)
        XCTAssertEqual(backend.reads, 0)
        XCTAssertTrue(backend.writes.isEmpty)
    }

    func testPowerStatusRemainsCompatibleWithoutResetField() throws {
        struct LegacyReply: Decodable {
            let active: Bool
            let restorationBlocked: Bool
            let lease: String?
        }
        let legacy = Data(#"{"active":false,"restorationBlocked":false}"#.utf8)
        let decoder = JSONDecoder()
        XCTAssertNil(try decoder.decode(PowerReply.self, from: legacy).ownershipReset)

        let reset = UUID()
        let status = PowerReply(active: false, restorationBlocked: false, ownershipReset: reset)
        let bytes = try JSONEncoder().encode(status)
        XCTAssertEqual(try decoder.decode(PowerReply.self, from: bytes).ownershipReset, reset)
        let oldView = try decoder.decode(LegacyReply.self, from: bytes)
        XCTAssertFalse(oldView.active)
        XCTAssertFalse(oldView.restorationBlocked)
        XCTAssertNil(oldView.lease)
    }

    func testServiceReplacementBetweenStatusAndAcquireCannotMutatePower() throws {
        let b = Backend(), j = Journal(), current = PowerServiceBuild.current
        let engine = PowerLeaseEngine(backend: b, journal: j, now: { 0 })
        let status = engine.status(uid: 501).serviceStatus(registrationBuild: current)
        let reply = try JSONDecoder().decode(PowerReply.self, from: JSONEncoder().encode(status))
        XCTAssertTrue(reply.isCurrentHelper)
        func request(_ caller: String, _ loaded: String?, _ observation: String?) throws -> LeaseIdentity {
            let id = try PowerServiceBuild.authorize(expectedBuild: caller, registrationBuild: loaded, observation: observation)
            return try engine.acquire(uid: 501, connection: UUID(), batteryThreshold: 20, acknowledgingReset: id)
        }
        for (caller, loaded) in [(current, nil), ("old", current), (current, "old"), ("old", "old")] {
            XCTAssertThrowsError(try request(caller, loaded, nil)) {
                XCTAssertEqual($0 as? PowerError, .incompatibleService)
            }
        }
        XCTAssertThrowsError(try request(current, current, "not a UUID"))
        XCTAssertNil(engine.activeLease)
        XCTAssertNil(j.record)
        XCTAssertEqual(b.value, 0)
        let token = try request(current, current, nil)
        XCTAssertEqual(b.value, 1)
        try engine.release(token)
        let reset = UUID()
        try j.saveOwnershipReset(reset, uid: 501)
        XCTAssertThrowsError(try request(current, "old", reset.uuidString))
        XCTAssertEqual(try j.loadOwnershipReset(uid: 501), reset)
        let acknowledged = try request(current, current, reset.uuidString)
        try engine.release(acknowledged)
    }

    func testBatteryAndRestoreFailureBlockFutureAcquisition() throws {
        let b = Backend(), j = Journal(); let e = PowerLeaseEngine(backend: b, journal: j, now: {0})
        _ = try e.acquire(uid: 1, connection: UUID(), batteryThreshold: 20); b.safe = false; b.failWrite = true
        XCTAssertThrowsError(try e.tick()); XCTAssertTrue(e.restorationBlocked); XCTAssertNotNil(j.record)
        XCTAssertThrowsError(try e.acquire(uid: 2, connection: UUID(), batteryThreshold: 20))
    }
    func testCleanInactiveStatusCannotExplainAStaleLease() throws {
        for cause in ["observation", "expiration", "replacement", "reset"] {
            let backend = Backend(), journal = Journal()
            var time = 0.0
            var engine = PowerLeaseEngine(backend: backend, journal: journal, now: { time })
            let token = try engine.acquire(uid: 1, connection: UUID(), batteryThreshold: 20)
            switch cause {
            case "observation":
                backend.failNextRead = true
                XCTAssertThrowsError(try engine.tick())
            case "expiration":
                time = 31
                try engine.tick()
            default:
                if cause == "reset" { backend.value = 0 }
                engine = PowerLeaseEngine(backend: backend, journal: journal, now: { time })
                try engine.recover()
            }
            let reply = engine.status(uid: 1)
            XCTAssertFalse(reply.active)
            XCTAssertFalse(reply.restorationBlocked)
            XCTAssertEqual(reply.ownershipReset != nil, cause == "reset")
            XCTAssertThrowsError(try engine.renew(token)) { XCTAssertEqual($0 as? PowerError, .staleLease) }
            XCTAssertEqual(backend.writes, cause == "reset" ? [true] : [true, false])
            XCTAssertNil(journal.record)
        }
    }
    func testExpiredLeaseRestoresDespiteFailedObservationsAndRetriesCleanup() throws {
        let b = Backend(), j = Journal(); var time = 0.0
        let e = PowerLeaseEngine(backend: b, journal: j, now: { time })
        let token = try e.acquire(uid: 1, connection: UUID(), batteryThreshold: 20)
        time = 31; b.failRead = true; b.failBattery = true
        XCTAssertThrowsError(try e.tick())
        XCTAssertEqual(b.value, 0); XCTAssertNil(e.activeLease)
        XCTAssertTrue(e.restorationBlocked); XCTAssertNotNil(j.record)
        b.failRead = false
        try e.tick()
        XCTAssertFalse(e.restorationBlocked); XCTAssertNil(j.record)
        XCTAssertThrowsError(try e.renew(token))
        XCTAssertEqual(b.writes, [true, false])
    }
    func testSensorFailureReleasesBeforeDeadlineAndFailedWriteRetries() throws {
        let b = Backend(), j = Journal()
        let e = PowerLeaseEngine(backend: b, journal: j, now: { 0 })
        _ = try e.acquire(uid: 1, connection: UUID(), batteryThreshold: 20)
        b.failBattery = true; b.failWrite = true
        XCTAssertThrowsError(try e.tick()); XCTAssertNil(e.activeLease)
        XCTAssertTrue(e.restorationBlocked); XCTAssertEqual(b.value, 1)
        b.failWrite = false
        try e.tick()
        XCTAssertEqual(b.value, 0); XCTAssertNil(j.record)
        XCTAssertFalse(e.restorationBlocked)
    }

}
