#if os(macOS)
import XCTest
@testable import NightrApp

final class SetupChoicesTests: XCTestCase {
    func testUnselectedPreferencesFollowExistingGrantsWithoutSavingThem() throws {
        let suite = "ai.nightr.tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let existing = SetupChoices(defaults: defaults, notificationsAllowed: true, locationAllowed: true)
        XCTAssertTrue(existing.nearby)
        XCTAssertTrue(existing.alerts)
        let revoked = SetupChoices(defaults: defaults)
        XCTAssertFalse(revoked.nearby)
        XCTAssertFalse(revoked.alerts)
    }

    func testReopeningBeforeContinueOrAfterSkippingKeepsExplicitChoices() throws {
        let suite = "ai.nightr.tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var choices = SetupChoices(defaults: defaults, notificationsAllowed: true)
        choices.nearby = true
        choices.alerts = false
        var reopened = SetupChoices(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)),
                                    notificationsAllowed: true, locationAllowed: false)
        XCTAssertTrue(reopened.nearby)
        XCTAssertFalse(reopened.alerts)
        reopened.nearby = false
        reopened.alerts = true
        let afterGrant = SetupChoices(defaults: defaults, notificationsAllowed: false, locationAllowed: true)
        XCTAssertFalse(afterGrant.nearby)
        XCTAssertTrue(afterGrant.alerts)
    }

    func testChangingOnlyNearbyLeavesNotificationsAndSetupCompletionAlone() throws {
        let suite = "ai.nightr.tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: "guidedSetupCompleted")
        var choices = SetupChoices(defaults: defaults)
        choices.nearby = true
        let reopened = SetupChoices(defaults: defaults, notificationsAllowed: true)
        XCTAssertTrue(reopened.alerts)
        XCTAssertTrue(reopened.nearby)
        XCTAssertTrue(defaults.bool(forKey: "guidedSetupCompleted"))
    }
}
#endif
