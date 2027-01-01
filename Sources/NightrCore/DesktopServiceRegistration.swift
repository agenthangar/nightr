import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

@_silgen_name("flock") private func serviceRemovalFlock(_ fd: Int32, _ operation: Int32) -> Int32

public enum DesktopServiceStatus: Equatable { case notRegistered, enabled, requiresApproval, unavailable, missingBundleFiles, notFound }
@MainActor public protocol DesktopServiceRegistration: AnyObject {
    var name: String { get }
    var status: DesktopServiceStatus { get }
    func register() throws
    func unregister() throws
    func isJobNotFound(_ error: Error) -> Bool
    func recordNewRegistration() throws
}

@MainActor public extension DesktopServiceRegistration {
    /// macOS services override this with ServiceManagement's exact domain/code
    /// check. The conservative default keeps every other error visible.
    func isJobNotFound(_ error: Error) -> Bool { false }
    func recordNewRegistration() throws {}
}

public struct DesktopServiceError: LocalizedError {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

package struct DesktopServiceRefreshBusyError: LocalizedError, Sendable {
    package init() {}
    package var errorDescription: String? {
        "A Nightr controller is still running or shutting down. Quit Nightr or end the foreground monitor, then retry setup."
    }
}

/// Uses the installer’s machine lock in a directory verified by the caller.
@MainActor public struct DesktopRegistrationGate {
    // Controller startup runs off the main actor, sometimes in this same
    // process. POSIX locks are process-owned: even closing a second descriptor
    // for update.lock would drop the first operation's exclusion.
    package final class ProcessLock: Sendable {
        private let available = DispatchSemaphore(value: 1)
        package func `try`() -> Bool { available.wait(timeout: .now()) == .success }
        package func unlock() { available.signal() }
    }
    nonisolated package static let processLock = ProcessLock()
    private let directory: URL
    private let expectedUID: uid_t
    private let now: () -> UInt64

    public init(directory: URL) {
        self.init(directory: directory, expectedUID: 0, now: { DispatchTime.now().uptimeNanoseconds })
    }

    init(directory: URL, expectedUID: uid_t, now: @escaping () -> UInt64) {
        self.directory = directory
        self.expectedUID = expectedUID
        self.now = now
    }

    public func withLock<Value>(_ operation: () throws -> Value) throws -> Value {
        try reserveProcess()
        defer { Self.processLock.unlock() }
        let descriptor = try openLock("update.lock")
        defer { close(descriptor) }
        try lockPackage(descriptor)
        try requireNoPackageTransaction()
        return try operation()
    }

    /// Only the dedicated maintenance process uses this scope. Reserve the
    /// process before opening update.lock and retain both file descriptors
    /// across the bounded operation. The reservation is not thread-owned.
    package func withRefreshLocks(_ operation: @MainActor () async throws -> Void) async throws {
        try Task.checkCancellation()
        try reserveProcess()
        defer { Self.processLock.unlock() }
        var info = stat()
        guard lstat(directory.path, &info) == 0, info.st_uid == expectedUID,
              info.st_mode & S_IFMT == S_IFDIR, info.st_mode & 0o7777 == 0o755 else {
            throw Self.unsafeGuard
        }
        let update = try openLock("update.lock")
        defer { close(update) }
        try lockPackage(update)
        try requireNoPackageTransaction()
        let controller = try openLock("controller.lock")
        defer { close(controller) }
        guard serviceRemovalFlock(controller, LOCK_EX | LOCK_NB) == 0 else {
            if errno == EWOULDBLOCK || errno == EAGAIN { throw DesktopServiceRefreshBusyError() }
            throw Self.unsafeGuard
        }
        try Task.checkCancellation()
        try await operation()
    }

    private static let unsafeGuard = DesktopServiceError("Nightr’s package guard is unsafe. Reinstall the signed package to continue.")

    private func reserveProcess() throws {
        guard Self.processLock.try() else {
            throw DesktopServiceError("Nightr is starting or changing setup. Retry when it finishes.")
        }
    }

    private func openLock(_ name: String) throws -> Int32 {
        let fd = open(directory.appendingPathComponent(name).path, O_RDWR | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw DesktopServiceError("Nightr’s package guard is unavailable. Reinstall Nightr to continue.") }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == expectedUID, info.st_mode & S_IFMT == S_IFREG,
              info.st_nlink == 1, info.st_mode & 0o7777 == 0o666 else {
            close(fd)
            throw Self.unsafeGuard
        }
        return fd
    }

    private func lockPackage(_ fd: Int32) throws {
        var record = flock()
        record.l_type = Int16(F_WRLCK)
        record.l_whence = Int16(SEEK_SET)
        guard fcntl(fd, F_SETLK, &record) == 0 else {
            throw DesktopServiceError("Another Nightr setup or package operation is in progress. Retry setup after it finishes.")
        }
    }

    /// Evaluate the requested intent, prepare and change registration inside
    /// one machine lock scope. The completion can also roll back a failed save.
    public func withLoginRegistration<Value>(
        _ services: [any DesktopServiceRegistration], enabled: @autoclosure () throws -> Bool,
        preparing: () throws -> Void = {}, failureGuidance: String = "",
        _ operation: (DesktopRegistrationReceipt) throws -> Value
    ) throws -> Value {
        try withLock {
            let enabled = try enabled()
            try preparing()
            let receipt = try Self.updateLoginRegistration(services, enabled: enabled, failureGuidance: failureGuidance)
            return try operation(receipt)
        }
    }

    public func enableLoginAndSave<Value>(
        _ services: [any DesktopServiceRegistration], failureGuidance: String = "",
        _ save: () throws -> Value
    ) throws -> (saved: Value, approvalPending: Bool) {
        try withLock {
            try Self.enableLoginAndSaveWhileLocked(services, failureGuidance: failureGuidance, save)
        }
    }

    /// For callers already holding the machine gate as well as the settings lock.
    package static func enableLoginAndSaveWhileLocked<Value>(
        _ services: [any DesktopServiceRegistration], failureGuidance: String = "",
        _ save: () throws -> Value
    ) throws -> (saved: Value, approvalPending: Bool) {
        let receipt = try updateLoginRegistration(services, enabled: true, failureGuidance: failureGuidance)
        do { return (try save(), !receipt.pending.isEmpty) }
        catch let saveError {
            do { try receipt.rollback() }
            catch { throw DesktopServiceError(saveError.localizedDescription + " " + error.localizedDescription) }
            throw saveError
        }
    }

    /// After controller reconciliation, a newer save may already have enabled
    /// login. Read the preference under the same lock as enable, save and rollback.
    public func disableLoginIfSavedDisabled(
        _ services: [any DesktopServiceRegistration], loadLaunchAtLogin: () throws -> Bool
    ) throws {
        try withLock {
            guard try !loadLaunchAtLogin() else { return }
            _ = try Self.updateLoginRegistration(services, enabled: false)
        }
    }

    package static func updateLoginRegistration(
        _ services: [any DesktopServiceRegistration], enabled: Bool, failureGuidance: String = ""
    ) throws -> DesktopRegistrationReceipt {
        do {
            if enabled { return try DesktopRegistrationReceipt.enable(services) }
            try DesktopRegistrationReceipt.disable(services)
            return DesktopRegistrationReceipt()
        } catch {
            let action = enabled ? "enable" : "disable"
            throw DesktopServiceError("Could not \(action) “Launch Nightr at login”. " + error.localizedDescription + failureGuidance)
        }
    }

    private func requireNoPackageTransaction() throws {
        let unfinished = DesktopServiceError("Finish or repair the Nightr package operation before retrying setup.")
        var info = stat()
        let markersAbsent = GUIHelperSetup.packageMarkersAreAbsent { marker in
            lstat(directory.appendingPathComponent(marker).path, &info) == -1 && errno == ENOENT
        }
        guard markersAbsent else { throw unfinished }
        // Removal hands off from the user's coordinator to the root guard.
        // Protect the gap as well as a still-running service cleanup.
        let path = directory.appendingPathComponent("uninstall-services.json").path
        let fd = open(path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0 && errno == ENOENT { return }
        guard fd >= 0 else { throw unfinished }
        defer { close(fd) }
        guard fstat(fd, &info) == 0, info.st_uid == expectedUID, info.st_mode & S_IFMT == S_IFREG,
              info.st_nlink == 1, info.st_mode & 0o7777 == 0o644, (1...4096).contains(info.st_size),
              serviceRemovalFlock(fd, LOCK_SH | LOCK_NB) == 0 else { throw unfinished }
        var bytes = [UInt8](repeating: 0, count: Int(info.st_size))
        let count = bytes.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
        guard count == bytes.count,
              let authorization = try? JSONDecoder().decode(ServiceRemovalTime.self, from: Data(bytes)) else { throw unfinished }
        let instant = now()
        // Match the signed uninstall guard's bounded authorization. An expired
        // record with an idle service lock cannot authorize package removal.
        guard instant < authorization.issuedAt || instant - authorization.issuedAt > 120_000_000_000 else { throw unfinished }
    }

    private struct ServiceRemovalTime: Decodable { let issuedAt: UInt64 }
}

/// Refreshes an existing registration once. It never treats absence or pending
/// approval as permission to register. The caller owns machine and user
/// exclusion for reconcile(), and supplies fresh signed status and async exit.
@MainActor package struct DesktopServiceRefresh<Service: DesktopServiceRegistration> {
    package enum Work: Equatable, Sendable { case none, helper, helperAndLogin }

    package struct PowerStatus: Sendable {
        let current: Bool
        let active: Bool
        let restorationBlocked: Bool

        package init(current: Bool, active: Bool = false, restorationBlocked: Bool = false) {
            self.current = current
            self.active = active
            self.restorationBlocked = restorationBlocked
        }
    }

    package struct Login {
        let service: Service
        let savedEnabled: @MainActor () throws -> Bool
        let isCurrent: @MainActor () throws -> Bool
        let prepareExit: @MainActor () throws -> Bool
        // Keep the settings stable during the final transition and record the
        // generation only if the callback confirms enabled registration.
        let finishRegistration: @MainActor (_ register: () throws -> Bool) throws -> Void

        package init(service: Service, savedEnabled: @escaping @MainActor () throws -> Bool,
                      isCurrent: @escaping @MainActor () throws -> Bool,
                      prepareExit: @escaping @MainActor () throws -> Bool = { true },
                      finishRegistration: @escaping @MainActor (_ register: () throws -> Bool) throws -> Void) {
            self.service = service
            self.savedEnabled = savedEnabled
            self.isCurrent = isCurrent
            self.prepareExit = prepareExit
            self.finishRegistration = finishRegistration
        }
    }

    private let helper: Service
    private let login: Login?
    private let observePower: @MainActor () async throws -> PowerStatus
    private let confirmUnloaded: (@MainActor () throws -> Void)?
    private let budget: DesktopServiceRefreshBudget?
    private let unregister: @MainActor (Service) async throws -> Void

    package init(helper: Service, login: Login? = nil, observePower: @escaping @MainActor () async throws -> PowerStatus,
                 confirmUnloaded: (@MainActor () throws -> Void)? = nil,
                 budget: DesktopServiceRefreshBudget? = nil,
                 unregister: @escaping @MainActor (Service) async throws -> Void) {
        self.helper = helper
        self.login = login
        self.observePower = observePower
        self.confirmUnloaded = confirmUnloaded
        self.budget = budget
        self.unregister = unregister
    }

    package var explicitSetup: Bool { confirmUnloaded != nil }

    /// Read-only preflight so ordinary setup can proceed with a current helper
    /// and no eligible login work even when a controller owns a hold.
    package func preflight() async throws -> Work {
        try checkTime()
        // Only explicit setup has a registration path for an unknown helper lookup.
        guard try isEnabled(helper, skipNotFound: explicitSetup) else { return .none }
        if try needsLoginRefresh() { return .helperAndLogin }
        // A failed probe can select work for explicit setup. It authorizes
        // nothing, and the privileged proof is never run during preflight.
        let power = try await signedPower(requireIdle: false, allowUnreachable: explicitSetup)
        return power?.current == true ? .none : .helper
    }

    package func reconcile(_ work: Work, requireUnloaded: Bool = false, authorizeChanges: () throws -> Void) async throws {
        guard work != .none else { return }
        func authorize() throws {
            try checkTime()
            try authorizeChanges()
        }

        try authorize()
        // A later approval or opt-in does not add login work to this pass.
        // Repeat the checks for any work selected by the read-only preflight.
        let refreshLogin = try !requireUnloaded && work == .helperAndLogin && needsLoginRefresh()
        let power = try await signedPower(requireIdle: true, allowUnreachable: explicitSetup)
        if power == nil {
            guard let confirmUnloaded else { throw DesktopServiceError("Could not verify power helper status.") }
            try authorize()
            try requireEnabled(helper)
            try confirmUnloaded()
        } else if requireUnloaded {
            throw DesktopServiceError("Open Nightr and choose Stop and Quit to finish power restoration, then retry setup.")
        }
        if power?.current != true {
            try authorize()
            try requireEnabled(helper)
            try await unregisterForRefresh(helper, reserving: DesktopServiceRefreshBudget.helperReservation)
            try authorize()
            try registerAfterExit(helper)
            try await requireCurrentIdlePower()
            try authorize()
        }

        guard refreshLogin, let login else { return }
        try authorize()
        guard try needsLoginRefresh() else { return }
        // Leave an approved agent available for explicit setup if the update
        // budget cannot cover its exit, signed power check and registration.
        try checkTime(reserving: DesktopServiceRefreshBudget.loginReservation)
        guard try login.prepareExit() else { return }
        try authorize()
        try requireEnabled(helper)
        try requireEnabled(login.service)
        try await unregisterForRefresh(login.service, reserving: DesktopServiceRefreshBudget.loginReservation)
        try authorize()
        // A newer saved opt-out may have crossed the unregister callback.
        guard try login.savedEnabled() else { return }
        try requireAbsent(login.service)
        try await requireCurrentIdlePower()
        try login.finishRegistration {
            try authorize()
            guard try login.savedEnabled() else { return false }
            try requireEnabled(helper)
            try registerAfterExit(login.service)
            return true
        }
        try checkTime()
    }

    private func needsLoginRefresh() throws -> Bool {
        // A lookup that can't find the optional login agent authorizes no login
        // work. The separately approved helper can still be refreshed.
        guard let login, try login.savedEnabled(),
              try isEnabled(login.service, skipNotFound: true) else { return false }
        return try !login.isCurrent()
    }

    private func signedPower(requireIdle: Bool, allowUnreachable: Bool = false) async throws -> PowerStatus? {
        try checkTime()
        try requireEnabled(helper)
        try checkTime()
        let status: PowerStatus
        do { status = try await observePower() }
        catch {
            try checkTime()
            try requireEnabled(helper)
            guard allowUnreachable, !(error is CancellationError) else { throw error }
            return nil
        }
        try checkTime()
        try requireEnabled(helper)
        guard !status.restorationBlocked else {
            throw DesktopServiceError("Nightr still needs to restore power settings from an earlier run. Check Nightr, then retry setup.")
        }
        guard !requireIdle || !status.active else {
            throw DesktopServiceError("Power protection must be released and restored before refreshing Nightr services.")
        }
        return status
    }

    private func requireCurrentIdlePower() async throws {
        let status = try await signedPower(requireIdle: true)
        guard status?.current == true else {
            throw DesktopServiceError("The registered power helper is still out of date. Review System Settings → General → Login Items, then retry setup.")
        }
    }

    private func isEnabled(_ service: Service, skipNotFound: Bool) throws -> Bool {
        switch service.status {
        case .enabled: return true
        case .notRegistered, .requiresApproval: return false
        case .notFound where skipNotFound: return false
        case .missingBundleFiles: throw DesktopRegistrationReceipt.missingFiles(service)
        case .notFound, .unavailable:
            throw DesktopRegistrationReceipt.failure(service, operation: "verify", detail: "macOS could not determine its registration status.")
        }
    }

    private func requireEnabled(_ service: Service) throws {
        guard service.status == .enabled else {
            throw DesktopRegistrationReceipt.failure(service, operation: "refresh", detail: "macOS did not confirm enabled registration.")
        }
    }

    private func checkTime(reserving nanoseconds: UInt64 = 0) throws {
        try Task.checkCancellation()
        try budget?.check(reserving: nanoseconds)
    }

    private func unregisterForRefresh(_ service: Service, reserving nanoseconds: UInt64) async throws {
        // This is an admission check at the last reversible point. After a
        // confirmed exit, only the remaining deadline applies to registration.
        try checkTime(reserving: nanoseconds)
        do { try await unregister(service) }
        catch {
            try checkTime()
            // Even job-not-found can mean somebody else removed it. Only our
            // successful exit callback can authorize restarting this service.
            throw DesktopRegistrationReceipt.failure(service, operation: "refresh", detail: error.localizedDescription)
        }
    }

    private func requireAbsent(_ service: Service) throws {
        // The documented unregistered state is distinct from a failed lookup.
        guard service.status == .notRegistered else {
            throw DesktopRegistrationReceipt.failure(service, operation: "refresh", detail: "macOS did not confirm removal.")
        }
    }

    private func registerAfterExit(_ service: Service) throws {
        try requireAbsent(service)
        try checkTime()
        do { try service.register() }
        catch {
            // A failed call can still publish registration or request approval.
            // Leave that result for observation by the next explicit operation.
            throw DesktopRegistrationReceipt.failure(service, operation: "refresh", detail: error.localizedDescription)
        }
        try checkTime()
        try requireEnabled(service)
        try checkTime()
        try service.recordNewRegistration()
    }
}

@MainActor public enum DesktopSettingsDelivery {
    /// A saved disable can outlive the delivery of its original commit. Confirm
    /// the current desktop commit before removing a potentially running agent.
    public static func finish<Commit>(
        _ saved: Commit, removingLogin: Bool, identify: (Commit) -> UUID,
        apply: (Commit) async throws -> Void,
        removeLoginIfReconciled: (UUID?) throws -> Commit?, loginRemovalFinished: () -> Void
    ) async throws {
        guard removingLogin else {
            try await apply(saved)
            return
        }
        let savedID = identify(saved)

        let deliveryError: Error?
        do { try await apply(saved); deliveryError = nil }
        catch { deliveryError = error }

        var pending: Commit?
        do {
            pending = try removeLoginIfReconciled(deliveryError == nil ? savedID : nil)
            if let current = pending, identify(current) != savedID {
                // Give one newer commit a chance to finish. If settings keep
                // changing or the controller rejects it, leave removal pending.
                try await apply(current)
                pending = try removeLoginIfReconciled(identify(current))
                guard pending == nil else { throw DesktopServiceError("Settings changed again. Retry to finish login removal.") }
            }
        } catch {
            if let deliveryError {
                throw DesktopServiceError(deliveryError.localizedDescription + " " + error.localizedDescription)
            }
            throw error
        }
        if pending == nil { loginRemovalFinished() }
        if let deliveryError { throw deliveryError }
    }
}

/// A token contains only newly enabled registrations. Pending approval is an
/// explicit user consent state, and is retained even when another step fails.
@MainActor public struct DesktopRegistrationReceipt {
    private var newlyEnabled: [any DesktopServiceRegistration] = []
    public private(set) var pending: [String] = []
    public init() {}
    public mutating func ensure(_ service: any DesktopServiceRegistration) throws {
        switch service.status {
        case .enabled: return
        case .requiresApproval: pending.append(service.name); return
        case .unavailable: throw Self.failure(service, operation: "enable", detail: "macOS could not determine its registration status.")
        case .missingBundleFiles: throw Self.missingFiles(service)
        case .notRegistered, .notFound: break
        }
        do { try service.register() }
        catch {
            if service.status == .requiresApproval { pending.append(service.name); return }
            if service.status == .enabled { newlyEnabled.append(service) }
            throw Self.failure(service, operation: "enable", detail: error.localizedDescription)
        }
        switch service.status {
        case .enabled:
            newlyEnabled.append(service)
            try service.recordNewRegistration()
        case .requiresApproval: pending.append(service.name)
        case .notRegistered, .notFound, .unavailable: throw Self.failure(service, operation: "enable", detail: "macOS did not confirm registration.")
        case .missingBundleFiles: throw Self.missingFiles(service)
        }
    }
    public func rollback() throws {
        var failures: [String] = []
        for service in newlyEnabled.reversed() {
            // Pending approval remains an explicit consent state. Other lookup
            // failures cannot prove that a newly created registration is gone.
            let initial = service.status
            if initial == .notRegistered || initial == .requiresApproval { continue }
            do { try service.unregister() }
            catch {
                // Only ServiceManagement's exact already-absent error can be
                // accepted, and only after a fresh status confirms absence.
                if !service.isJobNotFound(error) {
                    failures.append(service.name)
                    continue
                }
            }
            let final = service.status
            if final != .notRegistered && final != .notFound { failures.append(service.name) }
        }
        if !failures.isEmpty { throw DesktopServiceError("Could not undo new registrations: \(failures.joined(separator: ", ")). Review System Settings → General → Login Items and turn off those Nightr entries, then retry.") }
    }
    public static func enable(_ services: [any DesktopServiceRegistration]) throws -> Self {
        var receipt = Self()
        do { for service in services { try receipt.ensure(service) }; return receipt }
        catch {
            let original = error
            do { try receipt.rollback() }
            catch { throw DesktopServiceError(original.localizedDescription + " " + error.localizedDescription) }
            throw original
        }
    }
    public static func disable(_ services: [any DesktopServiceRegistration]) throws {
        // Caller puts mainApp first and the potentially self-terminating agent last.
        for service in services {
            switch service.status {
            case .notRegistered: continue
            case .unavailable: throw failure(service, operation: "disable", detail: "macOS could not determine its registration status.")
            case .missingBundleFiles: throw missingFiles(service)
            case .enabled, .requiresApproval, .notFound:
                do { try service.unregister() }
                catch {
                    // A job-not-found reply is an absence result, not a
                    // blanket success. Re-read status below; every other
                    // failure remains an error even if status later changes.
                    guard service.isJobNotFound(error) else {
                        throw failure(service, operation: "disable", detail: error.localizedDescription)
                    }
                }
                let final = service.status
                guard final == .notRegistered || final == .notFound else {
                    throw failure(service, operation: "disable", detail: "macOS did not confirm removal.")
                }
            }
        }
    }
    fileprivate static func missingFiles(_ service: any DesktopServiceRegistration) -> DesktopServiceError {
        DesktopServiceError("\(service.name) is missing required files from the Nightr app bundle. Reinstall Nightr using your installation manager, then retry.")
    }
    fileprivate static func failure(_ service: any DesktopServiceRegistration, operation: String, detail: String) -> DesktopServiceError {
        DesktopServiceError("Could not \(operation) \(service.name). \(detail) Review System Settings → General → Login Items, then retry.")
    }

}

/// This invocation is separate from setup and is handled before AppModel exists.
public enum DesktopServiceRemovalInvocation: Equatable, Sendable {
    case remove, invalid
    public static let arguments = ["--unregister-services"]

    public init?(arguments: [String]) {
        let options = arguments.dropFirst()
        let flag = Self.arguments[0]
        guard options.contains(where: { $0 == flag || $0.hasPrefix(flag + "=") }) else { return nil }
        self = options.elementsEqual(Self.arguments) ? .remove : .invalid
    }
}

@MainActor public enum DesktopServiceRemoval {
    public static func remove<Service: DesktopServiceRegistration>(
        helper: Service,
        login: [Service],
        authorizeChanges: () throws -> Void,
        inventoryConfirmsAbsence: (Service) -> Bool = { _ in false },
        unregister: (Service) async throws -> Void = { try $0.unregister() },
        observePower: (DesktopServiceStatus) async throws -> (active: Bool, restorationBlocked: Bool)
    ) async throws {
        let initialStatus = try knownStatus(helper)
        for service in login { _ = try knownStatus(service) }
        let power = try await observePower(initialStatus)
        guard !power.active, !power.restorationBlocked else {
            throw DesktopServiceError("Power protection must be released and restored before removing Nightr services.")
        }
        @MainActor func authorize() throws {
            try authorizeChanges()
            guard helper.status == initialStatus else {
                throw DesktopServiceError("The power helper registration changed. Verify power restoration and retry uninstall.")
            }
        }
        // mainApp first; the controller and helper can be terminated by
        // ServiceManagement. Revalidate before each asynchronous operation.
        for service in login {
            try authorize()
            try await removeRegistration(service, inventoryConfirmsAbsence: inventoryConfirmsAbsence, unregister: unregister)
        }
        try authorize()
        // An unloaded job proves inactivity, not the absence of a registration
        // waiting for approval. The service needs its own registration evidence.
        try await removeRegistration(helper, inventoryConfirmsAbsence: inventoryConfirmsAbsence, unregister: unregister)
    }

    private static func knownStatus(_ service: any DesktopServiceRegistration) throws -> DesktopServiceStatus {
        let status = service.status
        switch status {
        case .notRegistered, .enabled, .requiresApproval, .notFound: return status
        case .missingBundleFiles: throw DesktopRegistrationReceipt.missingFiles(service)
        case .unavailable:
            throw DesktopRegistrationReceipt.failure(service, operation: "verify removal of", detail: "macOS could not confirm its registration status.")
        }
    }

    private static func removeRegistration<Service: DesktopServiceRegistration>(
        _ service: Service, inventoryConfirmsAbsence: (Service) -> Bool,
        unregister: (Service) async throws -> Void
    ) async throws {
        let initialStatus = try knownStatus(service)
        if initialStatus == .notRegistered || (initialStatus == .notFound && inventoryConfirmsAbsence(service)) { return }
        do { try await unregister(service) }
        catch {
            guard service.isJobNotFound(error) else {
                throw DesktopRegistrationReceipt.failure(service, operation: "disable", detail: error.localizedDescription)
            }
        }
        // An attempted unregister needs success or the documented already-
        // unregistered result, followed by a fresh lookup.
        let status = try knownStatus(service)
        guard status == .notRegistered || status == .notFound else {
            throw DesktopRegistrationReceipt.failure(service, operation: "disable", detail: "macOS did not confirm removal.")
        }
    }
}
