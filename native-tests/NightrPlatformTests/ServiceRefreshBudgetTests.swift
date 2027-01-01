import Foundation
@testable import NightrCore
@testable import NightrPlatform
import XCTest

final class ServiceRefreshBudgetTests: XCTestCase {
    func testMaintenanceInvocationRequiresAValidUptimeDeadline() throws {
        let now: UInt64 = 100_000_000_000
        let valid = String(now + 8_000_000_000)
        let key = DesktopServiceRefreshBudget.environmentKey
        let arguments = ["NightrApp"] + DesktopServiceRefreshInvocation.arguments
        let invocation = try XCTUnwrap(DesktopServiceRefreshInvocation(arguments: arguments))

        XCTAssertThrowsError(try invocation.budget(environment: [:], now: { now }))
        for value in ["", "-1", "+\(valid)", " \(valid)", "\(valid).0", String(now - 1), String(now),
                      String(now + 28_000_000_001), String(UInt64.max), "18446744073709551616"] {
            XCTAssertThrowsError(try invocation.budget(environment: [key: value], now: { now }), value)
        }
        for value in [valid, String(now + 28_000_000_000)] {
            XCTAssertNoThrow(try invocation.budget(environment: [key: value], now: { now }).check())
        }
        let mixed = try XCTUnwrap(DesktopServiceRefreshInvocation(arguments: arguments + ["--setup-desktop"]))
        XCTAssertThrowsError(try mixed.budget(environment: [key: valid], now: { now }))
        XCTAssertNil(DesktopServiceRefreshInvocation(arguments: ["NightrApp", "--setup-desktop"]))
    }

    func testInstalledRefreshUsesOneDeadlineAndCancellationWinsOverZeroExit() async {
        let key = DesktopServiceRefreshBudget.environmentKey
        let started = expectation(description: "Synthetic maintenance child started")
        let terminate = DispatchSemaphore(value: 0)
        let earliest = DispatchTime.now() + .seconds(8)
        let attempt = Task {
            await InstalledServiceRefresh.attempt(timeout: 8, environment: [key: "inherited", "TEST": "kept"],
                                                  cancel: { terminate.signal() }) { deadline, environment in
                XCTAssertGreaterThanOrEqual(deadline, earliest)
                XCTAssertLessThanOrEqual(deadline, DispatchTime.now() + .seconds(8))
                XCTAssertEqual(environment[key], String(deadline.uptimeNanoseconds))
                XCTAssertEqual(environment["TEST"], "kept")
                started.fulfill()
                guard terminate.wait(timeout: .now() + .seconds(3)) == .success else {
                    XCTFail("Cancellation did not reach the synthetic child")
                    throw NativeOperationError.timedOut
                }
                // The child exits successfully as soon as it receives cancellation.
            }
        }
        defer { attempt.cancel() }
        await fulfillment(of: [started], timeout: 3)
        attempt.cancel()
        let completed = await attempt.value
        XCTAssertFalse(completed)
    }

    func testMaintenanceWatchdogRejectsAnExpiredDeadlineBeforeSpawn() {
        let nonExecutable = URL(fileURLWithPath: "/dev/null")
        XCTAssertThrowsError(try BoundedProcess().run(executable: nonExecutable, arguments: [],
                                                      deadline: DispatchTime(uptimeNanoseconds: 0))) { error in
            guard let failure = error as? NativeOperationError, case .timedOut = failure else {
                return XCTFail("Expected an expired deadline before attempting to spawn")
            }
        }
    }

    @MainActor func testLegacyMaintenanceDefersHelperWhenReadOnlyChecksConsumeItsReservation() async throws {
        for slowCheck in ["preflight", "payload", "signed observation", "controller journal"] {
            let clock = RefreshClock()
            let helper = SyntheticRefreshService("helper")
            let agent = SyntheticRefreshService("agent", status: .notFound)
            var observations = 0
            let refresh = BudgetedRefresh(helper: helper, login: login(agent), observePower: {
                observations += 1
                if (observations == 1 && slowCheck == "preflight") ||
                    (observations == 2 && slowCheck == "signed observation") { clock.advance(2) }
                return .init(current: false)
            }, budget: try clock.budget(seconds: 8), unregister: { try $0.unregister() })

            let work = try await refresh.preflight()
            XCTAssertEqual(work, .helper)
            if slowCheck == "payload" { clock.advance(2) }
            var journalChecks = 0
            await expectTimeFailure {
                try await refresh.reconcile(work) {
                    journalChecks += 1
                    if journalChecks == 2 && slowCheck == "controller journal" { clock.advance(2) }
                }
            }
            XCTAssertEqual(observations, 2, slowCheck)
            XCTAssertEqual(helper.status, .enabled, slowCheck)
            XCTAssertEqual(helper.changes, [], slowCheck)
            XCTAssertEqual(agent.changes, [], slowCheck)
        }
    }

    @MainActor func testLegacyMaintenanceRegistersAnAdmittedHelperWithinTheRemainingTime() async throws {
        let clock = RefreshClock()
        let helper = SyntheticRefreshService("helper")
        let agent = SyntheticRefreshService("agent", status: .notFound)
        let refresh = BudgetedRefresh(helper: helper, login: login(agent), observePower: {
            clock.advance(0.5)
            return .init(current: helper.changes.contains(.register))
        }, budget: try clock.budget(seconds: 8), unregister: {
            clock.advance(5)
            try $0.unregister()
        })

        let work = try await refresh.preflight()
        clock.advance(0.5) // Synthetic payload verification; exactly 6.5 seconds remain at admission.
        try await refresh.reconcile(work, authorizeChanges: {})
        XCTAssertEqual(helper.status, .enabled)
        XCTAssertEqual(helper.changes, [.unregister, .register, .record])
        XCTAssertEqual(agent.changes, [])
    }

    @MainActor func testLegacyMaintenanceLeavesLateLoginRegisteredBeforeOrAfterHelperRefresh() async throws {
        for helperCurrent in [true, false] {
            let clock = RefreshClock()
            let helper = SyntheticRefreshService("helper")
            let agent = SyntheticRefreshService("agent")
            let refresh = BudgetedRefresh(helper: helper, login: login(agent, prepareExit: {
                XCTFail("A clearly late login refresh should not prepare Settings for exit")
                return true
            }), observePower: {
                .init(current: helperCurrent || helper.changes.contains(.register))
            }, budget: try clock.budget(seconds: 8), unregister: {
                clock.advance(2)
                try $0.unregister()
            })

            let work = try await refresh.preflight()
            XCTAssertEqual(work, .helperAndLogin)
            await expectTimeFailure { try await refresh.reconcile(work, authorizeChanges: {}) }
            XCTAssertEqual(helper.changes, helperCurrent ? [] : [.unregister, .register, .record])
            XCTAssertEqual(agent.status, .enabled)
            XCTAssertEqual(agent.changes, [])
        }
    }

    @MainActor func testExtendedMaintenanceRechecksLoginAdmissionAfterPreparationAndJournal() async throws {
        let clock = RefreshClock()
        let helper = SyntheticRefreshService("helper")
        let agent = SyntheticRefreshService("agent")
        var prepared = false
        let refresh = BudgetedRefresh(helper: helper, login: login(agent, prepareExit: {
            prepared = true
            clock.advance(1)
            return true
        }), observePower: { .init(current: true) }, budget: try clock.budget(seconds: 28),
           unregister: { try $0.unregister() })

        let work = try await refresh.preflight()
        clock.advance(15)
        await expectTimeFailure {
            try await refresh.reconcile(work) {
                if prepared { clock.advance(1) }
            }
        }
        XCTAssertTrue(prepared)
        XCTAssertEqual(helper.changes, [])
        XCTAssertEqual(agent.status, .enabled)
        XCTAssertEqual(agent.changes, [])
    }

    @MainActor func testExtendedMaintenanceCompletesBothReplacementsWithinOneDeadline() async throws {
        let clock = RefreshClock()
        let helper = SyntheticRefreshService("helper")
        let agent = SyntheticRefreshService("agent")
        var observationDelays: [TimeInterval] = [3, 2, 5]
        let refresh = BudgetedRefresh(helper: helper, login: login(agent), observePower: {
            guard !observationDelays.isEmpty else { throw DesktopServiceError("Unexpected signed observation") }
            clock.advance(observationDelays.removeFirst())
            return .init(current: helper.changes.contains(.register))
        }, budget: try clock.budget(seconds: 28), unregister: {
            clock.advance(5)
            try $0.unregister()
        })

        let work = try await refresh.preflight()
        clock.advance(5)
        try await refresh.reconcile(work, authorizeChanges: {})
        XCTAssertTrue(observationDelays.isEmpty)
        XCTAssertEqual(helper.changes, [.unregister, .register, .record])
        XCTAssertEqual(agent.changes, [.unregister, .register, .record])
    }

    @MainActor func testMaintenanceRejectsFailedAmbiguousLateAndCancelledExitCallbacks() async throws {
        enum ExitOutcome: CaseIterable, Equatable { case failed, ambiguous, late, cancelled }
        for outcome in ExitOutcome.allCases {
            let clock = RefreshClock()
            let helper = SyntheticRefreshService("helper")
            var running: Task<Void, Error>?
            let refresh = BudgetedRefresh(helper: helper, observePower: { .init(current: false) },
                                          budget: try clock.budget(seconds: 8), unregister: { service in
                try service.unregister()
                switch outcome {
                case .failed: throw DesktopServiceError("Synthetic callback error")
                case .ambiguous: service.status = .notFound
                case .late: clock.advance(8)
                case .cancelled: running?.cancel()
                }
            })
            let work = try await refresh.preflight()
            let attempt = Task { try await refresh.reconcile(work, authorizeChanges: {}) }
            running = attempt
            do {
                try await attempt.value
                XCTFail("An unconfirmed, expired or cancelled exit must not be treated as success: \(outcome)")
            } catch {
                if outcome == .cancelled { XCTAssertTrue(error is CancellationError) }
            }
            XCTAssertEqual(helper.changes, [.unregister], "\(outcome)")
        }
    }

    @MainActor private func login(_ service: SyntheticRefreshService,
                                  prepareExit: @escaping @MainActor () throws -> Bool = { true }) -> BudgetedRefresh.Login {
        .init(service: service, savedEnabled: { true }, isCurrent: {
            XCTAssertEqual(service.status, .enabled, "Only an enabled service has a generation to check")
            return service.changes.contains(.record)
        }, prepareExit: prepareExit, finishRegistration: { _ = try $0() })
    }

    @MainActor private func expectTimeFailure(_ operation: @MainActor () async throws -> Void,
                                              file: StaticString = #filePath, line: UInt = #line) async {
        do {
            try await operation()
            XCTFail("The budget should have deferred service refresh", file: file, line: line)
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("run nightr setup"), error.localizedDescription, file: file, line: line)
        }
    }
}

private typealias BudgetedRefresh = DesktopServiceRefresh<SyntheticRefreshService>

@MainActor private final class RefreshClock {
    private var now: UInt64 = 100_000_000_000

    func advance(_ seconds: TimeInterval) { now += UInt64(seconds * 1_000_000_000) }

    func budget(seconds: UInt64) throws -> DesktopServiceRefreshBudget {
        let deadline = String(now + seconds * 1_000_000_000)
        return try DesktopServiceRefreshInvocation.refresh.budget(
            environment: [DesktopServiceRefreshBudget.environmentKey: deadline], now: { self.now })
    }
}

@MainActor private final class SyntheticRefreshService: DesktopServiceRegistration {
    enum Change: Equatable { case unregister, register, record }

    let name: String
    var status: DesktopServiceStatus
    private(set) var changes: [Change] = []

    init(_ name: String, status: DesktopServiceStatus = .enabled) {
        self.name = name
        self.status = status
    }

    func unregister() throws {
        changes.append(.unregister)
        status = .notRegistered
    }

    func register() throws {
        changes.append(.register)
        status = .enabled
    }

    func recordNewRegistration() throws { changes.append(.record) }
}
