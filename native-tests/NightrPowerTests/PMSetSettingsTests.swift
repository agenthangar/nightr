import Foundation
import XCTest
@testable import NightrPowerProtocol

private let liveReport = """
Currently in use:
 standby              1
 hibernatefile        /var/vm/sleepimage
 sleep                1 (sleep prevented by example-agent)
 displaysleep         10 (display sleep prevented by example-agent) (Graphics dim captured)
 disksleep            10
 Sleep On Power Button 1
""" + "\n"

private func reportWithSleepDisabled(_ value: Int) -> String {
    "System-wide power settings:\n SleepDisabled\t\t\(value)\n" + liveReport
}

private func reportWithAnnotations(
    sleep: String = "", display: String = "", sleepDisabled: Int? = nil
) -> String {
    let system = sleepDisabled.map { "System-wide power settings:\n SleepDisabled\t\t\($0)\n" } ?? ""
    return system + """
Currently in use:
 standby              1
 hibernatefile        /var/vm/sleepimage
 sleep                1\(sleep)
 displaysleep         10\(display)
 disksleep            10
 Sleep On Power Button 1
""" + "\n"
}

private func cappedAnnotation(
    prefix: String, byteCount: Int, holders: [String] = ["caffeinate"], finalDelimiter: String = ""
) -> String {
    let body = holders.joined(separator: ", ")
    let fixedBytes = prefix.utf8.count + body.utf8.count + finalDelimiter.utf8.count
    precondition(fixedBytes <= byteCount)
    let padding = String(repeating: "x", count: byteCount - fixedBytes)
    let annotation = prefix + body + padding + finalDelimiter
    precondition(annotation.utf8.count == byteCount)
    return annotation
}

private func acquisitionValue(in report: String) throws -> Int {
    try PMSetSettings.sleepDisabledForAcquisition(in: report) { ["IOClass": "IOPMrootDomain"] }
}

private func assertInvalidReport(_ report: String) {
    XCTAssertThrowsError(try acquisitionValue(in: report)) {
        XCTAssertEqual($0 as? PowerError, .externalChange)
    }
}

private final class ReportPowerBackend: PowerBackend {
    var report: String
    var reportsAfterWrite: [Bool: String] = [:]
    var rootDomainProperties: [String: Any] = ["IOClass": "IOPMrootDomain"]
    private(set) var rootDomainReads = 0
    private(set) var writes: [Bool] = []

    init(report: String) { self.report = report }

    func readDisabledSleep() throws -> Int {
        try PMSetSettings.sleepDisabled(in: report)
    }
    func readDisabledSleepForAcquisition() throws -> Int {
        try PMSetSettings.sleepDisabledForAcquisition(in: report) {
            rootDomainReads += 1
            return rootDomainProperties
        }
    }
    func setDisabledSleep(_ disabled: Bool) throws {
        writes.append(disabled)
        report = reportsAfterWrite[disabled] ?? reportWithSleepDisabled(disabled ? 1 : 0)
    }
    func batteryIsSafe(threshold: Int) throws -> Bool { true }
}

final class PMSetSettingsTests: XCTestCase {
    func testOnlyCompleteBoundedUTF8OutputCanSupplyAnObservation() throws {
        let pipe = Pipe()
        try pipe.fileHandleForWriting.write(contentsOf: Data(liveReport.utf8))
        // A valid prefix is insufficient while an inherited writer is open.
        XCTAssertThrowsError(try PMSetSettings.completedOutput(from: pipe.fileHandleForReading))
        try pipe.fileHandleForWriting.close()

        let process = Process(), report = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/printf")
        process.arguments = ["%s", liveReport]
        process.standardOutput = report
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        XCTAssertEqual(try PMSetSettings.completedOutput(from: report.fileHandleForReading), liveReport)

        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        func decode(_ bytes: Data) throws -> String {
            try bytes.write(to: file)
            let input = try FileHandle(forReadingFrom: file)
            defer { try? input.close() }
            return try PMSetSettings.completedOutput(from: input)
        }
        let limit = Data(repeating: 65, count: 16_384)
        XCTAssertEqual(try decode(limit).utf8.count, limit.count)
        XCTAssertThrowsError(try decode(limit + [10]))
        XCTAssertThrowsError(try decode(Data(liveReport.utf8) + [0xff]))
    }

    func testCapturedGlobalSettingsZeroAndOne() throws {
        for value in [0, 1] {
            let captured = reportWithSleepDisabled(value)
            XCTAssertEqual(try PMSetSettings.sleepDisabled(in: captured), value)
            XCTAssertEqual(try PMSetSettings.sleepDisabledForAcquisition(in: captured) {
                XCTFail("An explicit value must not read IOKit")
                throw PowerError.restoreFailed
            }, value)
        }
    }

    private func clippedReport(
        _ tail: [UInt8], count: Int = 254, value: Int? = 0, display: Bool = false,
        graphics: Bool = false, transform: (String) -> String = { $0 }
    ) throws -> String {
        let prefix = display ? " (display sleep prevented by " : " (sleep prevented by "
        let annotation = cappedAnnotation(prefix: prefix, byteCount: count - tail.count) + "@"
        let report = reportWithAnnotations(
            sleep: display ? "" : annotation,
            display: display ? annotation + (graphics ? " (Graphics dim captured)" : "") : "",
            sleepDisabled: value
        )
        var bytes = Data(transform(report).utf8)
        let marker = try XCTUnwrap(bytes.firstIndex(of: 0x40))
        bytes.replaceSubrange(marker...marker, with: tail)
        let pipe = Pipe()
        try pipe.fileHandleForWriting.write(contentsOf: bytes)
        try pipe.fileHandleForWriting.close()
        return try PMSetSettings.completedOutput(from: pipe.fileHandleForReading)
    }

    func testClippedUTF8HolderPreservesExplicitPowerObservations() throws {
        for scalar in ["é", "猫", "🌙"] {
            for length in 1..<scalar.utf8.count {
                let tail = Array(scalar.utf8.prefix(length))
                for (display, graphics) in [(false, false), (true, false), (true, true)] {
                    for value in [0, 1] {
                        let report = try clippedReport(tail, value: value, display: display, graphics: graphics)
                        XCTAssertEqual(try PMSetSettings.sleepDisabled(in: report), value)
                        XCTAssertEqual(try acquisitionValue(in: report), value)
                    }
                }
            }
        }

        let released = try clippedReport([0xc3])
        let held = try clippedReport([0xf0, 0x9f, 0x8c], value: 1, display: true, graphics: true)
        let backend = ReportPowerBackend(report: released)
        backend.reportsAfterWrite = [true: held, false: released]
        let engine = PowerLeaseEngine(backend: backend, journal: Journal(), now: { 0 })
        let token = try engine.acquire(uid: 501, connection: UUID(), batteryThreshold: 20)
        try engine.renew(token)
        try engine.release(token)
        XCTAssertEqual(backend.writes, [true, false])
        XCTAssertEqual(backend.rootDomainReads, 0)
        XCTAssertFalse(engine.restorationBlocked)
    }

    func testClippedHolderCannotRepairAmbiguousOrMalformedOutput() {
        for tail: [UInt8] in [[0xff], [0x80], [0xc0], [0xc1], [0xf5], [0xe0, 0x80], [0xed, 0xa0],
                              [0xf0, 0x8f], [0xf4, 0x90], [0xc3, 0x61], [0xff, 0xc3], [0x00, 0xc3]] {
            XCTAssertThrowsError(try clippedReport(tail))
        }
        XCTAssertThrowsError(try clippedReport([0xc3], count: 253))
        XCTAssertThrowsError(try clippedReport([0xc3], count: 255))
        XCTAssertThrowsError(try clippedReport([0xc3], value: nil))
        XCTAssertThrowsError(try clippedReport([0xc3], value: 2))
        XCTAssertThrowsError(try clippedReport([0xc3]) { $0 + " SleepDisabled 0\n" })
        XCTAssertThrowsError(try clippedReport([0xc3]) { String($0.dropLast()) })
        XCTAssertThrowsError(try clippedReport([0xc3]) { $0.replacingOccurrences(of: "disksleep", with: "other") })
        XCTAssertThrowsError(try clippedReport([0xc3]) { $0.replacingOccurrences(of: "prevented", with: "unrelated") })
        XCTAssertThrowsError(try clippedReport([0xc3]) { $0.replacingOccurrences(of: "1 (sleep", with: "x (sleep") })
        XCTAssertThrowsError(try clippedReport([0xc3]) { $0.replacingOccurrences(of: " sleep ", with: " other ") })
        XCTAssertThrowsError(try clippedReport([0xc3]) { $0.replacingOccurrences(of: "@", with: "@ (Graphics dim captured)") })
    }

    func testCappedAnnotationLengthAndGraphicsRules() throws {
        let sleepPrefix = " (sleep prevented by "
        let displayPrefix = " (display sleep prevented by "
        let graphicsSuffix = " (Graphics dim captured)"
        for setting in ["sleep", "display"] {
            let prefix = setting == "sleep" ? sleepPrefix : displayPrefix
            let graphicsSuffixes = setting == "display" ? ["", graphicsSuffix, graphicsSuffix + " "] : [""]
            for byteCount in [253, 254, 255] {
                let annotation = cappedAnnotation(prefix: prefix, byteCount: byteCount)
                for graphics in graphicsSuffixes {
                    let report = setting == "sleep"
                        ? reportWithAnnotations(sleep: annotation, sleepDisabled: 0)
                        : reportWithAnnotations(display: annotation + graphics, sleepDisabled: 0)
                    if byteCount == 254 {
                        XCTAssertEqual(try acquisitionValue(in: report), 0, report)
                    } else {
                        assertInvalidReport(report)
                    }
                }
            }
        }

        let completeSleep = cappedAnnotation(prefix: sleepPrefix, byteCount: 254) + ")"
        let completeDisplay = cappedAnnotation(prefix: displayPrefix, byteCount: 254) + ")" + graphicsSuffix
        XCTAssertEqual(try acquisitionValue(in: reportWithAnnotations(
            sleep: completeSleep, display: completeDisplay, sleepDisabled: 0
        )), 0)
    }

    func testCappedAnnotationsCountUTF8BytesAndKeepFinalDelimiters() throws {
        let holders = Array(repeating: "caffeinate", count: 8) + ["café", "caffeinate-🌙"]
        let sleep = cappedAnnotation(
            prefix: " (sleep prevented by ", byteCount: 254, holders: holders
        )
        XCTAssertEqual(sleep.utf8.count, 254)
        XCTAssertLessThan(sleep.count, sleep.utf8.count)

        for delimiter in [" ", ",", ", "] {
            let display = cappedAnnotation(
                prefix: " (display sleep prevented by ", byteCount: 254,
                holders: holders, finalDelimiter: delimiter
            )
            XCTAssertEqual(display.utf8.count, 254)
            let report = reportWithAnnotations(
                sleep: sleep, display: display + " (Graphics dim captured)", sleepDisabled: 0
            )
            XCTAssertEqual(try acquisitionValue(in: report), 0, report)
        }
    }

    func testCappedAnnotationsRetainPrefixTimerAndControlChecks() {
        let sleepPrefix = " (sleep prevented by "
        let displayPrefix = " (display sleep prevented by "
        for setting in ["sleep", "display"] {
            let prefix = setting == "sleep" ? sleepPrefix : displayPrefix
            for control in ["\t", "\r", "\0", "\u{1}"] {
                let annotation = cappedAnnotation(
                    prefix: prefix, byteCount: 254, holders: ["caffeinate\(control)holder"]
                )
                let report = setting == "sleep"
                    ? reportWithAnnotations(sleep: annotation, sleepDisabled: 0)
                    : reportWithAnnotations(display: annotation, sleepDisabled: 0)
                assertInvalidReport(report)
            }
        }

        assertInvalidReport(reportWithAnnotations(
            sleep: cappedAnnotation(prefix: displayPrefix, byteCount: 254), sleepDisabled: 0
        ))
        assertInvalidReport(reportWithAnnotations(
            display: cappedAnnotation(prefix: sleepPrefix, byteCount: 254), sleepDisabled: 0
        ))

        let annotation = cappedAnnotation(prefix: sleepPrefix, byteCount: 254)
        assertInvalidReport(reportWithAnnotations(sleep: annotation + " (Graphics dim captured)", sleepDisabled: 0))
        assertInvalidReport(reportWithAnnotations(sleep: annotation + " ", sleepDisabled: 0))
        assertInvalidReport(reportWithAnnotations(sleep: annotation, sleepDisabled: 0)
            .replacingOccurrences(of: " 1\(annotation)", with: " 1\u{301}\(annotation)"))
        let badSleepTimer = reportWithAnnotations(sleep: annotation, sleepDisabled: 0)
            .replacingOccurrences(of: " 1\(annotation)", with: " x\(annotation)")
        assertInvalidReport(badSleepTimer)
        let displayAnnotation = cappedAnnotation(prefix: displayPrefix, byteCount: 254)
        let badDisplayTimer = reportWithAnnotations(display: displayAnnotation, sleepDisabled: 0)
            .replacingOccurrences(of: " 10\(displayAnnotation)", with: " x\(displayAnnotation)")
        assertInvalidReport(badDisplayTimer)
    }

    func testRejectMissingAmbiguousAndMalformedObservations() {
        let reports = [
            liveReport, "disablesleep 1", "sleep 1", "SleepDisabled 2", "SleepDisabled no",
            "SleepDisabled", "SleepDisabled 0 1", "SleepDisabled 0\nSleepDisabled 1",
        ]
        for report in reports {
            XCTAssertThrowsError(try PMSetSettings.sleepDisabled(in: report), report) {
                XCTAssertEqual($0 as? PowerError, .externalChange)
            }
        }
    }

    func testCorroboratedUnsetIsAnAcquisitionBaseline() throws {
        let reports = [
            liveReport,
            "System-wide power settings:\n" + liveReport,
            "System-wide power settings:\n DestroyFVKeyOnStandby\t\t1\n VACTDisabled\t\t0\n" + liveReport,
        ]
        let snapshots: [[String: Any]] = [["IOClass": "IOPMrootDomain"], ["SleepDisabled": false]]
        for report in reports {
            for properties in snapshots {
                XCTAssertEqual(try PMSetSettings.sleepDisabledForAcquisition(in: report) { properties }, 0, report)
            }
            XCTAssertThrowsError(try PMSetSettings.sleepDisabled(in: report))
        }
    }

    func testInvalidOrIncompleteLiveReportsNeverReadRegistry() {
        let reports = [
            "", "Currently in use:\n", "System-wide power settings:\n DestroyFVKeyOnStandby 1\n",
            "Currently in use:\n sleep 1\n disksleep 10\n",
            "Battery Power:\n" + liveReport, String(liveReport.dropLast()),
            liveReport + "Currently in use:\n", liveReport + " sleep 2\n",
            liveReport + " powernap unknown\n", liveReport + " sleepdisabled 0\n",
            liveReport + " SleepDisabled 0\n", liveReport + " Sleep Disabled 0\n",
            liveReport + " SleepDisabled: 0\n", liveReport + " DisableSleep 0\n",
            "System-wide power settings:\n SleepDisabled 0\n", reportWithSleepDisabled(0) + " sleepdisabled 1\n",
            liveReport + " SleepDisabled\n", liveReport + " SleepDisabled 0 1\n",
            liveReport + " SleepDisabled +0\n", liveReport + " SleepDisabled 0\n SleepDisabled 1\n",
            "System-wide power settings:\n VACTDisabled 0\n VACTDisabled 1\n" + liveReport,
        ]
        for report in reports {
            XCTAssertThrowsError(try PMSetSettings.sleepDisabledForAcquisition(in: report) {
                XCTFail("An invalid report must not read IOKit: \(report)")
                return ["IOClass": "IOPMrootDomain"]
            }, report) { XCTAssertEqual($0 as? PowerError, .externalChange) }
        }
    }

    func testUnsetReportFailsClosedOnRegistryErrorOrUnknownState() {
        let snapshots: [[String: Any]] = [
            [:], ["SleepDisabled": true], ["SleepDisabled": NSNumber(value: 0)],
            ["SleepDisabled": "0"], ["SleepDisabled": NSNull()],
        ]
        for properties in snapshots {
            XCTAssertThrowsError(try PMSetSettings.sleepDisabledForAcquisition(in: liveReport) { properties }) {
                XCTAssertEqual($0 as? PowerError, .externalChange)
            }
        }
        XCTAssertThrowsError(try PMSetSettings.sleepDisabledForAcquisition(in: liveReport) {
            throw PowerError.restoreFailed
        }) { XCTAssertEqual($0 as? PowerError, .restoreFailed) }
    }

    func testCorroboratedUnsetAcquiresAndReleasesWithExplicitVerification() throws {
        let backend = ReportPowerBackend(report: liveReport), journal = Journal()
        let engine = PowerLeaseEngine(backend: backend, journal: journal, now: { 0 })
        try engine.recover()
        let token = try engine.acquire(uid: 501, connection: UUID(), batteryThreshold: 20)
        XCTAssertEqual(engine.activeLease, token)
        XCTAssertEqual(journal.record?.generation, token.generation)
        XCTAssertEqual(journal.record?.original, 0)
        XCTAssertEqual(journal.record?.phase, "active")
        XCTAssertEqual(backend.writes, [true])

        try engine.release(token)
        XCTAssertEqual(backend.writes, [true, false])
        XCTAssertEqual(backend.rootDomainReads, 1)
        XCTAssertEqual(try backend.readDisabledSleep(), 0)
        XCTAssertNil(engine.activeLease)
        XCTAssertNil(journal.record)
        XCTAssertFalse(engine.restorationBlocked)
    }

    func testCappedReportsPreserveAcquisitionStates() throws {
        let annotation = cappedAnnotation(prefix: " (sleep prevented by ", byteCount: 254)
        let displayAnnotation = cappedAnnotation(prefix: " (display sleep prevented by ", byteCount: 254)
        let explicitZero = reportWithAnnotations(
            sleep: annotation, display: displayAnnotation, sleepDisabled: 0
        )
        let explicitOne = reportWithAnnotations(
            sleep: annotation, display: displayAnnotation, sleepDisabled: 1
        )
        XCTAssertEqual(try acquisitionValue(in: explicitZero), 0)
        XCTAssertEqual(try acquisitionValue(in: explicitOne), 1)

        let preexistingBackend = ReportPowerBackend(report: explicitOne)
        let preexistingEngine = PowerLeaseEngine(
            backend: preexistingBackend, journal: Journal(), now: { 0 }
        )
        XCTAssertThrowsError(try preexistingEngine.acquire(
            uid: 501, connection: UUID(), batteryThreshold: 20
        )) { XCTAssertEqual($0 as? PowerError, .preexistingHold) }
        XCTAssertTrue(preexistingBackend.writes.isEmpty)

        let unset = reportWithAnnotations(sleep: annotation, display: displayAnnotation)
        let unsetBackend = ReportPowerBackend(report: unset)
        unsetBackend.reportsAfterWrite[true] = explicitOne
        let unsetEngine = PowerLeaseEngine(backend: unsetBackend, journal: Journal(), now: { 0 })
        let token = try unsetEngine.acquire(uid: 501, connection: UUID(), batteryThreshold: 20)
        XCTAssertEqual(unsetEngine.activeLease, token)
        XCTAssertEqual(unsetBackend.rootDomainReads, 1)
        XCTAssertEqual(unsetBackend.writes, [true])
    }

    func testCappedReportsSurviveLeaseAcquisitionRenewalAndRelease() throws {
        let annotation = cappedAnnotation(prefix: " (sleep prevented by ", byteCount: 254)
        let displayAnnotation = cappedAnnotation(prefix: " (display sleep prevented by ", byteCount: 254)
        let initial = reportWithAnnotations(
            sleep: annotation, display: displayAnnotation + " (Graphics dim captured)", sleepDisabled: 0
        )
        let held = reportWithAnnotations(
            sleep: annotation, display: displayAnnotation + " (Graphics dim captured)", sleepDisabled: 1
        )
        let released = reportWithAnnotations(
            sleep: annotation, display: displayAnnotation + " (Graphics dim captured)", sleepDisabled: 0
        )
        let backend = ReportPowerBackend(report: initial)
        backend.reportsAfterWrite[true] = held
        backend.reportsAfterWrite[false] = released
        let engine = PowerLeaseEngine(backend: backend, journal: Journal(), now: { 0 })
        let token = try engine.acquire(uid: 501, connection: UUID(), batteryThreshold: 20)
        try engine.renew(token)
        XCTAssertEqual(engine.activeLease, token)
        try engine.release(token)
        XCTAssertEqual(backend.writes, [true, false])
        XCTAssertEqual(backend.rootDomainReads, 0)
        XCTAssertNil(engine.activeLease)
        XCTAssertNil(engine.status(uid: 501).ownershipReset)
        XCTAssertFalse(engine.restorationBlocked)
    }

    func testAcquisitionRefusesPreexistingHoldAndUncertainReadsWithoutWriting() {
        let reports: [(String, PowerError, Int)] = [
            (reportWithSleepDisabled(1), .preexistingHold, 0),
            (reportWithSleepDisabled(2), .externalChange, 0),
            ("SleepDisabled 0\n", .externalChange, 0),
            (liveReport + " SleepDisabled 0\n", .externalChange, 0),
            ("System-wide power settings:\n SleepDisabled 0\nCurrently in use:\n sleep 1\n", .externalChange, 0),
            (reportWithSleepDisabled(0) + " SleepDisabled 1\n", .externalChange, 0),
            (liveReport, .externalChange, 1),
        ]
        for (report, error, registryReads) in reports {
            let backend = ReportPowerBackend(report: report), journal = Journal()
            backend.rootDomainProperties = ["SleepDisabled": true]
            let engine = PowerLeaseEngine(backend: backend, journal: journal, now: { 0 })
            XCTAssertThrowsError(try engine.acquire(uid: 501, connection: UUID(), batteryThreshold: 20)) {
                XCTAssertEqual($0 as? PowerError, error)
            }
            XCTAssertEqual(backend.rootDomainReads, registryReads)
            XCTAssertTrue(backend.writes.isEmpty)
            XCTAssertNil(journal.record)
        }
    }

    func testMissingObservationDuringRenewalIsNotAResetOrNewBaseline() throws {
        let backend = ReportPowerBackend(report: liveReport), journal = Journal()
        let engine = PowerLeaseEngine(backend: backend, journal: journal, now: { 0 })
        let token = try engine.acquire(uid: 501, connection: UUID(), batteryThreshold: 20)
        backend.report = liveReport
        XCTAssertThrowsError(try engine.renew(token)) {
            XCTAssertEqual($0 as? PowerError, .externalChange)
        }
        XCTAssertEqual(backend.rootDomainReads, 1)
        XCTAssertNil(engine.activeLease)
        XCTAssertNil(engine.status(uid: 501).ownershipReset)
        XCTAssertEqual(backend.writes, [true, false])
        XCTAssertNil(journal.record)
    }

    func testMissingAcquireVerificationCannotGrantLeaseOrRecordReset() {
        let backend = ReportPowerBackend(report: reportWithSleepDisabled(0)), journal = Journal()
        backend.reportsAfterWrite[true] = liveReport
        let engine = PowerLeaseEngine(backend: backend, journal: journal, now: { 0 })
        XCTAssertThrowsError(try engine.acquire(uid: 501, connection: UUID(), batteryThreshold: 20)) {
            XCTAssertEqual($0 as? PowerError, .externalChange)
        }
        XCTAssertEqual(backend.writes, [true, false])
        XCTAssertEqual(backend.rootDomainReads, 0)
        XCTAssertNil(engine.activeLease)
        XCTAssertNil(journal.record)
        XCTAssertNil(engine.status(uid: 501).ownershipReset)
        XCTAssertFalse(engine.restorationBlocked)
    }

    func testMissingReleaseVerificationKeepsJournalThroughCrashRecovery() throws {
        let backend = ReportPowerBackend(report: reportWithSleepDisabled(0)), journal = Journal()
        backend.reportsAfterWrite[false] = liveReport
        let engine = PowerLeaseEngine(backend: backend, journal: journal, now: { 0 })
        let token = try engine.acquire(uid: 501, connection: UUID(), batteryThreshold: 20)
        XCTAssertThrowsError(try engine.release(token)) {
            XCTAssertEqual($0 as? PowerError, .restoreFailed)
        }
        XCTAssertNil(engine.activeLease)
        XCTAssertTrue(engine.restorationBlocked)
        let pending = try XCTUnwrap(journal.record)
        XCTAssertEqual(pending.phase, "pending")
        XCTAssertEqual(backend.writes, [true, false])

        let replacement = PowerLeaseEngine(backend: backend, journal: journal, now: { 0 })
        XCTAssertThrowsError(try replacement.recover()) {
            XCTAssertEqual($0 as? PowerError, .restoreFailed)
        }
        XCTAssertTrue(replacement.restorationBlocked)
        XCTAssertEqual(journal.record, pending)
        XCTAssertEqual(backend.writes, [true, false, false])
        XCTAssertNil(replacement.status(uid: 501).ownershipReset)

        backend.report = reportWithSleepDisabled(0)
        try replacement.recover()
        XCTAssertEqual(backend.writes, [true, false, false])
        XCTAssertEqual(backend.rootDomainReads, 0)
        XCTAssertNil(journal.record)
        XCTAssertFalse(replacement.restorationBlocked)
    }
}
