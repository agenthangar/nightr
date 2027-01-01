import Foundation

/// Only an absent/refused local endpoint permits an explicit bootstrap.
/// Unsafe endpoints, peer validation and application rejections use other errors.
public struct ControllerUnavailableError: Error, LocalizedError, Equatable, Sendable {
    public let message: String
    public init(message: String = "Nightr controller is not running.") { self.message = message }
    public var errorDescription: String? { message }
}

public enum NightrSettingsSection: String, CaseIterable, Identifiable, Sendable {
    case general = "General", protection = "Protection", connectivity = "Connectivity", advanced = "Advanced"
    public var id: String { rawValue }
}

/// Presentation-only destinations; these are never registered URL handlers.
public enum GUISettingsRoute: String, CaseIterable, Equatable, Sendable {
    case general, connectivity
    public var section: NightrSettingsSection { self == .general ? .general : .connectivity }
}

/// A package handoff may refresh existing registrations only. Never fall
/// through to a controller launch for a malformed maintenance invocation.
package enum DesktopServiceRefreshInvocation: Equatable {
    case refresh, invalid
    package static let arguments = ["--refresh-installed-services"]

    package init?(arguments: [String]) {
        let options = arguments.dropFirst()
        let flag = Self.arguments[0]
        guard options.contains(where: { $0 == flag || $0.hasPrefix(flag + "=") }) else { return nil }
        self = options.elementsEqual(Self.arguments) ? .refresh : .invalid
    }

    package func budget(environment: [String: String],
                        now: @escaping () -> UInt64 = { DispatchTime.now().uptimeNanoseconds }) throws -> DesktopServiceRefreshBudget {
        guard self == .refresh, let budget = DesktopServiceRefreshBudget(
            environmentValue: environment[DesktopServiceRefreshBudget.environmentKey], now: now
        ) else { throw DesktopServiceError("Invalid or expired Nightr service refresh invocation. Run nightr setup in Terminal.") }
        return budget
    }
}

/// Setup is an explicit process invocation, never a distributed Settings route.
/// The app handles this mode before constructing any controller or app model.
public enum DesktopSetupInvocation: Equatable, Sendable {
    case desktop, helperOnly
    public static let desktopArguments = ["--setup-desktop"]
    public static let helperOnlyArguments = ["--setup-helper-only"]
    private static let legacyDesktopArgument = "--setup"

    public init?(arguments: [String]) {
        // NightrApp supplies argv; flag-only callers can omit the executable.
        let options = arguments.first?.hasPrefix("-") == false ? arguments.dropFirst() : arguments[...]
        guard options.count == 1, let option = options.first else { return nil }
        if option == Self.desktopArguments[0] || option == Self.legacyDesktopArgument { self = .desktop }
        else if option == Self.helperOnlyArguments[0] { self = .helperOnly }
        else { return nil }
    }

    fileprivate static func hasSetupArgument(in arguments: [String]) -> Bool {
        arguments.contains { $0 == desktopArguments[0] || $0 == helperOnlyArguments[0] || $0 == legacyDesktopArgument }
    }

    package enum ExitStatus: Int32 {
        case ready = 0, failed = 1, requiresApproval = 2, cancelled = 3
    }

    package typealias Outcome = (status: ExitStatus, message: String?)
    package static let helperApprovalGuidance = "Complete Nightr power helper approval in System Settings → General → Login Items."

    /// Only a confirmed setup command may request an Off-only handoff. A
    /// failed registration, ambiguous callback or package conflict must never
    /// repeat maintenance. A second controller can win the race; leave it alone.
    @MainActor package static func refreshForSetup(
        refresh: () async throws -> Void, retireStoppedOwner: () async throws -> Void
    ) async throws {
        try Task.checkCancellation()
        do { try await refresh() }
        catch is DesktopServiceRefreshBusyError {
            try Task.checkCancellation()
            try await retireStoppedOwner()
            try Task.checkCancellation()
            try await refresh()
        }
    }

    @MainActor package func run(confirmDesktop: () -> Bool,
                                refreshServices: (_ includeLogin: Bool) async throws -> Void,
                                registerDesktop: () throws -> Void,
                                registerHelperOnly: () throws -> Void,
                                helperStatus: () -> DesktopServiceStatus,
                                loginPending: () -> Bool,
                                verifyHelper: () async -> GUIHelperVerification) async -> Outcome {
        guard !Task.isCancelled, self != .desktop || confirmDesktop(), !Task.isCancelled else {
            return (.cancelled, "Nightr setup cancelled. No setup changes were made.")
        }
        let cancelled: Outcome = (.cancelled, "Nightr setup cancelled.")
        do {
            try await refreshServices(self == .desktop)
            try Task.checkCancellation()
            switch self {
            case .desktop: try registerDesktop()
            case .helperOnly: try registerHelperOnly()
            }
        } catch {
            if Task.isCancelled || error is CancellationError { return cancelled }
            let pending = helperStatus() == .requiresApproval || (self == .desktop && loginPending())
            return (pending ? .requiresApproval : .failed, error.localizedDescription)
        }
        guard !Task.isCancelled else { return cancelled }
        if let failure = Self.registrationFailure(helperStatus()) { return failure }
        let verification = await verifyHelper()
        guard !Task.isCancelled else { return cancelled }
        // The daemon may still answer after its Service Management registration is lost.
        if let failure = Self.registrationFailure(helperStatus()) { return failure }
        switch verification {
        case .verified: return (.ready, nil)
        case .outdated: return (.failed, GUIHelperVerification.refreshGuidance)
        case .restorationBlocked:
            return (.failed, "Nightr still needs to restore power settings from an earlier run. Check Nightr, then retry setup.")
        case .unavailable:
            return (.failed, "The power helper didn’t respond. Retry setup.")
        case .untrustedInstallation:
            return (.failed, "Reinstall the signed copy of Nightr to verify the power helper.")
        }
    }

    private static func registrationFailure(_ status: DesktopServiceStatus) -> Outcome? {
        switch status {
        case .enabled: return nil
        case .requiresApproval: return (.requiresApproval, helperApprovalGuidance)
        case .missingBundleFiles: return (.failed, "Power helper files are missing. Reinstall Nightr to continue.")
        case .notRegistered, .notFound, .unavailable:
            return (.failed, "macOS could not confirm enabled power helper registration. Review System Settings → General → Login Items, then retry setup.")
        }
    }
}

public enum GUIStartupMode: Equatable, Sendable {
    case presentation, controller
    public static let settingsArguments = ["--settings-only"]
    public init(arguments: [String]) {
        // Mixed setup arguments still cannot bootstrap the controller even
        // though they are no longer a valid explicit setup invocation.
        let presentationFlags = ["--settings-only", "--hotspot-setup", "--enable-discovery"]
        self = DesktopSetupInvocation.hasSetupArgument(in: arguments) ||
            arguments.contains(where: presentationFlags.contains) ? .presentation : .controller
    }
}

/// Desktop launches can own or observe the controller while remaining
/// visible. Only the explicit internal owner mode suppresses presentation.
public struct GUILaunchConfiguration: Equatable, Sendable {
    private static let controllerOnlyArgument = "--controller-only"
    private static let afterUpdateArgument = "--after-update"
    public static let setupHelperAfterUpdateArguments = ["--setup-helper-after-update"]

    public let startup: GUIStartupMode
    public let headless: Bool
    public let afterDesktopInstall: Bool
    public let afterUpdate: Bool
    public let hasDesktopHelperHandoff: Bool
    private let canClaimRelaunch: Bool
    public var exitsAfterConnectingToExistingOwner: Bool { headless && startup == .controller }

    public static func controllerArguments(afterUpdate: Bool) -> [String] {
        afterUpdate ? [controllerOnlyArgument, afterUpdateArgument] : [controllerOnlyArgument]
    }

    /// Arguments after the executable name, exactly as supplied by the caller.
    public init(arguments: [String]) {
        startup = GUIStartupMode(arguments: arguments)
        headless = arguments.contains(Self.controllerOnlyArgument) && startup == .controller
        afterDesktopInstall = arguments == ["--after-install"]
        afterUpdate = arguments == Self.controllerArguments(afterUpdate: true)
        hasDesktopHelperHandoff = afterDesktopInstall || arguments == Self.setupHelperAfterUpdateArguments
        canClaimRelaunch = arguments.isEmpty || arguments == Self.setupHelperAfterUpdateArguments
    }

    /// 0.1.5 reopens with no arguments. Only an actual visible open can
    /// consume the new owner's one-shot offer. New launchers consume it too.
    public func helperLaunch(openApplication: Bool, launchedAtLogin: Bool,
                             claim: () async -> Bool) async -> Self {
        guard canClaimRelaunch, !launchedAtLogin, openApplication || hasDesktopHelperHandoff,
              await claim() else { return self }
        return Self(arguments: Self.setupHelperAfterUpdateArguments)
    }
}

public enum GUIHelperVerification: Equatable, Sendable {
    case verified, restorationBlocked, unavailable, untrustedInstallation, outdated
    public static let refreshGuidance = "The power helper needs an update. Choose Stop and Quit, then run nightr setup in Terminal."
}

public enum GUISetupEntry: Equatable {
    case welcome, helper, helperOnly

    public static func resumeHelper(guideCompleted: Bool) -> Self {
        guideCompleted ? .helperOnly : .helper
    }
}

/// `.enabled` means both Service Management and a signed, unblocked helper reply
/// were confirmed. Service Management's enabled status alone is still checking.
public enum GUIHelperSetupState: Equatable, Sendable {
    case checking, needsRegistration, requiresApproval, enabled, missingFiles
    case registrationFailed(String), verificationFailed, restorationBlocked, untrustedInstallation, outdated

    public func allows(_ command: ControllerCommand) -> Bool {
        self == .enabled || (command != .start && command != .beginForce)
    }
}

/// Tracks only the helper. Neither a registration nor an approval can advance the
/// guide, change saved preferences, or set protection intent.
public struct GUIHelperSetup {
    public typealias RegistrationGate = @MainActor (() throws -> Void) throws -> Void

    private var serviceStatus: DesktopServiceStatus?
    private var registrationError: String?
    private var verification: GUIHelperVerification?
    private var generation = 0
    private var usedDesktopHandoff = false

    public init() {}

    public static func packageMarkersAreAbsent(_ markerIsAbsent: (String) -> Bool) -> Bool {
        ["install-transaction.json", "uninstall-transaction.json", "uninstall-completed.json"].allSatisfy(markerIsAbsent)
    }

    public var state: GUIHelperSetupState {
        switch serviceStatus {
        case nil: return .checking
        case .requiresApproval: return .requiresApproval
        case .missingBundleFiles: return .missingFiles
        case .notRegistered, .notFound: return registrationError.map(GUIHelperSetupState.registrationFailed) ?? .needsRegistration
        case .unavailable: return .registrationFailed(registrationError ?? "macOS could not check the power helper registration.")
        case .enabled:
            switch verification {
            case nil: return .checking
            case .verified: return .enabled
            case .outdated: return .outdated
            case .restorationBlocked: return .restorationBlocked
            case .unavailable: return .verificationFailed
            case .untrustedInstallation: return .untrustedInstallation
            }
        }
    }

    public var verificationGeneration: Int? { serviceStatus == .enabled ? generation : nil }

    public mutating func observe(_ status: DesktopServiceStatus) {
        guard serviceStatus != status else { return }
        serviceStatus = status
        generation += 1
        verification = nil
        if status == .enabled || status == .requiresApproval || status == .missingBundleFiles { registrationError = nil }
    }

    public mutating func finishVerification(_ reply: GUIHelperVerification, generation: Int) {
        guard verificationGeneration == generation else { return }
        verification = reply
    }

    @MainActor public mutating func useDesktopHandoff(_ launch: GUILaunchConfiguration, launchedAtLogin: Bool,
                                                     trustedInstallation: () -> Bool,
                                                     service: @autoclosure () -> any DesktopServiceRegistration,
                                                     within gate: RegistrationGate) -> Bool {
        guard launch.hasDesktopHelperHandoff, !launchedAtLogin, !usedDesktopHandoff else { return false }
        usedDesktopHandoff = true
        guard trustedInstallation() else { return false }
        retryRegistration(service(), within: gate)
        return true
    }

    @MainActor public mutating func retryRegistration(_ service: any DesktopServiceRegistration, within gate: RegistrationGate) {
        let initial = service.status
        observe(initial)
        guard initial == .notRegistered || initial == .notFound else { return }
        do {
            try gate { _ = try DesktopRegistrationReceipt.enable([service]) }
            registrationError = nil
        } catch {
            registrationError = error.localizedDescription
        }
        // Service Management can indicate pending consent even if register()
        // throws. Resample instead of treating that either as failure or a grant.
        observe(service.status)
    }
}

/// Untrusted distributed notifications accept exactly a UUID and one fixed tab.
/// Their object is the launched application's PID, scoped to this login session.
public struct GUISettingsRequest: Equatable, Sendable {
    public static let requestName = "ai.nightr.settings.request.v1"
    public static let acknowledgementName = "ai.nightr.settings.ack.v1"
    public let id: UUID
    public let route: GUISettingsRoute
    public init(id: UUID = UUID(), route: GUISettingsRoute) { self.id = id; self.route = route }
    public var userInfo: [AnyHashable: Any] { ["requestID": id.uuidString, "section": route.rawValue] }
    public init?(userInfo: [AnyHashable: Any]?) {
        guard let userInfo, Set(userInfo.keys) == Set([AnyHashable("requestID"), AnyHashable("section")]),
              let text = userInfo["requestID"] as? String, let id = UUID(uuidString: text), text == id.uuidString,
              let section = userInfo["section"] as? String, let route = GUISettingsRoute(rawValue: section) else { return nil }
        self.id = id; self.route = route
    }
    public static func acceptsReceiver(bundleID: String?, bundlePath: String) -> Bool {
        bundleID == "ai.nightr.app" && bundlePath == "/Applications/Nightr.app"
    }
}

/// Fixed retry/deadline budget: delivery and ACK loss must produce a visible
/// failure rather than claiming that Settings opened.
public struct GUISettingsDelivery: Sendable {
    public enum Action: Equatable { case post, wait, acknowledged, expired }
    public let request: GUISettingsRequest
    private let deadline: TimeInterval
    private var nextPost: TimeInterval
    private var attempts = 0
    private var acknowledged = false
    public init(request: GUISettingsRequest, now: TimeInterval) {
        self.request = request; deadline = now + 3; nextPost = now
    }
    public mutating func acknowledge(_ response: GUISettingsRequest) {
        if response == request { acknowledged = true }
    }
    public mutating func next(now: TimeInterval) -> Action {
        if acknowledged { return .acknowledged }
        if now >= deadline { return .expired }
        if attempts < 6 && now >= nextPost {
            attempts += 1; nextPost = now + 0.4; return .post
        }
        return .wait
    }
}

public struct GUIPresentationState: Equatable, Sendable {
    public var menuVisible: Bool
    public var section: NightrSettingsSection = .general
    public init(headless: Bool) { menuVisible = !headless }
    public mutating func receive(_ route: GUISettingsRoute) {
        menuVisible = true
        section = route.section
    }
    public mutating func reopen() { menuVisible = true }
}

/// Owner and attached windows reconcile command replies against the same
/// observations. A successful status poll alone does not resolve a failed Start.
public struct GUIControllerFeedback: Sendable {
    public private(set) var status: ControllerStatus?
    public var error: String? {
        observationError ?? (status?.controllerRestartRequired == true ? status?.message : failure?.message)
    }
    public var canToggleForce: Bool { status?.controllerRestartRequired != true || status?.forceMode == true }
    public var forceError: String? {
        if !canToggleForce { return "Choose Stop and Quit, reopen Nightr, then start protection." }
        guard let failure, failure.command == .beginForce || failure.command == .endForce else { return nil }
        return failure.message
    }
    public var forceHint: String {
        forceError ?? (status?.forceMode == true ? "Automatic checks are paused." : "Pause automatic checks until you turn it off.")
    }
    private var observationError: String?
    private var failure: (command: ControllerCommand, message: String, requiresStart: Bool)?

    public init() {}
    public mutating func complete(_ command: ControllerCommand, _ reply: ControllerResponse) {
        updateStatus(reply.status, confirmedStop: command == .stop && reply.error == nil)
        observationError = nil
        failure = reply.error.map { (command, $0, command == .beginForce && reply.status?.state.forceRequiresStart == true) }
    }
    public mutating func observe(_ reply: ControllerResponse) {
        updateStatus(reply.status)
        observationError = reply.error
        guard observationError == nil, let status = reply.status, let failure else { return }
        // A Start from another client can lift the recovery restriction even
        // when a separate safety pause still prevents a confirmed hold.
        if failure.requiresStart && status.state.desiredEnabled && !status.state.forceRequiresStart {
            self.failure = nil
        } else if status.holding && status.state.desiredEnabled &&
            (failure.command == .start || (failure.command == .beginForce && status.forceMode == true)) {
            self.failure = nil
        }
    }
    private mutating func updateStatus(_ observed: ControllerStatus?, confirmedStop: Bool = false) {
        // A missing reply cannot confirm recovery. Retain Stop and the Start
        // retry until a fresh observation or a durable offline Stop arrives.
        if observed != nil || confirmedStop || status?.state.requiresProtectionRecovery != true {
            status = observed
        }
    }
}

/// A later Stop or Quit invalidates a Start that is waiting for reconnection.
public final class GUIStartIntent: @unchecked Sendable {
    private let lock = NSLock()
    private var generation = UUID()
    public init() {}
    public func begin() -> UUID { lock.lock(); defer { lock.unlock() }; generation = UUID(); return generation }
    public func cancel() { lock.lock(); generation = UUID(); lock.unlock() }
    public func isCurrent(_ token: UUID) -> Bool { lock.lock(); defer { lock.unlock() }; return generation == token }

    /// An absent endpoint permits one bootstrap and resend. A later Stop,
    /// End Force or Start supersedes the request, including its feedback.
    @MainActor public func retryAfterBootstrap(
        _ token: UUID,
        bootstrap: () async -> ControllerResponse,
        resend: () async throws -> ControllerResponse?
    ) async throws -> ControllerResponse? {
        guard isCurrent(token) else { return nil }
        let connection = await bootstrap()
        guard isCurrent(token) else { return nil }
        if let error = connection.error { throw IPCError.invalid(error) }
        guard connection.status != nil else {
            throw ControllerUnavailableError(message: "Could not start the Nightr controller. Try again.")
        }
        let reply: ControllerResponse?
        do { reply = try await resend() }
        catch {
            guard isCurrent(token) else { return nil }
            throw error
        }
        guard isCurrent(token) else { return nil }
        guard let reply, reply.status != nil || reply.error != nil else {
            throw ControllerUnavailableError(message: "Nightr did not return a protection command response. Try again.")
        }
        return reply
    }
}

/// Keep mutating GUI requests in order without blocking the UI thread. A queued
/// Start checks its shared intent immediately before transport; any Stop already
/// queued behind an in-flight request will be delivered after that request.
public actor GUIControllerCommands {
    private let send: @Sendable (ControllerRequest) throws -> ControllerResponse
    public init(send: @escaping @Sendable (ControllerRequest) throws -> ControllerResponse) { self.send = send }
    public func request(_ request: ControllerRequest, intent: GUIStartIntent? = nil, token: UUID? = nil) throws -> ControllerResponse? {
        if let intent, let token, !intent.isCurrent(token) { return nil }
        return try send(request)
    }
}

public enum GUIEvent: Equatable, Sendable { case settings(GUISettingsRoute), reopen }
public struct GUIEventQueue: Sendable {
    private var settings: GUISettingsRoute?
    private var reopening = false
    public init() {}
    public mutating func receive(_ route: GUISettingsRoute) { settings = route }
    public mutating func reopen() { reopening = true }
    public mutating func drain(ready: Bool) -> [GUIEvent] {
        guard ready else { return [] }
        defer { settings = nil; reopening = false }
        if let settings { return [.settings(settings)] }
        return reopening ? [.reopen] : []
    }
}
