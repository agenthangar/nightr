import Foundation

/// A maintenance child sees the same boot-relative uptime deadline as its
/// parent. The deadline limits work; it does not authorize service changes.
package struct DesktopServiceRefreshBudget {
    package static let environmentKey = "NIGHTR_INTERNAL_SERVICE_REFRESH_DEADLINE"
    package static let maximumSeconds: TimeInterval = 28
    private static let maximumNanoseconds = UInt64(maximumSeconds * 1_000_000_000)

    // Match ServiceRemoval's exit callback and SignedPowerClient's status
    // bounds, with time to confirm absence and call register after exit.
    private static let exitCallback: UInt64 = 5_000_000_000
    private static let signedObservation: UInt64 = 5_000_000_000
    private static let registrationMargin: UInt64 = 1_500_000_000
    static let helperReservation = exitCallback + registrationMargin
    static let loginReservation = helperReservation + signedObservation

    private let deadline: UInt64
    private let now: () -> UInt64

    init?(environmentValue: String?, now: @escaping () -> UInt64) {
        let instant = now()
        guard let value = environmentValue, let deadline = UInt64(value), String(deadline) == value,
              deadline > instant, deadline - instant <= Self.maximumNanoseconds else { return nil }
        self.deadline = deadline
        self.now = now
    }

    package func check(reserving nanoseconds: UInt64 = 0) throws {
        let instant = now()
        guard deadline > instant, deadline - instant >= nanoseconds else {
            throw DesktopServiceError("Not enough time to refresh Nightr’s background services. Choose Stop and Quit, then run nightr setup in Terminal.")
        }
    }
}
