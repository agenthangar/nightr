import Foundation

/// Optional setup choices are user preferences. Permission changes do not edit them.
struct SetupChoices {
    private enum Key {
        static let alerts = "guidedSetupHotspotNotifications"
        static let nearby = "guidedSetupNearbyWiFi"
    }

    private let defaults: UserDefaults
    var alerts: Bool {
        didSet { defaults.set(alerts, forKey: Key.alerts) }
    }
    var nearby: Bool {
        didSet { defaults.set(nearby, forKey: Key.nearby) }
    }

    init(defaults: UserDefaults = .standard, notificationsAllowed: Bool = false, locationAllowed: Bool = false) {
        self.defaults = defaults
        // Use the existing grant only until the user makes an explicit choice.
        alerts = defaults.object(forKey: Key.alerts) as? Bool ?? notificationsAllowed
        nearby = defaults.object(forKey: Key.nearby) as? Bool ?? locationAllowed
    }
}
