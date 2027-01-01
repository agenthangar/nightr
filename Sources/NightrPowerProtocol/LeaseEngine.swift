import Foundation

public struct LeaseIdentity: Equatable, Sendable {
    public let uid: UInt32
    public let connection: UUID
    public let generation: UUID
    public init(uid: UInt32, connection: UUID, generation: UUID = UUID()) {
        self.uid = uid; self.connection = connection; self.generation = generation
    }
}
public struct PowerJournal: Codable, Equatable {
    fileprivate struct Owner: Codable, Equatable {
        let uid: UInt32
        let resetObservation: UUID
    }
    fileprivate enum Phase: String {
        case pending, active, restored, resetPending
    }

    public let generation: UUID
    public let original: Int
    public var phase: String
    fileprivate var owner: Owner?

    public init(generation: UUID, original: Int = 0, phase: String = "pending") {
        self.generation = generation; self.original = original; self.phase = phase
    }

    fileprivate func recoveryPhase() throws -> Phase {
        guard original == 0, let phase = Phase(rawValue: self.phase),
              phase != .resetPending || owner != nil else { throw PowerError.invalidJournal }
        return phase
    }
}
public protocol PowerBackend {
    func readDisabledSleep() throws -> Int
    /// Only for the pre-mutation read of a new lease.
    func readDisabledSleepForAcquisition() throws -> Int
    func setDisabledSleep(_ disabled: Bool) throws
    func batteryIsSafe(threshold: Int) throws -> Bool
}
public extension PowerBackend {
    func readDisabledSleepForAcquisition() throws -> Int { try readDisabledSleep() }
}
public protocol JournalStore {
    func load() throws -> PowerJournal?
    func save(_ journal: PowerJournal) throws
    func clear() throws
    func loadOwnershipReset(uid: UInt32) throws -> UUID?
    func saveOwnershipReset(_ observation: UUID, uid: UInt32) throws
    /// A published removal commits an otherwise successful acknowledged acquire.
    /// Throw only if removal did not publish.
    func clearOwnershipReset(uid: UInt32) throws
}
public enum PowerError: Error, Equatable {
    case busy, preexistingHold, staleLease, unsafeBattery, externalChange, restoreFailed, invalidThreshold, invalidJournal
    case ownershipResetRequired, incompatibleService
}
/// Single global engine, serialized by the root helper. This does not establish
/// exclusive OS ownership: other utilities must not write disablesleep while held.
public final class PowerLeaseEngine {
    public static let leaseDuration: TimeInterval = 30
    private let backend: PowerBackend
    private let journal: JournalStore
    private let now: () -> TimeInterval
    private var lease: LeaseIdentity?
    // Exact-token queries are valid only on the original live connection.
    private var revocations: [UUID: (token: LeaseIdentity, reason: PowerError)] = [:]
    private var deadline: TimeInterval = 0
    private var threshold = 20
    private var blocked = false
    private var record: PowerJournal?
    // A failed pending save can publish even though we never called the backend.
    private struct UnattemptedAcquire {
        let record: PowerJournal
        var clearStarted = false
    }
    private var unattemptedAcquire: UnattemptedAcquire?

    // A verified zero ends authority to change power, even if storage is
    // unavailable. External resets also require a fresh Start from the owner.
    private struct ResetRecovery {
        let owner: PowerJournal.Owner
        var checkpointed = false
        var slotSaved = false
    }
    private enum ZeroObservation {
        case externalReset(ResetRecovery)
        case restored
    }
    private var observedZero: ZeroObservation?
    public init(backend: PowerBackend, journal: JournalStore, now: @escaping () -> TimeInterval) {
        self.backend = backend; self.journal = journal; self.now = now
    }
    /// Must succeed before accepting any connection. Pending covers an
    /// unverified acquire or a restore the helper already began. Restored and
    /// resetPending permit only storage work, never another power change.
    public func recover() throws {
        guard lease == nil else { throw PowerError.busy }
        // A retry may know more than the last successful disk write.
        if try retryRestoration() { return }
        blocked = true
        if let saved = try journal.load() {
            let phase = try saved.recoveryPhase()
            if phase == .restored {
                observedZero = .restored
            } else if let owner = saved.owner, try hasExternalReset(phase: phase, owner: owner) {
                observedZero = .externalReset(ResetRecovery(owner: owner))
            }
            record = saved
            try finishRestoration()
        }
        blocked = false
    }

    private func hasExternalReset(phase: PowerJournal.Phase, owner: PowerJournal.Owner) throws -> Bool {
        // The terminal checkpoint suffices even when the UID slot is unreadable.
        if phase == .resetPending { return true }
        do {
            return try journal.loadOwnershipReset(uid: owner.uid) == owner.resetObservation
        } catch {
            // Preserve a zero we can independently observe for an active lease.
            // With a hold present and the slot unreadable, authority is unknown.
            if phase == .active, (try? backend.readDisabledSleep()) == 0 { return true }
            throw error
        }
    }

    public func acquire(uid: UInt32, connection: UUID, batteryThreshold: Int, acknowledgingReset: UUID? = nil) throws -> LeaseIdentity {
        // Retirement can happen inside this request. Only the retired uid's
        // current observation can require acknowledgment from this caller.
        _ = try checkLease()
        guard !blocked else { throw PowerError.restoreFailed }
        guard lease == nil else { throw PowerError.busy }
        let reset = try journal.loadOwnershipReset(uid: uid)
        guard reset == acknowledgingReset else { throw PowerError.ownershipResetRequired }
        guard (0...100).contains(batteryThreshold) else { throw PowerError.invalidThreshold }
        guard try batteryIsSafe(threshold: batteryThreshold) else { throw PowerError.unsafeBattery }
        guard try backend.readDisabledSleepForAcquisition() == 0 else { throw PowerError.preexistingHold }
        let token = LeaseIdentity(uid: uid, connection: connection)
        let owner = PowerJournal.Owner(uid: uid, resetObservation: UUID())
        var owned = PowerJournal(generation: token.generation)
        owned.owner = owner
        // Never mutate before a durable pending original=0 record.
        do { try journal.save(owned) }
        catch {
            unattemptedAcquire = UnattemptedAcquire(record: owned)
            try discardUnattemptedAcquire()
            throw error
        }
        record = owned
        do {
            try backend.setDisabledSleep(true)
            let verification = try backend.readDisabledSleep()
            guard verification == 1 else {
                if verification == 0 { observedZero = .externalReset(ResetRecovery(owner: owner)) }
                throw PowerError.externalChange
            }
            owned.phase = PowerJournal.Phase.active.rawValue
            record = owned
            try journal.save(owned)
            if reset != nil { try journal.clearOwnershipReset(uid: uid) }
        } catch {
            try finishRestoration()
            throw error
        }
        lease = token; threshold = batteryThreshold; deadline = now() + Self.leaseDuration
        return token
    }
    public func renew(_ token: LeaseIdentity, batteryThreshold: Int? = nil) throws {
        try requireActive(token)
        try tick()
        try requireActive(token)
        if let updated = batteryThreshold {
            guard (0...100).contains(updated) else { throw PowerError.invalidThreshold }
            let safe: Bool
            do { safe = try batteryIsSafe(threshold: updated) }
            catch {
                if try endLease(reason: .unsafeBattery) { throw PowerError.externalChange }
                throw error
            }
            if !safe {
                if try endLease(reason: .unsafeBattery) { throw PowerError.externalChange }
                throw PowerError.unsafeBattery
            }
            threshold = updated
        }
        deadline = now() + Self.leaseDuration
    }
    public func release(_ token: LeaseIdentity) throws {
        try requireActive(token)
        if try endLease() { throw PowerError.externalChange }
    }
    private func requireActive(_ token: LeaseIdentity) throws {
        if lease == token { return }
        if let revoked = revocations[token.connection], revoked.token == token { throw revoked.reason }
        throw PowerError.staleLease
    }
    public func disconnected(_ connection: UUID) throws {
        defer { revocations[connection] = nil }
        if let token = lease, token.connection == connection { try release(token) }
    }
    public func tick() throws {
        if try checkLease() { throw PowerError.externalChange }
    }
    private func batteryIsSafe(threshold: Int) throws -> Bool {
        // Zero is the explicit opt-out. All enabled policies require a reading.
        if threshold == 0 { return true }
        return try backend.batteryIsSafe(threshold: threshold)
    }
    /// Returns true only for an observed and settled external reset. A failed
    /// power observation is still an error for a caller waiting to acquire.
    private func checkLease() throws -> Bool {
        // Cleanup retries survive invalidated leases. An invalid journal alone
        // never authorizes a power change.
        guard lease != nil else {
            _ = try retryRestoration()
            return false
        }
        // Expiry is independent of successful power or battery observations.
        if now() >= deadline { return try endLease() }
        let disabled: Int
        do { disabled = try backend.readDisabledSleep() }
        catch {
            if try endLease() { return true }
            throw error
        }
        if disabled == 0 { return try endLease(externalReset: true) }
        let batterySafe: Bool
        do { batterySafe = try batteryIsSafe(threshold: threshold) }
        catch {
            // A sensor failure revokes this exact token for battery safety.
            // A separately observed external reset still takes precedence.
            if try endLease(reason: .unsafeBattery) { return true }
            throw error
        }
        if !batterySafe { return try endLease(reason: .unsafeBattery) }
        return false
    }
    private func endLease(reason: PowerError? = nil, externalReset: Bool = false) throws -> Bool {
        guard let token = lease else { throw PowerError.staleLease }
        lease = nil
        return try finishRestoration(retiring: token, reason: reason, externalReset: externalReset)
    }

    private func retryRestoration() throws -> Bool {
        if unattemptedAcquire != nil { try discardUnattemptedAcquire(); return true }
        if record != nil { try finishRestoration(); return true }
        return false
    }

    private func discardUnattemptedAcquire() throws {
        guard var attempt = unattemptedAcquire else { throw PowerError.invalidJournal }
        do {
            if let saved = try journal.load() {
                var disarmed = attempt.record
                disarmed.phase = PowerJournal.Phase.restored.rawValue
                guard saved == attempt.record || saved == disarmed else { throw PowerError.invalidJournal }
                // Either a durable terminal checkpoint or a durable unlink
                // disarms this generation. Still try unlink if the write fails.
                try? journal.save(disarmed)
                attempt.clearStarted = true
                unattemptedAcquire = attempt
            }
            // Also sync a previously attempted unlink if the path is now absent.
            if attempt.clearStarted { try journal.clear() }
            unattemptedAcquire = nil
            blocked = false
        } catch { blocked = true; throw PowerError.restoreFailed }
    }

    private func preserveReset(_ reset: ResetRecovery, for record: PowerJournal) throws {
        var reset = reset
        defer { observedZero = .externalReset(reset) }
        if !reset.checkpointed {
            var checkpoint = record
            checkpoint.phase = PowerJournal.Phase.resetPending.rawValue
            // Independently remove power authority even if the UID slot is
            // unwritable. Old helpers reject the terminal phase.
            if (try? journal.save(checkpoint)) != nil { reset.checkpointed = true }
        }
        // Only a durable UID slot permits losing the lease checkpoint.
        if !reset.slotSaved {
            try journal.saveOwnershipReset(reset.owner.resetObservation, uid: reset.owner.uid)
            reset.slotSaved = true
        }
    }

    @discardableResult private func finishRestoration(retiring token: LeaseIdentity? = nil, reason: PowerError? = nil,
                                                      externalReset: Bool = false) throws -> Bool {
        guard var record else { throw PowerError.invalidJournal }
        do {
            // An intentional release may observe the reset before the timer.
            if observedZero == nil, externalReset || (try? backend.readDisabledSleep()) == 0 {
                if record.phase == PowerJournal.Phase.active.rawValue, let owner = record.owner {
                    observedZero = .externalReset(ResetRecovery(owner: owner))
                } else {
                    observedZero = .restored
                }
            }
            let reset: ResetRecovery?
            if case .externalReset(let observation)? = observedZero { reset = observation } else { reset = nil }
            if let token, let cause = reset != nil ? PowerError.externalChange : reason {
                revocations[token.connection] = (token, cause)
            }
            if let reset {
                try preserveReset(reset, for: record)
            } else if record.phase != PowerJournal.Phase.restored.rawValue {
                if observedZero == nil {
                    if record.phase == PowerJournal.Phase.active.rawValue {
                        // Once our own restore is attempted, zero on recovery is
                        // no longer evidence of an external reset. Restore even
                        // if the transition to pending cannot be persisted.
                        record.phase = PowerJournal.Phase.pending.rawValue
                        self.record = record
                        try? journal.save(record)
                    }
                    try backend.setDisabledSleep(false)
                    guard try backend.readDisabledSleep() == 0 else { throw PowerError.restoreFailed }
                }
                // A later hold may belong to someone else. Checkpoint before
                // unlink for a replacement helper. If storage is full, still
                // try the durable unlink; if both fail, retry only storage.
                observedZero = .restored
                record.phase = PowerJournal.Phase.restored.rawValue
                if (try? journal.save(record)) != nil { self.record = record }
            }
            try journal.clear()
            self.record = nil; observedZero = nil; blocked = false
            return reset != nil
        } catch { blocked = true; throw PowerError.restoreFailed }
    }
    public var activeLease: LeaseIdentity? { lease }
    public var restorationBlocked: Bool { blocked }

    public func status(uid: UInt32) -> PowerReply {
        // Read-only, with no token or reset observation for any other uid.
        do {
            return PowerReply(active: lease != nil, restorationBlocked: blocked,
                              ownershipReset: try journal.loadOwnershipReset(uid: uid))
        } catch {
            return PowerReply(active: lease != nil, restorationBlocked: true)
        }
    }
}
