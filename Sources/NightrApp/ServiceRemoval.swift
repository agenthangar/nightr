#if os(macOS)
import Foundation
import Darwin
import Security
import ServiceManagement
import NightrCore
import NightrInstallProtocol
import NightrPowerClient

@MainActor enum ServiceRemoval {
    static func runCommand() -> Never {
        Task {
            do { try await remove(); exit(0) }
            catch {
                FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
                exit(1)
            }
        }
        RunLoop.main.run()
        exit(1)
    }

    private static func remove() async throws {
        let team = try installedSigningTeam()
        let fd = try openMachineFile("uninstall-services.json", mode: 0o644)
        defer { close(fd) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw notAuthorized }
        var file = stat()
        guard fstat(fd, &file) == 0, (1...4096).contains(file.st_size) else { throw notAuthorized }
        var bytes = [UInt8](repeating: 0, count: Int(file.st_size))
        let count = bytes.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
        guard count == bytes.count else { throw notAuthorized }
        let authorization = try JSONDecoder().decode(UninstallServiceAuthorization.self, from: Data(bytes))
        try checkAuthorization(authorization, file: file, team: team)

        try await DesktopServiceRemoval.remove(helper: DesktopSetup.helperService(), login: DesktopSetup.loginServices(),
            authorizeChanges: {
                try checkAuthorization(authorization, file: file, team: team)
            }, inventoryConfirmsAbsence: { service in
                authorization.registrationAbsence?.services.contains(service.kind) == true
            }, unregister: unregister, observePower: { status in
                switch status {
                case .enabled:
                    let client = try SignedPowerClient(teamID: team)
                    defer { client.invalidate() }
                    return try await withCheckedThrowingContinuation { continuation in
                        client.status { result in
                            continuation.resume(with: result.map { ($0.active, $0.restorationBlocked || $0.lease != nil) })
                        }
                    }
                case .notRegistered, .requiresApproval, .notFound:
                    // These statuses alone do not exclude a loaded helper or
                    // an outstanding lease. Only the fixed root guard can.
                    guard authorization.helperUnloaded else {
                        throw DesktopServiceError("Could not confirm the power helper is unloaded and power settings are restored. Check the power warning in Nightr, then retry uninstall.")
                    }
                    return (false, false)
                case .unavailable, .missingBundleFiles:
                    throw notAuthorized
                }
            })
    }

    private static let appPath = "/Applications/Nightr.app"
    private static let statePath = "/Library/Application Support/Nightr"
    private static let notAuthorized = DesktopServiceError("Run service removal through nightr uninstall from the signed installation.")

    private final class UnregistrationReply: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Void, Error>?

        init(_ continuation: CheckedContinuation<Void, Error>) {
            self.continuation = continuation
        }

        func finish(_ error: Error?) {
            lock.lock()
            let reply = continuation
            continuation = nil
            lock.unlock()
            if let error { reply?.resume(throwing: error) }
            else { reply?.resume() }
        }
    }

    static func isJobNotFound(_ error: Error) -> Bool {
        // SMAppService documents this specific error for a service that was
        // already unregistered. Other lookup/IPC errors remain failures.
        let failure = error as NSError
        let domain: String
        if #available(macOS 15, *) { domain = SMAppServiceErrorDomain }
        else { domain = "SMAppServiceErrorDomain" }
        return failure.domain == domain && failure.code == Int(kSMErrorJobNotFound)
    }

    static func unregister(_ service: MacDesktopService) async throws {
        try Task.checkCancellation()
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let reply = UnregistrationReply(continuation)
            let timeout = DesktopServiceError("macOS did not confirm service exit in time.")
            DispatchQueue.global().asyncAfter(deadline: .now() + 5) { reply.finish(timeout) }
            // Unlike the synchronous call, this callback waits until any
            // running agent or daemon has been killed by ServiceManagement.
            // Hold the caller's exclusion until completion or timeout, even
            // if the task is cancelled. The caller verifies status separately.
            service.service.unregister { error in reply.finish(error) }
        }
    }

    private static func installedSigningTeam() throws -> String {
        let bundle = Bundle.main
        guard getuid() != 0, getuid() == geteuid(), bundle.bundleURL.path == appPath,
              try executablePath(getpid()) == appPath + "/Contents/MacOS/NightrApp",
              let team = bundle.object(forInfoDictionaryKey: "NightrTeamID") as? String else { throw notAuthorized }
        for path in [appPath, appPath + "/Contents", appPath + "/Contents/MacOS", appPath + "/Contents/MacOS/NightrApp"] {
            var item = stat()
            guard lstat(path, &item) == 0, item.st_uid == 0, item.st_mode & 0o022 == 0,
                  item.st_mode & S_IFMT != S_IFLNK else { throw notAuthorized }
        }
        let policy = try SigningPolicy.requirement(teamID: team, identifiers: ["ai.nightr.app"])
        var code: SecCode?
        var requirement: SecRequirement?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
              SecRequirementCreateWithString(policy as CFString, [], &requirement) == errSecSuccess, let requirement,
              SecCodeCheckValidity(code, [], requirement) == errSecSuccess else { throw notAuthorized }
        return team
    }

    private static func openMachineFile(_ name: String, mode: mode_t) throws -> Int32 {
        for path in ["/Library", "/Library/Application Support", statePath] {
            var directory = stat()
            guard lstat(path, &directory) == 0, directory.st_uid == 0,
                  directory.st_mode & S_IFMT == S_IFDIR, directory.st_mode & 0o022 == 0 else { throw notAuthorized }
        }
        let fd = open(statePath + "/" + name, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw notAuthorized }
        var item = stat()
        guard fstat(fd, &item) == 0, item.st_uid == 0, item.st_mode & S_IFMT == S_IFREG,
              item.st_nlink == 1, item.st_mode & 0o7777 == mode else { close(fd); throw notAuthorized }
        return fd
    }

    private static func executablePath(_ pid: Int32) throws -> String {
        var bytes = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        guard proc_pidpath(pid, &bytes, UInt32(bytes.count)) > 0 else { throw notAuthorized }
        let path = String(cString: bytes)
        let dataVolume = "/System/Volumes/Data"
        return path.hasPrefix(dataVolume + "/") ? String(path.dropFirst(dataVolume.count)) : path
    }

    private static func processInfo(_ pid: Int32) throws -> proc_bsdinfo {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard pid > 1, proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size,
              info.pbi_pid == UInt32(pid) else { throw notAuthorized }
        return info
    }

    private static func checkAuthorization(_ authorization: UninstallServiceAuthorization, file: stat, team: String) throws {
        let owner = authorization.owner
        guard let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String else { throw notAuthorized }
        try authorization.validate(teamID: team, version: version, now: DispatchTime.now().uptimeNanoseconds)
        var current = stat(), app = stat()
        guard owner.pid > 1, owner.uid == getuid(),
              lstat(statePath + "/uninstall-services.json", &current) == 0,
              current.st_dev == file.st_dev, current.st_ino == file.st_ino,
              lstat(appPath, &app) == 0, app.st_uid == 0, app.st_mode & S_IFMT == S_IFDIR,
              app.st_mode & 0o022 == 0 else { throw notAuthorized }
        try authorization.payload.authorizePayload(device: UInt64(truncatingIfNeeded: app.st_dev), inode: UInt64(app.st_ino))

        let parent = getppid()
        let caller = try processInfo(parent)
        let coordinator = try processInfo(owner.pid)
        guard try executablePath(parent) == appPath + "/Contents/MacOS/nightr-native",
              caller.pbi_uid == owner.uid, caller.pbi_ppid == UInt32(owner.pid), coordinator.pbi_uid == owner.uid,
              coordinator.pbi_start_tvsec == owner.processStartSeconds,
              coordinator.pbi_start_tvusec == owner.processStartMicroseconds else { throw notAuthorized }
        var boot = [CChar](repeating: 0, count: 128)
        var length = boot.count
        guard sysctlbyname("kern.bootsessionuuid", &boot, &length, nil, 0) == 0, length > 0, length <= boot.count,
              UUID(uuidString: String(cString: boot))?.uuidString == owner.bootID else { throw notAuthorized }

        let update = try openMachineFile("update.lock", mode: 0o666)
        defer { close(update) }
        let controller = try openMachineFile("controller.lock", mode: 0o666)
        defer { close(controller) }
        for fd in [update, controller] {
            var query = Darwin.flock(l_start: 0, l_len: 0, l_pid: 0, l_type: Int16(F_WRLCK), l_whence: Int16(SEEK_SET))
            guard fcntl(fd, F_GETLK, &query) == 0, query.l_type == Int16(F_WRLCK), query.l_start == 0,
                  query.l_len == 0, query.l_pid == owner.pid else { throw notAuthorized }
        }
        guard flock(controller, LOCK_SH | LOCK_NB) != 0, errno == EWOULDBLOCK || errno == EAGAIN else { throw notAuthorized }
    }
}
#endif
