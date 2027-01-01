import Foundation
import Darwin
import NightrInstallProtocol

private let removalName = "uninstall-transaction.json"
private let completionName = "uninstall-completed.json"
private let authorizationName = "uninstall-services.json"
private let stagedName = "removed.app"
private let stagedApp = statePath + "/" + stagedName
private let appName = "Nightr.app"
private let commandLink = "/usr/local/bin/nightr"

private func installationNamespace(_ path: String) -> String {
    let dataVolume = "/System/Volumes/Data"
    return path.hasPrefix(dataVolume + "/") ? String(path.dropFirst(dataVolume.count)) : path
}

private func absent(_ name: String, in directory: Int32 = AT_FDCWD) throws -> Bool {
    var item = stat()
    if fstatat(directory, name, &item, AT_SYMLINK_NOFOLLOW) == 0 { return false }
    try require(errno == ENOENT)
    return true
}

func requireNoUninstall(_ store: RootStore) throws {
    guard try absent(removalName, in: store.directory) else { throw InstallGuardError.transactionExists }
}

private func openRecord(_ name: String, store: RootStore, mode: mode_t) throws -> Int32? {
    let fd = openat(store.directory, name, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
    if fd < 0 && errno == ENOENT { return nil }
    try require(fd >= 0)
    do {
        try metadata(fd, uid: 0, mode: mode)
        return fd
    } catch { close(fd); throw error }
}

private func loadRecord<T: Decodable>(_ type: T.Type, name: String, store: RootStore, mode: mode_t = 0o600) throws -> T? {
    guard let fd = try openRecord(name, store: store, mode: mode) else { return nil }
    defer { close(fd) }
    return try JSONDecoder().decode(type, from: readBounded(fd))
}

private func saveRecord<T: Encodable>(_ record: T, name: String, store: RootStore, mode: mode_t = 0o600) throws {
    let temporary = ".uninstall-" + UUID().uuidString
    let fd = openat(store.directory, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode)
    try require(fd >= 0)
    defer { close(fd); _ = unlinkat(store.directory, temporary, 0) }
    let data = try JSONEncoder().encode(record)
    let count = data.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
    try require(count == data.count && fchmod(fd, mode) == 0 && fsync(fd) == 0)
    try require(renameat(store.directory, temporary, store.directory, name) == 0 && fsync(store.directory) == 0)
}

private func loadRemoval(_ store: RootStore, name: String = removalName) throws -> UninstallTransaction? {
    guard let record = try loadRecord(UninstallTransaction.self, name: name, store: store) else { return nil }
    try record.validate(teamID: BuildPolicy.teamID, version: name == completionName ? record.payload.version : BuildPolicy.version)
    if name == completionName { try require(record.authorized && record.payload.payloadRemoved) }
    return record
}

/// An exclusive lock on this authorization inode outlives the coordinator if
/// it is interrupted while the app is still calling ServiceManagement.
func lockIdleServiceAuthorization(_ store: RootStore) throws -> Int32? {
    guard let fd = try openRecord(authorizationName, store: store, mode: 0o644) else { return nil }
    guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { close(fd); throw InstallGuardError.liveController }
    return fd
}

private func requireNoAppProcesses(includeHelper: Bool) throws {
    let names = includeHelper ? ["NightrApp", "NightrNetworkWorker", "nightr-powerhelper"] : ["NightrApp", "NightrNetworkWorker"]
    let count = proc_listallpids(nil, 0)
    try require(count > 0 && count < 1_048_576)
    var pids = [Int32](repeating: 0, count: Int(count) + 1024)
    let actual = pids.withUnsafeMutableBytes { proc_listallpids($0.baseAddress, Int32($0.count)) }
    try require(actual > 0 && actual < pids.count)
    for pid in pids.prefix(Int(actual)) where pid > 0 {
        var name = [CChar](repeating: 0, count: 256)
        guard proc_name(pid, &name, UInt32(name.count)) > 0, names.contains(String(cString: name)) else { continue }
        var path = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        if proc_pidpath(pid, &path, UInt32(path.count)) <= 0 {
            if errno == ESRCH || errno == ENOENT { continue }
            throw InstallGuardError.systemFailure
        }
        let executable = installationNamespace(String(cString: path))
        // The CLI and bundled Python may be the uninstall caller. The desktop
        // host and network worker, including other users' instances, must exit.
        guard !executable.hasPrefix(appPath + "/") && !executable.hasPrefix(stagedApp + "/") else {
            throw InstallGuardError.liveController
        }
    }
}

private func systemCommand(_ path: String, _ arguments: [String]) -> Process {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: path)
    process.arguments = arguments
    process.environment = ["PATH": "/usr/bin:/bin", "LC_ALL": "C"]
    process.standardInput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    return process
}

private func helperIsUnloaded() throws -> Bool {
    let process = systemCommand("/bin/launchctl", ["print", "system/\(UninstallHelperProof.label)"])
    var data = Data()
    let status = try UninstallReceipt.readOutput(from: process, seconds: 5, maximumBytes: 65_536, mergeStderr: true) {
        data.append(contentsOf: $0)
    }
    return try UninstallHelperProof.unloaded(exitStatus: status, output: data)
}

/// Confirm registrations across accounts using the OS's separate read-only
/// inventory. SMAppService reports login registrations for the requesting user
/// and may refuse unregister for an already absent item.
private func backgroundItemInventory(ownerUID: UInt32) throws -> UninstallBackgroundItemInventory {
    let process = systemCommand("/usr/bin/sfltool", ["dumpbtm"])
    let errors = Pipe()
    process.standardError = errors
    var data = Data()
    let status = try UninstallReceipt.readOutput(from: process, seconds: 5, maximumBytes: 2 * 1024 * 1024) {
        data.append(contentsOf: $0)
    }
    // Any diagnostic invalidates the observation. Never block on another
    // process retaining a writer, or retain or print the inventory itself.
    let errorFD = errors.fileHandleForReading.fileDescriptor
    var byte: UInt8 = 0
    guard status == 0, fcntl(errorFD, F_SETFL, O_NONBLOCK) == 0, read(errorFD, &byte, 1) == 0 else {
        throw InstallGuardError.serviceRegistrationUnconfirmed
    }
    return try UninstallBackgroundItemInventory.inspect(data, ownerUID: ownerUID)
}

/// The daemon holds this lock for its lifetime. A loaded daemon must prove
/// inactivity over signed XPC; independently refuse any on-disk lease, old
/// or new. The separate reset-UID records are durable user observations.
private func verifyPowerJournal(requireUnlocked: Bool) throws -> Int32? {
    let path = "/private/var/db/ai.nightr.powerhelper"
    try protectedPath("/private/var/db")
    let directory = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    if directory < 0 && errno == ENOENT { return nil }
    try require(directory >= 0)
    defer { close(directory) }
    try metadata(directory, uid: 0, mode: 0o700, directory: true)
    let fd = openat(directory, "lock", O_RDWR | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
    try require(fd >= 0)
    var retained = false
    defer { if !retained { close(fd) } }
    try metadata(fd, uid: 0, mode: 0o600)
    if requireUnlocked { try require(flock(fd, LOCK_EX | LOCK_NB) == 0) }
    try require(try absent("lease.json", in: directory))
    retained = requireUnlocked
    return retained ? fd : nil
}

private func hasPackageReceipt() throws -> Bool {
    var found = false
    try UninstallReceipt.readLines(from: systemCommand("/usr/sbin/pkgutil", ["--pkgs"])) {
        if $0 == "ai.nightr.package" { found = true }
    }
    return found
}

private func validateReceipt() throws {
    let data = try run("/usr/sbin/pkgutil", ["--pkg-info-plist", "ai.nightr.package"])
    try UninstallReceipt.validateMetadata(data, version: BuildPolicy.version)
    try UninstallReceipt.validateListing(from: systemCommand("/usr/sbin/pkgutil", ["--files", "ai.nightr.package"]))
}

private func removableCommandLink() throws -> Bool {
    try FixedCommandLink.canUnlinkAsRoot(atPath: commandLink, canonicalTarget: appPath + "/Contents/MacOS/nightr")
}

private func appIdentity(_ name: String, in directory: Int32 = AT_FDCWD) throws -> UninstallRecord {
    var item = stat()
    try require(fstatat(directory, name, &item, AT_SYMLINK_NOFOLLOW) == 0)
    try require(item.st_uid == 0 && item.st_mode & S_IFMT == S_IFDIR && item.st_mode & 0o022 == 0)
    return UninstallRecord(teamID: BuildPolicy.teamID, version: BuildPolicy.version,
                           device: UInt64(truncatingIfNeeded: item.st_dev), inode: UInt64(item.st_ino))
}

private func verifiedPayload(at path: String = appPath) throws -> UninstallRecord {
    let identity = try appIdentity(path)
    try require(try installedVersion(receipt: false, at: path, verifyNestedCode: true) == BuildPolicy.version)
    try validateReceipt()
    try require(try appIdentity(path) == identity)
    return identity
}

private func syncProtectedDirectory(_ path: String) throws {
    try protectedPath(path)
    let fd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    try require(fd >= 0)
    defer { close(fd) }
    try require(fsync(fd) == 0)
}

private func requireCoordinator(_ owner: InstallOwner) throws {
    try InstallPolicy.validateOwner(owner)
    try require(try owner.uid != 0 && owner.bootID == bootIdentifier())
    var pid = getppid()
    for _ in 0..<12 {
        guard pid > 1 else { break }
        let info = try processInfo(pid)
        if pid == owner.pid {
            try require(info.pbi_uid == owner.uid && info.pbi_start_tvsec == owner.processStartSeconds &&
                        info.pbi_start_tvusec == owner.processStartMicroseconds)
            let runtime = URL(fileURLWithPath: appPath + "/Contents/Resources/runtime")
            let executable = try installationNamespace(executablePath(pid))
            try require(executable.hasPrefix(runtime.path + "/") && ["arm64", "x86_64"].contains { architecture in
                let python = runtime.appendingPathComponent(architecture + "/bin/python3")
                return executable == installationNamespace(python.resolvingSymlinksInPath().path)
            })
            try protectedPath(executable, stop: "/Applications")
            return
        }
        pid = Int32(info.pbi_ppid)
    }
    throw InstallGuardError.ownerMismatch
}

func uninstallCheck(_ store: RootStore, update: Int32) throws {
    try exclusiveRecordLock(update)
    try require(try store.load() == nil)
    try requireNoUninstall(store)
    try require(try absent(completionName, in: store.directory) && absent(stagedName, in: store.directory))
    _ = try removableCommandLink()
    _ = try verifiedPayload()
}

func checkInactiveHelper(_ store: RootStore) throws {
    try require(try store.load() == nil)
    try requireNoUninstall(store)
    _ = try verifiedPayload()
    try require(try helperIsUnloaded())
    let power = try verifyPowerJournal(requireUnlocked: true)
    defer { if let power { close(power) } }
    try require(try helperIsUnloaded())
}

func checkUninstallServices(_ store: RootStore, update: Int32, controller: Int32, confirmation: [String]) throws {
    guard let owner = try lockOwner(update) else { throw InstallGuardError.ownerMismatch }
    try requireCoordinator(owner)
    try require(try lockOwner(controller) == owner)
    guard managedControllerIsExclusive(controller) else { throw InstallGuardError.liveController }
    try require(try store.load() == nil)
    try requireNoUninstall(store)
    try require(try absent(completionName, in: store.directory) && absent(stagedName, in: store.directory))
    let idle = try lockIdleServiceAuthorization(store)
    defer { if let idle { close(idle) } }
    _ = try removableCommandLink()
    let payload = try verifiedPayload()
    try payload.confirm(arguments: confirmation)
    try requireNoAppProcesses(includeHelper: false)
    let unloaded = try helperIsUnloaded()
    let power = try verifyPowerJournal(requireUnlocked: unloaded)
    defer { if let power { close(power) } }
    if unloaded { try require(try helperIsUnloaded()) }
    let inventory = try? backgroundItemInventory(ownerUID: owner.uid)
    let absence = try UninstallRegistrationAbsence(checking: inventory, helperUnloaded: unloaded)
    try require(try lockOwner(update) == owner && lockOwner(controller) == owner && managedControllerIsExclusive(controller))
    let authorization = UninstallServiceAuthorization(payload: payload, owner: owner,
        issuedAt: DispatchTime.now().uptimeNanoseconds, helperUnloaded: unloaded, registrationAbsence: absence)
    try saveRecord(authorization, name: authorizationName, store: store, mode: 0o644)
}

private func freshRemoval(_ store: RootStore, update: Int32, controller: Int32, confirmation: [String]) throws -> UninstallTransaction {
    guard !confirmation.isEmpty, try absent(stagedName, in: store.directory),
          let authorization = try loadRecord(UninstallServiceAuthorization.self, name: authorizationName,
                                             store: store, mode: 0o644)
    else { throw InstallGuardError.invalidRequest }
    try authorization.validate(teamID: BuildPolicy.teamID, version: BuildPolicy.version, now: DispatchTime.now().uptimeNanoseconds)
    try requireCoordinator(authorization.owner)
    try require(try lockOwner(update) == authorization.owner && lockOwner(controller) == authorization.owner &&
                managedControllerIsExclusive(controller))
    let payload = try verifiedPayload()
    try payload.confirm(arguments: confirmation)
    try require(payload == authorization.payload)
    // Publish before the last ownership check: if the parent exits just as
    // we check, new controllers already see the marker. An interrupted
    // provisional marker never grants permission to delete the app.
    var transaction = UninstallTransaction(authorization)
    try saveRecord(transaction, name: removalName, store: store)
    do {
        let inventory = try? backgroundItemInventory(ownerUID: transaction.owner.uid)
        try transaction.authorizePublished(using: authorization, updateOwner: lockOwner(update),
            controllerOwner: lockOwner(controller), controllerExclusive: managedControllerIsExclusive(controller),
            now: DispatchTime.now().uptimeNanoseconds, inventory: inventory)
    } catch {
        try require(unlinkat(store.directory, removalName, 0) == 0 && fsync(store.directory) == 0)
        throw error
    }
    try saveRecord(transaction, name: removalName, store: store)
    return transaction
}

private func stagePayload(_ transaction: UninstallTransaction, store: RootStore, recovering: Bool) throws {
    let record = transaction.payload
    let applications = open("/Applications", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    try require(applications >= 0)
    defer { close(applications) }
    var directory = stat()
    try require(fstat(applications, &directory) == 0 && directory.st_uid == 0 && directory.st_mode & 0o002 == 0)
    let original = try verifiedPayload()
    try record.authorizePayload(device: original.device, inode: original.inode)
    // Even an authorized interruption may outlive the earlier inventory.
    // Require fresh evidence whenever the original app is still in place.
    try transaction.verifyRegistrationInventory(try? backgroundItemInventory(ownerUID: transaction.owner.uid),
                                                recoveringUnstaged: recovering)
    try require(try appIdentity(appName, in: applications) == original)
    try requireNoAppProcesses(includeHelper: true)
    try require(renameatx_np(applications, appName, store.directory, stagedName, UInt32(RENAME_EXCL)) == 0)
    do {
        let staged = try appIdentity(stagedName, in: store.directory)
        try record.authorizePayload(device: staged.device, inode: staged.inode)
    } catch {
        // An administrator might have swapped the app entry in /Applications.
        // Return the moved name if still possible and never delete that vnode.
        try require(renameatx_np(store.directory, stagedName, applications, appName, UInt32(RENAME_EXCL)) == 0)
        try require(fsync(applications) == 0 && fsync(store.directory) == 0)
        throw error
    }
    try require(fsync(applications) == 0 && fsync(store.directory) == 0)
}

private func validateStagedTree(device: UInt64) throws {
    var enumerationError: Error?
    let url = URL(fileURLWithPath: stagedApp)
    guard let entries = FileManager.default.enumerator(at: url, includingPropertiesForKeys: nil, errorHandler: { _, error in
        enumerationError = error
        return false
    }) else { throw InstallGuardError.unsafeFile }
    for case let entry as URL in entries {
        var info = stat()
        // Enumeration and removal do not follow symbolic links. Exclude even
        // a locally mounted filesystem beneath the otherwise fixed app path.
        try require(lstat(entry.path, &info) == 0 && UInt64(truncatingIfNeeded: info.st_dev) == device)
    }
    if let enumerationError { throw enumerationError }
}

private func removePayload(_ initial: UninstallTransaction, store: RootStore, recovering: Bool) throws {
    try require(initial.authorized)
    var transaction = initial
    let record = initial.payload
    if try !absent(appPath) {
        try require(try !record.staged && absent(stagedName, in: store.directory))
        try stagePayload(transaction, store: store, recovering: recovering)
    }
    if try !absent(stagedName, in: store.directory) {
        let staged = try appIdentity(stagedName, in: store.directory)
        try record.authorizePayload(device: staged.device, inode: staged.inode)
        if !record.staged {
            let verified = try verifiedPayload(at: stagedApp)
            try record.authorizePayload(device: verified.device, inode: verified.inode)
            transaction.payload.staged = true
            try saveRecord(transaction, name: removalName, store: store)
        }
        try validateStagedTree(device: record.device)
        try FileManager.default.removeItem(atPath: stagedApp)
    } else { try require(record.staged) }
    transaction.payload.payloadRemoved = true
    try saveRecord(transaction, name: removalName, store: store)
}

/// A crash after the guard unlinks itself can leave only the completion
/// receipt. A later signed package can discard that fully finished record.
func discardCompletedRemovalForInstall(_ store: RootStore) throws {
    guard try loadRemoval(store, name: completionName) != nil else { return }
    try require(try absent(guardPath) && absent(appPath) && absent(stagedName, in: store.directory) && !hasPackageReceipt())
    try require(unlinkat(store.directory, completionName, 0) == 0 && fsync(store.directory) == 0)
}

func uninstall(_ store: RootStore, update: Int32, controller: Int32, confirmation: [String]) throws {
    let recovering = confirmation.isEmpty
    if recovering {
        // Only a standalone recovery acquires the gates itself. The live
        // coordinator owns both throughout a newly confirmed removal.
        try exclusiveRecordLock(update)
        guard flock(controller, LOCK_EX | LOCK_NB) == 0 else { throw InstallGuardError.liveController }
    } else {
        try requireNoUninstall(store)
        try require(try absent(completionName, in: store.directory))
    }
    let idle = try lockIdleServiceAuthorization(store)
    defer { if let idle { close(idle) } }
    try require(try store.load() == nil)
    // Acquire this only after unload, and hold it across the entire removal.
    try require(try helperIsUnloaded())
    let power = try verifyPowerJournal(requireUnlocked: true)
    defer { if let power { close(power) } }
    try require(try helperIsUnloaded())
    try requireNoAppProcesses(includeHelper: true)
    _ = try removableCommandLink()

    if let completed = try loadRemoval(store, name: completionName) {
        try require(recovering)
        try completed.validate(teamID: BuildPolicy.teamID, version: BuildPolicy.version)
        try requireNoUninstall(store)
    } else {
        let transaction: UninstallTransaction
        if recovering {
            guard let saved = try loadRemoval(store) else { throw InstallGuardError.invalidRequest }
            guard saved.authorized else {
                // A crash before the post-publication check can only be
                // rolled back, under both locks and with the original intact.
                try require(try absent(stagedName, in: store.directory) && verifiedPayload() == saved.payload)
                try require(unlinkat(store.directory, removalName, 0) == 0 && fsync(store.directory) == 0)
                fputs("Removal was not authorized. Run nightr uninstall again to confirm.\n", stderr)
                throw InstallGuardError.invalidRequest
            }
            transaction = saved
        } else {
            transaction = try freshRemoval(store, update: update, controller: controller, confirmation: confirmation)
        }
        let record = transaction.payload
        if !record.payloadRemoved {
            do { try removePayload(transaction, store: store, recovering: recovering) }
            catch {
                // There is nothing to recover if staging never took place and
                // the same intact app remains at its original location.
                if !record.staged, try absent(stagedName, in: store.directory),
                   (try? verifiedPayload()) == record, try loadRemoval(store) == transaction {
                    try require(unlinkat(store.directory, removalName, 0) == 0 && fsync(store.directory) == 0)
                }
                throw error
            }
        }
        try require(try absent(appPath) && absent(stagedName, in: store.directory))
        if try removableCommandLink() {
            try require(unlink(commandLink) == 0)
            try syncProtectedDirectory("/usr/local/bin")
        }
        if try hasPackageReceipt() {
            try validateReceipt()
            _ = try run("/usr/sbin/pkgutil", ["--forget", "ai.nightr.package"])
        }
        if idle != nil { try require(unlinkat(store.directory, authorizationName, 0) == 0) }
        try require(renameatx_np(store.directory, removalName, store.directory, completionName, UInt32(RENAME_EXCL)) == 0)
        try require(fsync(store.directory) == 0)
    }

    try require(try absent(appPath) && absent(stagedName, in: store.directory) && !removableCommandLink() && !hasPackageReceipt())
    // Keep the root lock inodes in place for waiting installers. The completed
    // receipt covers interruption until the guard itself is gone.
    try require(unlink(guardPath) == 0)
    try syncProtectedDirectory("/Library/PrivilegedHelperTools")
    try require(unlinkat(store.directory, completionName, 0) == 0 && fsync(store.directory) == 0)
    if recovering {
        // Root must not act on a user's package record or run their Homebrew.
        fputs("System removal complete. User and Homebrew receipts may remain.\n" +
              "To finish cleanup, restore the signed Nightr.pkg for \(BuildPolicy.version) with the command-line installer. " +
              "Then run nightr uninstall as the original user and confirm the same owner and version.\n", stderr)
    }
}
