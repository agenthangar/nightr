import Foundation
import NightrCore

extension ServiceRefreshJournal {
    @MainActor package static func reconcile<Service>(
        _ refresh: DesktopServiceRefresh<Service>, work: DesktopServiceRefresh<Service>.Work,
        holding ownership: RuntimeOwnership
    ) async throws {
        guard work != .none else { return }
        do { try requireQuiescence(holding: ownership) }
        catch {
            guard refresh.explicitSetup else { throw error }
            let stop = try stoppedPowerRecovery(holding: ownership)
            try await refresh.reconcile(.helper, requireUnloaded: true) {
                guard try stoppedPowerRecovery(holding: ownership) == stop else {
                    throw IPCError.invalid("The saved Stop changed during setup. Retry setup.")
                }
            }
            // Do not fall through to ordinary desktop setup: that path can
            // launch a login agent before the owner has finished recovery.
            throw IPCError.invalid("The power helper was updated. Open Nightr and choose Stop and Quit to finish power restoration, then retry setup.")
        }
        try await refresh.reconcile(work) {
            try requireQuiescence(holding: ownership)
        }
    }

    /// A failed 0.1.5 reopen may need an unloaded daemon to be registered
    /// before the next owner can settle power.pending. This is not proof of
    /// restoration. Explicit setup must also obtain the signed guard's proof
    /// of an unloaded daemon and an empty root lease journal under exclusion.
    /// Never consume the controller's evidence or authorize a login restart.
    package static func stoppedPowerRecovery(holding ownership: RuntimeOwnership) throws -> UUID {
        let directory = ownership.directory
        let state = try StateJournal.load(directory: directory)
        guard !state.desiredEnabled, state.pause == .stopped, let stop = state.lastStopID,
              state.requiresPowerRestoration, try DisplayRestorationStore.load(directory: directory) == nil,
              try StateJournal.startIntent(directory: directory).lastStop == stop.uuidString else {
            throw IPCError.invalid("Run nightr stop and check for outstanding display restoration before retrying setup.")
        }
        return stop
    }
}

public extension OfflineController {
    /// Service removal requires Off as well as restored power. Hold the private
    /// lock throughout the operation; the package coordinator owns both machine
    /// gates, so this check must not acquire a controller's shared gate.
    static func withStoppedController(runtimeDirectory: URL = NightrPaths.runtime,
                                      perform: () throws -> Void) throws {
        let ownership = try RuntimeOwnership(directory: runtimeDirectory, globalLockDirectory: nil)
        try withExtendedLifetime(ownership) {
            let state = try StateJournal.loadForUpdate(directory: runtimeDirectory)
            guard !state.desiredEnabled else { throw IPCError.invalid("Stop protection before removing Nightr.") }
            try perform()
        }
    }

    /// The installer still holds the machine update gate. If the prepare
    /// reply was lost, wait for the original owner without sending a second
    /// shutdown request. A missing or dirty journal is not a clean handoff.
    static func confirmUpdateShutdown(
        runtimeDirectory: URL = NightrPaths.runtime,
        pause: @Sendable () async throws -> Void = { try await Task.sleep(nanoseconds: 100_000_000) }
    ) async throws {
        for attempt in 0...150 {
            try Task.checkCancellation()
            do {
                try assertQuiescent(runtimeDirectory: runtimeDirectory, requireJournal: true)
                return
            } catch is RuntimeOwnershipBusyError {
                guard attempt < 150 else { throw IPCError.invalid("controller is still running or shutting down") }
                try await pause()
            }
        }
    }
}
