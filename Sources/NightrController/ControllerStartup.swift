import Foundation
import NightrCore

public enum ControllerStartup {
    static let startingMessage = "controller starting"
    static let managedResumeMessage = "Protection could not resume after the update. Finish setting up the signed power helper, then choose Start."
    private static let refusedResume = "update-resume-refused.json"
    private enum Endpoint { case absent, starting, ready }

    /// Use the existing durable Start gate. Track which generation belongs to
    /// this refusal so a duplicate finish-update cannot mistake a paused owner
    /// for a successful resume after the helper has been approved.
    static func requireStartAfterRefusal(_ engine: inout MonitorEngine, directory: URL, observedLoss: UUID?) throws {
        if observedLoss == nil || observedLoss == engine.state.lastPowerOwnershipLoss,
           try hasManagedRefusal(engine.state, directory: directory) { return }
        let generation = UUID()
        engine.requireStartAfterManagedRefusal(generation: generation, observedLoss: observedLoss)
        try StateJournal.saveOwned(engine.journalState, directory: directory)
        try StateJournal.writePrivateFile(JSONEncoder().encode(generation), to: refusedResume, directory: directory)
    }

    static func hasManagedRefusal(_ state: ControllerState, directory: URL) throws -> Bool {
        guard state.powerOwnershipResetRequired == true, let generation = state.ownershipGeneration,
              let data = try StateJournal.readPrivateFile(directory.appendingPathComponent(refusedResume)) else { return false }
        return try JSONDecoder().decode(UUID.self, from: data) == generation
    }

    /// A ready endpoint has returned a successful status. Launch at most once,
    /// and never replace a controller that is still taking its initial sample.
    public static func ensure(
        afterUpdate: Bool,
        runtimeDirectory: URL = NightrPaths.runtime,
        pause: @Sendable () async throws -> Void = { try await Task.sleep(nanoseconds: 100_000_000) },
        recoverDesktop: (() async throws -> Void)? = nil,
        launch: @Sendable ([String]) async throws -> Void
    ) async throws {
        let client = ControllerClient(runtimeDirectory: runtimeDirectory)
        try Task.checkCancellation()
        var legacy = false
        do {
            switch try endpoint(client, afterUpdate: afterUpdate, desktop: recoverDesktop != nil) {
            case .ready: return
            case .absent:
                if afterUpdate {
                    let ownership: RuntimeOwnership
                    do { ownership = try RuntimeOwnership(directory: runtimeDirectory, globalLockDirectory: nil) }
                    catch is RuntimeOwnershipBusyError {
                        // Login may already own the journal but not yet have
                        // published its socket. Probe that owner, never replace it.
                        break
                    }
                    legacy = try withExtendedLifetime(ownership) {
                        try StateJournal.loadForReopen(directory: runtimeDirectory).requiresPowerRestoration
                    }
                }
                try Task.checkCancellation()
                try await launch(GUILaunchConfiguration.controllerArguments(afterUpdate: afterUpdate))
            case .starting: break
            }
            try await waitUntilReady(client, afterUpdate: afterUpdate, desktop: recoverDesktop != nil, pause: pause)
        } catch {
            // A Settings launcher exits on a failed resume, before opening
            // the replacement. Reopen its visible setup without confirming resume.
            if afterUpdate, !Task.isCancelled, let recoverDesktop,
               canRecoverDesktop(in: runtimeDirectory, legacy: legacy) || canRecoverLiveDesktop(client) {
                try? await recoverDesktop()
            }
            throw error
        }
    }

    /// A racing login controller can stay alive and serve the visible app.
    /// Require a committed refusal, not just contention on the owner lock.
    public static func canRecoverLiveDesktop(_ client: ControllerClient) -> Bool {
        guard let reply = try? client.request(.init(command: .status)), reply.error == nil,
              let status = reply.status, status.state.desiredEnabled, !status.holding else { return false }
        return (try? hasManagedRefusal(status.state, directory: client.runtimeDirectory)) == true
    }

    private static func canRecoverDesktop(in directory: URL, legacy: Bool) -> Bool {
        // A vanished socket alone does not prove the owner has finished draining.
        guard let ownership = try? RuntimeOwnership(directory: directory) else { return false }
        return withExtendedLifetime(ownership) {
            guard let state = try? StateJournal.load(directory: directory) else { return false }
            if legacy, state.uncleanShutdown, state.requiresPowerRestoration {
                return !state.desiredEnabled || state.powerOwnershipResetRequired == true || state.crashLimitReached
            }
            return (try? hasManagedRefusal(state, directory: directory)) == true
        }
    }

    private static func waitUntilReady(_ client: ControllerClient, afterUpdate: Bool, desktop: Bool,
                                       pause: @Sendable () async throws -> Void) async throws {
        // The first machine sample alone can use a full five-second helper
        // deadline. The installer also budgets for the first and last
        // managed status calls and any visible recovery after refusal.
        let budgetSeconds = 15
        let maxPauses = budgetSeconds * 10
        let deadline = DispatchTime.now() + .seconds(budgetSeconds)
        for attempt in 0...maxPauses {
            try Task.checkCancellation()
            switch try endpoint(client, afterUpdate: afterUpdate, desktop: desktop) {
            case .ready: return
            case .absent:
                // Until a refusal has committed, do not compete with the
                // replacement for the lifetime lock as it opens the socket.
                if afterUpdate, let state = try? StateJournal.load(directory: client.runtimeDirectory), state.desiredEnabled,
                   try hasManagedRefusal(state, directory: client.runtimeDirectory),
                   canRecoverDesktop(in: client.runtimeDirectory, legacy: false) {
                    throw IPCError.invalid(managedResumeMessage)
                }
            case .starting: break
            }
            if DispatchTime.now() >= deadline { break }
            if attempt < maxPauses { try await pause() }
        }
        throw IPCError.invalid("controller did not become ready; open Nightr and run setup")
    }

    private static func endpoint(_ client: ControllerClient, afterUpdate: Bool, desktop: Bool) throws -> Endpoint {
        var request = ControllerRequest(command: .status)
        if afterUpdate {
            request.confirmManagedResume = true
            if desktop { request.offerDesktopHandoff = true }
        }
        let response: ControllerResponse
        do { response = try client.request(request) }
        catch is ControllerUnavailableError { return .absent }
        if response.status == nil, response.error == startingMessage { return .starting }
        if let error = response.error { throw IPCError.invalid(error) }
        guard let status = response.status else { throw IPCError.invalid("controller returned no status") }
        try status.settings.validate()
        if afterUpdate {
            if !status.sample.setupReady && (status.state.desiredEnabled || status.state.requiresPowerRestoration) {
                throw IPCError.invalid(managedResumeMessage)
            }
            if status.state.desiredEnabled, try hasManagedRefusal(status.state, directory: client.runtimeDirectory) {
                throw IPCError.invalid(managedResumeMessage)
            }
        }
        return .ready
    }
}
