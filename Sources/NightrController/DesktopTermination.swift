import Foundation
import NightrCore
#if os(macOS)
import Darwin
#endif

/// Logout is not Stop. Join any explicit Stop already accepted by the UI,
/// then retire only this process's owner, including one still connecting.
@MainActor package final class DesktopTermination {
    package private(set) var requested = false
    private var stops = 0
    private var stopsDrained: CheckedContinuation<Void, Never>?
    package var hasPendingStops: Bool { stops != 0 }

    package init() {}

    package func beginStop() { stops += 1 }
    package func finishStop() {
        stops -= 1
        if !hasPendingStops {
            stopsDrained?.resume()
            stopsDrained = nil
        }
    }

    package func request(connecting: Task<ControllerResponse, Never>?,
                         owner: @escaping @MainActor () -> ControllerService?) -> Task<Void, Never>? {
        guard !requested else { return nil }
        requested = true
        return Task {
            _ = await connecting?.value
            if hasPendingStops { await withCheckedContinuation { stopsDrained = $0 } }
            await owner()?.shutdown(preserveIntent: true)
        }
    }

    #if os(macOS)
    // launchd may send SIGTERM instead of an AppKit quit event. A caught
    // disposition, unlike SIG_IGN, resets on exec in subprocesses.
    package static func observeSignal(_ terminate: @escaping @MainActor @Sendable () -> Void) -> DispatchSourceSignal {
        let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        signal(SIGTERM, { _ in })
        source.setEventHandler { MainActor.assumeIsolated { terminate() } }
        source.resume()
        return source
    }
    #endif
}
