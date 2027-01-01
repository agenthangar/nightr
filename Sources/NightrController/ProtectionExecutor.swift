import Foundation
import NightrCore

/// A latest-intent mailbox serializes lease transitions across actor suspension.
/// Stop remains durable immediately while an in-flight bounded acquire is drained.
actor ProtectionExecutor {
    struct RestorationFailure: LocalizedError {
        let cause: Error
        let acquireError: Error?
        init(cause: Error, acquireError: Error? = nil) {
            self.cause = cause; self.acquireError = acquireError
        }
        var displayDeferred: Bool { cause is DisplayRestorationDeferred }
        var message: String {
            let restoration = "Unable to confirm power restoration: \(cause.localizedDescription)"
            if let acquireError { return "\(acquireError.localizedDescription) \(restoration)" }
            return restoration
        }
        var errorDescription: String? { message }
    }

    private let platform: any ControllerPlatform
    private var desired: Settings?
    private var acquireAuthorization: ProtectionAuthorization?
    private var batterySleep: (@Sendable () async -> Int?)?
    private var sleepRequest: Task<Void, Never>?
    private var previousRestorationPending: Bool
    private let runtimeDirectory: URL?
    private var restorationError: RestorationFailure?
    private var retryDeferredDisplay = false
    private var releasedAfterFailedAcquire = false
    private var revision = 0
    private var epoch = 0
    private var draining = false
    private var waiters: [CheckedContinuation<String?, Never>] = []
    private let willRelease: (@Sendable () async -> Void)?
    private let report: @Sendable (Int, Bool, Error?) async -> Void
    init(platform: any ControllerPlatform, previousRestorationPending: Bool = false, runtimeDirectory: URL? = nil,
         willRelease: (@Sendable () async -> Void)? = nil,
         report: @escaping @Sendable (Int, Bool, Error?) async -> Void) {
        self.platform = platform; self.previousRestorationPending = previousRestorationPending; self.report = report
        self.runtimeDirectory = runtimeDirectory; self.willRelease = willRelease
    }
    func submit(_ settings: Settings?, epoch: Int, authorization: ProtectionAuthorization? = nil,
                sleepCutoff: (@Sendable () async -> Int?)? = nil) {
        // The original effect and shutdown may deliver the same cutoff.
        guard epoch >= self.epoch, sleepCutoff == nil || epoch != self.epoch else { return }
        sleepRequest?.cancel()
        acquireAuthorization?.revoke()
        self.epoch = epoch
        // The controller re-evaluates current intent after brightness is
        // confirmed. An acquire already en route cannot supersede this debt.
        if restorationError?.displayDeferred == true {
            authorization?.revoke()
            return
        }
        acquireAuthorization = settings.map { _ in authorization ?? ProtectionAuthorization() }
        desired = settings; batterySleep = sleepCutoff
        revision += 1
        scheduleDrain()
    }
    private func scheduleDrain() {
        guard !draining else { return }
        draining = true
        Task { await drain() }
    }
    func cancelSleep(through epoch: Int) {
        guard epoch >= self.epoch else { return }
        batterySleep = nil
        sleepRequest?.cancel()
    }
    func helperBecameAvailable(epoch: Int) {
        // An Off or paused owner has no acquisition to drive the next check.
        // A real failed live release cannot be settled by readiness.
        guard previousRestorationPending, epoch == self.epoch, desired == nil, batterySleep == nil else { return }
        submit(nil, epoch: epoch)
    }
    func retryDeferredDisplayRestoration(epoch: Int) {
        guard epoch == self.epoch, restorationError?.displayDeferred == true else { return }
        retryDeferredDisplay = true
        scheduleDrain()
    }
    func retire(epoch: Int) {
        guard epoch > self.epoch else { return }
        retryDeferredDisplay = false
        if desired != nil || revision == 0 {
            submit(nil, epoch: epoch)
        } else {
            // Join a started or completed release and retain its result.
            cancelSleep(through: epoch)
            self.epoch = epoch
        }
    }
    @discardableResult func flush() async -> String? {
        guard draining else { return restorationError?.message }
        return await withCheckedContinuation { waiters.append($0) }
    }
    private func confirmDisplayRestored() throws {
        if let runtimeDirectory, try DisplayRestorationStore.load(directory: runtimeDirectory) != nil {
            throw IPCError.invalid("Display brightness has not been restored")
        }
    }
    private func confirmPreviousRestoration() async throws {
        guard previousRestorationPending else { return }
        do { try await platform.confirmPreviousPowerRestoration() }
        catch let deferred as DisplayRestorationDeferred {
            // This confirmation checked the previous helper, too. The next
            // release can settle brightness without rechecking the helper.
            previousRestorationPending = false
            throw deferred
        }
        try confirmDisplayRestored()
        previousRestorationPending = false
    }
    private func release() async -> RestorationFailure? {
        await willRelease?()
        do {
            do { try await platform.releaseProtection() }
            catch is DisplayRestorationDeferred where previousRestorationPending {
                // This adapter has no token for a previous controller's hold.
                // Its local release alone cannot confirm inherited helper cleanup.
                try await confirmPreviousRestoration()
            }
            try await confirmPreviousRestoration()
            try confirmDisplayRestored()
            restorationError = nil
        } catch {
            restorationError = RestorationFailure(cause: error)
        }
        return restorationError
    }
    private func reportDeferred(_ failure: RestorationFailure, epoch: Int) async {
        restorationError = failure
        desired = nil
        acquireAuthorization?.revoke()
        acquireAuthorization = nil
        // This release vetoed sleep for its hold. A later brightness retry is
        // not another decision about that hold, even if it succeeds.
        batterySleep = nil
        releasedAfterFailedAcquire = false
        await report(epoch, false, failure)
    }
    private func drain() async {
        while true {
            let current = revision
            let currentEpoch = epoch
            let target = desired
            if let deferred = restorationError, deferred.displayDeferred {
                if retryDeferredDisplay {
                    retryDeferredDisplay = false
                    let failure = await release()
                    if let failure, failure.displayDeferred {
                        await reportDeferred(.init(cause: failure.cause, acquireError: deferred.acquireError), epoch: epoch)
                    } else {
                        retryDeferredDisplay = false
                        await report(epoch, false, failure)
                    }
                }
            } else if let settings = target, let authorization = acquireAuthorization {
                releasedAfterFailedAcquire = false
                do {
                    try await confirmPreviousRestoration()
                    guard current == revision else { continue }
                    let acquire = try authorization.start { [platform] in
                        try await platform.acquireProtection(settings: settings, authorization: authorization)
                    }
                    defer { authorization.acquisitionFinished() }
                    try await acquire.value
                    // A completed hold can take the newest policy directly. A
                    // partially installed hold throws and needs cleanup below.
                    guard current == revision else { continue }
                    try authorization.check()
                    await report(currentEpoch, true, nil)
                } catch let deferred as DisplayRestorationDeferred {
                    // Preflight did not acquire anything. Retain the obligation
                    // even if Start or Stop superseded this attempt.
                    await reportDeferred(.init(cause: deferred), epoch: currentEpoch)
                } catch {
                    // Every failed acquire is followed by release in this same serial lane.
                    if current != revision, desired == nil { continue }
                    if current == revision { desired = nil; acquireAuthorization = nil }
                    // Report a revocation before slow cleanup. A newer policy
                    // may still depend on this lease; the controller knows if
                    // a release and separate Start have intervened.
                    let revoked = error is PowerLeaseRevocation
                    if revoked { await report(currentEpoch, false, error) }
                    let failure = await release()
                    if let failure, failure.displayDeferred {
                        let acquireError = revoked || error is CancellationError ? nil : error
                        await reportDeferred(.init(cause: failure.cause, acquireError: acquireError), epoch: currentEpoch)
                    } else {
                        releasedAfterFailedAcquire = true
                        if !revoked || (current == revision && failure != nil) {
                            await report(currentEpoch, false, failure.map { $0 as Error } ?? error)
                        }
                    }
                }
            } else {
                // A rejected policy update already released the lease. A
                // concurrent cutoff or retirement must use that same result;
                // a second release could conceal a failed first restoration.
                let failure = releasedAfterFailedAcquire ? restorationError : await release()
                releasedAfterFailedAcquire = false
                if let failure, failure.displayDeferred {
                    await reportDeferred(failure, epoch: currentEpoch)
                } else {
                    if current == revision, failure == nil, let batterySleep {
                        let request = Task { [platform] in
                            guard !Task.isCancelled, await batterySleep() != nil, !Task.isCancelled else { return }
                            await platform.requestBatterySleep(cutoff: batterySleep)
                        }
                        sleepRequest = request
                        await request.value
                        sleepRequest = nil
                    }
                    if current == revision { await report(currentEpoch, false, failure) }
                }
            }
            if current == revision && !retryDeferredDisplay {
                batterySleep = nil
                draining = false
                let completed = waiters; waiters.removeAll(); completed.forEach { $0.resume(returning: restorationError?.message) }
                return
            }
        }
    }
}
