#if os(macOS)
import CoreLocation
import SwiftUI

@MainActor protocol SetupLocationProvider: AnyObject {
    var servicesEnabled: Bool { get }
    var status: CLAuthorizationStatus { get }
    var authorizationDidChange: (@MainActor () -> Void)? { get set }
    func request()
}

@MainActor final class SetupLocationAccess: ObservableObject {
    enum State {
        case request, waiting, settings, allowed
    }

    @Published private(set) var state = State.request
    var canContinue: Bool { state == .allowed }
    var canSkip: Bool { !canContinue }
    var actionTitle: String {
        switch state {
        case .waiting: return "Waiting for macOS…"
        case .settings: return "Open Location Settings"
        case .request: return "Allow Location Access"
        case .allowed: return "Allowed"
        }
    }
    private let provider: SetupLocationProvider
    private let now: () -> ContinuousClock.Instant
    private var deadline: ContinuousClock.Instant?

    init(provider: SetupLocationProvider, now: @escaping () -> ContinuousClock.Instant = { .now }) {
        self.provider = provider
        self.now = now
        provider.authorizationDidChange = { [weak self] in self?.refresh() }
        refresh()
    }

    func refresh() {
        let next: State
        let enabled = provider.servicesEnabled
        let status = provider.status
        if enabled && status == .notDetermined {
            // A missing dialog isn't a denial. Offer a way out and keep listening for a late grant.
            if let deadline { next = now() < deadline ? .waiting : .settings }
            else { next = .request }
        } else {
            deadline = nil
            next = enabled && status == .authorizedAlways ? .allowed : .settings
        }
        if state != next { state = next }
    }

    func activate(openSettings: () -> Void) {
        refresh()
        switch state {
        case .request:
            deadline = now().advanced(by: .seconds(8))
            state = .waiting
            provider.request()
        case .settings:
            openSettings()
        case .waiting, .allowed:
            break
        }
    }

    func leaveStep() {
        deadline = nil
        refresh()
    }
}
#endif
