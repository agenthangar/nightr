import Foundation

public enum PauseReason: String, Codable, Sendable { case stopped, asleep, maintenanceWake, battery, inactivity, connectivity, setup, ownership, crashLimit, loginOptOut }
public enum InternetState: String, Codable, Sendable { case unknown, checking, verified, unavailable, stale }
public enum JoinResult: String, Codable, Sendable { case associated, unavailable, missingCredential, permissionDenied, failed }
/// An unreadable power source is distinct from AC and from a battery with unknown charge.
public typealias BatteryReading = (onBattery: Bool?, percent: Int?)
public struct MachineSample: Codable, Equatable, Sendable {
    // Protocol v1 clients require a Boolean. Only failed reads need the extra field.
    public var onBattery = false
    private var powerSourceUnavailable: Bool?
    public var batteryPercent: Int?
    public var batteryReading: BatteryReading {
        get { powerSourceUnavailable == true ? (nil, nil) : (onBattery, batteryPercent) }
        set {
            onBattery = newValue.onBattery ?? false
            powerSourceUnavailable = newValue.onBattery == nil ? true : nil
            batteryPercent = newValue.onBattery == nil ? nil : newValue.percent
        }
    }
    public var agentObservation: AgentObservation?
    public var activity: ActivityObservation?
    public var agentActive: Bool
    public var lidClosed: Bool
    public var setupReady: Bool
    public var powerOwnershipLoss: UUID?
    public var displayAwake: Bool?
    public mutating func discardActivity() {
        agentActive = false; agentObservation = nil; activity = nil
    }
    public init(onBattery: Bool? = false, batteryPercent: Int? = nil, agentActive: Bool = false, lidClosed: Bool = false, setupReady: Bool = true, agentObservation: AgentObservation? = nil, activity: ActivityObservation? = nil, powerOwnershipLoss: UUID? = nil) {
        self.agentObservation = agentObservation; self.activity = activity
        self.agentActive = agentActive; self.lidClosed = lidClosed; self.setupReady = setupReady
        self.powerOwnershipLoss = powerOwnershipLoss
        batteryReading = (onBattery, batteryPercent)
    }
}
public struct OutageLedger: Codable, Equatable, Sendable {
    public var beganAt: Date
    public var capturedLimit: Int
    public var consumed = 0
    public var prompted = false
    public var skipped = false
    public var nextAttemptAt: Date
    public var repairRequired: JoinResult?
    public init(now: Date, settings: Settings) {
        beganAt = now; capturedLimit = settings.hotspotAttempts
        nextAttemptAt = now.addingTimeInterval(Double(settings.hotspotAfter))
    }
}
public struct ControllerState: Codable, Equatable, Sendable {
    public var schemaVersion = 1
    public var desiredEnabled = false
    public var pause: PauseReason? = .stopped
    // The stopped intent and its generation commit in the same atomic rename.
    public private(set) var lastStopID: UUID?
    public var resumePause: PauseReason?
    public var outage: OutageLedger?
    public var crashRestarts = 0
    // Keep the generation after Start: an earlier acknowledgement cannot
    // clear a different exhaustion, even if both counters say four.
    public package(set) var lastCrashLimit: UUID?
    public var uncleanShutdown = false
    // Older journals only have the process lifecycle marker.
    public var powerRestorationPending: Bool?
    public var requiresPowerRestoration: Bool { powerRestorationPending ?? uncleanShutdown }
    public var powerOwnershipResetRequired: Bool?
    // Start acknowledges the reset; only confirmation of a new hold completes recovery.
    public package(set) var ownershipRecoveryPending: Bool?
    // Retain the observation even after acknowledgement. Older requests
    // must stay distinguishable from a fresh Start across owner changes.
    public package(set) var lastPowerOwnershipLoss: UUID?
    // After a failed acquisition, the helper may still report the very same
    // reset. Keep the client's consent generation separate from its token.
    package var ownershipGeneration: UUID?
    package var ownershipIntent: UUID? { ownershipGeneration ?? lastPowerOwnershipLoss }
    // Sleep also gates an explicit Start while a harder pause is on display.
    public var awaitingNormalWake: Bool?
    public var requiresNormalWake: Bool { awaitingNormalWake == true || pause == .asleep || pause == .maintenanceWake }
    public var internet: InternetState = .unknown
    public var lastInternetVerified = false
    public var verifiedAt: Date?
    public var lastVerificationStarted: Date?
    public var lastAgentActiveAt: Date?
    public var lastInternetAvailableAt: Date?
    public var agentSamples = 0
    public var retryFor: PauseReason?
    public var failureBeganAt: Date?
    public var conditionRetries = 0
    public var nextConditionRetryAt: Date?
    public init() {}
    package var crashLimitReached: Bool { pause == .crashLimit || crashRestarts >= 4 }
    // Stop can hide either recovery requirement behind the Off status.
    var forceRequiresStart: Bool {
        powerOwnershipResetRequired == true || pause == .ownership || crashLimitReached
    }
    fileprivate mutating func recordRestart(unclean: Bool) {
        // Only Start resets an exhausted allowance. Older clean replacements
        // could persist .crashLimit with a zeroed counter.
        if crashLimitReached { crashRestarts = 4 }
        else if !unclean || desiredEnabled || requiresPowerRestoration {
            // An idle Off owner cannot restart protection. An interrupted
            // release (including temporary Force) still needs recovery.
            crashRestarts = unclean ? crashRestarts + 1 : 0
            if crashLimitReached { lastCrashLimit = UUID() }
        }
    }
    public mutating func recordStop() {
        if pause == .crashLimit { crashRestarts = 4 }
        desiredEnabled = false; pause = .stopped; resumePause = nil; failureBeganAt = nil
        lastStopID = UUID()
        invalidateInternetObservation()
    }
    fileprivate mutating func finishPendingCheck() {
        if internet == .checking { internet = verifiedAt == nil ? .unknown : .stale }
    }
    fileprivate mutating func invalidateInternetObservation() {
        // Retain history, verification cadence and any captured outage budget.
        // A previous run or a pre-pause result cannot establish connectivity.
        finishPendingCheck()
        if internet == .verified || internet == .unavailable { internet = .stale }
        lastInternetVerified = false
    }
}
public enum MonitorEvent: Sendable {
    case bootstrap(wasUnclean: Bool, afterDesktopInstall: Bool = false)
    case lifecycleStarted, lifecycleStopped, start, stop, beginForce, endForce, tick(MachineSample), sleep, normalWake, maintenanceWake, pathChanged
    case sample(MachineSample, ownershipRejected: Bool = false)
    case internetResult(UUID, Bool), hotspotResult(UUID, JoinResult)
    case retryNow, tryAgain, skipFallback, settings(Settings), login, crashed, ownershipLost
}
public enum MonitorEffect: Equatable, Sendable {
    case acquireHold(Settings), releaseHold, releaseHoldForBattery(cutoff: Int), cancelOperations
    case verifyInternet(UUID, timeout: TimeInterval), joinHotspot(UUID, ssid: String, timeout: TimeInterval)
    case promptHotspot, persist
}

/// A release can start before a concurrent helper renewal has reported low charge.
public enum BatteryReleaseEvidence: Sendable { case awaitingLease, confirmedLow }

/// All decisions are deterministic and system mutations belong to ControllerPlatform.
/// In-flight identities are deliberately not persisted: reservations are persisted before effects.
public struct MonitorEngine: Sendable {
    public private(set) var settings: Settings
    public private(set) var state: ControllerState
    public private(set) var sample = MachineSample()
    public private(set) var holding = false
    package private(set) var displayRestorationDeferred = false
    public private(set) var verificationToken: UUID?
    public private(set) var joinToken: UUID?
    // Force is a session override. A replacement resumes the underlying intent.
    public private(set) var forceMode = false
    private var forcePriorIntent: (enabled: Bool, pause: PauseReason?)?
    public var forceRequiresStart: Bool { state.forceRequiresStart }
    public var journalState: ControllerState {
        var durable = state
        if let prior = forcePriorIntent, !prior.enabled || prior.pause == .loginOptOut {
            durable.desiredEnabled = prior.enabled
            if durable.powerOwnershipResetRequired != true { durable.pause = prior.pause }
            // An enabled login opt-out suspends its automatic cause; retain it
            // for a later resume. Off and ownership still invalidate it.
            if durable.powerOwnershipResetRequired == true || !prior.enabled || prior.pause != .loginOptOut {
                durable.resumePause = nil
            }
        } else if durable.pause == nil {
            // Neither Force nor a producer's inference lease survives replacement.
            // Restore the automatic cause they temporarily overrode.
            durable.pause = durable.resumePause
            durable.resumePause = nil
        }
        return durable
    }
    private var asleep = false
    public var awaitingNormalWake: Bool { asleep }
    private var maintenance = false
    private var reconcilingWake = false
    // Only the owner that imposed a login pause at bootstrap may undo it
    // during managed handoff. A pause loaded from disk is already durable.
    private var bootstrapLoginPause = false
    private var restartReserved = false
    private var pendingSettings: Settings?
    private var lastConditionCheck: Date?
    private var inferenceWasActive = false
    private var agentCheckingBeganAt: Date?
    private var checkingAllowanceWasActive = false
    private var lastAgentObservation: AgentObservation?
    private var agentObservation: AgentObservation {
        sample.agentObservation ?? (sample.agentActive ? .active : .idle)
    }
    public init(settings: Settings = Settings(), state: ControllerState = ControllerState(), sample: MachineSample = MachineSample()) {
        self.settings = settings; self.state = state; self.sample = sample
        if state.powerOwnershipResetRequired == true || state.pause == .ownership {
            self.state.ownershipRecoveryPending = true
        }
        self.asleep = state.requiresNormalWake
        self.maintenance = state.pause == .maintenanceWake
        self.reconcilingWake = asleep
    }
    // The service journals the reservation before it can suspend in a helper
    // call or sample. This step must not evaluate conditions or start effects.
    package mutating func reserveStartup() {
        guard !restartReserved else { return }
        state.powerRestorationPending = state.requiresPowerRestoration
        state.recordRestart(unclean: state.uncleanShutdown)
        state.uncleanShutdown = true
        state.invalidateInternetObservation()
        restartReserved = true
    }
    // Keep live sleep notifications received while the first sample was in flight.
    public mutating func setInitialSample(_ value: MachineSample) { sample = value }
    package mutating func setBootstrapSettings(_ value: Settings) {
        // No hold has started. Preserve the owner's wake and login history.
        settings = value
        pendingSettings = nil
    }
    public mutating func resetForRun(settings: Settings) {
        // Off and other hard pauses can hide the kind of wake in the journal.
        // Changing run options is not a new owner or a wake notification.
        let wake = (asleep, maintenance, reconcilingWake)
        let displayDeferred = displayRestorationDeferred
        self = MonitorEngine(settings: settings, state: state, sample: sample)
        (asleep, maintenance, reconcilingWake) = wake
        displayRestorationDeferred = displayDeferred
    }
    package var canResumeBootstrapLoginPause: Bool {
        bootstrapLoginPause && state.desiredEnabled && state.pause == .loginOptOut && !forceMode && !forceRequiresStart
    }
    package mutating func resumeBootstrapLoginPause(now: Date) {
        guard canResumeBootstrapLoginPause else { return }
        bootstrapLoginPause = false
        // Keep a suspended connectivity pause underneath sleep. Normal wake
        // can end inactivity, but cannot substitute for a successful check.
        if asleep {
            state.pause = maintenance ? .maintenanceWake : .asleep
            return
        }
        state.pause = state.resumePause
        state.resumePause = nil
        refreshSamples(now: now); state.internet = .unknown
    }
    public mutating func replaceActivityObservation(_ observation: ActivityObservation?) { sample.activity = observation }
    public mutating func setPowerRestorationPending(_ pending: Bool) { state.powerRestorationPending = pending }
    package mutating func setDisplayRestorationDeferred(_ deferred: Bool) {
        displayRestorationDeferred = deferred
        if deferred {
            // Only the display obligation remains. Keep the cause of the
            // release independent of brightness and do not reserve a new hold.
            holding = false
            state.powerRestorationPending = true
        }
        lastConditionCheck = nil
    }
    package mutating func confirmOwnershipRecovery() { state.ownershipRecoveryPending = nil }
    public var acknowledgedPowerOwnershipLoss: UUID? {
        state.powerOwnershipResetRequired == true ? nil : state.lastPowerOwnershipLoss
    }
    /// Keep the wake latch and pending settings. A racing owner may also
    /// have an active hold, which the service retires after committing this gate.
    package mutating func requireStartAfterManagedRefusal(generation: UUID, observedLoss: UUID?) {
        sample.setupReady = false
        if let observedLoss { sample.powerOwnershipLoss = observedLoss }
        state.lastPowerOwnershipLoss = sample.powerOwnershipLoss ?? state.lastPowerOwnershipLoss ?? UUID()
        state.ownershipGeneration = generation
        state.powerOwnershipResetRequired = true
        state.ownershipRecoveryPending = true
        if state.requiresNormalWake { state.awaitingNormalWake = true }
        state.pause = state.crashLimitReached ? .crashLimit : .ownership
        state.resumePause = nil
    }
    @discardableResult public mutating func observePowerOwnershipLoss(_ observation: UUID?) -> Bool {
        guard let observation, observation != state.lastPowerOwnershipLoss else { return false }
        return requireOwnershipStart(for: observation)
    }
    @discardableResult private mutating func requireOwnershipStart(for observation: UUID) -> Bool {
        if state.lastPowerOwnershipLoss != nil { state.ownershipGeneration = UUID() }
        state.lastPowerOwnershipLoss = observation
        state.powerOwnershipResetRequired = true
        state.ownershipRecoveryPending = true
        guard state.desiredEnabled, state.pause != .stopped, state.pause != .crashLimit else { return false }
        state.pause = .ownership
        state.resumePause = nil
        return true
    }
    public var verificationEligible: Bool {
        !forceMode && settings.monitoring && settings.internet && state.desiredEnabled && !asleep && !maintenance && sample.setupReady && !unsafeBattery && state.pause != .battery &&
        !hardPause
    }
    public var unsafeBattery: Bool { unsafeBattery(below: settings.batteryBelow) }
    private func unsafeBattery(below cutoff: Int) -> Bool {
        guard settings.batteryProtection else { return false }
        let reading = sample.batteryReading
        guard let onBattery = reading.onBattery else { return true }
        return onBattery && (reading.percent.map { $0 < cutoff } ?? true)
    }
    public var enabledBatteryCutoff: Int? {
        let policy = pendingSettings ?? settings
        return policy.batteryProtection ? policy.batteryBelow : nil
    }
    public mutating func handle(_ event: MonitorEvent, now: Date, pendingRelease: BatteryReleaseEvidence? = nil,
                                installedBatteryCutoff: Int? = nil) -> [MonitorEffect] {
        var effects: [MonitorEffect] = []
        var changedSettings = false
        switch event {
        case .lifecycleStarted: state.uncleanShutdown = true
        case .lifecycleStopped:
            state.uncleanShutdown = false; state.powerRestorationPending = false
            state.invalidateInternetObservation()
            return [.persist]
        case .bootstrap(let wasUnclean, let afterDesktopInstall):
            // A legacy writer or a crash can leave a current-looking result
            // even when this owner is going to stay Off.
            state.invalidateInternetObservation()
            state.uncleanShutdown = true
            // A standalone engine can also bootstrap in one step.
            if !restartReserved { state.recordRestart(unclean: wasUnclean) }
            restartReserved = false
            if state.desiredEnabled && !hardPause {
                if state.crashLimitReached { state.pause = .crashLimit }
                else if !settings.launchAtLogin && !afterDesktopInstall {
                    rememberSafetyPause()
                    bootstrapLoginPause = true
                    state.pause = .loginOptOut
                }
                else if !asleep { refreshSamples(now: now); state.internet = .unknown }
            }
        case .beginForce:
            guard !forceMode, !forceRequiresStart else { return [] }
            forcePriorIntent = (state.desiredEnabled, state.pause)
            forceMode = true
            state.desiredEnabled = true
            // Use the same underlying cause as battery/setup interruptions.
            // Normal wake and policy changes can still discharge it during Force.
            rememberSafetyPause()
            state.pause = nil
            state.lastVerificationStarted = nil
            state.internet = .unknown
            state.lastInternetVerified = false
            cancel(&effects)
        case .endForce:
            guard forceMode else { return [] }
            state = journalState
            forceMode = false
            forcePriorIntent = nil
            state.lastVerificationStarted = nil
            if state.pause == .inactivity || state.pause == .connectivity { lastConditionCheck = nil }
            else { refreshSamples(now: now) }
        case .stop:
            bootstrapLoginPause = false
            forceMode = false
            forcePriorIntent = nil
            state.recordStop()
            cancel(&effects); release(&effects)
        case .start:
            bootstrapLoginPause = false
            forceMode = false
            forcePriorIntent = nil
            state.powerOwnershipResetRequired = nil
            state.desiredEnabled = true; state.pause = nil; state.resumePause = nil; state.crashRestarts = 0
            refreshSamples(now: now); state.internet = .unknown; state.lastInternetVerified = false
        case .settings(let value): pendingSettings = value
        case .sample(let value, _): sample = value
        case .tick(let value):
            sample = value
            if let pendingSettings {
                changedSettings = settings != pendingSettings
                let changedHotspot = !settings.hotspotSSID.utf8.elementsEqual(pendingSettings.hotspotSSID.utf8)
                settings = pendingSettings; self.pendingSettings = nil
                if !settings.monitoring || !settings.internet {
                    cancel(&effects); state.internet = .unknown; state.lastInternetVerified = false
                } else if !settings.hotspot || changedHotspot {
                    cancelJoin(&effects)
                    if changedHotspot { state.outage?.repairRequired = nil }
                }
            }
        case .sleep:
            recordSleep(maintenance: false)
            cancel(&effects); release(&effects)
        case .maintenanceWake:
            recordSleep(maintenance: true)
            cancel(&effects); release(&effects)
        case .normalWake:
            // A replacement can see didWake without willSleep. Retire any
            // pre-wake work before reserving a fresh check for this wake.
            if verificationToken != nil || joinToken != nil { cancel(&effects) }
            recordNormalWake(now: now)
        case .pathChanged:
            if state.internet != .checking { state.internet = .stale }
        case .internetResult(let token, let success):
            guard token == verificationToken else { return [] }
            verificationToken = nil
            guard verificationEligible else { return [] }
            let recovered = success && !state.lastInternetVerified
            state.internet = success ? .verified : .unavailable; state.lastInternetVerified = success
            if success {
                state.verifiedAt = now; state.outage = nil; cancelJoin(&effects)
                state.lastInternetAvailableAt = now
                clearConnectivityPause()
                if recovered { refreshSamples(now: now) }
            } else if state.outage == nil { state.outage = OutageLedger(now: now, settings: settings) }
        case .hotspotResult(let token, let result):
            guard token == joinToken else { return [] }
            joinToken = nil
            if let consumed = state.outage?.consumed { state.outage?.nextAttemptAt = now.addingTimeInterval(min(300, 30 * pow(2, Double(consumed - 1)))) }
            if result == .missingCredential || result == .permissionDenied { state.outage?.repairRequired = result }
            // Wi-Fi association is never internet proof.
        case .retryNow:
            if verificationEligible, joinToken == nil, let outage = state.outage, outage.consumed < outage.capturedLimit {
                // Explicit user retry can follow a repair; automatic retries stay suppressed.
                state.outage?.repairRequired = nil; state.outage?.skipped = false; state.outage?.nextAttemptAt = now
            }
        case .tryAgain:
            if verificationEligible && state.outage.map({ $0.consumed >= $0.capturedLimit }) == true && joinToken == nil {
                state.outage = OutageLedger(now: now, settings: settings); state.outage?.nextAttemptAt = now
            }
        case .skipFallback:
            state.outage?.skipped = true; cancelJoin(&effects)
        case .login:
            bootstrapLoginPause = false
            if !settings.launchAtLogin && !hardPause {
                state.pause = .loginOptOut; state.invalidateInternetObservation()
                cancel(&effects); release(&effects)
            } else if state.desiredEnabled && !hardPause { state.pause = nil; resetConditions(); state.internet = .unknown }
        case .crashed:
            state.recordRestart(unclean: true)
            if state.desiredEnabled && state.crashLimitReached { state.pause = .crashLimit }
        case .ownershipLost:
            if state.pause != .stopped && state.pause != .crashLimit && state.powerOwnershipResetRequired != true {
                // A failed acquisition may not supply a helper observation.
                // Its recovery requirement must still survive Stop.
                requireOwnershipStart(for: state.lastPowerOwnershipLoss ?? UUID())
            }
            cancel(&effects); release(&effects)
        }
        // A replacement loads saved settings, which may differ from the CLI
        // run that recorded the pause. Only wait for a check we still require.
        if waitingForConnectivity && (!settings.monitoring || !settings.internet) {
            clearConnectivityPause()
            resetConditions()
        }
        // A replacement can miss didWake before its observer is registered.
        // Only affirmative evidence on a new sample can reconcile a persisted
        // latch. Never replay a pre-sleep reading over a live sleep event.
        if reconcilingWake && sample.displayAwake == true {
            switch event {
            case .bootstrap, .tick: recordNormalWake(now: now)
            default: break
            }
        }
        state.awaitingNormalWake = asleep ? true : nil
        if asleep && state.desiredEnabled && !hardPause { state.pause = maintenance ? .maintenanceWake : .asleep }
        let powerOwnershipLost: Bool
        if case .sample(_, ownershipRejected: true) = event,
           let loss = sample.powerOwnershipLoss, loss == acknowledgedPowerOwnershipLoss {
            // A rejected attempt consumes Start even when a legacy helper
            // has no new reset ID. Passive samples of that ID stay idempotent.
            powerOwnershipLost = requireOwnershipStart(for: loss)
        } else {
            powerOwnershipLost = observePowerOwnershipLoss(sample.powerOwnershipLoss)
        }
        // The helper checks the installed threshold before applying a new one.
        // Either check can revoke the hold; only the latest enabled policy can
        // authorize sleep against the fresh reading after restoration.
        let evidenceCutoff = max(installedBatteryCutoff ?? 0, settings.batteryBelow)
        let unsafeDuringHold = unsafeBattery(below: evidenceCutoff)
        if !state.desiredEnabled { release(&effects) }
        else if asleep || maintenance { release(&effects) }
        else if hardPause {
            cancel(&effects)
            if powerOwnershipLost && unsafeDuringHold { releaseForBattery(&effects, cutoff: evidenceCutoff) }
            else { release(&effects) }
        }
        // An enabled threshold edit can make a pre-release sample look safe.
        // Finish the outstanding release and fresh power check before rearming.
        else if unsafeDuringHold || (pendingRelease == .confirmedLow && sample.batteryReading.onBattery == true && settings.batteryProtection) {
            rememberSafetyPause(); state.pause = .battery; cancel(&effects)
            releaseForBattery(&effects, cutoff: evidenceCutoff)
        }
        else if !sample.setupReady { rememberSafetyPause(); state.pause = .setup; cancel(&effects); release(&effects) }
        else if pendingRelease == .awaitingLease || displayRestorationDeferred {
            // A new producer can arrive while release is unsettled. Ordinary
            // verification can continue, but only a completed release allows a hold.
            lastConditionCheck = nil
        }
        else if forceMode {
            state.pause = nil
            if !holding { holding = true; effects.append(.acquireHold(settings)) }
        }
        else if !hardPause {
            if state.pause == .battery || state.pause == .setup { state.pause = state.resumePause; state.resumePause = nil; refreshSamples(now: now); state.internet = .stale }
            if state.pause == .inactivity { release(&effects) }
            else {
                if changedSettings || agentObservation != lastAgentObservation || checkingAllowance(now: now) != checkingAllowanceWasActive || inferenceActive(now: now) || inferenceWasActive || (state.nextConditionRetryAt.map({ now >= $0 }) ?? false) || (lastConditionCheck.map({ now.timeIntervalSince($0) >= Double(settings.every) }) ?? true) {
                    evaluateConditions(now: now, effects: &effects); lastConditionCheck = now
                }
            }
        }
        lastAgentObservation = agentObservation
        checkingAllowanceWasActive = checkingAllowance(now: now)
        inferenceWasActive = inferenceActive(now: now)
        if verificationEligible {
            startVerification(now: now, effects: &effects)
            startHotspot(now: now, effects: &effects)
        } else {
            // A safety pause can start between probes, after a completed
            // result. There need not be a pending check to cancel.
            state.invalidateInternetObservation()
        }
        if changedSettings && holding && !effects.contains(.acquireHold(settings)) { effects.append(.acquireHold(settings)) }
        effects.append(.persist)
        return effects
    }
    private var fallbackEligible: Bool { verificationEligible && settings.hotspot && !settings.hotspotSSID.isEmpty }
    private var hardPause: Bool { [.stopped, .ownership, .crashLimit, .loginOptOut].contains(where: { state.pause == $0 }) }
    // The retiring owner must journal these transitions without starting
    // another verification, reserving a hotspot attempt or acquiring a hold.
    public mutating func recordSleep(maintenance: Bool) {
        asleep = true; self.maintenance = maintenance; reconcilingWake = false
        sample.discardActivity()
        state.awaitingNormalWake = true
        rememberSafetyPause()
        if state.desiredEnabled && !hardPause { state.pause = maintenance ? .maintenanceWake : .asleep }
        state.invalidateInternetObservation()
        if !maintenance { state.internet = .stale }
    }
    public mutating func recordNormalWake(now: Date) {
        asleep = false; maintenance = false; reconcilingWake = false
        // didWake can arrive without willSleep having retired these observations.
        sample.discardActivity()
        state.awaitingNormalWake = nil
        // Wake ends inactivity, but it is not evidence of internet recovery.
        // Force and login opt-out keep the network pause suspended until
        // automatic checks can verify it.
        let needsVerification = waitingForConnectivity
        state.resumePause = (forceMode || bootstrapLoginPause || state.pause == .loginOptOut) && needsVerification ? .connectivity : nil
        state.lastVerificationStarted = nil; state.lastInternetVerified = false
        if state.desiredEnabled && !hardPause {
            state.pause = !forceMode && needsVerification ? .connectivity : nil
            refreshSamples(now: now); state.internet = .stale
        }
    }
    private mutating func resetConditions() { lastConditionCheck = nil; state.failureBeganAt = nil; state.conditionRetries = 0; state.nextConditionRetryAt = nil; state.retryFor = nil }
    private mutating func rememberSafetyPause() {
        if state.pause == .inactivity || state.pause == .connectivity { state.resumePause = state.pause }
    }
    private var waitingForConnectivity: Bool { state.pause == .connectivity || state.resumePause == .connectivity }
    private mutating func clearConnectivityPause() {
        if state.pause == .connectivity { state.pause = nil }
        if state.resumePause == .connectivity { state.resumePause = nil }
    }
    private mutating func refreshSamples(now: Date) {
        agentCheckingBeganAt = now
        resetConditions(); state.lastAgentActiveAt = now; state.lastInternetAvailableAt = now; state.agentSamples = 0
    }
    public var inferenceEligible: Bool {
        !forceMode && settings.localInference && pendingSettings?.localInference != false && !settings.forever && state.desiredEnabled && !asleep && !maintenance && sample.setupReady && !unsafeBattery && state.pause != .battery && !hardPause && state.pause != .inactivity && state.resumePause != .inactivity
    }
    private func inferenceActive(now: Date) -> Bool { inferenceEligible && (sample.activity?.hasActiveInference(at: now) ?? false) }
    private func checkingAllowance(now: Date) -> Bool {
        guard sample.agentObservation == .checking, let beganAt = agentCheckingBeganAt else { return false }
        let age = now.timeIntervalSince(beganAt)
        return age >= 0 && age < 15
    }
    private mutating func evaluateConditions(now: Date, effects: inout [MonitorEffect]) {
        let inference = inferenceActive(now: now)
        if settings.requiresLocalInference {
            if inference && !holding { holding = true; effects.append(.acquireHold(settings)) }
            if !inference { release(&effects) }
            return
        }
        let observedAgentActive = agentObservation == .active
        if waitingForConnectivity {
            // An actual observation can satisfy "busy OR online". Startup
            // grace and a pending activity check cannot end an existing pause.
            if settings.conditionsPass(agentActive: observedAgentActive, internetVerified: state.lastInternetVerified) {
                clearConnectivityPause()
                resetConditions()
            } else if inference {
                state.resumePause = .connectivity
                state.pause = nil
            } else {
                state.pause = .connectivity
                state.resumePause = nil
                release(&effects)
                return
            }
        }
        if state.lastAgentActiveAt == nil { state.lastAgentActiveAt = now }
        if state.lastInternetAvailableAt == nil { state.lastInternetAvailableAt = now }
        state.agentSamples = min(Int.max - 1, state.agentSamples) + 1
        if observedAgentActive { state.lastAgentActiveAt = now }
        if state.lastInternetVerified { state.lastInternetAvailableAt = now }
        // Local processing is independent; only real agent/internet observations
        // update their respective grace timestamps above.
        if inference {
            if state.pause == nil && !holding { holding = true; effects.append(.acquireHold(settings)) }
            return
        }
        // The first bounded asynchronous probe must be allowed to complete even
        // with zero user grace. Checking is never an activity/grace observation.
        let checkingPass = checkingAllowance(now: now)
        let agentPass = observedAgentActive || checkingPass || state.agentSamples <= 1 || now.timeIntervalSince(state.lastAgentActiveAt!) <= Double(settings.grace)
        let internetPass = state.lastInternetVerified || now.timeIntervalSince(state.lastInternetAvailableAt!) <= Double(settings.grace)
        if settings.conditionsPass(agentActive: agentPass, internetVerified: internetPass) {
            resetConditions()
            if state.pause == nil && !holding { holding = true; effects.append(.acquireHold(settings)) }
            return
        }
        // Grace is tracked independently for each selected signal, matching legacy runs.
        let missing: PauseReason = settings.internet && !internetPass ? .connectivity : .inactivity
        if state.retryFor != missing {
            resetConditions(); state.retryFor = missing; state.failureBeganAt = now
        }
        if !holding { holding = true; effects.append(.acquireHold(settings)) }
        if state.conditionRetries < settings.retries {
            if state.nextConditionRetryAt == nil {
                state.nextConditionRetryAt = now.addingTimeInterval(min(300, Double(settings.backoff) * pow(2, Double(state.conditionRetries))))
            }
            if let deadline = state.nextConditionRetryAt, now >= deadline {
                state.conditionRetries += 1
                state.nextConditionRetryAt = state.conditionRetries < settings.retries ? now.addingTimeInterval(min(300, Double(settings.backoff) * pow(2, Double(state.conditionRetries)))) : nil
            }
            if state.conditionRetries < settings.retries { return }
        }
        // A live bounded fallback cycle gets its configured outage delay and attempts.
        if let outage = state.outage, fallbackEligible, !outage.skipped, outage.repairRequired == nil,
           outage.consumed < outage.capturedLimit || joinToken != nil { return }
        state.pause = missing
        release(&effects)
    }
    private mutating func startVerification(now: Date, effects: inout [MonitorEffect]) {
        guard verificationToken == nil, state.lastVerificationStarted.map({ now.timeIntervalSince($0) >= Double(settings.every) }) ?? true else { return }
        let token = UUID(); verificationToken = token; state.lastVerificationStarted = now; state.internet = .checking
        effects.append(.verifyInternet(token, timeout: 10))
    }
    private mutating func startHotspot(now: Date, effects: inout [MonitorEffect]) {
        guard fallbackEligible, joinToken == nil, var outage = state.outage,
              !outage.skipped, outage.repairRequired == nil, outage.consumed < outage.capturedLimit,
              now >= outage.nextAttemptAt else { return }
        if !outage.prompted { outage.prompted = true; effects.append(.promptHotspot) }
        outage.consumed += 1
        outage.nextAttemptAt = now.addingTimeInterval(30 + min(300, 30 * pow(2, Double(outage.consumed - 1))))
        state.outage = outage
        let token = UUID(); joinToken = token
        effects.append(.joinHotspot(token, ssid: settings.hotspotSSID, timeout: min(30, Double(settings.hotspotTimeout))))
    }
    private mutating func release(_ effects: inout [MonitorEffect]) { if holding { holding = false; effects.append(.releaseHold) } }
    private mutating func releaseForBattery(_ effects: inout [MonitorEffect], cutoff: Int) {
        guard holding else { return }
        // This is evidence under the active policy, not permission to sleep.
        // An opt-out cancels it; an edited threshold applies to the fresh
        // post-restoration reading, not retroactively to this observation.
        guard enabledBatteryCutoff != nil, sample.batteryReading.onBattery == true, let charge = sample.batteryPercent,
               (0..<cutoff).contains(charge) else { release(&effects); return }
        holding = false
        effects.append(.releaseHoldForBattery(cutoff: cutoff))
    }
    private mutating func cancelJoin(_ effects: inout [MonitorEffect]) {
        if joinToken != nil { cancel(&effects) }
    }
    private mutating func cancel(_ effects: inout [MonitorEffect]) {
        verificationToken = nil; joinToken = nil
        state.finishPendingCheck()
        if !effects.contains(.cancelOperations) { effects.append(.cancelOperations) }
    }
}
