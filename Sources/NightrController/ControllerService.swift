import Foundation
import NightrCore
#if canImport(OSLog)
import OSLog
#endif
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

// Capture notifications synchronously, before a callback's Task can race the
// first sample. The owner consumes them in delivery order, including on startup.
private final class SystemEventInbox: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [MonitorEvent] = []
    func append(_ event: MonitorEvent) {
        lock.withLock { events.append(event) }
    }
    func next() -> MonitorEvent? {
        lock.withLock { events.isEmpty ? nil : events.removeFirst() }
    }
}

public actor ControllerService {
    static let stoppingMessage = "controller stopping"
    private let platform: any ControllerPlatform
    private let settingsStore: SettingsStore
    private let runtimeDirectory: URL
    private var ownership: RuntimeOwnership?
    private var socket: ControllerSocket?
    private var engine: MonitorEngine
    private var timer: Task<Void, Never>?
    private var activityRead: Task<(AgentObservation, ActivityObservation), Never>?
    private var activityDrain: Task<Void, Never>?
    private var activityGeneration = 0
    private var operations: [UUID: Task<Void, Never>] = [:]
    private var cancellationBarrier: (requested: Task<Void, Never>, drained: Task<Void, Never>)?
    private var socketGeneration = 0
    private var protection: ProtectionExecutor?
    // Settings can change before the helper accepts the new lease policy.
    // Keep the confirmed policy until that update succeeds or the hold ends.
    private var confirmedProtection: Settings?
    // A new acquire can be reserved while an earlier release is still settling.
    private var releasePending = false
    private var protectionEpoch = 0
    private var protectionAuthorization: ProtectionAuthorization?
    private struct BatteryCutoff {
        let epoch: Int
        var threshold: Int
        let evidence: BatteryReleaseEvidence
    }
    private var batteryCutoff: BatteryCutoff?
    private var desktopPolicyAtStart: UUID?
    private var desktopHandoffUntil: ContinuousClock.Instant?
    private var protectionMessage: String?
    private var restorationMessage: String?
    private var controllerRestartRequired = false
    private var starting = false
    private var running = false
    private var shutdownTask: Task<ControllerResponse, Never>?
    private var persistenceError: String?
    private var inferenceLeases = InferenceLeases()
    private var rawSample = MachineSample()
    private var sampleRevision = 0
    private let systemEvents = SystemEventInbox()
    public init(platform: any ControllerPlatform, settingsStore: SettingsStore = SettingsStore(), runtimeDirectory: URL = NightrPaths.runtime) throws {
        self.platform = platform; self.settingsStore = settingsStore; self.runtimeDirectory = runtimeDirectory
        engine = MonitorEngine(settings: try settingsStore.load())
    }
    public func start(afterDesktopInstall: Bool = false, afterUpdate: Bool = false,
                      foregroundStop: ForegroundStopSignal? = nil,
                      desktopIsExiting: (@MainActor @Sendable () -> Bool)? = nil) async throws {
        guard !running else { return }
        guard hasFinishedShutdown() else { throw IPCError.invalid("controller is already starting or stopping") }
        ownership = try RuntimeOwnership(directory: runtimeDirectory)
        desktopHandoffUntil = nil
        socketGeneration += 1
        let generation = socketGeneration
        var refusedAfterCleanRestoration = false
        do {
            let state = try afterUpdate ? StateJournal.loadForReopen(directory: runtimeDirectory)
                                        : StateJournal.load(directory: runtimeDirectory)
            if !state.desiredEnabled, state.pause == .stopped {
                _ = try StateJournal.startIntent(directory: runtimeDirectory, migrateLegacyStop: true)
            }
            let saved = try settingsStore.loadForRun()
            engine = MonitorEngine(settings: saved.settings, state: state)
            desktopPolicyAtStart = saved.desktopID
            engine.reserveStartup()
            // The initial sample can wait on the helper. Accept Stop as soon as
            // this owner has the journal, before any protection can be acquired.
            starting = true
            socket = try ControllerSocket(directory: runtimeDirectory) { [weak self, runtimeDirectory] request, peer in
                let reply = await self?.request(request, peer: peer, generation: generation)
                    ?? ControllerResponse(error: Self.stoppingMessage)
                if request.command == .stop, request.retriesStop != true,
                   reply.status == nil, reply.error == Self.stoppingMessage {
                    return await StopRecovery.relayStop(runtimeDirectory: runtimeDirectory)
                }
                return reply
            }
            // Sampling can start work independently of protection. Its witness
            // survives power restoration and a legacy rewrite of state.json.
            try StateJournal.beginLifecycle(engine.state, directory: runtimeDirectory)
            recordPendingWakeTransitions()
            foregroundStop?.observeStartupStop { [weak self] in
                Task { await self?.stopDuringStartup(generation: generation) }
            }
            defer { foregroundStop?.observeStartupStop(nil) }
            if afterUpdate && state.requiresPowerRestoration {
                // A 0.1.5 lifecycle commit precedes release, even when enabled.
                // Keep accepting Stop, but verify cleanup before readiness.
                do { try await platform.confirmPreviousPowerRestoration() }
                catch let deferred as DisplayRestorationDeferred { throw deferred }
                catch {
                    // A refused managed resume must not turn into an automatic
                    // Start when the user approves setup in the visible app.
                    if engine.state.desiredEnabled { try recordManagedResumeRefusal() }
                    throw error
                }
                engine.setPowerRestorationPending(false)
            }
            let initialActivity = activityGeneration
            var initialSample = await sampleMachine(foregroundStop: foregroundStop)
            if afterUpdate, engine.state.desiredEnabled, initialSample.setupReady {
                // A verified package must not acquire even briefly on the basis
                // of a reachable but disabled or blocked daemon.
                initialSample.setupReady = await platform.managedHelperReady()
                if let loss = await platform.powerOwnershipLoss() { initialSample.powerOwnershipLoss = loss }
            }
            let exiting = await desktopIsExiting?() == true
            // Settings can commit while sampling or verifying the helper,
            // even before the desktop can deliver its tagged notification.
            try reconcileStartupSettings()
            recordPendingWakeTransitions()
            try Task.checkCancellation()
            // The sample can resume on this actor before the signal's Task.
            // Check the synchronous latch before bootstrap can resume saved work.
            if foregroundStop?.requested == true, engine.state.lastStopID == state.lastStopID {
                stopDuringStartup(generation: generation)
            }
            if engine.awaitingNormalWake || initialActivity != activityGeneration { initialSample.discardActivity() }
            rawSample = initialSample; inferenceLeases.clear()
            engine.setInitialSample(initialSample)
            // Stop can commit while the helper sample is in flight. A stopped
            // replacement has no protection to resume, even without its helper.
            if afterUpdate, engine.state.desiredEnabled, !initialSample.setupReady {
                try recordManagedResumeRefusal()
                refusedAfterCleanRestoration = true
                throw IPCError.invalid(ControllerStartup.managedResumeMessage)
            }
            let previousRestorationPending = engine.state.requiresPowerRestoration
            releasePending = previousRestorationPending
            protection = ProtectionExecutor(platform: platform, previousRestorationPending: previousRestorationPending,
                                            runtimeDirectory: runtimeDirectory, willRelease: { [weak self] in
                await self?.noteReleaseStarted()
            }) { [weak self] epoch, holding, error in
                await self?.protectionChanged(epoch: epoch, holding: holding, error: error)
            }
            starting = false; running = true
            if exiting {
                // A logout during the first sample must drain any inherited
                // restoration, but must not acquire protection on the way out.
                engine.observePowerOwnershipLoss(initialSample.powerOwnershipLoss)
                await shutdown(preserveIntent: true)
                return
            }
            // Both package reopen paths use the saved intent without imposing the
            // login preference. Bootstrap still applies saved pauses and safety gates.
            await send(.bootstrap(wasUnclean: state.uncleanShutdown, afterDesktopInstall: afterDesktopInstall || afterUpdate))
            guard running, generation == socketGeneration else { return }
            // Even an Off or paused replacement can own a display recovery.
            if previousRestorationPending && !engine.holding {
                await protection?.submit(nil, epoch: protectionEpoch)
                guard running, generation == socketGeneration else { return }
            }
            timer = Task { [weak self] in
                while !Task.isCancelled {
                    do { try await Task.sleep(nanoseconds: 1_000_000_000) } catch { return }
                    guard let self else { return }
                    await self.periodicTick()
                }
            }
        } catch {
            var failure = error
            if !refusedAfterCleanRestoration {
                starting = false; socket?.stop()
            }
            running = false; protection = nil
            await activityDrain?.value
            await platform.drainSampling()
            if refusedAfterCleanRestoration {
                // No hold or controller operation ever started. Keep accepting
                // Stop and wake notifications until sampling has drained.
                recordPendingWakeTransitions()
                _ = engine.handle(.lifecycleStopped, now: Date())
                if let detail = persist(finished: true) { failure = IPCError.invalid(detail) }
                starting = false; socket?.stop()
            }
            ownership = nil
            await socket?.waitForReplies()
            throw failure
        }
    }
    private func reconcileStartupSettings() throws {
        if let policy = try settingsStore.desktopPolicy(), policy.id != desktopPolicyAtStart {
            guard let settings = policy.settings else { throw SettingsError.invalid("Settings changed during startup. Try again.") }
            engine.setBootstrapSettings(settings)
            desktopPolicyAtStart = policy.id
        }
    }
    private func recordManagedResumeRefusal(observedLoss: UUID? = nil) throws {
        rawSample.setupReady = false
        if let observedLoss { rawSample.powerOwnershipLoss = observedLoss }
        try ControllerStartup.requireStartAfterRefusal(&engine, directory: runtimeDirectory, observedLoss: observedLoss)
    }
    private func confirmManagedResume(generation: Int, desktop: Bool) async throws -> ControllerResponse {
        if controllerRestartRequired {
            return .init(status: status(), error: persistenceError ?? UnacknowledgedPowerAcquire.recoveryMessage)
        }
        if engine.state.desiredEnabled {
            let stop = engine.state.lastStopID
            let wasReady = engine.sample.setupReady
            let displayWasDeferred = engine.displayRestorationDeferred
            let readinessEpoch = protectionEpoch
            let ready = await platform.managedHelperReady()
            // A racing login owner can still have a negative idle sample from
            // before approval. The signed check refreshed its platform cache.
            // Recheck registration and power without starting activity probes.
            let revision = sampleRevision
            var refresh: MachineSample?
            if ready, !wasReady, !engine.sample.setupReady, running, generation == socketGeneration,
               engine.state.desiredEnabled, stop == engine.state.lastStopID {
                refresh = await platform.sample()
            }
            let loss = await platform.powerOwnershipLoss()
            await deliverSystemEvents()
            guard running, generation == socketGeneration else { return .init(error: Self.stoppingMessage) }
            if controllerRestartRequired {
                return .init(status: status(), error: persistenceError ?? UnacknowledgedPowerAcquire.recoveryMessage)
            }
            // Stop remains available throughout the RPC. Its receipt also
            // distinguishes an intervening Stop followed by a different run.
            if engine.state.desiredEnabled {
                guard stop == engine.state.lastStopID else {
                    return .init(status: status(), error: "Protection changed during the update. Check its current status.")
                }
                // Don't overwrite an observation delivered during the
                // refresh. The bounded launcher will check this owner again.
                if refresh != nil, revision != sampleRevision { return .init(error: ControllerStartup.startingMessage) }
                if !ready || !(refresh?.setupReady ?? engine.sample.setupReady) {
                    // The check may overlap release and its local display veto.
                    // Wait for that result before interpreting a negative helper check.
                    if displayWasDeferred || engine.displayRestorationDeferred ||
                       (releasePending && restorationMessage == nil) || readinessEpoch != protectionEpoch {
                        await applyPowerOwnershipObservation(loss)
                        guard running, generation == socketGeneration else { return .init(error: Self.stoppingMessage) }
                        return managedRestorationPendingResponse()
                    }
                    desktopHandoffUntil = nil
                    do { try recordManagedResumeRefusal(observedLoss: loss) }
                    catch {
                        // A journal error must not leave a stale lease running.
                        await send(.ownershipLost)
                        throw error
                    }
                    // The ordinary login owner might even be holding. Revoke
                    // queued work and release through the usual ordered lane.
                    await send(.ownershipLost)
                    return .init(status: status(), error: persistenceError ?? ControllerStartup.managedResumeMessage)
                }
                if let refresh {
                    guard try !ControllerStartup.hasManagedRefusal(engine.state, directory: runtimeDirectory) else {
                        return .init(status: status(), error: ControllerStartup.managedResumeMessage)
                    }
                    // Approval can end a safety pause before the first hold.
                    // A desktop Save may have committed ahead of its IPC.
                    if engine.state.pause == .setup || engine.state.pause == .battery {
                        try reconcileStartupSettings()
                    }
                    var sample = refresh
                    sample.agentObservation = rawSample.agentObservation
                    sample.agentActive = rawSample.agentActive
                    sample.activity = rawSample.activity
                    sample.powerOwnershipLoss = loss ?? refresh.powerOwnershipLoss ?? rawSample.powerOwnershipLoss
                    if let error = await send(.tick(sample)) { return .init(status: status(), error: error) }
                    guard running, generation == socketGeneration else { return .init(error: Self.stoppingMessage) }
                } else if let loss, loss != engine.state.lastPowerOwnershipLoss {
                    await applyPowerOwnershipObservation(loss)
                    guard running, generation == socketGeneration else { return .init(error: Self.stoppingMessage) }
                }
            }
        }
        if engine.state.desiredEnabled, try ControllerStartup.hasManagedRefusal(engine.state, directory: runtimeDirectory) {
            return .init(status: status(), error: ControllerStartup.managedResumeMessage)
        }
        // A fresh status or a queued acquire cannot certify a pending release.
        if releasePending || engine.displayRestorationDeferred {
            return managedRestorationPendingResponse()
        }
        if engine.canResumeBootstrapLoginPause {
            // A racing ordinary owner evaluated the login preference. Re-run
            // the normal safety checks without treating confirmation as Start.
            try reconcileStartupSettings()
            engine.resumeBootstrapLoginPause(now: Date())
            if let error = await send(.tick(rawSample), replayingSample: true) {
                return .init(status: status(), error: error)
            }
            guard running, generation == socketGeneration else { return .init(error: Self.stoppingMessage) }
        }
        if controllerRestartRequired {
            return .init(status: status(), error: persistenceError ?? UnacknowledgedPowerAcquire.recoveryMessage)
        }
        if releasePending || (!engine.holding && engine.state.requiresPowerRestoration) {
            return managedRestorationPendingResponse()
        }
        if desktop, persistenceError == nil, engine.sample.setupReady || !engine.state.requiresPowerRestoration {
            // Only the verified Settings installer requests this one-shot offer.
            // The published launcher can take five seconds to close old windows.
            desktopHandoffUntil = .now.advanced(by: .seconds(15))
        }
        return .init(status: status(), error: persistenceError)
    }
    private func managedRestorationPendingResponse() -> ControllerResponse {
        if let error = persistenceError ?? restorationMessage { return .init(status: status(), error: error) }
        return .init(error: ControllerStartup.startingMessage)
    }
    private func stopDuringStartup(generation: Int) {
        guard generation == socketGeneration, starting else { return }
        _ = recordStop()
        if activityRead != nil { pauseActivity() }
    }
    private func periodicTick() async {
        // Activity can suspend after power was read. Never carry an earlier
        // lease's AC, readiness or ownership across a protection transition.
        // Take a new reading on the next tick instead.
        let epoch = protectionEpoch
        let activity = activityGeneration
        let revision = sampleRevision
        var sample = await sampleMachine()
        await deliverSystemEvents()
        guard !Task.isCancelled, running, epoch == protectionEpoch, revision == sampleRevision else { return }
        if activity != activityGeneration { sample.discardActivity() }
        await send(.tick(sample))
    }
    private func sampleMachine(foregroundStop: ForegroundStopSignal? = nil) async -> MachineSample {
        var sample = await platform.sample()
        // Sleep may have arrived while waiting for the helper. Don't start an
        // independent probe until the controller has processed that transition.
        if starting { recordPendingWakeTransitions() }
        else { await deliverSystemEvents() }
        guard !Task.isCancelled, foregroundStop?.requested != true, !engine.awaitingNormalWake, activityDrain == nil,
              let sampler = platform.activitySampler else { return sample }
        let checkAgent = !engine.forceMode
        let read = Task { await sampler.snapshot(checkAgentActivity: checkAgent) }
        activityRead = read
        let (agent, telemetry) = await read.value
        // A sleep/wake pair can finish while a completed snapshot is still
        // queued for delivery. Cancellation alone cannot invalidate its value.
        guard activityRead == read else { return sample }
        activityRead = nil
        guard !read.isCancelled, !engine.awaitingNormalWake else { return sample }
        sample.agentObservation = agent
        sample.agentActive = agent == .active
        sample.activity = telemetry
        return sample
    }
    private func pauseActivity() {
        activityGeneration += 1
        rawSample.discardActivity()
        guard platform.activitySampler != nil, activityDrain == nil else { return }
        let read = activityRead
        activityRead = nil
        read?.cancel()
        // A snapshot can be between its two refreshes. Join it before draining
        // those workers, without making protection release wait for either.
        activityDrain = Task {
            _ = await read?.value
            await platform.drainSampling()
            activityDrain = nil
        }
    }
    public func isRunning() -> Bool { running }
    /// Accepted frames may still contain a legacy Stop. Keep the process alive
    /// for their bounded replies after releasing the ownership locks.
    public func hasFinishedShutdown() -> Bool {
        ownership == nil && socket?.hasPendingReplies != true
    }
    public func status() -> ControllerStatus {
        if controllerRestartRequired {
            let guidance = !running && !engine.state.desiredEnabled
                ? "Stop saved. Power restoration is unconfirmed. Once the controller stops, reopen Nightr and choose Start protection, or run `nightr start`."
                : UnacknowledgedPowerAcquire.recoveryMessage
            var status = ControllerStatus(engine: engine, message: persistenceError ?? guidance, holding: false, controllerRestartRequired: true)
            status.verificationEligible = false
            return status
        }
        let recovering = engine.state.desiredEnabled && engine.state.ownershipRecoveryPending == true
        let guidance = recovering ? PowerLeaseRevocation.ownershipMessage : nil
        var restoration = restorationMessage
        if let message = restoration, engine.displayRestorationDeferred, recovering, engine.state.powerOwnershipResetRequired == true {
            restoration = "\(message) \(PowerLeaseRevocation.ownershipMessage)"
        }
        return ControllerStatus(engine: engine, message: persistenceError ?? restoration ?? protectionMessage ?? guidance,
                                holding: confirmedProtection != nil && engine.holding)
    }
    public func request(_ request: ControllerRequest, peer: ControllerPeer? = nil) async -> ControllerResponse {
        await self.request(request, peer: peer, generation: socketGeneration)
    }
    private func request(_ request: ControllerRequest, peer: ControllerPeer?, generation: Int) async -> ControllerResponse {
        guard request.version == ControllerRequest.version else { return ControllerResponse(error: "incompatible controller protocol") }
        let startupSave = starting && request.command == .applySettings
        if generation == socketGeneration, starting, !startupSave {
            guard request.command == .stop else { return ControllerResponse(error: ControllerStartup.startingMessage) }
            stopDuringStartup(generation: generation)
            return ControllerResponse(status: status(), error: persistenceError)
        }
        let duringShutdown = shutdownTask != nil && (request.command == .stop || request.command == .applySettings)
        guard generation == socketGeneration, running || duringShutdown || startupSave else {
            return ControllerResponse(error: Self.stoppingMessage)
        }
        do {
            if request.command == .start || request.command == .beginForce {
                if controllerRestartRequired {
                    return .init(status: status(), error: persistenceError ?? UnacknowledgedPowerAcquire.recoveryMessage)
                }
                if request.command == .start, let source = request.configSource {
                    _ = try settingsStore.targetForRun(configSource: source)
                }
                let current = try StateJournal.startIntent(directory: runtimeDirectory)
                // A missing observation isn't proof of an empty history: the
                // surviving client may predate both this owner and its last Stop.
                guard let intent = request.startIntent, intent.lastStop == current.lastStop,
                      engine.state.lastStopID == nil || engine.state.lastStopID?.uuidString == current.lastStop else {
                    let error = request.startIntent == nil
                        ? "This client predates the last Stop. Reopen the updated Nightr client to start protection."
                        : "A later Stop cancelled this request. Choose Start to enable protection."
                    return ControllerResponse(status: status(), error: error)
                }
                // Also check the live observation: an unsuccessful journal
                // write cannot make a previous reset safe to acknowledge.
                guard intent.lastPowerOwnershipLoss == current.lastPowerOwnershipLoss,
                      current.lastPowerOwnershipLoss == engine.state.ownershipIntent else {
                    return ControllerResponse(status: status(), error: "Power protection was revoked. Choose Start to regain protection.")
                }
                guard intent.lastCrashLimit == current.lastCrashLimit,
                      current.lastCrashLimit == engine.state.lastCrashLimit else {
                    return ControllerResponse(status: status(), error: "Nightr reached its restart limit. Choose Start to restore protection.")
                }
            }
            var requestError: String?
            var inferenceToken: UUID?
            switch request.command {
            case .status:
                if request.confirmManagedResume == true {
                    return try await confirmManagedResume(generation: generation, desktop: request.offerDesktopHandoff == true)
                }
                if request.claimDesktopHandoff == true, let until = desktopHandoffUntil {
                    desktopHandoffUntil = nil
                    var reply = ControllerResponse(status: status(), error: persistenceError)
                    reply.desktopHandoff = persistenceError == nil && !releasePending && ContinuousClock.now < until
                    return reply
                }
            case .start, .beginForce:
                let force = request.command == .beginForce
                // Matching the last reset is necessary, but only Start can
                // acknowledge it. Stop can leave that requirement behind Off.
                guard !force || !engine.forceRequiresStart else {
                    return ControllerResponse(status: status(), error: "Choose Start to restore protection before using Force mode.")
                }
                let newRun = !engine.state.desiredEnabled || engine.state.pause == .loginOptOut
                let options = force ? nil : request.runOptions
                if newRun || options != nil {
                    // CLI / MCP validate before bootstrapping, but that snapshot
                    // can predate a desktop Save. Pair the receipt with its own
                    // defaults and reapply only the user's explicit switches.
                    let saved = try settingsStore.loadForRun(configSource: force ? nil : request.configSource)
                    let requested: Settings
                    if let options {
                        requested = options.isEmpty ? saved.settings : try CLIOptions.applying(options, to: saved.settings)
                    } else {
                        requested = force ? saved.settings : request.settings ?? saved.settings
                    }
                    try requested.validate()
                    if newRun {
                        desktopPolicyAtStart = saved.desktopID
                        engine.resetForRun(settings: requested)
                    } else if requested != engine.settings {
                        return ControllerResponse(error: "monitor is already running with different settings; stop it first")
                    }
                } else if !force, let requested = request.settings, requested != engine.settings {
                    return ControllerResponse(error: "monitor is already running with different settings; stop it first")
                }
                requestError = await send(force ? .beginForce : .start)
            case .endForce: requestError = await send(.endForce)
            case .stop: requestError = await send(.stop)
            case .applySettings:
                guard let settings = request.settings else { return ControllerResponse(error: "settings required") }
                try settings.validate()
                // A surviving 0.1.5 window cannot identify its commit. Even
                // matching defaults may predate explicit options for this run.
                guard let id = request.desktopSaveID else {
                    return ControllerResponse(status: status(), error: "Reopen the updated Nightr app and save Settings again to apply them to this run.")
                }
                guard let policy = try settingsStore.desktopPolicy(), policy.id == id else {
                    return ControllerResponse(status: status(), error: "Newer settings were saved. Reopen Settings.")
                }
                // Start has already accounted for this Save, including any
                // intervening CLI defaults and explicit options for this run.
                if id == desktopPolicyAtStart { return ControllerResponse(status: status()) }
                guard policy.cutoff == (settings.batteryProtection ? settings.batteryBelow : nil) else {
                    return ControllerResponse(status: status(), error: "Newer battery settings were saved. Reopen Settings.")
                }
                if starting {
                    // Acknowledge this generation without evaluating a
                    // synthetic initial sample or clearing a concurrent Stop.
                    engine.setBootstrapSettings(policy.settings ?? settings)
                    desktopPolicyAtStart = id
                } else {
                    requestError = await send(.settings(settings))
                }
            case .retryNow: requestError = await send(.retryNow)
            case .tryAgain: requestError = await send(.tryAgain)
            case .skipFallback: requestError = await send(.skipFallback)
            case .inferenceBegin, .inferenceHeartbeat, .inferenceEnd:
                guard running, let peer, peer.uid == getuid(), engine.inferenceEligible else { return ControllerResponse(error: "local inference is disabled or protection is paused; producer cannot start protection") }
                let uptime = ProcessInfo.processInfo.systemUptime
                switch request.command {
                case .inferenceBegin:
                    guard let metadata = request.inference else { return ControllerResponse(error: "inference metadata required") }
                    inferenceToken = try inferenceLeases.begin(metadata, peer: peer, uptime: uptime)
                case .inferenceHeartbeat:
                    guard let token = request.inferenceToken else { return ControllerResponse(error: "inference token required") }
                    try inferenceLeases.heartbeat(token, peer: peer, uptime: uptime); inferenceToken = token
                case .inferenceEnd:
                    guard let token = request.inferenceToken else { return ControllerResponse(error: "inference token required") }
                    try inferenceLeases.end(token, peer: peer, uptime: uptime)
                default: break
                }
                requestError = await send(.tick(rawSample), replayingSample: true)
            case .prepareUpdate:
                if request.onlyIfStopped == true {
                    guard !engine.state.desiredEnabled, !engine.forceMode, !engine.holding,
                          !controllerRestartRequired, persistenceError == nil else {
                        return .init(status: status(), error: persistenceError ??
                            "Choose Stop and Quit or run nightr stop before retrying setup.")
                    }
                    // Reserve the shutdown before suspending. A Start winning
                    // the actor first must keep its controller and protection.
                    var reply = await beginShutdown(preserveIntent: true).value
                    if let error = reply.error, persistenceError == nil,
                       reply.status?.state.requiresPowerRestoration == true {
                        reply.error = error + " The stopped controller has closed. Retry the same setup command to check for safe helper repair."
                    }
                    return reply
                }
                return await drain(preserveIntent: true)
            }
            return ControllerResponse(status: status(), error: requestError ?? persistenceError, inferenceToken: inferenceToken)
        } catch { return ControllerResponse(error: error.localizedDescription) }
    }
    public nonisolated func receiveSystemEvent(_ event: MonitorEvent) {
        switch event {
        case .sleep, .maintenanceWake, .normalWake, .pathChanged: systemEvents.append(event)
        default: return
        }
        Task { await deliverSystemEvents() }
    }
    private func deliverSystemEvents() async {
        // The observer is installed before start(). Leave these events queued
        // until this instance owns the journal. Discard post-retirement events.
        guard socketGeneration > 0 else { return }
        while let event = systemEvents.next() { await send(event) }
    }
    private func recordPendingWakeTransitions() {
        while let event = systemEvents.next() { recordWakeTransition(event) }
    }
    private func recordWakeTransition(_ event: MonitorEvent) {
        switch event {
        case .sleep, .maintenanceWake:
            if starting { pauseActivity() }
            if case .sleep = event { engine.recordSleep(maintenance: false) }
            else { engine.recordSleep(maintenance: true) }
        case .normalWake:
            // A new owner can receive didWake even if no owner saw willSleep.
            // This is the notification itself, not a sampled display inference.
            if starting { pauseActivity() }
            engine.recordNormalWake(now: Date())
        default: return
        }
        _ = persist()
    }
    @discardableResult public func send(_ event: MonitorEvent) async -> String? {
        await send(event, replayingSample: false)
    }
    private func send(_ event: MonitorEvent, replayingSample: Bool) async -> String? {
        if starting {
            recordWakeTransition(event)
            return ControllerStartup.startingMessage
        }
        guard running else {
            guard shutdownTask != nil else { return Self.stoppingMessage }
            switch event {
            case .stop:
                let failure = recordStop()
                await retireProtection()
                return failure
            case .tick(let sample), .sample(let sample, _):
                if batteryCutoff != nil, sample.batteryReading.onBattery == false { await retireProtection() }
            case .settings(let settings):
                // Only an outstanding cutoff can change during shutdown.
                // The replacement loads the rest of the saved preferences.
                if batteryCutoff != nil {
                    if settings.batteryProtection { batteryCutoff?.threshold = settings.batteryBelow }
                    else { await retireProtection() }
                }
            case .sleep, .maintenanceWake:
                recordWakeTransition(event)
                if batteryCutoff != nil { await retireProtection() }
            case .normalWake: recordWakeTransition(event)
            case .ownershipLost:
                if batteryCutoff != nil { await retireProtection() }
            default: break
            }
            return Self.stoppingMessage
        }
        if controllerRestartRequired {
            switch event {
            case .start, .beginForce:
                return persistenceError ?? UnacknowledgedPowerAcquire.recoveryMessage
            case .stop:
                // Acknowledge the durable Stop within its ordinary socket
                // deadline. Retirement still drains work and keeps the dirty
                // power record for the replacement to verify.
                if let failure = recordStop() { return failure }
                _ = beginShutdown(preserveIntent: true)
                return nil
            default: break
            }
        }
        let generation = socketGeneration
        let now = Date()
        let effectiveEvent: MonitorEvent
        var observedAC = false
        var helperBecameAvailable = false
        var retryDisplay = false
        switch event {
        case .tick(let sample), .sample(let sample, _):
            // Inference IPC re-evaluates activity using cached power. It cannot
            // cancel a more recent low reading obtained by the lease renewer.
            if !replayingSample { sampleRevision += 1 }
            observedAC = !replayingSample && sample.batteryReading.onBattery == false
            helperBecameAvailable = !replayingSample && !rawSample.setupReady && sample.setupReady
            retryDisplay = !replayingSample
            rawSample = sample
            if engine.awaitingNormalWake { rawSample.discardActivity() }
            var effective = rawSample
            effective.activity = inferenceLeases.adding(to: rawSample.activity, now: now, uptime: ProcessInfo.processInfo.systemUptime)
            if case .sample(_, let rejected) = event {
                effectiveEvent = .sample(effective, ownershipRejected: rejected)
            } else { effectiveEvent = .tick(effective) }
        case .sleep, .maintenanceWake, .normalWake:
            pauseActivity()
            inferenceLeases.clear(); effectiveEvent = event
        case .stop, .ownershipLost, .bootstrap, .crashed, .login:
            inferenceLeases.clear(); engine.replaceActivityObservation(rawSample.activity); effectiveEvent = event
        case .settings(let settings):
            if !settings.localInference { inferenceLeases.clear(); engine.replaceActivityObservation(rawSample.activity) }; effectiveEvent = event
        case .start, .beginForce:
            retryDisplay = true; effectiveEvent = event
        default: effectiveEvent = event
        }
        let installedCutoff = confirmedProtection.flatMap { $0.batteryProtection ? $0.batteryBelow : nil }
        let effects = engine.handle(effectiveEvent, now: now, pendingRelease: observedAC ? nil : batteryCutoff?.evidence,
                                    installedBatteryCutoff: installedCutoff)
        // End Force can restore Off or login opt-out, even in the middle of a
        // release. Neither is a new Stop. Cancel the old hold's sleep decision
        // only on an actual cancellation event, independently of future intent.
        let stopping: Bool
        if case .stop = effectiveEvent { stopping = true } else { stopping = false }
        let releaseCutoff = stopping || engine.awaitingNormalWake ? nil : engine.enabledBatteryCutoff
        let cutoff = observedAC ? nil : releaseCutoff
        let cancelBatterySleep = batteryCutoff != nil && cutoff == nil
        if let cutoff { batteryCutoff?.threshold = cutoff }
        if !engine.inferenceEligible { inferenceLeases.clear(); engine.replaceActivityObservation(rawSample.activity) }
        if cancelBatterySleep { batteryCutoff = nil }
        if effects.contains(where: { effect in
            switch effect { case .acquireHold, .releaseHold, .releaseHoldForBattery: return true; default: return false }
        }) {
            protectionAuthorization?.revoke()
            protectionAuthorization = nil
            batteryCutoff = nil; protectionEpoch += 1
        }
        let acquiring = engine.holding && effects.contains(.acquireHold(engine.settings))
        if acquiring { engine.setPowerRestorationPending(true) }
        let transitionEpoch = protectionEpoch
        // Desired intent and consumed attempt reservations reach disk before any external effect.
        if let failure = persist(stopping: stopping) {
            if !stopping { _ = engine.handle(.stop, now: Date()) }
            let cancellation = beginPlatformCancellation()
            protectionAuthorization?.revoke()
            protectionAuthorization = nil
            batteryCutoff = nil; confirmedProtection = nil
            releasePending = true
            protectionEpoch += 1; await protection?.submit(nil, epoch: protectionEpoch)
            await cancellation.value
            return failure
        }
        // Capture the authorized cutoff before cancellation (the first effect can
        // suspend). Shutdown may have to deliver the release on this event's behalf.
        if let threshold = effects.lazy.compactMap({ effect -> Int? in
            if case .releaseHoldForBattery(let cutoff) = effect { return cutoff }
            return nil
        }).first {
            releasePending = true
            if confirmedProtection != nil, confirmsLowBattery(engine.sample, below: threshold),
               let enabledCutoff = cutoff {
                batteryCutoff = BatteryCutoff(epoch: transitionEpoch, threshold: enabledCutoff, evidence: .confirmedLow)
                #if canImport(OSLog)
                if let percent = engine.sample.batteryPercent {
                    Logger(subsystem: "ai.nightr", category: "battery").notice("battery-cutoff percent=\(percent, privacy: .public) cutoff=\(threshold, privacy: .public)")
                }
                #endif
            }
            confirmedProtection = nil
        } else if effects.contains(.releaseHold) {
            releasePending = true
            // Even the tick ending a hold can read AC before a renewal
            // detects low charge. Join it and consult the platform's ordered
            // observations, just as for managed retirement.
            if confirmedProtection != nil, let releaseCutoff {
                batteryCutoff = BatteryCutoff(epoch: transitionEpoch, threshold: releaseCutoff, evidence: .awaitingLease)
            }
            confirmedProtection = nil
        }
        // Retire this event's operations once, before any actor suspension.
        // A new Start can then enqueue work behind this exact barrier without
        // a resumed cancellation reaching forward into the new run.
        let cancellation = effects.contains(.cancelOperations) ? beginPlatformCancellation() : nil
        if cancelBatterySleep {
            // Cancel sleep, not the original release or its restoration report.
            await protection?.cancelSleep(through: transitionEpoch)
        }
        await cancellation?.value
        if retryDisplay, engine.displayRestorationDeferred, !controllerRestartRequired, running,
           generation == socketGeneration, transitionEpoch == protectionEpoch {
            await protection?.retryDeferredDisplayRestoration(epoch: transitionEpoch)
        } else if helperBecameAvailable, !controllerRestartRequired, running, generation == socketGeneration, transitionEpoch == protectionEpoch,
           engine.state.requiresPowerRestoration, !engine.holding, batteryCutoff == nil {
            await protection?.helperBecameAvailable(epoch: transitionEpoch)
        }
        for effect in effects {
            guard running, generation == socketGeneration else { break }
            switch effect {
            case .persist, .cancelOperations: break
            case .releaseHold, .releaseHoldForBattery:
                if transitionEpoch == protectionEpoch && !engine.holding {
                    if let batteryCutoff { await submitBatteryCutoff(batteryCutoff) }
                    else { await protection?.submit(nil, epoch: transitionEpoch) }
                }
            case .acquireHold(let settings):
                if transitionEpoch == protectionEpoch && engine.holding && settings == engine.settings {
                    let authorization = ProtectionAuthorization(acknowledgedOwnershipLoss: engine.acknowledgedPowerOwnershipLoss) { [weak self] in
                        await self?.allowsLocalProtectionEffects(epoch: transitionEpoch) == true
                    }
                    protectionAuthorization = authorization
                    await protection?.submit(settings, epoch: transitionEpoch, authorization: authorization)
                }
            case .verifyInternet(let token, let timeout):
                guard engine.verificationEligible, engine.verificationToken == token else { continue }
                operations[token] = Task { [weak self] in guard let self else { return }; await self.performVerification(token: token, timeout: timeout) }
            case .joinHotspot(let token, let ssid, let timeout):
                guard engine.verificationEligible, engine.joinToken == token else { continue }
                let prompt = effects.contains(.promptHotspot)
                operations[token] = Task { [weak self] in
                    await self?.performJoin(token: token, ssid: ssid, timeout: timeout, prompt: prompt)
                }
            case .promptHotspot:
                // The first join owns the prompt, including its permission lookup.
                break
            }
        }
        return nil
    }
    private func allowsLocalProtectionEffects(epoch: Int) -> Bool {
        running && !controllerRestartRequired && epoch == protectionEpoch && engine.holding
    }
    private func confirmsLowBattery(_ sample: MachineSample, below threshold: Int) -> Bool {
        guard sample.batteryReading.onBattery == true, let percent = sample.batteryPercent, (0...100).contains(percent) else { return false }
        return percent < threshold
    }
    private func submitBatteryCutoff(_ cutoff: BatteryCutoff) async {
        await protection?.submit(nil, epoch: cutoff.epoch) { [weak self, platform] in
            // A release can discover AC after the last controller tick. Check
            // that veto even if the controller itself measured the low charge.
            let observation = await platform.leaseBatteryObservation()
            guard observation != .cancelledByExternalPower,
                  cutoff.evidence == .confirmedLow || observation == .confirmedLow else { return nil }
            return await self?.authorizedBatteryCutoff(epoch: cutoff.epoch)
        }
    }
    private func authorizedBatteryCutoff(epoch: Int) -> Int? {
        guard let current = batteryCutoff, current.epoch == epoch else { return nil }
        do {
            // A desktop commit during this run wins even before IPC arrives.
            // Defaults already present at Start cannot replace run options.
            if let policy = try settingsStore.desktopPolicy(), policy.id != desktopPolicyAtStart {
                return policy.cutoff
            }
            return current.threshold
        } catch { return nil }
    }
    private func retireProtection() async {
        batteryCutoff = nil
        protectionEpoch += 1
        await protection?.retire(epoch: protectionEpoch)
    }
    private func beginPlatformCancellation() -> Task<Void, Never> {
        let retired = operations.values
        operations.removeAll()
        retired.forEach { $0.cancel() }
        let previous = cancellationBarrier
        // Shutdown must not overtake a pending cancellation request and
        // deliver a cutoff while its original effect is still suspended.
        let cancellation = Task { [platform] in
            await previous?.requested.value
            await platform.cancelOperations()
        }
        // Don't delay power release for a worker's termination grace period.
        // New operations and shutdown must join the actual bounded work, even
        // when an earlier Stop already requested cancellation.
        let drained = Task {
            await cancellation.value
            await previous?.drained.value
            for operation in retired { await operation.value }
        }
        cancellationBarrier = (cancellation, drained)
        return cancellation
    }
    private func performVerification(token: UUID, timeout: TimeInterval) async {
        guard !Task.isCancelled else { return } // Never join a barrier waiting on this task.
        await cancellationBarrier?.drained.value
        guard !Task.isCancelled, running, engine.verificationEligible, engine.verificationToken == token else { operations[token] = nil; return }
        let result = await platform.verifyInternet(timeout: timeout)
        guard !Task.isCancelled else { return }
        await completed(.internetResult(token, result), token: token)
    }
    private func currentJoin(_ token: UUID) -> Bool {
        !Task.isCancelled && running && engine.verificationEligible && engine.joinToken == token
    }
    private func commitHotspotNotification(_ submit: @Sendable () -> Void, token: UUID) -> Bool {
        guard currentJoin(token) else { return false }
        submit()
        return true
    }
    private func performJoin(token: UUID, ssid: String, timeout: TimeInterval, prompt: Bool) async {
        guard !Task.isCancelled else { return }
        await cancellationBarrier?.drained.value
        guard currentJoin(token) else { operations[token] = nil; return }
        if prompt {
            await platform.notifyHotspot { [weak self] submit in
                await self?.commitHotspotNotification(submit, token: token) == true
            }
            guard currentJoin(token) else { operations[token] = nil; return }
        }
        let result = await platform.joinHotspot(ssid: ssid, timeout: timeout)
        guard !Task.isCancelled else { return }
        await completed(.hotspotResult(token, result), token: token)
    }
    private func noteReleaseStarted() {
        // Cleanup of a superseded policy can begin inside the executor,
        // without a release effect from the engine.
        releasePending = true
    }
    private func protectionChanged(epoch: Int, holding: Bool, error: Error?) async {
        guard !controllerRestartRequired else { return }
        let restorationFailure = error as? ProtectionExecutor.RestorationFailure
        if (restorationFailure?.acquireError ?? restorationFailure?.cause ?? error) is UnacknowledgedPowerAcquire {
            // A Stop or a newer effect can supersede this epoch, but cannot
            // order a second connection after the original acquire.
            controllerRestartRequired = true
            engine.setPowerRestorationPending(true)
            desktopHandoffUntil = nil
            protectionAuthorization?.revoke()
            protectionAuthorization = nil
            batteryCutoff = nil
            confirmedProtection = nil
            if running { await send(.ownershipLost) }
            return
        }
        if let failure = restorationFailure, failure.displayDeferred {
            guard !engine.displayRestorationDeferred else { return }
            // Unlike the obsolete policy, its brightness record still belongs
            // to this owner. Revoke any acquire reserved during the release.
            engine.setDisplayRestorationDeferred(true)
            protectionAuthorization?.revoke()
            protectionAuthorization = nil
            confirmedProtection = nil
            batteryCutoff = nil
            releasePending = true
            restorationMessage = failure.acquireError == nil ? failure.cause.localizedDescription : failure.message
            desktopHandoffUntil = nil
            if let acquireError = failure.acquireError { protectionMessage = acquireError.localizedDescription }
            protectionEpoch += 1
            _ = persist()
            await protection?.retire(epoch: protectionEpoch)
            // A helper reset can have been discovered by the original release
            // even though its remaining cleanup is only the dimmed panel.
            await applyPowerOwnershipObservation(await platform.powerOwnershipLoss())
            if running, failure.acquireError != nil { await send(.ownershipLost) }
            return
        }
        let wasDisplayDeferred = engine.displayRestorationDeferred
        // Edits supersede a policy, not the underlying confirmed lease.
        // Reports are serialized before the next acquire. A release (including
        // Stop followed by Start) has already cleared the old confirmation.
        if epoch != protectionEpoch && !wasDisplayDeferred {
            guard running, engine.holding, confirmedProtection != nil, let error else { return }
            if error is CancellationError {
                // The cancelled update finished cleanup. Don't attribute the
                // old confirmation to a fresh acquire or turn a policy edit
                // into an ownership reset. A low reading still needs its check.
                let observation = await platform.leaseBatteryObservation()
                guard running, engine.holding, confirmedProtection != nil else { return }
                guard observation == .confirmedLow else { confirmedProtection = nil; return }
                var sample = rawSample
                sample.setupReady = false
                _ = await send(.sample(sample), replayingSample: true)
                return
            }
        }
        if batteryCutoff?.epoch == epoch { batteryCutoff = nil }
        if let revocation = error as? PowerLeaseRevocation, running {
            var sample = rawSample
            sample.batteryReading = (revocation.onBattery, revocation.batteryPercent)
            sample.setupReady = false
            if let loss = revocation.ownershipLoss { sample.powerOwnershipLoss = loss }
            // An update can revoke a previously confirmed hold. Let the battery
            // policy see that hold before clearing its confirmation.
            await send(.sample(sample, ownershipRejected: revocation.ownershipLoss != nil))
            if epoch == protectionEpoch { confirmedProtection = nil }
            return
        }
        if let error {
            if let failure = restorationFailure {
                restorationMessage = failure.message
            } else {
                protectionMessage = error.localizedDescription
            }
            if wasDisplayDeferred {
                // A real failure during a brightness retry uses the existing
                // release-failure path, without automatically retrying it.
                await applyPowerOwnershipObservation(await platform.powerOwnershipLoss())
                engine.setDisplayRestorationDeferred(false)
            }
            // A generic update failure can still end a confirmed hold. As with
            // a typed revocation, let release consult the joined lease evidence
            // before dropping confirmation. A failed cleanup still vetoes sleep.
            if running { await send(.ownershipLost) }
            if epoch == protectionEpoch { confirmedProtection = nil }
            return
        }
        confirmedProtection = holding && engine.holding ? engine.settings : nil
        if confirmedProtection != nil {
            releasePending = false
            protectionMessage = nil; restorationMessage = nil
            if engine.state.ownershipRecoveryPending == true {
                engine.confirmOwnershipRecovery()
                _ = persist()
            }
        }
        if !holding {
            let ownershipLoss = await platform.powerOwnershipLoss()
            if wasDisplayDeferred { await deliverSystemEvents() }
            await applyPowerOwnershipObservation(ownershipLoss)
            guard epoch == protectionEpoch, !engine.holding else { return }
            // Cleanup resolves a restoration failure, not a revoked lease.
            // Only a confirmed new hold can dismiss the Start guidance.
            restorationMessage = nil
            releasePending = false
            if wasDisplayDeferred { engine.setDisplayRestorationDeferred(false) }
            engine.setPowerRestorationPending(false)
            if persist() == nil, wasDisplayDeferred, running {
                // The old acquire was discarded. Re-evaluate the latest intent
                // and policy, including any Stop, wake or verified connection.
                await send(.tick(rawSample), replayingSample: true)
            }
        }
    }
    private func applyPowerOwnershipObservation(_ loss: UUID?) async {
        guard running, let loss, loss != engine.state.lastPowerOwnershipLoss else { return }
        var sample = rawSample
        sample.powerOwnershipLoss = loss
        // This is a fresh ownership observation, not fresh battery evidence.
        await send(.sample(sample), replayingSample: true)
    }
    private func completed(_ event: MonitorEvent, token: UUID) async {
        operations[token] = nil
        // The notification can already be queued even if the Task created
        // by the observer has not reached this actor yet.
        await deliverSystemEvents()
        await send(event)
    }
    public func shutdown(preserveIntent: Bool = false) async {
        let retiringSocket = socket
        _ = await drain(preserveIntent: preserveIntent)
        await retiringSocket?.waitForReplies()
    }
    private func drain(preserveIntent: Bool) async -> ControllerResponse {
        if let shutdownTask {
            if !preserveIntent { await send(.stop) }
            return await shutdownTask.value
        }
        guard running else { return ControllerResponse(error: Self.stoppingMessage) }
        return await beginShutdown(preserveIntent: preserveIntent).value
    }
    private func beginShutdown(preserveIntent: Bool) -> Task<ControllerResponse, Never> {
        running = false
        protectionAuthorization?.revoke()
        protectionAuthorization = nil
        inferenceLeases.clear()
        timer?.cancel()
        activityRead?.cancel()
        operations.values.forEach { $0.cancel() }
        if !preserveIntent { _ = recordStop() }
        else if batteryCutoff == nil, confirmedProtection != nil, engine.holding, let threshold = engine.enabledBatteryCutoff {
            // Release joins any in-flight renewal. Arm a conditional check now
            // so Stop, sleep, AC and policy changes can cancel it while retiring.
            protectionEpoch += 1
            batteryCutoff = BatteryCutoff(epoch: protectionEpoch, threshold: threshold, evidence: .awaitingLease)
        }
        let task = Task { await finishShutdown() }
        shutdownTask = task
        return task
    }
    private func finishShutdown() async -> ControllerResponse {
        // A cancelled sample can still enqueue a bounded telemetry refresh.
        // Join it first, then drain its probes concurrently with power release.
        let sampling = Task { [timer, activityDrain, platform] in
            await timer?.value
            await activityDrain?.value
            await platform.drainSampling()
        }
        timer = nil
        // Join an already-triggered cutoff's cancellation barrier first.
        // Ordinary retirement must still start releasing power immediately.
        let triggered = batteryCutoff?.evidence == .confirmedLow
        if triggered { await beginPlatformCancellation().value }
        if let batteryCutoff { await submitBatteryCutoff(batteryCutoff) }
        else { await retireProtection() }
        if !triggered { await beginPlatformCancellation().value }
        let failure = await protection?.flush()
        await sampling.value
        let ownershipLoss = await platform.powerOwnershipLoss()
        engine.observePowerOwnershipLoss(ownershipLoss)
        await cancellationBarrier?.drained.value
        cancellationBarrier = nil
        protection = nil
        confirmedProtection = nil
        recordPendingWakeTransitions()
        // A lost prepare reply may be recovered only after confirmed restoration.
        if failure == nil {
            _ = engine.handle(.lifecycleStopped, now: Date())
        } else {
            engine.setPowerRestorationPending(true)
            if !engine.state.uncleanShutdown { _ = engine.handle(.lifecycleStarted, now: Date()) }
        }
        _ = persist(finished: failure == nil)
        restorationMessage = failure
        // The updater verifies quiescence as soon as it receives this reply.
        socket?.stop(); ownership = nil; shutdownTask = nil
        return ControllerResponse(status: status(), error: failure ?? persistenceError)
    }
    private func recordStop() -> String? {
        // Make Stop durable and revoke any sleep authorization before awaiting
        // cancellation. Shutdown joins any release already in flight.
        batteryCutoff = nil
        _ = engine.handle(.stop, now: Date())
        return persist(stopping: true)
    }
    private func persist(stopping: Bool = false, finished: Bool = false) -> String? {
        guard ownership != nil else { return Self.stoppingMessage }
        do {
            try StateJournal.saveOwned(engine.journalState, directory: runtimeDirectory, finished: finished)
            if stopping, let id = engine.state.lastStopID {
                try StateJournal.invalidateStarts(id: id, directory: runtimeDirectory)
            }
            persistenceError = nil
            return nil
        } catch {
            let failure = "Unable to persist controller safety state: \(error.localizedDescription)"
            persistenceError = failure
            return failure
        }
    }
}
