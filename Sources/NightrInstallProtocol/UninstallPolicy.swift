import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// A root-written record binds even partial removal to one verified payload.
public struct UninstallRecord: Codable, Equatable {
    public let schemaVersion: Int
    public let teamID: String
    public let version: String
    public let device: UInt64
    public let inode: UInt64
    public var staged = false
    public var payloadRemoved = false

    public init(teamID: String, version: String, device: UInt64, inode: UInt64) {
        schemaVersion = 1
        self.teamID = teamID
        self.version = version
        self.device = device
        self.inode = inode
    }

    public func validate(teamID: String, version: String) throws {
        guard schemaVersion == 1, self.teamID == teamID, self.version == version,
              InstallPolicy.validTeam(teamID), InstallPolicy.validVersion(version), inode > 0,
              !payloadRemoved || staged else { throw InstallGuardError.invalidRequest }
    }

    public func confirm(arguments: [String]) throws {
        guard arguments == [version, String(device), String(inode)] else { throw InstallGuardError.invalidRequest }
    }

    public func authorizePayload(device: UInt64, inode: UInt64) throws {
        guard !payloadRemoved, self.device == device, self.inode == inode else { throw InstallGuardError.unsafeFile }
    }
}

/// A recognized background-item inventory from the signed guard. An empty set
/// still records that the guard checked for registrations owned by other users.
/// The enclosing record binds it to the user, payload, boot and machine locks.
public struct UninstallRegistrationAbsence: Codable, Equatable {
    private let schemaVersion: Int
    public let services: Set<UninstallServiceKind>

    public init(services: Set<UninstallServiceKind>) {
        schemaVersion = 1
        self.services = services
    }

    public init(checking inventory: UninstallBackgroundItemInventory?, helperUnloaded: Bool) throws {
        guard let inventory else { throw InstallGuardError.backgroundItemInventoryUnavailable }
        try inventory.requireNoOtherUserServices()
        self.init(services: helperUnloaded ? inventory.absentServices : inventory.absentServices.subtracting([.powerHelper]))
    }

    fileprivate func validate() throws {
        guard schemaVersion == 1 else { throw InstallGuardError.invalidRequest }
    }
}

private extension UninstallBackgroundItemInventory {
    func requireNoOtherUserServices() throws {
        guard otherUserServices.isEmpty else { throw InstallGuardError.serviceRegisteredForAnotherUser }
    }
}

public struct UninstallServiceAuthorization: Codable, Equatable {
    public let id: UUID
    public let payload: UninstallRecord
    public let owner: InstallOwner
    public let issuedAt: UInt64
    public let helperUnloaded: Bool
    public let registrationAbsence: UninstallRegistrationAbsence?

    public init(id: UUID = UUID(), payload: UninstallRecord, owner: InstallOwner, issuedAt: UInt64,
                helperUnloaded: Bool, registrationAbsence: UninstallRegistrationAbsence? = nil) {
        self.id = id
        self.payload = payload
        self.owner = owner
        self.issuedAt = issuedAt
        self.helperUnloaded = helperUnloaded
        self.registrationAbsence = registrationAbsence
    }

    public func validate(teamID: String, version: String, now: UInt64) throws {
        try payload.validate(teamID: teamID, version: version)
        try InstallPolicy.validateOwner(owner)
        guard !payload.staged, owner.uid != 0, now >= issuedAt,
               now - issuedAt <= 120_000_000_000 else { throw InstallGuardError.invalidRequest }
        if let registrationAbsence {
            try registrationAbsence.validate()
            // A registration inventory does not prove launchd absence or power
            // restoration. Never let it contradict the independent helper check.
            guard helperUnloaded || !registrationAbsence.services.contains(.powerHelper) else {
                throw InstallGuardError.invalidRequest
            }
        }
    }
}

/// Once the package guard observes both machine claims on either side of
/// publication, the durable marker can authorize interrupted recovery.
public struct UninstallTransaction: Codable, Equatable {
    public let authorizationID: UUID
    public let owner: InstallOwner
    public let registrationAbsence: UninstallRegistrationAbsence?
    public private(set) var authorized = false
    public var payload: UninstallRecord

    public init(_ authorization: UninstallServiceAuthorization) {
        authorizationID = authorization.id
        owner = authorization.owner
        payload = authorization.payload
        registrationAbsence = authorization.registrationAbsence
    }

    public func validate(teamID: String, version: String) throws {
        try payload.validate(teamID: teamID, version: version)
        try InstallPolicy.validateOwner(owner)
        guard owner.uid != 0, authorized || !payload.staged else { throw InstallGuardError.invalidRequest }
        try registrationAbsence?.validate()
    }

    public func verifyRegistrationInventory(_ observed: UninstallBackgroundItemInventory?, recoveringUnstaged: Bool = false) throws {
        guard let observed else { throw InstallGuardError.backgroundItemInventoryUnavailable }
        try observed.requireNoOtherUserServices()
        // An earlier native unregister reply cannot establish the current
        // state after an interrupted coordinator has released its locks.
        let required = recoveringUnstaged ? Set(UninstallServiceKind.allCases) : registrationAbsence?.services ?? []
        guard observed.registeredServices.isEmpty, required.isSubset(of: observed.absentServices) else {
            throw InstallGuardError.serviceRegistrationUnconfirmed
        }
    }

    public mutating func authorizePublished(
        using authorization: UninstallServiceAuthorization,
        updateOwner: InstallOwner?,
        controllerOwner: InstallOwner?,
        controllerExclusive: Bool,
        now: UInt64,
        inventory: UninstallBackgroundItemInventory?
    ) throws {
        try authorization.validate(teamID: payload.teamID, version: payload.version, now: now)
        guard !authorized, authorizationID == authorization.id, payload == authorization.payload,
              registrationAbsence == authorization.registrationAbsence, owner == authorization.owner,
              updateOwner == owner, controllerOwner == owner else {
            throw InstallGuardError.ownerMismatch
        }
        guard controllerExclusive else { throw InstallGuardError.liveController }
        try verifyRegistrationInventory(inventory)
        authorized = true
    }
}

/// launchctl failure is not proof of absence unless it names this exact job.
public enum UninstallHelperProof {
    public static let label = "ai.nightr.powerhelper"

    public static func unloaded(exitStatus: Int32, output: Data) throws -> Bool {
        guard let text = String(data: output, encoding: .utf8) else { throw InstallGuardError.systemFailure }
        if exitStatus == 0 {
            guard text.hasPrefix("system/\(label) = {") else { throw InstallGuardError.systemFailure }
            return false
        }
        guard text.split(separator: "\n").contains(where: { $0 == "Could not find service \"\(label)\" in domain for system" })
        else { throw InstallGuardError.systemFailure }
        return true
    }
}

public enum UninstallReceipt {
    private static let directories: Set<String> = [
        "Applications", "usr", "usr/local", "usr/local/bin", "Library", "Library/PrivilegedHelperTools"
    ]
    private static let requiredPaths: Set<String> = [
        "Applications/Nightr.app", "Applications/Nightr.app/Contents/MacOS/NightrApp",
        "usr/local/bin/nightr", "Library/PrivilegedHelperTools/ai.nightr.installguard"
    ]

    public static func validate(path: String) throws {
        let components = path.split(separator: "/", omittingEmptySubsequences: false)
        guard !components.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }),
              !path.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              directories.contains(path) || requiredPaths.contains(path) || path.hasPrefix("Applications/Nightr.app/") else {
            throw InstallGuardError.unsafeFile
        }
    }

    public static func validateMetadata(_ data: Data, version: String) throws {
        guard let info = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              info["pkgid"] as? String == "ai.nightr.package", info["pkg-version"] as? String == version,
              info["volume"] as? String == "/", let location = info["install-location"] as? String,
              location == "/" || location.isEmpty else { throw InstallGuardError.incompleteInstallation }
    }

    public static func validateListing(from process: Process) throws {
        var missing = requiredPaths
        try readLines(from: process) { path in
            try validate(path: path)
            missing.remove(path)
        }
        guard missing.isEmpty else { throw InstallGuardError.incompleteInstallation }
    }

    /// Drain pkgutil while it runs. The runtime's receipt exceeds the pipe buffer.
    public static func readLines(from process: Process, visit: (String) throws -> Void) throws {
        var pending = Data()
        var emitted = false
        func emit() throws {
            guard !pending.isEmpty, let line = String(data: pending, encoding: .utf8) else {
                throw InstallGuardError.incompleteInstallation
            }
            try visit(line)
            emitted = true
            pending.removeAll(keepingCapacity: true)
        }
        let status = try readOutput(from: process, seconds: 15, maximumBytes: 8 * 1024 * 1024) { bytes in
            for byte in bytes {
                if byte == 10 { try emit() }
                else {
                    guard pending.count < 4096 else { throw InstallGuardError.incompleteInstallation }
                    pending.append(byte)
                }
            }
        }
        if !pending.isEmpty { try emit() }
        guard emitted, status == 0 else { throw InstallGuardError.incompleteInstallation }
    }

    public static func readOutput(from process: Process, seconds: Int, maximumBytes: Int, mergeStderr: Bool = false,
                                  consume: (ArraySlice<UInt8>) throws -> Void) throws -> Int32 {
        let pipe = Pipe()
        process.standardOutput = pipe
        if mergeStderr { process.standardError = pipe }
        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }
        try process.run()
        defer {
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            process.waitUntilExit()
        }
        let deadline = DispatchTime.now() + .seconds(seconds)
        let fd = pipe.fileHandleForReading.fileDescriptor
        var buffer = [UInt8](repeating: 0, count: 16_384)
        var total = 0
        while true {
            let now = DispatchTime.now()
            guard now < deadline else { throw InstallGuardError.systemFailure }
            let milliseconds = Int32((deadline.uptimeNanoseconds - now.uptimeNanoseconds + 999_999) / 1_000_000)
            var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&descriptor, 1, milliseconds)
            if ready < 0 && errno == EINTR { continue }
            guard ready > 0 else { throw InstallGuardError.systemFailure }
            let count = buffer.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
            if count < 0 && errno == EINTR { continue }
            guard count >= 0 else { throw InstallGuardError.systemFailure }
            if count == 0 { break }
            total += count
            guard total <= maximumBytes else { throw InstallGuardError.incompleteInstallation }
            try consume(buffer.prefix(count))
        }
        guard finished.wait(timeout: deadline) == .success, process.terminationReason == .exit else {
            throw InstallGuardError.systemFailure
        }
        return process.terminationStatus
    }
}

extension FixedCommandLink {
    /// A user-owned Intel Homebrew prefix is valid. Leave its entries to the
    /// prefix owner, even when the exact command link points into this app.
    public static func canUnlinkAsRoot(atPath path: String, canonicalTarget: String) throws -> Bool {
        let components = path.split(separator: "/", omittingEmptySubsequences: false)
        guard path.hasPrefix("/"), components.count > 1,
              !components.dropFirst().contains(where: { $0.isEmpty || $0 == ".." || $0 == "." }) else {
            throw InstallGuardError.unsafeFile
        }
        var parent = ""
        var protected = true
        for component in components.dropFirst().dropLast() {
            parent += "/" + component
            var directory = stat()
            if lstat(parent, &directory) != 0 {
                if errno == ENOENT { return false }
                throw InstallGuardError.unsafeFile
            }
            guard directory.st_mode & S_IFMT == S_IFDIR else { throw InstallGuardError.unsafeFile }
            if directory.st_uid != 0 || directory.st_mode & 0o022 != 0 { protected = false }
        }
        var link = stat()
        if lstat(path, &link) != 0 {
            if errno == ENOENT { return false }
            throw InstallGuardError.unsafeFile
        }
        guard link.st_mode & S_IFMT == S_IFLNK,
              try FileManager.default.destinationOfSymbolicLink(atPath: path) == canonicalTarget else {
            throw InstallGuardError.unrelatedCommand
        }
        guard protected else { return false }
        guard link.st_uid == 0 else { throw InstallGuardError.unsafeFile }
        return true
    }
}
