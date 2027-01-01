// Built only in check_terminal.py's temporary package, in place of the GUI.
import Foundation
import NightrController
import NightrCore

private struct SamplePlatform: ControllerPlatform {
    private var helperUnavailable: Bool {
        FileManager.default.fileExists(atPath: NightrPaths.runtime.appendingPathComponent("helper-unavailable").path)
    }
    private var helperBlocked: Bool {
        FileManager.default.fileExists(atPath: NightrPaths.runtime.appendingPathComponent("helper-restoration-blocked").path)
    }
    private var acquireTimedOut: Bool {
        FileManager.default.fileExists(atPath: NightrPaths.runtime.appendingPathComponent("acquire-timeout").path)
    }

    func managedHelperReady() async -> Bool {
        // A cached healthy sample can outlive the service registration.
        let disabled = NightrPaths.runtime.appendingPathComponent("registration-disabled")
        return !helperUnavailable && !helperBlocked && !FileManager.default.fileExists(atPath: disabled.path)
    }
    func sample() async -> MachineSample {
        let gate = NightrPaths.runtime.appendingPathComponent("block-sample")
        if FileManager.default.fileExists(atPath: gate.path) {
            try? Data().write(to: NightrPaths.runtime.appendingPathComponent("sampling"), options: .atomic)
            let deadline = ContinuousClock.now.advanced(by: .seconds(8))
            while FileManager.default.fileExists(atPath: gate.path), ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(10))
            }
            // A desktop Save can finish after client preflight but before Start
            // reaches the socket. Commit on the same thread as the gated sample.
            let raise = NightrPaths.runtime.appendingPathComponent("raise-cutoff")
            if FileManager.default.fileExists(atPath: raise.path) {
                do {
                    let store = SettingsStore()
                    let before = try Data(contentsOf: store.url)
                    var saved = try store.load()
                    saved.batteryBelow = 30
                    saved.lock = false
                    try store.save(saved, expected: before)
                    try FileManager.default.removeItem(at: raise)
                } catch { fatalError("Synthetic desktop Save failed: \(error)") }
            }
        }
        let fixture = NightrPaths.runtime.appendingPathComponent("sample.json")
        let data = try? Data(contentsOf: fixture)
        var sample = data.flatMap { try? JSONDecoder().decode(MachineSample.self, from: $0) } ?? MachineSample()
        if helperUnavailable || helperBlocked { sample.setupReady = false }
        return sample
    }
    func acquireProtection(settings: Settings) async throws {
        if acquireTimedOut { throw UnacknowledgedPowerAcquire() }
        try Data().write(to: NightrPaths.runtime.appendingPathComponent("acquired"), options: .atomic)
    }
    func confirmPreviousPowerRestoration() async throws {
        // Helper is inactive. The display backend can independently fail
        // across processes until the driver allows brightness restoration.
        let directory = NightrPaths.runtime
        try Data().write(to: directory.appendingPathComponent("queried-helper"))
        if helperUnavailable { throw IPCError.invalid("Injected unavailable previous helper") }
        if helperBlocked { throw IPCError.invalid("Injected blocked previous helper restoration") }
        let display = directory.appendingPathComponent("display.json")
        if FileManager.default.fileExists(atPath: directory.appendingPathComponent("restore-display").path),
           FileManager.default.fileExists(atPath: display.path) {
            try FileManager.default.moveItem(at: display, to: directory.appendingPathComponent("restored-display"))
        }
    }
    func releaseProtection() async throws {
        if acquireTimedOut { throw UnacknowledgedPowerAcquire() }
        // Let the driver drop a verified request after the controller has
        // accepted it, but before the release and prepare reply complete.
        let gate = NightrPaths.runtime.appendingPathComponent("block-release")
        guard FileManager.default.fileExists(atPath: gate.path) else { return }
        let waiting = NightrPaths.runtime.appendingPathComponent("releasing")
        try? Data().write(to: waiting, options: .atomic)
        let deadline = ContinuousClock.now.advanced(by: .seconds(8))
        while FileManager.default.fileExists(atPath: gate.path), ContinuousClock.now < deadline {
            do { try await Task.sleep(for: .milliseconds(10)) } catch { return }
        }
    }
    func requestBatterySleep(cutoff: @Sendable () async -> Int?) async {
        let fresh = await sample()
        guard let threshold = await cutoff(), fresh.onBattery,
              let charge = fresh.batteryPercent, charge < threshold else { return }
        try? Data("\(threshold)".utf8).write(to: NightrPaths.runtime.appendingPathComponent("sleep-cutoff"), options: .atomic)
    }
    func verifyInternet(timeout: TimeInterval) async -> Bool {
        try? Data().write(to: NightrPaths.runtime.appendingPathComponent("verified"))
        return false
    }
    func joinHotspot(ssid: String, timeout: TimeInterval) async -> JoinResult {
        try? Data().write(to: NightrPaths.runtime.appendingPathComponent("joined"))
        return .failed
    }
}

@main enum UpdateControllerSmoke {
    static func main() async throws {
        if let refresh = DesktopServiceRefreshInvocation(arguments: CommandLine.arguments) {
            guard refresh == .refresh, NightrPaths.runtime.lastPathComponent == "smoke-runtime",
                  NightrPaths.globalLocks == nil else { exit(1) }
            // The fixture has no Apple services. A test marker represents
            // the old job, and a separate one can refuse its replacement.
            let pending = NightrPaths.runtime.appendingPathComponent("stale-service")
            if FileManager.default.fileExists(atPath: pending.path) {
                let result = NightrPaths.runtime.appendingPathComponent("refresh-attempt")
                try FileManager.default.moveItem(at: pending, to: result)
                let outcome = try Data(contentsOf: result)
                if outcome == Data("refused".utf8) { exit(1) }
                if outcome == Data("delayed".utf8) {
                    // Still quick enough for the new installer, but a legacy
                    // handoff must reserve time for the owner and recovery.
                    try await Task.sleep(nanoseconds: 12_000_000_000)
                }
                try FileManager.default.removeItem(at: NightrPaths.runtime.appendingPathComponent("helper-unavailable"))
            }
            return
        }
        let launch = GUILaunchConfiguration(arguments: Array(CommandLine.arguments.dropFirst()))
        guard launch.headless, NightrPaths.runtime.lastPathComponent == "smoke-runtime",
              NightrPaths.globalLocks == nil else { throw IPCError.invalid("unexpected smoke launch") }
        let controller = try ControllerService(platform: SamplePlatform())
        do { try await controller.start(afterUpdate: launch.afterUpdate) }
        catch {
            FileHandle.standardError.write(Data("Synthetic startup refused: \(error.localizedDescription)\n".utf8))
            exit(1)
        }
        // Bind the same launch-agent signal and owned-controller drain as
        // the desktop, with no AppKit event loop or registration required.
        let termination = DesktopTermination()
        let source = DesktopTermination.observeSignal {
            _ = termination.request(connecting: nil, owner: { controller })
        }
        defer { source.cancel() }
        try Data().write(to: NightrPaths.runtime.appendingPathComponent("signal-ready"))
        // Never leave an orphaned fixture behind if the driver fails.
        let deadline = ContinuousClock.now.advanced(by: .seconds(45))
        while !(await controller.hasFinishedShutdown()) {
            if ContinuousClock.now >= deadline {
                await controller.shutdown()
                return
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }
}
