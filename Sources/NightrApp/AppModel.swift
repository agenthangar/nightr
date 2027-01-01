#if os(macOS)
import AppKit
import Darwin
import Security
import SwiftUI
import Network
import ServiceManagement
import UserNotifications
import NightrCore
import NightrController
import NightrInstallProtocol
import NightrPlatform
import NightrPowerClient
import NightrPowerProtocol

@MainActor final class AppModel: NSObject, ObservableObject {
    @Published private(set) var feedback = GUIControllerFeedback()
    var status: ControllerStatus? { feedback.status }
    var error: String? { feedback.error }
    @Published private(set) var helperState = GUIHelperSetupState.checking
    @Published var presentation: GUIPresentationState
    let launch: GUILaunchConfiguration
    private var helperSetup = GUIHelperSetup()
    private var helperCheck: Task<Void, Never>?
    private var nextHelperCheck = ContinuousClock.now
    private var settingsRequests: GUISettingsNotificationReceiver?
    private var service: ControllerService?
    private var events: MacSystemEvents?
    private var poll: Task<Void, Never>?
    private var connecting: Task<ControllerResponse, Never>?
    private let termination = DesktopTermination()
    var isTerminating: Bool { termination.requested }
    private(set) var readyToTerminate = false
    private var terminationReply: NSApplication?
    private let startIntent = GUIStartIntent()
    private let controllerCommands = GUIControllerCommands { try ControllerClient().request($0) }
    let store = SettingsStore()
    let updater = DesktopUpdater()
    override init() {
        let launch = GUILaunchConfiguration(arguments: Array(CommandLine.arguments.dropFirst()))
        self.launch = launch
        presentation = GUIPresentationState(headless: launch.headless)
        super.init()
        settingsRequests = GUISettingsNotificationReceiver()
    }

    func start() {
        Task {
            guard !isTerminating else { return }
            if launch.startup == .presentation {
                await refresh()
                beginPolling()
            } else { _ = await boot(initialLaunch: true) }
            if CommandLine.arguments.contains("--hotspot-setup") || CommandLine.arguments.contains("--enable-discovery") { GUIEventInbox.receive(.connectivity) }
        }
    }

    private func boot(initialLaunch: Bool = false) async -> ControllerResponse {
        guard !isTerminating else { return .init(error: "Nightr is exiting.") }
        if let service {
            let running = await service.isRunning()
            return .init(status: await service.status(), error: running ? nil : "The Nightr controller is stopping. Try again.")
        }
        if let connecting { return await connecting.value }
        poll?.cancel(); poll = nil
        let launch = launch
        let connection = Task { @MainActor [weak self] in
            await self?.connectController(afterDesktopInstall: initialLaunch && launch.afterDesktopInstall,
                                          afterUpdate: initialLaunch && launch.afterUpdate) ?? ControllerResponse()
        }
        connecting = connection
        let reply = await connection.value
        connecting = nil
        guard !isTerminating else { return reply }
        if initialLaunch {
            feedback.observe(reply)
            if launch.exitsAfterConnectingToExistingOwner && service == nil {
                exit(reply.error == nil && reply.status != nil ? 0 : 1)
            }
        }
        beginPolling()
        return reply
    }
    private func connectController(afterDesktopInstall: Bool, afterUpdate: Bool) async -> ControllerResponse {
        service = nil; events = nil
        let reply: ControllerResponse
        do {
            reply = try await Task.detached { try ControllerClient().request(.init(command: .status)) }.value
        } catch is ControllerUnavailableError {
            // Only a genuinely absent endpoint permits acquiring a new owner.
            guard !isTerminating else { return .init(error: "Nightr is exiting.") }
            reply = await startController(afterDesktopInstall: afterDesktopInstall, afterUpdate: afterUpdate)
        } catch { reply = .init(error: error.localizedDescription) }
        return reply
    }
    private func startController(afterDesktopInstall: Bool, afterUpdate: Bool) async -> ControllerResponse {
        do {
            let owner = try ControllerService(platform: MacControllerPlatform())
            let observer = MacSystemEvents { owner.receiveSystemEvent($0) }
            try await owner.start(afterDesktopInstall: afterDesktopInstall, afterUpdate: afterUpdate,
                                  desktopIsExiting: { [termination] in termination.requested })
            service = owner
            events = observer
            let observed = await owner.status()
            let running = await owner.isRunning()
            return .init(status: observed, error: running ? nil : "The Nightr controller is stopping. Try again.")
        } catch {
            let bootstrapError = error
            // Another legitimate owner may have won the lock while we connected.
            do {
                let reply = try await Task.detached { try ControllerClient().request(.init(command: .status)) }.value
                if reply.status != nil || reply.error != nil { return reply }
            } catch is ControllerUnavailableError {
                // Keep the actionable reason startup was refused.
            } catch { return .init(error: error.localizedDescription) }
            return .init(error: bootstrapError.localizedDescription)
        }
    }
    private func beginPolling() {
        guard !isTerminating else { return }
        poll?.cancel()
        poll = Task { [weak self] in
            while !Task.isCancelled {
                if let service = self?.service, await service.hasFinishedShutdown(),
                   self?.termination.hasPendingStops == false, !Task.isCancelled {
                    self?.requestTermination(); return
                }
                await self?.refresh()
                do { try await Task.sleep(nanoseconds: 1_000_000_000) } catch { return }
            }
        }
    }
    func refresh() async {
        refreshHelper()
        if let service {
            let observed = await service.status()
            guard !Task.isCancelled else { return }
            feedback.observe(.init(status: observed))
        } else {
            do {
                let response = try await Task.detached { try ControllerClient().request(.init(command: .status)) }.value
                guard !Task.isCancelled else { return }
                feedback.observe(response)
            } catch {
                guard !Task.isCancelled else { return }
                feedback.observe(.init(error: error.localizedDescription))
            }
            // Polling never creates a controller or changes protection intent.
        }
    }
    func command(_ command: ControllerCommand, settings: NightrCore.Settings? = nil) {
        guard !isTerminating else { return }
        if command == .stop || command == .endForce { startIntent.cancel() }
        let enablesProtection = command == .start || command == .beginForce
        if enablesProtection { refreshHelper() }
        guard helperState.allows(command) else {
            let explanation = helperState.detail ?? "Finish setting up the power helper."
            let guidance = helperState.paneAction.map { " Choose \($0.rawValue) from Nightr’s menu bar." } ?? ""
            commandFailed(command, DesktopServiceError(explanation + guidance))
            return
        }
        let startToken = enablesProtection ? startIntent.begin() : nil
        let intent: ControllerStartIntent?
        do { intent = startToken == nil ? nil : try ControllerClient().startIntent() }
        catch { commandFailed(command, error); return }
        let request = ControllerRequest(command: command, settings: settings, startIntent: intent)
        if command == .stop { termination.beginStop() }
        Task {
            do {
                if command == .stop {
                    defer { termination.finishStop() }
                    let stopped = try await StopRecovery.stop(through: controllerCommands)
                    feedback.complete(.stop, .init(status: stopped))
                    return
                }
                if let startToken, !startIntent.isCurrent(startToken) { return }
                guard let response = try await controllerCommands.request(request, intent: startIntent, token: startToken) else { return }
                if let startToken, !startIntent.isCurrent(startToken) { return }
                // An application rejection is a completed response, never a retry signal.
                feedback.complete(command, response)
            } catch let unavailable as ControllerUnavailableError {
                if let startToken {
                    do {
                        guard let response = try await startIntent.retryAfterBootstrap(startToken, bootstrap: { await self.boot() }, resend: {
                            try await self.controllerCommands.request(request, intent: self.startIntent, token: startToken)
                        }), startIntent.isCurrent(startToken) else { return }
                        feedback.complete(command, response)
                    } catch {
                        if startIntent.isCurrent(startToken) { commandFailed(command, error) }
                    }
                } else { commandFailed(command, unavailable) }
            } catch {
                if let startToken, !startIntent.isCurrent(startToken) { return }
                commandFailed(command, error)
            }
        }
    }
    private func commandFailed(_ command: ControllerCommand, _ error: Error) {
        feedback.complete(command, .init(status: status, error: error.localizedDescription))
    }
    /// Reconcile the commit before checking saved login intent and removing a
    /// login agent that may be this process. Never bootstrap an absent controller.
    func applySettingsForSave(_ commit: SettingsStore.Commit) async throws {
        do {
            guard let response = try await controllerCommands.request(commit.request) else {
                throw IPCError.invalid("Controller returned no settings response.")
            }
            if let message = response.error { throw IPCError.invalid(message) }
            guard response.status != nil else { throw IPCError.invalid("Controller returned no settings status.") }
            feedback.complete(.applySettings, response)
        } catch let error as ControllerUnavailableError {
            // An absent owner cannot acknowledge a saved opt-out before a
            // potentially active login agent is removed. Ordinary settings keep
            // their existing durable-save behavior.
            if commit.loginRemovalPending { throw error }
        }
    }
    func prepareHelperAfterHandoff(openApplication: Bool, launchedAtLogin: Bool) async -> Bool {
        let handoff = await launch.helperLaunch(openApplication: openApplication, launchedAtLogin: launchedAtLogin) {
            await Task.detached {
                var request = ControllerRequest(command: .status)
                request.claimDesktopHandoff = true
                guard let reply = try? ControllerClient().request(request), reply.error == nil, reply.status != nil else {
                    return false
                }
                return reply.desktopHandoff == true
            }.value
        }
        // The graphical installer has no CLI coordinator. Run maintenance in
        // a separate process before this one competes for controller ownership.
        // Settings updates already had their opportunity in finish-update.
        guard !isTerminating else { return false }
        if handoff.afterDesktopInstall, !launchedAtLogin, DesktopSetup.canonicalTeam() != nil,
           let executable = Bundle.main.executableURL {
            _ = await InstalledServiceRefresh.attempt(appExecutable: executable)
            guard !isTerminating else { return false }
        }
        // Offer registration before the initial power sample checks readiness.
        let attempted = helperSetup.useDesktopHandoff(handoff, launchedAtLogin: launchedAtLogin,
                                                       trustedInstallation: { DesktopSetup.canonicalTeam() != nil },
                                                       service: DesktopSetup.helperService(),
                                                       within: DesktopSetup.withHelperRegistrationLock)
        if attempted { refreshHelper() }
        return attempted
    }
    func performHelperSetupAction() {
        refreshHelper()
        if helperState == .requiresApproval {
            SMAppService.openSystemSettingsLoginItems()
        } else {
            retryHelperSetup()
        }
    }
    func retryHelperSetup() {
        let startupInProgress = connecting != nil
        helperSetup.retryRegistration(DesktopSetup.helperService()) { operation in
            guard !startupInProgress else { throw DesktopServiceError("Nightr is starting. Retry setup when startup finishes.") }
            try DesktopSetup.withHelperRegistrationLock(operation)
        }
        refreshHelper(recheck: true)
    }
    @discardableResult func refreshHelper(recheck: Bool = false) -> Task<Void, Never>? {
        guard presentation.menuVisible else { return nil }
        helperSetup.observe(DesktopSetup.helperStatus)
        publishHelperState()
        guard let generation = helperSetup.verificationGeneration else { return nil }
        if let helperCheck { return helperCheck }
        guard recheck || helperState == .checking || ContinuousClock.now >= nextHelperCheck else { return nil }
        let check = Task { [weak self] in
            let reply = await DesktopSetup.verifyHelper()
            guard let self else { return }
            self.helperCheck = nil
            self.nextHelperCheck = .now.advanced(by: .seconds(10))
            self.helperSetup.observe(DesktopSetup.helperStatus)
            self.helperSetup.finishVerification(reply, generation: generation)
            self.publishHelperState()
        }
        helperCheck = check
        return check
    }
    private func publishHelperState() {
        let observed = helperSetup.state
        guard observed != helperState else { return }
        if helperState == .enabled { startIntent.cancel() }
        helperState = observed
    }
    func requestTermination(replyTo sender: NSApplication? = nil) {
        // AppKit can request termination while SIGTERM or Stop and Quit
        // is draining. Reply once instead of starting a second termination.
        if let sender { terminationReply = sender }
        guard let drain = termination.request(connecting: connecting, owner: { self.service }) else { return }
        startIntent.cancel()
        poll?.cancel()
        Task {
            await drain.value
            readyToTerminate = true
            // Programmatic exits must not enter AppKit's modal termination
            // loop while still waiting for work on the main executor.
            if let terminationReply { terminationReply.reply(toApplicationShouldTerminate: true) }
            else { NSApplication.shared.terminate(nil) }
        }
    }
    func quit() {
        guard !isTerminating else { return }
        startIntent.cancel()
        termination.beginStop()
        Task {
            do { _ = try await StopRecovery.stop(through: controllerCommands) }
            catch { termination.finishStop(); commandFailed(.stop, error); return }
            if let connecting { _ = await connecting.value }
            if let service { await service.shutdown(preserveIntent: false) }
            termination.finishStop()
            requestTermination()
        }
    }
}

@MainActor enum DesktopSetup {
    /// It exits before AppModel exists, so setup cannot create a controller.
    static func runCommand(_ invocation: DesktopSetupInvocation) -> Never {
        Task { @MainActor in
            let result = await invocation.run(confirmDesktop: confirmDesktop,
                                              refreshServices: refreshForSetup,
                                              registerDesktop: complete,
                                              registerHelperOnly: helper,
                                              helperStatus: { helperStatus },
                                              loginPending: { loginPending },
                                              verifyHelper: verifyHelper)
            if invocation == .desktop && result.status == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
            if let message = result.message { report(message) }
            exit(result.status.rawValue)
        }
        // Let the main actor resume the verification without starting the app.
        RunLoop.main.run()
        exit(1)
    }
    private static func refreshForSetup(includeLogin: Bool) async throws {
        try await DesktopSetupInvocation.refreshForSetup(refresh: {
            try await ServiceRefresh.run(includeLogin: includeLogin)
        }, retireStoppedOwner: {
            try await Task.detached { try ControllerClient().retireStoppedOwnerForSetup() }.value
        })
    }
    private static func confirmDesktop() -> Bool {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        app.activate(ignoringOtherApps: true)
        let confirmation = NSAlert()
        confirmation.messageText = "Set up Nightr?"
        confirmation.informativeText = "Authorize the power helper and apply your saved “Launch Nightr at login” preference. Previously enabled protection may resume at login. Your saved preferences are preserved."
        confirmation.addButton(withTitle: "Set Up Nightr")
        confirmation.addButton(withTitle: "Cancel")
        return confirmation.runModal() == .alertFirstButtonReturn
    }
    private static func report(_ message: String) {
        FileHandle.standardError.write(Data((message + "\n").utf8))
    }
    static func notifications() async throws {
        _ = try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
    }
    static func complete() throws {
        let store = SettingsStore()
        try registrationGate().withLock {
            try verifyEmbeddedHelper()
            try registerHelper()
            try store.withLoginRefreshSettings {
                let receipt = try DesktopRegistrationGate.updateLoginRegistration(
                    loginServices(), enabled: try savedLaunchAtLogin(in: store))
                if !receipt.pending.isEmpty { throw DesktopServiceError(approvalGuidance) }
            }
        }
    }
    static let approvalGuidance = "“Launch Nightr at login” is saved and waiting for approval. Review System Settings → General → Login Items."
    static var helperStatus: DesktopServiceStatus { helperService().status }
    static func helperService() -> MacDesktopService {
        MacDesktopService(name: "Power helper", kind: .powerHelper, service: .daemon(plistName: "ai.nightr.powerhelper.plist"),
                          requiredPaths: ["Contents/Library/LaunchDaemons/ai.nightr.powerhelper.plist", "Contents/MacOS/nightr-powerhelper"])
    }
    static func helper() throws {
        try withHelperRegistrationLock { try registerHelper() }
    }
    private static func registerHelper() throws {
        let receipt = try DesktopRegistrationReceipt.enable([helperService()])
        if !receipt.pending.isEmpty { throw DesktopServiceError(DesktopSetupInvocation.helperApprovalGuidance) }
    }
    static func canonicalTeam() -> String? {
        let bundle = Bundle.main
        let app = bundle.bundleURL.standardizedFileURL
        let executable = app.appendingPathComponent("Contents/MacOS/NightrApp")
        var actualExecutable = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        guard getuid() != 0, getuid() == geteuid(),
              GUISettingsRequest.acceptsReceiver(bundleID: bundle.bundleIdentifier, bundlePath: app.path),
              bundle.executableURL?.standardizedFileURL.path == executable.path,
              proc_pidpath(getpid(), &actualExecutable, UInt32(actualExecutable.count)) > 0,
              protectedPath(executable, stoppingAt: "/Applications"),
              let team = bundle.object(forInfoDictionaryKey: "NightrTeamID") as? String,
              let requirement = requirement(team: team, identifier: "ai.nightr.app") else { return nil }
        let processPath = String(cString: actualExecutable)
        guard processPath == executable.path || processPath == "/System/Volumes/Data" + executable.path else { return nil }
        var code: SecCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
              SecCodeCheckValidity(code, [], requirement) == errSecSuccess else { return nil }
        return team
    }
    /// Take the same exclusive record lock as package operations. Keep the
    /// scope synchronous and leave it before waiting for approval or XPC.
    static func withHelperRegistrationLock(_ operation: () throws -> Void) throws {
        try registrationGate().withLock {
            try verifyEmbeddedHelper()
            try operation()
        }
    }
    static func registrationGate() throws -> DesktopRegistrationGate {
        guard let directory = NightrPaths.globalLocks, protectedPath(directory, stoppingAt: "/") else {
            throw DesktopServiceError("Nightr’s package guard is missing or unsafe. Reinstall the signed package to continue.")
        }
        return DesktopRegistrationGate(directory: directory)
    }
    static func verifyEmbeddedHelper() throws {
        let app = Bundle.main.bundleURL
        let helper = app.appendingPathComponent("Contents/MacOS/nightr-powerhelper")
        let plist = app.appendingPathComponent("Contents/Library/LaunchDaemons/ai.nightr.powerhelper.plist")
        guard let team = canonicalTeam(),
              protectedPath(helper, stoppingAt: "/Applications"), protectedPath(plist, stoppingAt: "/Applications"),
              let requirement = requirement(team: team, identifier: "ai.nightr.powerhelper") else {
            throw DesktopServiceError("Reinstall the signed copy of Nightr to set up its power helper.")
        }
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(helper as CFURL, [], &code) == errSecSuccess, let code,
              SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckAllArchitectures), requirement) == errSecSuccess else {
            throw DesktopServiceError("Nightr’s embedded power helper signature could not be verified. Reinstall the signed package.")
        }
    }
    static func confirmUnloadedHelper() throws {
        try InstalledServiceRefresh.confirmUnloaded(arguments: CommandLine.arguments) { guardURL in
            var code: SecStaticCode?
            guard let team = canonicalTeam(), protectedPath(guardURL, stoppingAt: "/"),
                  let requirement = requirement(team: team, identifier: "ai.nightr.installguard"),
                  SecStaticCodeCreateWithPath(guardURL as CFURL, [], &code) == errSecSuccess, let code,
                  SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckAllArchitectures), requirement) == errSecSuccess else {
                throw DesktopServiceError("Couldn’t verify Nightr’s installer guard. Reinstall the signed package before retrying setup.")
            }
        }
    }

    private static func requirement(team: String, identifier: String) -> SecRequirement? {
        guard let expression = try? SigningPolicy.requirement(teamID: team, identifiers: [identifier]) else { return nil }
        var result: SecRequirement?
        guard SecRequirementCreateWithString(expression as CFString, [], &result) == errSecSuccess else { return nil }
        return result
    }
    private static func protectedPath(_ url: URL, stoppingAt parent: String) -> Bool {
        var current = url.standardizedFileURL
        while current.path != parent {
            var info = stat()
            guard current.path != "/", lstat(current.path, &info) == 0, info.st_uid == 0,
                  info.st_mode & 0o022 == 0, info.st_mode & S_IFMT != S_IFLNK else { return false }
            current.deleteLastPathComponent()
        }
        return true
    }
    static func verifyHelper() async -> GUIHelperVerification {
        guard let team = canonicalTeam(),
              let client = try? SignedPowerClient(teamID: team) else { return .untrustedInstallation }
        defer { client.invalidate() }
        do {
            let reply: PowerReply = try await withCheckedThrowingContinuation { continuation in
                client.status { continuation.resume(with: $0) }
            }
            return reply.desktopVerification
        } catch { return .unavailable }
    }
    static var loginPending: Bool { loginServices().contains { $0.status == .requiresApproval } }
    static func loginServices() -> [MacDesktopService] {
        [MacDesktopService(name: "Nightr menu bar app", kind: .menuBarApp, service: .mainApp, requiredPaths: ["Contents/MacOS/NightrApp"]),
         MacDesktopService(name: "Nightr background controller", kind: .loginAgent, service: .agent(plistName: "ai.nightr.agent.plist"),
                           requiredPaths: ["Contents/Library/LaunchAgents/ai.nightr.agent.plist", "Contents/MacOS/NightrApp"]) {
             try ServiceRefreshJournal.recordLoginBuild(PowerServiceBuild.current, in: NightrPaths.runtime)
         }]
    }
    static func enableLoginAndSave<Value>(
        failureGuidance: String = "", _ save: () throws -> Value
    ) throws -> (saved: Value, approvalPending: Bool) {
        try registrationGate().enableLoginAndSave(loginServices(), failureGuidance: failureGuidance, save)
    }
    static func prepareGuidedLogin(_ choice: inout SettingsStore.GuidedLoginChoice, in store: SettingsStore) throws
        -> (commit: SettingsStore.Commit?, approvalPending: Bool) {
        try store.prepareGuidedLogin(&choice, gate: registrationGate, services: { loginServices() })
    }
    static func finishSettingsDelivery(
        _ saved: SettingsStore.Commit, in store: SettingsStore,
        apply: (SettingsStore.Commit) async throws -> Void, loginRemovalFinished: () -> Void = {}
    ) async throws {
        try await store.finishDesktopSave(saved, gate: registrationGate, services: { loginServices() }, apply: apply,
                                          loginRemovalFinished: loginRemovalFinished)
    }
    static func savedLaunchAtLogin(in store: SettingsStore) throws -> Bool {
        do { return try store.loadForEditing().settings.launchAtLogin }
        catch { throw DesktopServiceError("Could not read the saved “Launch Nightr at login” preference. " + error.localizedDescription) }
    }
    static func systemWiFi() { NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.wifi-settings-extension")!) }
}
@MainActor final class MacDesktopService: DesktopServiceRegistration {
    let name: String
    let kind: UninstallServiceKind
    let service: SMAppService
    let requiredPaths: [String]
    private let recordEnabled: () throws -> Void
    init(name: String, kind: UninstallServiceKind, service: SMAppService, requiredPaths: [String],
         recordEnabled: @escaping () throws -> Void = {}) {
        self.name = name; self.kind = kind; self.service = service; self.requiredPaths = requiredPaths
        self.recordEnabled = recordEnabled
    }
    func recordNewRegistration() throws { try recordEnabled() }
    var status: DesktopServiceStatus {
        guard requiredPaths.allSatisfy({ FileManager.default.fileExists(atPath: Bundle.main.bundleURL.appendingPathComponent($0).path) }) else { return .missingBundleFiles }
        switch service.status {
        case .notRegistered: return .notRegistered
        case .enabled: return .enabled
        case .requiresApproval: return .requiresApproval
        // A lookup error alone is not evidence of missing app files or successful
        // registration/removal. The receipt handles the requested operation.
        case .notFound: return .notFound
        @unknown default: return .unavailable
        }
    }
    func register() throws { try service.register() }
    func unregister() throws { try service.unregister() }
    func isJobNotFound(_ error: Error) -> Bool { ServiceRemoval.isJobNotFound(error) }
}
#endif
