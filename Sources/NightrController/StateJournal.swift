import Foundation
import NightrCore
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

private extension ControllerState {
    var isLegacyStop: Bool { powerRestorationPending == nil && !desiredEnabled && pause == .stopped }

    mutating func inheritLegacyPowerObligation(lifecyclePending: Bool) {
        guard powerRestorationPending == nil else { return }
        // 0.1.5 wrote "clean" before release, and offline Stop cleared the
        // same bit after a crash. Only a newer owner's independent lifecycle
        // marker lets us distinguish a Stop during a worker-only drain.
        powerRestorationPending = uncleanShutdown || !isLegacyStop || !lifecyclePending
    }
}

enum StateJournal {
    static func load(directory: URL) throws -> ControllerState {
        var saved = try loadIfPresent(directory: directory)
        let lifecyclePending = try lifecycleOutstanding(directory: directory)
        saved?.inheritLegacyPowerObligation(lifecyclePending: lifecyclePending)
        var state = try restoringObligations(saved, directory: directory)
        if try restorationOutstanding(directory: directory) { state.powerRestorationPending = true }
        if lifecyclePending {
            // A legacy offline writer may have cleared the lifecycle bit.
            // An unfinished worker drain alone does not imply an active lease.
            state.powerRestorationPending = state.requiresPowerRestoration
            state.uncleanShutdown = true
        }
        return state
    }
    static func loadIfPresent(directory: URL, metadata: (stat) -> Void = { _ in }) throws -> ControllerState? {
        var info = stat()
        guard let data = try readPrivateFile(directory.appendingPathComponent("state.json"), metadata: { info = $0 }) else { return nil }
        metadata(info)
        var state = try JSONDecoder().decode(ControllerState.self, from: data)
        try validate(state)
        // 0.1.5 persisted the pause but no recovery IDs. Promote it *before*
        // Stop or a new bootstrap can replace the only evidence. Cold clients
        // and the owner must independently derive the same observation.
        if state.pause == .ownership {
            state.powerOwnershipResetRequired = true
            if state.lastPowerOwnershipLoss == nil { state.lastPowerOwnershipLoss = legacyObservation(info) }
        }
        if state.crashLimitReached && state.lastCrashLimit == nil {
            state.lastCrashLimit = legacyObservation(info)
        }
        return state
    }
    private static func legacyObservation(_ info: stat) -> UUID {
        #if canImport(Darwin)
        let timestamp = info.st_ctimespec
        #else
        let timestamp = info.st_ctim
        #endif
        // File identity only. This is never submitted as a helper-issued token.
        let key = (UInt64(info.st_ino), UInt32(truncatingIfNeeded: timestamp.tv_sec), UInt32(timestamp.tv_nsec))
        return withUnsafeBytes(of: key) { UUID(uuid: $0.load(as: uuid_t.self)) }
    }
    // Stop must also invalidate clients waiting for a first-ever launch, when
    // creating a state journal would falsely certify a clean shutdown.
    static func startIntent(directory: URL, migrateLegacyStop: Bool = false,
                            betweenReads: () throws -> Void = {}) throws -> ControllerStartIntent {
        // Migration writes the identifier before replacing the legacy journal.
        // Read in reverse order: either the old inode still identifies the Stop
        // or the new journal is visible and its marker has already committed.
        var info = stat()
        let state = try loadIfPresent(directory: directory, metadata: { info = $0 })
        let observation = try restoringOwnership(state, directory: directory).ownershipIntent
        try betweenReads()
        let data = try readPrivateFile(directory.appendingPathComponent("stop.json"))
        if let state, state.isLegacyStop {
            // 0.1.5 replaces state.json for each Stop but writes no stop.json.
            // A cold client and the new owner must see the same identifier, even
            // though bootstrap will immediately replace that legacy journal.
            #if canImport(Darwin)
            let timestamp = info.st_ctimespec
            #else
            let timestamp = info.st_ctim
            #endif
            let id = "legacy-\(info.st_ino)-\(timestamp.tv_sec)-\(timestamp.tv_nsec)"
            if migrateLegacyStop {
                try writePrivateFile(JSONEncoder().encode(id), to: "stop.json", directory: directory)
            }
            return ControllerStartIntent(lastStop: id, lastPowerOwnershipLoss: observation, lastCrashLimit: state.lastCrashLimit)
        }
        // A crash can leave stop.json one write behind. The journal's ID
        // is authoritative whenever it carries a committed candidate Stop.
        let marker = try data.map { try JSONDecoder().decode(String.self, from: $0) }
        return ControllerStartIntent(lastStop: state?.lastStopID?.uuidString ?? marker,
                                     lastPowerOwnershipLoss: observation, lastCrashLimit: state?.lastCrashLimit)
    }
    static func invalidateStarts(id: UUID, directory: URL) throws {
        try writePrivateFile(JSONEncoder().encode(id), to: "stop.json", directory: directory)
    }
    static func readPrivateFile(_ url: URL, metadata: (stat) -> Void = { _ in }) throws -> Data? {
        try readPrivateFile(metadata: metadata) {
            open(url.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        }
    }
    static func readPrivateFile(metadata: (stat) -> Void = { _ in }, openForReading: () -> Int32) throws -> Data? {
        for attempt in 0..<3 {
            let fd = openForReading()
            if fd < 0 && errno == ENOENT && attempt == 0 { return nil }
            guard fd >= 0 else { throw IPCError.invalid("cannot open controller state") }
            defer { close(fd) }
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_uid == getuid(), (info.st_mode & S_IFMT) == S_IFREG,
                  (info.st_mode & 0o777) == 0o600, info.st_size >= 0, info.st_size <= 65_536 else {
                throw IPCError.invalid("unsafe controller state")
            }
            // A concurrent atomic commit can unlink the old inode between
            // open and fstat. Reopen the name; never consume detached bytes
            // or mistake a subsequent disappearance for an empty history.
            if info.st_nlink == 0 { continue }
            guard info.st_nlink == 1 else { throw IPCError.invalid("unsafe controller state") }
            let data = try readContents(fd)
            metadata(info)
            return data
        }
        throw IPCError.invalid("controller state changed while reading")
    }
    private static func readContents(_ fd: Int32) throws -> Data {
        var data = Data(); var bytes = [UInt8](repeating: 0, count: 4096)
        while true {
            let size = read(fd, &bytes, bytes.count)
            if size < 0 && errno == EINTR { continue }
            guard size >= 0 else { throw IPCError.invalid("cannot read controller state") }
            if size == 0 { break }
            data.append(contentsOf: bytes.prefix(size))
            guard data.count <= 65_536 else { throw IPCError.invalid("controller state exceeds limit") }
        }
        return data
    }
    static func validate(_ state: ControllerState) throws {
        guard state.schemaVersion == 1 else { throw IPCError.invalid("incompatible controller state version") }
        guard (0...4).contains(state.crashRestarts), (0...10).contains(state.conditionRetries), state.agentSamples >= 0 else {
            throw IPCError.invalid("invalid controller recovery counters")
        }
        if let outage = state.outage {
            guard (1...10).contains(outage.capturedLimit), (0...outage.capturedLimit).contains(outage.consumed) else {
                throw IPCError.invalid("invalid captured hotspot attempt budget")
            }
        }
    }
    static func loadForUpdate(directory: URL, requireJournal: Bool = false) throws -> ControllerState {
        let state = try loadForReopen(directory: directory, requireJournal: requireJournal)
        guard !state.requiresPowerRestoration else {
            throw IPCError.invalid("controller did not record a clean shutdown")
        }
        return state
    }
    /// A replacement may verify prior restoration before resuming legacy
    /// intent. An offline checker cannot perform that verification.
    static func loadForReopen(directory: URL, requireJournal: Bool = false) throws -> ControllerState {
        var saved = try loadIfPresent(directory: directory)
        if requireJournal && saved == nil { throw IPCError.invalid("controller did not record a clean shutdown") }
        guard try !lifecycleOutstanding(directory: directory), try !restorationOutstanding(directory: directory),
              saved?.uncleanShutdown != true, saved?.requiresPowerRestoration != true else {
            throw IPCError.invalid("controller did not record a clean shutdown")
        }
        saved?.inheritLegacyPowerObligation(lifecyclePending: false)
        return try restoringObligations(saved, directory: directory)
    }
    static func save(_ state: ControllerState, directory: URL) throws {
        try writePrivateFile(JSONEncoder().encode(state), to: "state.json", directory: directory)
    }
    private static let pending = "power.pending"
    private static let wake = "wake.pending"
    private static let lifecycle = "controller.pending"
    private static let ownership = "ownership.json"
    // A 0.1.5 offline Stop drops both fields. A legacy helper cannot report
    // the lost token again, even if it confirms restoration successfully.
    private struct OwnershipRecord: Codable, Equatable {
        let observation: UUID
        let generation: UUID?
        let requiresStart: Bool
        let recoveryPending: Bool?
    }
    private static func ownershipRecord(directory: URL) throws -> OwnershipRecord? {
        guard let data = try readPrivateFile(directory.appendingPathComponent(ownership)) else { return nil }
        return try JSONDecoder().decode(OwnershipRecord.self, from: data)
    }
    private static func restoringOwnership(_ saved: ControllerState?, directory: URL) throws -> ControllerState {
        var state = saved ?? ControllerState()
        if let record = try ownershipRecord(directory: directory) {
            // A pending record can lead the journal by one commit. An older
            // acknowledgement must never override a newer pending observation.
            if record.requiresStart || state.lastPowerOwnershipLoss == nil {
                state.lastPowerOwnershipLoss = record.observation
                state.ownershipGeneration = record.generation
            }
            if record.requiresStart { state.powerOwnershipResetRequired = true }
            // An acknowledged Start may still be waiting for a new hold.
            // Legacy offline Stop drops this field from the main journal.
            if record.recoveryPending == true { state.ownershipRecoveryPending = true }
        }
        if state.powerOwnershipResetRequired == true, state.desiredEnabled, state.pause != .crashLimit {
            state.pause = .ownership
            state.resumePause = nil
        }
        return state
    }
    // A legacy Stop replaces the pause with Off and drops awaitingNormalWake.
    // Sleep gates acquisition, but does not prevent an otherwise clean update.
    private static func restoringObligations(_ saved: ControllerState?, directory: URL) throws -> ControllerState {
        var state = try restoringOwnership(saved, directory: directory)
        if try readPrivateFile(directory.appendingPathComponent(wake)) != nil { state.awaitingNormalWake = true }
        return state
    }
    private static func lifecycleOutstanding(directory: URL) throws -> Bool {
        try readPrivateFile(directory.appendingPathComponent(lifecycle)) != nil
    }
    private static func preserveLifecycle(directory: URL) throws {
        if try !lifecycleOutstanding(directory: directory) {
            try writePrivateFile(Data(), to: lifecycle, directory: directory)
        }
    }
    static func beginLifecycle(_ state: ControllerState, directory: URL) throws {
        _ = try preserveObligations(state, directory: directory)
        try preserveLifecycle(directory: directory)
        // The marker alone cannot distinguish repeated interrupted startups.
        // Commit the spent attempt and its consent generation before sampling.
        try save(state, directory: directory)
    }
    private static func restorationOutstanding(directory: URL) throws -> Bool {
        try readPrivateFile(directory.appendingPathComponent(pending)) != nil ||
            DisplayRestorationStore.load(directory: directory) != nil
    }
    /// Legacy offline Stop clears the lifecycle bit and discards unknown fields.
    /// Create each independent marker before the journal commit. Only the owner
    /// can clear a previous marker, after it commits positive recovery evidence.
    private static func preserveObligations(_ state: ControllerState, directory: URL) throws
        -> (power: Bool, wake: Bool, acknowledgement: OwnershipRecord?) {
        func preserve(_ name: String, needed: Bool) throws -> Bool {
            let marked = try readPrivateFile(directory.appendingPathComponent(name)) != nil
            if needed && !marked { try writePrivateFile(Data(), to: name, directory: directory) }
            return marked
        }
        var acknowledgement: OwnershipRecord?
        if let observation = state.lastPowerOwnershipLoss {
            let record = OwnershipRecord(observation: observation, generation: state.ownershipGeneration,
                                         requiresStart: state.powerOwnershipResetRequired == true,
                                         recoveryPending: state.ownershipRecoveryPending)
            let previous = try ownershipRecord(directory: directory)
            if record != previous {
                if record.requiresStart || previous == nil {
                    try writePrivateFile(JSONEncoder().encode(record), to: ownership, directory: directory)
                } else {
                    acknowledgement = record
                }
            }
        }
        return try (preserve(pending, needed: state.requiresPowerRestoration),
                    preserve(wake, needed: state.requiresNormalWake), acknowledgement)
    }
    static func saveOwned(_ state: ControllerState, directory: URL, finished: Bool = false) throws {
        let marked = try preserveObligations(state, directory: directory)
        try save(state, directory: directory)
        if let acknowledgement = marked.acknowledgement {
            try writePrivateFile(JSONEncoder().encode(acknowledgement), to: ownership, directory: directory)
        }
        if !state.requiresPowerRestoration && marked.power {
            try removePrivateFile(pending, directory: directory)
        }
        if !state.requiresNormalWake && marked.wake { try removePrivateFile(wake, directory: directory) }
        if finished && !state.uncleanShutdown && !state.requiresPowerRestoration {
            try removePrivateFile(lifecycle, directory: directory)
        }
    }
    static func stopOffline(directory: URL) throws -> ControllerState {
        // Missing state already means Off. Never manufacture shutdown evidence.
        guard let saved = try loadIfPresent(directory: directory) else {
            try invalidateStarts(id: UUID(), directory: directory)
            return ControllerState()
        }
        var state = try restoringOwnership(saved, directory: directory)
        // Promote inherited 0.1.5 obligations before another legacy writer
        // can discard them. Offline Stop has no authority to remove a marker.
        try state.inheritLegacyPowerObligation(lifecyclePending: lifecycleOutstanding(directory: directory))
        let marked = try preserveObligations(state, directory: directory)
        if state.uncleanShutdown { try preserveLifecycle(directory: directory) }
        state.powerRestorationPending = state.requiresPowerRestoration || marked.power
        if state.requiresNormalWake || marked.wake { state.awaitingNormalWake = true }
        state.recordStop()
        try save(state, directory: directory)
        if let id = state.lastStopID { try invalidateStarts(id: id, directory: directory) }
        return state
    }
    static func writePrivateFile(_ bytes: Data, to name: String, directory: URL) throws {
        let url = directory.appendingPathComponent(name)
        let temporary = directory.appendingPathComponent(".state-\(UUID().uuidString)")
        let fd = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw IPCError.invalid("cannot create private state journal") }
        defer { close(fd); unlink(temporary.path) }
        try bytes.withUnsafeBytes { buffer in
            var offset = 0
            while offset < bytes.count {
                let size = write(fd, buffer.baseAddress!.advanced(by: offset), bytes.count - offset)
                if size < 0 && errno == EINTR { continue }
                guard size > 0 else { throw IPCError.invalid("cannot write state journal") }; offset += size
            }
        }
        guard fsync(fd) == 0, rename(temporary.path, url.path) == 0 else { throw IPCError.invalid("cannot commit state journal") }
        try syncDirectory(directory)
    }
    fileprivate static func removePrivateFile(_ name: String, directory: URL) throws {
        guard unlink(directory.appendingPathComponent(name).path) == 0 else {
            if errno == ENOENT { return }
            throw IPCError.invalid("cannot clear restoration journal")
        }
        try syncDirectory(directory)
    }
    private static func syncDirectory(_ directory: URL) throws {
        let fd = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw IPCError.invalid("cannot open state directory") }
        defer { close(fd) }
        guard fsync(fd) == 0 || errno == EINVAL else { throw IPCError.invalid("cannot sync state directory") }
    }
}

package enum ServiceRefreshJournal {
    /// The caller also holds the two machine gates and checks fresh, signed
    /// idle status even for a markerless 0.1.5 journal. This check is read-only;
    /// any inherited power, wake, or ownership obligations remain for the owner.
    package static func requireQuiescence(holding ownership: RuntimeOwnership) throws {
        _ = try StateJournal.loadForReopen(directory: ownership.directory)
    }

    private static let loginBuildName = "login-service-build.json"

    package static func loginBuild(in directory: URL) throws -> String? {
        let fd = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0 && errno == ENOENT { return nil }
        guard fd >= 0 else { throw IPCError.invalid("cannot open the private login service receipt directory") }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == getuid(), info.st_mode & 0o7777 == 0o700 else {
            throw IPCError.invalid("unsafe private login service receipt directory")
        }
        var mode: mode_t = 0
        guard let data = try StateJournal.readPrivateFile(metadata: { mode = $0.st_mode }, openForReading: {
            openat(fd, loginBuildName, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        }) else { return nil }
        guard mode & 0o7777 == 0o600, let build = try? JSONDecoder().decode(String.self, from: data), !build.isEmpty else {
            throw IPCError.invalid("invalid private login service receipt")
        }
        return build
    }

    /// Registration writers hold the machine gate. A first explicit setup
    /// can precede any controller or private runtime directory.
    package static func recordLoginBuild(_ build: String, in directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        _ = try loginBuild(in: directory)
        try StateJournal.writePrivateFile(JSONEncoder().encode(build), to: loginBuildName, directory: directory)
    }
}

public struct DisplayRestoration: Codable, Equatable, Sendable {
    public let displayID: UUID
    public let brightness: Float
    public init(displayID: UUID, brightness: Float) {
        self.displayID = displayID; self.brightness = brightness
    }
}

/// The lifetime owner records the built-in display before the first dim.
/// An inactive helper cannot certify that this local change was undone.
public enum DisplayRestorationStore {
    private static let name = "display.json"
    public static func load(directory: URL = NightrPaths.runtime) throws -> DisplayRestoration? {
        guard let data = try StateJournal.readPrivateFile(directory.appendingPathComponent(name)) else { return nil }
        let value = try JSONDecoder().decode(DisplayRestoration.self, from: data)
        guard (0...1).contains(value.brightness) else { throw IPCError.invalid("invalid display brightness") }
        return value
    }
    public static func save(_ value: DisplayRestoration, directory: URL = NightrPaths.runtime) throws {
        guard (0...1).contains(value.brightness), try load(directory: directory) == nil else {
            throw IPCError.invalid("invalid or outstanding display restoration")
        }
        try StateJournal.writePrivateFile(JSONEncoder().encode(value), to: name, directory: directory)
    }
    public static func clear(directory: URL = NightrPaths.runtime) throws {
        try StateJournal.removePrivateFile(name, directory: directory)
    }
}
public enum OfflineController {
    /// Only succeeds after obtaining the same lifetime ownership lock as the live service.
    public static func stop(runtimeDirectory: URL = NightrPaths.runtime) throws {
        _ = try stopAndReadState(runtimeDirectory: runtimeDirectory)
    }
    static func stopAndReadState(runtimeDirectory: URL) throws -> ControllerState {
        let ownership = try RuntimeOwnership(directory: runtimeDirectory, globalLockDirectory: nil)
        return try withExtendedLifetime(ownership) {
            try StateJournal.stopOffline(directory: runtimeDirectory)
        }
    }
    public static func assertQuiescent(runtimeDirectory: URL = NightrPaths.runtime, requireJournal: Bool = false) throws {
        let ownership = try RuntimeOwnership(directory: runtimeDirectory, globalLockDirectory: nil)
        try withExtendedLifetime(ownership) {
            _ = try StateJournal.loadForUpdate(directory: runtimeDirectory, requireJournal: requireJournal)
        }
    }
}
