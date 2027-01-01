import XCTest
@testable import NightrCore

final class DesktopSetupInvocationTests: XCTestCase {
    func testOnlyExplicitSetupArgumentsSelectRegistration() {
        XCTAssertEqual(DesktopSetupInvocation(arguments: ["NightrApp", "--setup-desktop"]), .desktop)
        XCTAssertEqual(DesktopSetupInvocation(arguments: ["NightrApp", "--setup-helper-only"]), .helperOnly)
        XCTAssertEqual(DesktopSetupInvocation(arguments: ["--setup"]), .desktop)
        for arguments in [[], ["--settings-only"], ["--controller-only"], ["--after-install"], ["--hotspot-setup"]] {
            XCTAssertNil(DesktopSetupInvocation(arguments: arguments))
        }
    }
    func testSetupCanNeverSelectControllerStartup() {
        for arguments in [DesktopSetupInvocation.desktopArguments, DesktopSetupInvocation.helperOnlyArguments, ["--setup"]] {
            for extra in [[], ["--controller-only"], ["--after-install"]] {
                let launch = GUILaunchConfiguration(arguments: arguments + extra)
                XCTAssertEqual(launch.startup, .presentation)
                XCTAssertFalse(launch.headless)
                XCTAssertFalse(launch.afterDesktopInstall)
            }
        }
    }
    func testServiceRemovalRequiresItsExactStandaloneInvocation() {
        let flag = "--unregister-services"
        XCTAssertEqual(DesktopServiceRemovalInvocation(arguments: ["NightrApp", flag]), .remove)
        XCTAssertNil(DesktopSetupInvocation(arguments: ["NightrApp", flag]))
        for extra in [flag, "extra", "--setup-desktop", "--setup-helper-only", "--controller-only", "--render-presentations"] {
            XCTAssertEqual(DesktopServiceRemovalInvocation(arguments: ["NightrApp", flag, extra]), .invalid)
            XCTAssertEqual(DesktopServiceRemovalInvocation(arguments: ["NightrApp", extra, flag]), .invalid)
        }
        XCTAssertNil(DesktopServiceRemovalInvocation(arguments: [flag]))
        XCTAssertEqual(DesktopServiceRemovalInvocation(arguments: ["NightrApp", flag + "=true"]), .invalid)
        XCTAssertNil(DesktopServiceRemovalInvocation(arguments: ["NightrApp", "--setup-helper-only"]))
    }
    func testServiceRefreshRequiresItsExactStandaloneInvocation() {
        let flag = "--refresh-installed-services"
        XCTAssertEqual(DesktopServiceRefreshInvocation(arguments: ["NightrApp", flag]), .refresh)
        XCTAssertNil(DesktopSetupInvocation(arguments: ["NightrApp", flag]))
        XCTAssertNil(DesktopServiceRefreshInvocation(arguments: ["NightrApp", "--setup-helper-only"]))
        XCTAssertEqual(DesktopServiceRefreshInvocation(arguments: ["NightrApp", flag + "=true"]), .invalid)
        for extra in [flag, "extra", "--setup-desktop", "--setup-helper-only", "--controller-only", "--unregister-services"] {
            XCTAssertEqual(DesktopServiceRefreshInvocation(arguments: ["NightrApp", flag, extra]), .invalid)
            XCTAssertEqual(DesktopServiceRefreshInvocation(arguments: ["NightrApp", extra, flag]), .invalid)
        }
    }
    @MainActor func testSetupRetriesOnlyControllerContentionAfterVoluntaryRetirement() async throws {
        for scenario in ["current", "busy", "replacement", "enabled", "package"] {
            var events: [String] = []
            do {
                try await DesktopSetupInvocation.refreshForSetup(refresh: {
                    events.append("refresh")
                    if scenario == "package" { throw DesktopServiceError("Package conflict") }
                    if scenario == "replacement" || (scenario != "current" && events.count == 1) {
                        throw DesktopServiceRefreshBusyError()
                    }
                }, retireStoppedOwner: {
                    events.append("retire")
                    if scenario == "enabled" { throw DesktopServiceError("Still enabled") }
                })
                XCTAssertTrue(["current", "busy"].contains(scenario))
            } catch {
                switch scenario {
                case "replacement": XCTAssertTrue(error is DesktopServiceRefreshBusyError)
                case "enabled": XCTAssertEqual(error.localizedDescription, "Still enabled")
                case "package": XCTAssertEqual(error.localizedDescription, "Package conflict")
                default: XCTFail(error.localizedDescription)
                }
            }
            switch scenario {
            case "current", "package": XCTAssertEqual(events, ["refresh"])
            case "enabled": XCTAssertEqual(events, ["refresh", "retire"])
            default: XCTAssertEqual(events, ["refresh", "retire", "refresh"])
            }
        }
    }
    func testDistributedSettingsRequestsCannotRequestSetup() {
        for section in ["setup", "setup-desktop", "--setup-desktop", "setup-helper-only", "unregister-services", "--unregister-services", "--refresh-installed-services"] {
            XCTAssertNil(GUISettingsRequest(userInfo: ["requestID": UUID().uuidString, "section": section]))
        }
        let request = GUISettingsRequest(route: .general)
        var payload = request.userInfo
        payload["setup"] = true
        XCTAssertNil(GUISettingsRequest(userInfo: payload))
    }

    @MainActor func testDesktopSetupRequiresReachableUnblockedHelper() async throws {
        try await assertRequiresReachableUnblockedHelper(DesktopSetupInvocation.desktopArguments)
    }

    @MainActor func testCLIOnlySetupRequiresReachableUnblockedHelper() async throws {
        try await assertRequiresReachableUnblockedHelper(DesktopSetupInvocation.helperOnlyArguments)
    }

    @MainActor func testExplicitSetupCommandsRequireEnabledRegistrationBeforeAndAfterVerification() async throws {
        for arguments in Self.commandArguments {
            let disabled = Command()
            disabled.registration = .notRegistered
            let disabledResult = try await disabled.run(arguments)
            XCTAssertEqual(disabledResult.status.rawValue, 1)
            XCTAssertEqual(disabled.steps, registrationSteps(for: arguments) + [.helperStatus])

            let revoked = Command()
            revoked.registrationAfterVerification = .notRegistered
            let revokedResult = try await revoked.run(arguments)
            XCTAssertEqual(revokedResult.status.rawValue, 1)
            XCTAssertEqual(revoked.steps, registrationSteps(for: arguments) + [.helperStatus, .verify, .helperStatus])
        }
    }

    @MainActor func testExplicitSetupCommandsKeepPendingApprovalDistinct() async throws {
        for arguments in Self.commandArguments {
            let pending = Command()
            pending.registration = .requiresApproval
            pending.registrationError = DesktopServiceError("Approve the power helper.")
            let pendingResult = try await pending.run(arguments)
            XCTAssertEqual(pendingResult.status.rawValue, 2)
            XCTAssertEqual(pendingResult.message, "Approve the power helper.")
            XCTAssertEqual(pending.steps, registrationSteps(for: arguments) + [.helperStatus])

            let changed = Command()
            changed.registrationAfterVerification = .requiresApproval
            let changedResult = try await changed.run(arguments)
            XCTAssertEqual(changedResult.status.rawValue, 2)
            XCTAssertTrue(changedResult.message?.contains("Login Items") == true)
            XCTAssertEqual(changed.steps, registrationSteps(for: arguments) + [.helperStatus, .verify, .helperStatus])
        }
        let desktop = Command()
        desktop.loginPending = true
        desktop.registrationError = DesktopServiceError("Approve launch at login.")
        let desktopResult = try await desktop.run(DesktopSetupInvocation.desktopArguments)
        XCTAssertEqual(desktopResult.status.rawValue, 2)
        XCTAssertEqual(desktopResult.message, "Approve launch at login.")
        XCTAssertEqual(desktop.steps, [.confirm, .refreshDesktop, .registerDesktop, .helperStatus, .loginStatus])

        let helperOnly = Command()
        helperOnly.loginPending = true
        helperOnly.registrationError = DesktopServiceError("Could not register the power helper.")
        let helperOnlyResult = try await helperOnly.run(DesktopSetupInvocation.helperOnlyArguments)
        XCTAssertEqual(helperOnlyResult.status.rawValue, 1)
        XCTAssertEqual(helperOnly.steps, [.refreshHelperOnly, .registerHelperOnly, .helperStatus])
    }

    @MainActor func testRefusedRefreshDoesNotProceedWithRegistrationOrVerification() async throws {
        for arguments in Self.commandArguments {
            let command = Command()
            command.refreshError = DesktopServiceError("Another owner is active.")
            let result = try await command.run(arguments)
            XCTAssertEqual(result.status.rawValue, 1)
            XCTAssertEqual(result.message, "Another owner is active.")
            XCTAssertEqual(command.steps, arguments == DesktopSetupInvocation.desktopArguments
                ? [.confirm, .refreshDesktop, .helperStatus, .loginStatus] : [.refreshHelperOnly, .helperStatus])
        }
    }

    @MainActor func testDesktopSetupCancellationDoesNotRegisterOrVerify() async throws {
        let command = Command()
        command.confirmed = false
        let result = try await command.run(DesktopSetupInvocation.desktopArguments)
        XCTAssertEqual(result.status.rawValue, 3)
        XCTAssertTrue(result.message?.contains("No setup changes") == true)
        XCTAssertEqual(command.steps, [.confirm])
    }

    @MainActor func testExplicitSetupCommandsDiscardVerificationAfterCancellation() async throws {
        for arguments in Self.commandArguments {
            let command = Command()
            command.cancelVerification = true
            let result = try await Task { @MainActor in try await command.run(arguments) }.value
            XCTAssertEqual(result.status.rawValue, 3)
            XCTAssertEqual(command.steps, registrationSteps(for: arguments) + [.helperStatus, .verify])
        }
    }

    @MainActor func testExplicitSetupCommandsSucceedOnlyAfterFreshVerification() async throws {
        for arguments in Self.commandArguments {
            let command = Command()
            let result = try await command.run(arguments)
            XCTAssertEqual(result.status.rawValue, 0)
            XCTAssertNil(result.message)
            XCTAssertEqual(command.steps, registrationSteps(for: arguments) + [.helperStatus, .verify, .helperStatus])
        }
    }

    private static let commandArguments = [DesktopSetupInvocation.desktopArguments, DesktopSetupInvocation.helperOnlyArguments]

    private func registrationSteps(for arguments: [String]) -> [Command.Step] {
        arguments == DesktopSetupInvocation.desktopArguments ? [.confirm, .refreshDesktop, .registerDesktop] : [.refreshHelperOnly, .registerHelperOnly]
    }

    @MainActor private func assertRequiresReachableUnblockedHelper(_ arguments: [String]) async throws {
        for (verification, message) in [(GUIHelperVerification.restorationBlocked, "restore power settings"),
                                        (.unavailable, "didn’t respond"),
                                        (.outdated, "nightr setup"),
                                        (.untrustedInstallation, "signed copy")] {
            let command = Command()
            command.verification = verification
            let result = try await command.run(arguments)
            XCTAssertEqual(result.status.rawValue, 1, "\(arguments), \(verification)")
            XCTAssertTrue(result.message?.contains(message) == true)
            XCTAssertEqual(command.steps, registrationSteps(for: arguments) + [.helperStatus, .verify, .helperStatus])
        }
    }

    @MainActor private final class Command {
        enum Step: Equatable { case confirm, refreshDesktop, refreshHelperOnly, registerDesktop, registerHelperOnly, helperStatus, loginStatus, verify }

        var steps: [Step] = []
        var confirmed = true
        var refreshError: DesktopServiceError?
        var registrationError: DesktopServiceError?
        var registration = DesktopServiceStatus.enabled
        var loginPending = false
        var verification = GUIHelperVerification.verified
        var registrationAfterVerification: DesktopServiceStatus?
        var cancelVerification = false

        func run(_ arguments: [String]) async throws -> DesktopSetupInvocation.Outcome {
            let invocation = try XCTUnwrap(DesktopSetupInvocation(arguments: ["NightrApp"] + arguments))
            return await invocation.run(confirmDesktop: {
                steps.append(.confirm)
                return confirmed
            }, refreshServices: { login in
                steps.append(login ? .refreshDesktop : .refreshHelperOnly)
                if let refreshError { throw refreshError }
            }, registerDesktop: {
                try register(.registerDesktop)
            }, registerHelperOnly: {
                try register(.registerHelperOnly)
            }, helperStatus: {
                steps.append(.helperStatus)
                return registration
            }, loginPending: {
                steps.append(.loginStatus)
                return loginPending
            }, verifyHelper: {
                steps.append(.verify)
                await Task.yield()
                if let registrationAfterVerification { registration = registrationAfterVerification }
                if cancelVerification { withUnsafeCurrentTask { $0?.cancel() } }
                return verification
            })
        }

        private func register(_ step: Step) throws {
            steps.append(step)
            if let registrationError { throw registrationError }
        }
    }
}
