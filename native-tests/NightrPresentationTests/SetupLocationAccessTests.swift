#if os(macOS)
import CoreLocation
import XCTest
@testable import NightrApp

@MainActor private final class LocationFixture: SetupLocationProvider {
    var servicesEnabled = true
    var status = CLAuthorizationStatus.notDetermined
    var authorizationDidChange: (@MainActor () -> Void)?
    var requests = 0
    func request() { requests += 1 }
}

final class SetupLocationAccessTests: XCTestCase {
    @MainActor func testUnansweredRequestOffersSettingsAndAcceptsLateGrant() {
        let provider = LocationFixture()
        var time = ContinuousClock.Instant.now
        let access = SetupLocationAccess(provider: provider, now: { time })
        var settingsVisits = 0
        XCTAssertEqual(access.actionTitle, "Allow Location Access")
        XCTAssertEqual(provider.requests, 0)
        access.activate { settingsVisits += 1 }
        time = time.advanced(by: .seconds(7))
        access.refresh()
        XCTAssertEqual(access.actionTitle, "Waiting for macOS…")
        XCTAssertTrue(access.canSkip)
        time = time.advanced(by: .seconds(1))
        access.refresh()
        XCTAssertEqual(access.actionTitle, "Open Location Settings")
        XCTAssertFalse(access.canContinue)
        XCTAssertEqual(settingsVisits, 0)
        access.activate { settingsVisits += 1 }
        XCTAssertEqual(settingsVisits, 1)
        XCTAssertEqual(provider.requests, 1)
        provider.status = .authorizedAlways
        provider.authorizationDidChange?()
        XCTAssertTrue(access.canContinue)
        XCTAssertFalse(access.canSkip)
        provider.status = .denied
        provider.authorizationDidChange?()
        XCTAssertFalse(access.canContinue)
        XCTAssertEqual(access.state, .settings)
    }

    @MainActor func testSingleRequestUntilDecisionOrLeavingTheStep() {
        let provider = LocationFixture()
        let access = SetupLocationAccess(provider: provider)
        XCTAssertEqual(access.state, .request)
        access.activate { XCTFail("Fresh request opened Settings") }
        access.refresh()
        access.activate { XCTFail("Pending request opened Settings") }
        XCTAssertEqual(access.state, .waiting)
        XCTAssertFalse(access.canContinue)
        XCTAssertTrue(access.canSkip)
        XCTAssertEqual(provider.requests, 1)
        access.leaveStep()
        XCTAssertEqual(access.state, .request)
        access.activate { XCTFail("Retry opened Settings") }
        XCTAssertEqual(provider.requests, 2)
        provider.status = .authorizedAlways
        access.refresh()
        XCTAssertEqual(access.state, .allowed)
        XCTAssertTrue(access.canContinue)
        XCTAssertFalse(access.canSkip)
        access.activate { XCTFail("Allowed access opened Settings") }
        XCTAssertEqual(provider.requests, 2)
    }

    @MainActor func testDenialRestrictionAndDisabledServicesOpenSettings() {
        let provider = LocationFixture()
        let access = SetupLocationAccess(provider: provider)
        access.activate { XCTFail("Fresh request opened Settings") }
        var settingsVisits = 0
        for (enabled, status) in [(true, CLAuthorizationStatus.denied), (true, .restricted),
                                  (false, .authorizedAlways)] {
            provider.servicesEnabled = enabled
            provider.status = status
            access.activate { settingsVisits += 1 }
            XCTAssertEqual(access.state, .settings)
        }
        XCTAssertEqual(settingsVisits, 3)
        XCTAssertEqual(provider.requests, 1)
        provider.servicesEnabled = true
        access.refresh()
        XCTAssertEqual(access.state, .allowed)
    }
}
#endif
