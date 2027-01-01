import Foundation
#if canImport(CryptoKit)
import CryptoKit
#endif
#if canImport(Darwin)
import Darwin
import Security
#else
import Glibc
#endif
import NightrCore

public enum NightrPaths {
    public static var config: URL {
        let env = ProcessInfo.processInfo.environment
        return URL(fileURLWithPath: env["XDG_CONFIG_HOME"].flatMap { $0.isEmpty ? nil : $0 } ?? NSHomeDirectory() + "/.config")
            .appendingPathComponent("nosleep/config.json")
    }
    public static var globalLocks: URL? {
        // Signed distribution copies participate even if a user moves the executable.
        // Otherwise copying a legitimate signed CLI could bypass update exclusion.
        let directory = URL(fileURLWithPath: "/Library/Application Support/Nightr")
#if canImport(Darwin)
        var code: SecCode?
        var staticCode: SecStaticCode?
        var information: CFDictionary?
        if SecCodeCopySelf([], &code) == errSecSuccess, let code,
           SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode,
           SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &information) == errSecSuccess,
           let values = information as? [String: Any],
           let team = values[kSecCodeInfoTeamIdentifier as String] as? String, !team.isEmpty { return directory }
#endif
        // Canonical installation failures also fail closed before helper setup.
        let executable = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL.resolvingSymlinksInPath().path
        return executable.hasPrefix("/Applications/Nightr.app/Contents/MacOS/") ? directory : nil
    }
    public static var runtime: URL {
        URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support/Nightr/runtime")
    }
}
public struct SettingsStore: Sendable {
    public let url: URL
    public init(url: URL = NightrPaths.config) { self.url = url }
    public func load() throws -> Settings {
        try load(from: url)
    }
    private func load(from target: URL) throws -> Settings {
        guard FileManager.default.fileExists(atPath: target.path) else { return Settings() }
        return try JSONDecoder().decode(Settings.self, from: Data(contentsOf: target))
    }
    private static let unreadableStartConfig = SettingsError.invalid("Saved preferences could not be read or validated. Review preferences with nightr config.")

    public func loadForStart() throws -> (settings: Settings, configSource: Data) {
        let target = try resolvedStartTarget()
        do { return (try load(from: target), Self.sourceIdentity(for: target)) }
        catch { throw Self.unreadableStartConfig }
    }

    func targetForRun(configSource: Data?) throws -> URL {
        guard let configSource else { return url.resolvingSymlinksInPath() }
        let target = try resolvedStartTarget()
        guard Self.sourceIdentity(for: target) == configSource else {
            throw IPCError.invalid(IPCError.configSourceMismatchMessage)
        }
        return target
    }

    private func resolvedStartTarget() throws -> URL {
        var candidate = url.absoluteURL
        var missing: [String] = []
        // Config may not exist yet. Resolve the closest existing ancestor and
        // retain the missing suffix, following an alias even before its target exists.
        for _ in 0..<Int(PATH_MAX) {
            if let path = realpath(candidate.path, nil) {
                defer { free(path) }
                let ancestor = URL(fileURLWithPath: String(cString: path))
                return missing.reversed().reduce(ancestor) { $0.appendingPathComponent($1) }
            }
            guard errno == ENOENT else { break }
            if let destination = try? FileManager.default.destinationOfSymbolicLink(atPath: candidate.path) {
                candidate = URL(fileURLWithPath: destination, relativeTo: candidate.deletingLastPathComponent()).absoluteURL
            } else {
                missing.append(candidate.lastPathComponent)
                candidate.deleteLastPathComponent()
            }
        }
        throw Self.unreadableStartConfig
    }

    private static func sourceIdentity(for target: URL) -> Data {
        // No private path is sent on the wire. Hash the filename, not the
        // contents or stat data: an atomic Save replaces the destination inode.
        #if canImport(CryptoKit)
        return Data(SHA256.hash(data: Data(target.path.utf8)))
        #else
        // Portable FNV-1a (128-bit) for the controller library on Linux, where
        // the CLI cannot start protection.
        var high: UInt64 = 0x6c62272e07bb0142
        var low: UInt64 = 0x62b821756295c58d
        for byte in target.path.utf8 {
            let input = low ^ UInt64(byte)
            let product = input.multipliedFullWidth(by: 0x13b)
            high = (high &* 0x13b) &+ (input << 24) &+ product.high
            low = product.low
        }
        return [high.bigEndian, low.bigEndian].withUnsafeBytes { Data($0) }
        #endif
    }
    // The shared nosleep JSON has no writer or generation field. Only a
    // desktop Save publishes live intent; CLI replacements are next-run only.
    struct DesktopPolicy: Codable, Equatable {
        let id: UUID
        let cutoff: Int?
        // A CLI write can replace config.json between the desktop rename
        // and first acquisition. Keep that desktop generation in the private
        // receipt; older cutoff-only receipts still decode.
        let settings: Settings?
        var loginRemovalPending: Bool?
    }
    private struct PolicyReceipt: Codable {
        let committed: DesktopPolicy?
        let pending: DesktopPolicy?
    }
    private func receiptURL(for target: URL) -> URL {
        target.deletingLastPathComponent().appendingPathComponent(".\(target.lastPathComponent).nightr-battery")
    }
    private struct UnreadableReceipt: LocalizedError {
        var errorDescription: String? {
            "Cannot read the private Settings receipt beside your configuration. Check that the .nightr-battery file is a regular file owned by you with permissions 0600, then retry."
        }
    }
    private func readReceipt(_ url: URL) throws -> Data? {
        do { return try StateJournal.readPrivateFile(url) }
        catch { throw UnreadableReceipt() }
    }
    private func stagingURL(for target: URL, id: UUID) -> URL {
        target.deletingLastPathComponent().appendingPathComponent(".nightr-config-\(id.uuidString)")
    }
    private func recordPolicy(_ committed: DesktopPolicy?, preparing pending: DesktopPolicy? = nil, for target: URL) throws {
        let receipt = PolicyReceipt(committed: committed, pending: pending)
        try StateJournal.writePrivateFile(JSONEncoder().encode(receipt), to: receiptURL(for: target).lastPathComponent,
                                          directory: target.deletingLastPathComponent())
    }
    func desktopPolicy() throws -> DesktopPolicy? {
        try desktopPolicy(for: url.resolvingSymlinksInPath())
    }
    private func desktopPolicy(for target: URL) throws -> DesktopPolicy? {
        let receiptURL = receiptURL(for: target)
        for _ in 0..<3 {
            guard let data = try readReceipt(receiptURL) else { return nil }
            let receipt = try JSONDecoder().decode(PolicyReceipt.self, from: data)
            var policy = receipt.committed
            if let pending = receipt.pending {
                // The config rename consumes this unique staging name. Unlike
                // the destination inode, that fact survives a later CLI edit.
                var info = stat()
                if lstat(stagingURL(for: target, id: pending.id).path, &info) != 0 {
                    guard errno == ENOENT else { throw CocoaError(.fileReadUnknown) }
                    // Rollback replaces the receipt before removing the draft.
                    guard try readReceipt(receiptURL) == data else { continue }
                    policy = pending
                }
            }
            if let cutoff = policy?.cutoff, !(1...100).contains(cutoff) {
                throw SettingsError.invalid("Invalid desktop battery policy")
            }
            if let settings = policy?.settings,
               policy?.cutoff != (settings.batteryProtection ? settings.batteryBelow : nil) {
                throw SettingsError.invalid("Inconsistent desktop battery policy")
            }
            if policy?.loginRemovalPending == true, policy?.settings?.launchAtLogin != false {
                throw SettingsError.invalid("Inconsistent desktop login policy")
            }
            return policy
        }
        throw SettingsError.invalid("Desktop battery policy changed while reading")
    }
    func loadForRun(configSource: Data? = nil) throws -> (settings: Settings, desktopID: UUID?) {
        // A Save crossing the defaults read must neither be acknowledged
        // against older settings nor replayed over explicit run options.
        for _ in 0..<3 {
            let target = try targetForRun(configSource: configSource)
            let snapshot: (settings: Settings, desktopID: UUID?)
            do {
                let id = try desktopPolicy(for: target)?.id
                let settings = try load(from: configSource == nil ? url : target)
                guard try desktopPolicy(for: target)?.id == id else { continue }
                snapshot = (settings, id)
            } catch let error as UnreadableReceipt {
                throw error
            } catch where configSource != nil {
                throw Self.unreadableStartConfig
            }
            // Pair defaults and the receipt with the verified source even
            // if a config alias is retargeted while the defaults are read.
            if try targetForRun(configSource: configSource) == target { return snapshot }
        }
        throw SettingsError.invalid("Settings changed during startup. Try again.")
    }
    public struct Commit: Sendable {
        public let id: UUID
        public let bytes: Data
        public let request: ControllerRequest
        public let loginRemovalPending: Bool

        fileprivate init(bytes: Data, settings: Settings, id: UUID, loginRemovalPending: Bool) {
            self.id = id
            self.bytes = bytes
            self.loginRemovalPending = loginRemovalPending
            var request = ControllerRequest(command: .applySettings, settings: settings)
            request.desktopSaveID = id
            self.request = request
        }
    }
    /// The preferences reached the controller, but macOS did not confirm every
    /// login removal. Keep the receipt available for a later retry.
    package struct LoginRemovalPendingError: LocalizedError {
        package let commitID: UUID
        let detail: String
        package var errorDescription: String? { detail }
    }
    private func readForEditing(from target: URL) throws -> (settings: Settings, bytes: Data?) {
        let bytes: Data
        do { bytes = try Data(contentsOf: target) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return (.init(), nil) }
        return (try JSONDecoder().decode(Settings.self, from: bytes), bytes)
    }

    public func loadForEditing() throws -> (settings: Settings, bytes: Data?, pendingLoginRemoval: Commit?) {
        let target = try resolvedStartTarget()
        let defaults = try readForEditing(from: target)
        let pending = try pendingLoginPolicy(for: target, defaults: defaults.settings).map(removalCommit)
        return (defaults.settings, defaults.bytes, pending)
    }

    /// True only while the delivered opt-out is still the unresolved receipt.
    /// Guided Setup uses this to allow a second Continue without rewriting or
    /// clearing the removal obligation.
    package func isCurrentPendingLoginRemoval(_ commitID: UUID) throws -> Bool {
        try loadForEditing().pendingLoginRemoval?.id == commitID
    }

    /// Settings can finish saving unrelated preferences while the same
    /// opt-out remains pending. An offline Settings window saves defaults
    /// for the next owner without attempting to remove a login service.
    package func canFinishSaveWithPendingRemoval(_ saved: Commit, error: Error) -> Bool {
        guard error is ControllerUnavailableError || (error as? LoginRemovalPendingError)?.commitID == saved.id else {
            return false
        }
        return (try? isCurrentPendingLoginRemoval(saved.id)) == true
    }

    private func pendingLoginPolicy(for target: URL, defaults: Settings) throws -> DesktopPolicy? {
        guard !defaults.launchAtLogin, let policy = try desktopPolicy(for: target), policy.loginRemovalPending == true else {
            return nil
        }
        return policy
    }

    private func removalCommit(_ policy: DesktopPolicy) throws -> Commit {
        // The receipt, not the CLI defaults file, authorizes live settings.
        guard let settings = policy.settings else { throw SettingsError.invalid("Missing desktop login settings") }
        return Commit(bytes: try Self.encode(settings), settings: settings, id: policy.id, loginRemovalPending: true)
    }

    @MainActor public func finishDesktopSave(
        _ saved: Commit, gate: () throws -> DesktopRegistrationGate, services: () -> [any DesktopServiceRegistration],
        apply: (Commit) async throws -> Void, loginRemovalFinished: () -> Void = {}
    ) async throws {
        try await DesktopSettingsDelivery.finish(saved, removingLogin: saved.loginRemovalPending, identify: \.id, apply: apply,
            removeLoginIfReconciled: { acknowledged in
                try removeLoginIfReconciled(acknowledged, gate: gate, services: services)
            }, loginRemovalFinished: loginRemovalFinished)
    }

    @MainActor private func removeLoginIfReconciled(
        _ acknowledged: UUID?, gate: () throws -> DesktopRegistrationGate, services: () -> [any DesktopServiceRegistration]
    ) throws -> Commit? {
        let pending = try loadForEditing().pendingLoginRemoval
        guard let pending, pending.id == acknowledged else { return pending }
        return try gate().withLock {
            try withSettingsWriteLock { target in
                let defaults = try readForEditing(from: target).settings
                guard var policy = try pendingLoginPolicy(for: target, defaults: defaults) else { return nil }
                guard policy.id == acknowledged else { return try removalCommit(policy) }
                guard try resolvedStartTarget() == target else { throw Self.editConflict }
                do {
                    _ = try DesktopRegistrationGate.updateLoginRegistration(services(), enabled: false)
                } catch {
                    throw LoginRemovalPendingError(commitID: policy.id, detail: error.localizedDescription)
                }
                // Settling removal doesn't publish a new desktop generation
                // or change any unrelated next-run defaults.
                policy.loginRemovalPending = nil
                try recordPolicy(policy, for: target)
                return nil
            }
        }
    }

    public struct GuidedLoginChoice {
        public var enabled: Bool
        fileprivate var original: Bool
        fileprivate var undeliveredEnable: Commit?

        public init(enabled: Bool) {
            self.enabled = enabled
            original = enabled
        }

        public mutating func didDeliver(_ commit: Commit) {
            if undeliveredEnable?.id == commit.id { undeliveredEnable = nil }
        }
    }

    @MainActor public func prepareGuidedLogin(
        _ choice: inout GuidedLoginChoice,
        gate: () throws -> DesktopRegistrationGate, services: () -> [any DesktopServiceRegistration]
    ) throws -> (commit: Commit?, approvalPending: Bool) {
        let selected = choice.enabled
        let edited = selected != choice.original
        let snapshot = try loadForEditing()
        let result: (commit: Commit?, approvalPending: Bool)
        if selected && (edited || snapshot.settings.launchAtLogin) {
            result = try gate().withLock {
                try withSettingsWriteLock(creatingDirectory: true) { target in
                    let latest = try readForEditing(from: target)
                    // An unchanged checkmark can complete first-time registration
                    // only while login is still enabled in the saved preferences.
                    if !edited && !latest.settings.launchAtLogin {
                        let pending = try pendingLoginPolicy(for: target, defaults: latest.settings).map(removalCommit)
                        return (pending, false)
                    }
                    let currentID = try desktopPolicy(for: target)?.id
                    let registration = try DesktopRegistrationGate.enableLoginAndSaveWhileLocked(services()) { () -> Commit? in
                        if latest.settings.launchAtLogin {
                            let pending = choice.undeliveredEnable
                            return pending?.id == currentID ? pending : nil
                        }
                        var updated = latest.settings
                        updated.launchAtLogin = true
                        return try commit(updated, expected: latest.bytes, to: target)
                    }
                    return (registration.saved, registration.approvalPending)
                }
            }
        } else if edited && snapshot.settings.launchAtLogin {
            var updated = snapshot.settings
            updated.launchAtLogin = false
            result = (try commit(updated, expected: snapshot.bytes), false)
        } else {
            result = (snapshot.pendingLoginRemoval, false)
        }
        // A successful save consumes this edit even if delivery fails later.
        // Retry must treat the selection as unchanged and re-read the preference.
        choice.original = selected
        choice.undeliveredEnable = result.commit?.request.settings?.launchAtLogin == true ? result.commit : nil
        return result
    }

    private static func encode(_ settings: Settings) throws -> Data {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(settings)
    }
    /// Keep the delivery tied to this rename even if another writer commits
    /// before the app gets to send its controller request.
    public func commit(_ settings: Settings, expected: Data?) throws -> Commit {
        try withSettingsWriteLock(creatingDirectory: true) { target in
            try commit(settings, expected: expected, to: target)
        }
    }
    private func commit(_ settings: Settings, expected: Data?, to target: URL) throws -> Commit {
        try saveWhileLocked(settings, expected: expected, id: UUID(), to: target) { temporary, target in
            guard rename(temporary.path, target.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
        }
    }
    @discardableResult public func save(_ settings: Settings, expected: Data?) throws -> Data {
        try commit(settings, expected: expected).bytes
    }
    /// Optimistic conflict detection preserves existing linked legacy configurations.
    @discardableResult func save(_ settings: Settings, expected: Data?, id: UUID = UUID(), replace: (URL, URL) throws -> Void) throws -> Data {
        try withSettingsWriteLock(creatingDirectory: true) { target in
            try saveWhileLocked(settings, expected: expected, id: id, to: target, replace: replace).bytes
        }
    }

    private static let editConflict = SettingsError.invalid("config changed while editing; reopen Settings")

    /// Share the editor's directory lock for each synchronous registration
    /// decision. Leave it free during asynchronous service exit so a newer
    /// opt-out can commit. Never create a preferences file for defaults.
    package func withLoginRefreshSettings<Value>(_ operation: () throws -> Value) throws -> Value {
        try withSettingsWriteLock(creatingDirectory: true) { _ in try operation() }
    }

    private func withSettingsWriteLock<Value>(creatingDirectory: Bool = false, _ operation: (URL) throws -> Value) throws -> Value {
        let target = try resolvedStartTarget()
        let directory = target.deletingLastPathComponent()
        if creatingDirectory { try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true) }
        // Share the lock with nosleep_config.write. Login operations that also
        // need the machine gate take that gate before this nonblocking lock.
        let fd = open(directory.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
        defer { close(fd) }
        guard advisoryLock(fd, LOCK_EX | LOCK_NB) == 0 else { throw SettingsError.invalid("Another Settings save is in progress") }
        guard try resolvedStartTarget() == target else { throw Self.editConflict }
        return try operation(target)
    }

    private func saveWhileLocked(
        _ settings: Settings, expected: Data?, id: UUID, to target: URL, replace: (URL, URL) throws -> Void
    ) throws -> Commit {
        try settings.validate()
        let current = try readForEditing(from: target)
        guard current.bytes == expected else { throw Self.editConflict }
        let previous = try desktopPolicy(for: target)
        let removingLogin = !settings.launchAtLogin && (current.settings.launchAtLogin || previous?.loginRemovalPending == true)
        let policy = DesktopPolicy(id: id, cutoff: settings.batteryProtection ? settings.batteryBelow : nil,
                                   settings: settings, loginRemovalPending: removingLogin ? true : nil)
        let bytes = try Self.encode(settings)
        let mode = (try? FileManager.default.attributesOfItem(atPath: target.path)[.posixPermissions]) ?? NSNumber(value: 0o600)
        let temporary = stagingURL(for: target, id: id)
        try bytes.write(to: temporary, options: .withoutOverwriting)
        var staged = false
        defer { if !staged { try? FileManager.default.removeItem(at: temporary) } }
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: temporary.path)
        staged = true
        do {
            try recordPolicy(previous, preparing: policy, for: target)
            guard try readForEditing(from: target).bytes == expected, try resolvedStartTarget() == target else {
                throw Self.editConflict
            }
            try replace(temporary, target)
        } catch {
            // If even rollback fails, leave the staging name in place. Its
            // presence prevents an interrupted Save from publishing live policy.
            try recordPolicy(previous, for: target)
            staged = false
            throw error
        }
        // This only shortens future reads. The rename already committed both.
        try? recordPolicy(policy, for: target)
        return Commit(bytes: bytes, settings: settings, id: id, loginRemovalPending: removingLogin)
    }
}
