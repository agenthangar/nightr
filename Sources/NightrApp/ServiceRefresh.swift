#if os(macOS)
import Foundation
import Security
import NightrController
import NightrCore
import NightrPowerClient
import NightrPowerProtocol

/// Runs in the dedicated signed setup or post-upgrade process, before AppModel.
@MainActor enum ServiceRefresh {
    private typealias Refresh = DesktopServiceRefresh<MacDesktopService>

    static func run(includeLogin: Bool) async throws {
        guard DesktopSetupInvocation(arguments: CommandLine.arguments) != nil else {
            throw DesktopServiceError("Run nightr setup in Terminal to refresh services outside an update.")
        }
        try await run(includeLogin: includeLogin, budget: nil, confirmUnloaded: DesktopSetup.confirmUnloadedHelper)
    }

    static func runInstalled(budget: DesktopServiceRefreshBudget) async throws {
        try await run(includeLogin: true, budget: budget, confirmUnloaded: nil)
        try Task.checkCancellation()
        try budget.check()
    }

    private static func run(includeLogin: Bool, budget: DesktopServiceRefreshBudget?,
                            confirmUnloaded: (@MainActor () throws -> Void)?) async throws {
        try Task.checkCancellation()
        try budget?.check()
        guard let team = DesktopSetup.canonicalTeam() else {
            throw DesktopServiceError("Run Nightr setup from the signed installation in Applications.")
        }
        let runtime = NightrPaths.runtime
        let settings = SettingsStore()
        let login = includeLogin ? DesktopSetup.loginServices().last.map { agent in
            Refresh.Login(service: agent, savedEnabled: {
                try DesktopSetup.savedLaunchAtLogin(in: settings)
            }, isCurrent: {
                try ServiceRefreshJournal.loginBuild(in: runtime) == PowerServiceBuild.current
            }, prepareExit: {
                try settings.withLoginRefreshSettings { try DesktopSetup.savedLaunchAtLogin(in: settings) }
            }, finishRegistration: { register in
                try settings.withLoginRefreshSettings { _ = try register() }
            })
        } : nil
        let refresh = Refresh(helper: DesktopSetup.helperService(), login: login,
                              observePower: { try await signedPower(team: team) },
                              confirmUnloaded: confirmUnloaded, budget: budget,
                              unregister: ServiceRemoval.unregister)
        let work = try await refresh.preflight()
        guard work != .none else { return }

        try await DesktopSetup.registrationGate().withRefreshLocks {
            let ownership: RuntimeOwnership
            do { ownership = try RuntimeOwnership(directory: runtime, globalLockDirectory: nil) }
            catch is RuntimeOwnershipBusyError { throw DesktopServiceRefreshBusyError() }
            defer { withExtendedLifetime(ownership) {} }
            try verifyInstalledPayload(team: team)
            try await ServiceRefreshJournal.reconcile(refresh, work: work, holding: ownership)
        }
    }

    private static func signedPower(team: String) async throws -> Refresh.PowerStatus {
        do {
            let client = try SignedPowerClient(teamID: team)
            defer { client.invalidate() }
            let reply: PowerReply = try await withCheckedThrowingContinuation { continuation in
                client.status { continuation.resume(with: $0) }
            }
            return .init(current: reply.isCurrentHelper, active: reply.active || reply.lease != nil,
                         restorationBlocked: reply.restorationBlocked)
        } catch {
            throw DesktopServiceError("Could not verify power restoration with the signed helper. Check Nightr, then retry setup.")
        }
    }

    private static func verifyInstalledPayload(team: String) throws {
        try DesktopSetup.verifyEmbeddedHelper()
        let app = Bundle.main.bundleURL
        let mismatch = DesktopServiceError("The signed Nightr service files do not match this build. Reinstall the signed package, then retry setup.")
        let expression = try SigningPolicy.requirement(teamID: team, identifiers: ["ai.nightr.app"])
        var requirement: SecRequirement?
        var code: SecStaticCode?
        let flags = SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckAllArchitectures | kSecCSCheckNestedCode)
        guard SecRequirementCreateWithString(expression as CFString, [], &requirement) == errSecSuccess, let requirement,
              SecStaticCodeCreateWithPath(app as CFURL, [], &code) == errSecSuccess, let code,
              SecStaticCodeCheckValidity(code, flags, requirement) == errSecSuccess else { throw mismatch }

        // Read the sealed on-disk plists, not Bundle.main's cached metadata.
        let info = try plist(in: app, at: "Contents/Info.plist")
        guard info["NightrTeamID"] as? String == team,
              info["NightrServiceBuild"] as? String == PowerServiceBuild.current else { throw mismatch }
        for (location, label, program) in [
            ("LaunchDaemons", "ai.nightr.powerhelper", "Contents/MacOS/nightr-powerhelper"),
            ("LaunchAgents", "ai.nightr.agent", "Contents/MacOS/NightrApp")
        ] {
            let job = try plist(in: app, at: "Contents/Library/\(location)/\(label).plist")
            let environment = job["EnvironmentVariables"] as? [String: String]
            guard job["Label"] as? String == label, job["BundleProgram"] as? String == program,
                  environment?["NIGHTR_SERVICE_BUILD"] == PowerServiceBuild.current else { throw mismatch }
        }
    }

    private static func plist(in app: URL, at path: String) throws -> [String: Any] {
        let data = try Data(contentsOf: app.appendingPathComponent(path))
        guard let plist = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
            throw DesktopServiceError("Nightr’s signed service configuration is invalid. Reinstall the signed package, then retry setup.")
        }
        return plist
    }
}
#endif
