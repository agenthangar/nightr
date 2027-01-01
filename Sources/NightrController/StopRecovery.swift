import Foundation
import NightrCore

public struct RuntimeOwnershipBusyError: Error, LocalizedError, Sendable {
    public var errorDescription: String? { "another Nightr controller already owns this user session" }
    public init() {}
}

/// Stop always targets the current endpoint, including a replacement after update.
/// Only endpoint absence permits the offline path, which acquires the owner lock.
public enum StopRecovery {
    static var retryableStop: ControllerRequest {
        var request = ControllerRequest(command: .stop)
        request.retriesStop = true
        return request
    }
    public static func stop(runtimeDirectory: URL = NightrPaths.runtime,
                            through commands: GUIControllerCommands? = nil) async throws -> ControllerStatus? {
        try await confirm(send: {
            let stop = retryableStop
            if let commands {
                // Stay behind any in-flight GUI Start, including on a retry.
                guard let reply = try await commands.request(stop) else { throw IPCError.invalid("Stop was not delivered") }
                return reply
            }
            return try ControllerClient(runtimeDirectory: runtimeDirectory).request(stop)
        }, offline: {
            try OfflineController.stop(runtimeDirectory: runtimeDirectory)
            return nil
        })
    }
    /// The old socket has accepted a published client's Stop but lost its
    /// ownership before dispatch. Resolve it as a new client, never with the
    /// retired engine. The forwarded request cannot itself be forwarded.
    static func relayStop(runtimeDirectory: URL) async -> ControllerResponse {
        do {
            let status = try await confirm(send: {
                try ControllerClient(runtimeDirectory: runtimeDirectory).request(retryableStop)
            }, offline: {
                // Legacy Stop requires a status. Capture the committed state
                // under the same lock instead of rereading after replacement.
                let state = try OfflineController.stopAndReadState(runtimeDirectory: runtimeDirectory)
                return ControllerStatus(engine: MonitorEngine(state: state, sample: .init(onBattery: nil)))
            })
            return ControllerResponse(status: status)
        } catch { return ControllerResponse(error: error.localizedDescription) }
    }
    static func confirm(attempts: Int = 5,
                        send: @Sendable () async throws -> ControllerResponse,
                        offline: @Sendable () throws -> ControllerStatus?,
                        pause: @Sendable () async throws -> Void = { try await Task.sleep(nanoseconds: 100_000_000) }) async throws -> ControllerStatus? {
        let limit = max(1, attempts)
        for attempt in 0..<limit {
            do {
                let response = try await send()
                if response.status == nil, response.error == ControllerService.stoppingMessage {
                    throw ControllerDisconnectedError()
                }
                if let error = response.error { throw IPCError.invalid(error) }
                guard let status = response.status, !status.state.desiredEnabled else {
                    throw IPCError.invalid("controller did not confirm durable Stop; protection may resume")
                }
                return status
            } catch is ControllerUnavailableError {
                do { return try offline() }
                catch is RuntimeOwnershipBusyError { /* A new owner is publishing its socket. */ }
            } catch is ControllerDisconnectedError {
                // A retiring owner may have accepted the frame but exited before
                // dispatch or reply. Stop is idempotent; revalidate the endpoint.
            }
            if attempt + 1 < limit { try await pause() }
        }
        throw IPCError.invalid("Stop could not be confirmed during controller handoff; run `nightr stop` again")
    }
}
