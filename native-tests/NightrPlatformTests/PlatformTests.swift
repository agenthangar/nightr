import XCTest
import NightrCore
import NightrPowerProtocol
@testable import NightrPowerClient
@testable import NightrPlatform
#if os(macOS)
@testable import NightrController
#endif
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

final class MemoryCredentials: CredentialStore {
    var entries: [Data: Data] = [:]
    var failWrite = false
    var failRollback = false
    func read(ssid: String) throws -> Data? { entries[ssidIdentity(ssid)] }
    func write(ssid: String, password: Data) throws {
        if failWrite { throw TestFailure.failure }
        entries[ssidIdentity(ssid)] = password
    }
    func remove(ssid: String) throws { entries.removeValue(forKey: ssidIdentity(ssid)) }
    func savedSSIDs() throws -> [String] { [] }
}
enum TestFailure: Error { case failure }

final class ScheduledPowerAcquire {
    private var deadline: (() -> Void)?
    private var reply: BoundedReply<PowerReply>?
    private(set) var retired = false
    var started: Bool { reply != nil }

    func start(_ completion: @escaping (Result<PowerReply, Error>) -> Void) {
        reply = BoundedReply(completion, onFailure: { [weak self] in self?.retired = true },
                             schedule: { deadline = $0 })
    }

    func reachDeadline() {
        let deadline = self.deadline
        self.deadline = nil
        deadline?()
    }

    func deliver(_ result: Result<PowerReply, Error>) { reply?.finish(result) }
}

final class PlatformTests: XCTestCase {
    func testOfflineRefreshNeedsExplicitSetupAndVerifiedGuardWithoutPrompt() throws {
        var calls: [String] = []
        func check(_ flags: [String], trusted: Bool = true, unloaded: Bool = true) throws {
            calls = []
            try InstalledServiceRefresh.confirmUnloaded(arguments: ["NightrApp"] + flags, verifyGuard: { url in
                calls.append("verify")
                XCTAssertEqual(url.path, "/Library/PrivilegedHelperTools/ai.nightr.installguard")
                if !trusted { throw NativeOperationError.unavailable }
            }, run: { command, args, timeout in
                calls.append("proof")
                XCTAssertEqual(command.path, "/usr/bin/sudo")
                XCTAssertEqual(args, ["-n", "--", "/Library/PrivilegedHelperTools/ai.nightr.installguard",
                                      "uninstall-check-inactive-helper"])
                XCTAssertTrue(timeout > 0 && timeout <= 20)
                if !unloaded { throw NativeOperationError.failed }
            })
        }
        for flags in [[], ["--after-install"], ["--controller-only"], ["--setup-helper-after-update"],
                      ["--refresh-installed-services"], ["--setup-desktop", "extra"]] {
            XCTAssertThrowsError(try check(flags))
            XCTAssertTrue(calls.isEmpty)
        }
        for flags in [DesktopSetupInvocation.desktopArguments, DesktopSetupInvocation.helperOnlyArguments] {
            XCTAssertThrowsError(try check(flags, trusted: false))
            XCTAssertEqual(calls, ["verify"])
            XCTAssertThrowsError(try check(flags, unloaded: false)) { error in
                XCTAssertTrue(error.localizedDescription.contains("sudo -v"))
            }
            XCTAssertEqual(calls, ["verify", "proof"])
            try check(flags)
            XCTAssertEqual(calls, ["verify", "proof"])
        }
    }

    func testManagedReadinessRequiresCurrentRegistrationAndFreshSignedReply() async {
        var registration = DesktopServiceStatus.notRegistered
        var queries = 0
        var blocked = false
        var unavailable = false
        var revoke = false
        func check() async -> ManagedHelperReadiness {
            await ManagedHelperReadiness.check(enabled: { registration == .enabled }, signedStatus: {
                queries += 1
                if unavailable { throw TestFailure.failure }
                if revoke { registration = .notRegistered }
                return PowerReply(active: false, restorationBlocked: blocked).serviceStatus(registrationBuild: PowerServiceBuild.current)
            })
        }
        func assertSetupNeedsAttention(_ readiness: ManagedHelperReadiness, file: StaticString = #filePath, line: UInt = #line) {
            XCTAssertFalse(readiness.ready, file: file, line: line)
            XCTAssertEqual(readiness.setupCheck.exitStatus, 1, file: file, line: line)
            XCTAssertEqual(readiness.setupCheck.message,
                           "Nightr setup needs attention. Run `nightr setup` to authorize the power helper.", file: file, line: line)
        }
        var readiness = await check()
        assertSetupNeedsAttention(readiness)
        XCTAssertFalse(readiness.registrationEnabled)
        XCTAssertNil(readiness.restorationBlocked)
        registration = .requiresApproval
        readiness = await check()
        assertSetupNeedsAttention(readiness)
        XCTAssertFalse(readiness.registrationEnabled)
        XCTAssertEqual(queries, 0)

        registration = .enabled
        readiness = await check()
        XCTAssertTrue(readiness.ready)
        XCTAssertEqual(readiness.setupCheck.exitStatus, 0)
        XCTAssertEqual(readiness.setupCheck.message, "Nightr setup is ready.")
        unavailable = true
        readiness = await check()
        assertSetupNeedsAttention(readiness)
        XCTAssertTrue(readiness.registrationEnabled)
        XCTAssertNil(readiness.restorationBlocked)
        unavailable = false
        blocked = true
        readiness = await check()
        assertSetupNeedsAttention(readiness)
        XCTAssertEqual(readiness.restorationBlocked, true)
        blocked = false
        revoke = true
        readiness = await check()
        assertSetupNeedsAttention(readiness)
        XCTAssertFalse(readiness.registrationEnabled)
        XCTAssertNil(readiness.restorationBlocked)
        XCTAssertEqual(queries, 4)
    }

    func testStaleSignedHelperCanProveCleanupButNeverReadinessOrAcquisition() async throws {
        let current = PowerServiceBuild.current
        let legacy = try JSONDecoder().decode(PowerReply.self, from: Data(#"{"active":false,"restorationBlocked":false}"#.utf8))
        let ready = legacy.serviceStatus(registrationBuild: current)
        var ownership = PowerOwnershipState()
        for reply in [legacy, legacy.serviceStatus(registrationBuild: nil), legacy.serviceStatus(registrationBuild: "old"),
                      PowerReply(active: false, restorationBlocked: false, helperBuild: "old", registrationBuild: current)] {
            try await PowerLeaseLoss.confirmRestoration { reply }
            XCTAssertEqual(reply.desktopVerification, .outdated)
            let result = await ManagedHelperReadiness.check(enabled: { true }) { reply }
            XCTAssertFalse(result.ready)
            XCTAssertEqual(result.setupCheck.exitStatus, 1)
            XCTAssertNil(result.restorationBlocked, "MCP must not project a stale reply as ready")
            XCTAssertThrowsError(try ownership.authorizeAcquire(after: reply, using: .init()) { (false, 90) })
        }
        let malformed = PowerReply(active: false, restorationBlocked: false, lease: "leaked-token")
            .serviceStatus(registrationBuild: current)
        let invalid = await ManagedHelperReadiness.check(enabled: { true }) { malformed }
        XCTAssertEqual(malformed.desktopVerification, .restorationBlocked)
        XCTAssertFalse(invalid.ready)
        XCTAssertThrowsError(try ownership.authorizeAcquire(after: malformed, using: .init()) { (false, 90) })
        let result = await ManagedHelperReadiness.check(enabled: { true }) { ready }
        XCTAssertEqual(ready.desktopVerification, .verified)
        XCTAssertTrue(result.ready)
        XCTAssertNil(try ownership.authorizeAcquire(after: ready, using: .init()) { (false, 90) }.helperAcknowledgement)
    }

    func testOnlyOrderedBusyRejectionAvoidsAnotherOwnersRestoration() {
        var cache = HelperReadinessCache()
        func failure(_ text: String, code: Int = 1, domain: String = "ai.nightr.powerhelper") -> NSError {
            NSError(domain: domain, code: code, userInfo: [NSLocalizedDescriptionKey: text])
        }
        let pending = cache.beginManagedRead(at: 0)
        guard case .refused(let reason) = cache.recordAcquireFailure(failure("busy"), at: 1) else {
            return XCTFail("the other client's hold is not ours to restore")
        }
        XCTAssertTrue(reason.localizedDescription.contains("Another Nightr session"))
        XCTAssertNil(cache.unacknowledgedAcquire)
        XCTAssertFalse(cache.confirmIdleRead(since: pending, at: 2))
        for error in ["restoreFailed", "externalChange", "busy ", "unknown"] {
            guard case .verifyRestoration = cache.recordAcquireFailure(failure(error), at: 3) else {
                return XCTFail("unverified rejection: \(error)")
            }
        }
        for error in [failure("busy", code: 2), failure("busy", domain: "other")] {
            var other = HelperReadinessCache()
            other.recordAcquireFailure(error, at: 10)
            XCTAssertNotNil(other.unacknowledgedAcquire)
        }
    }

    func testSampledReadinessThrottlesSignedReadsAndDiscardsSupersededReplies() async {
        var enabled = true
        var cache = HelperReadinessCache()
        let initial = await ManagedHelperReadiness.check(enabled: { enabled }) {
            PowerReply(active: false, restorationBlocked: false).serviceStatus(registrationBuild: PowerServiceBuild.current)
        }
        XCTAssertTrue(cache.beginRead(at: 0, hasLease: false))
        XCTAssertFalse(cache.beginRead(at: 10, hasLease: false), "one read is already in flight")
        cache.finishRead(at: 0, observation: initial)
        XCTAssertTrue(cache.ready)
        XCTAssertFalse(cache.beginRead(at: 9, hasLease: false), "reuse the ordinary ten-second cache")

        XCTAssertTrue(cache.beginRead(at: 10, hasLease: false))
        let revoked = await ManagedHelperReadiness.check(enabled: { enabled }) {
            enabled = false
            return PowerReply(active: false, restorationBlocked: false).serviceStatus(registrationBuild: PowerServiceBuild.current)
        }
        cache.finishRead(at: 10, observation: revoked)
        XCTAssertFalse(cache.ready, "the reachable daemon lost registration during the read")

        XCTAssertTrue(cache.beginRead(at: 20, hasLease: false))
        cache.acquiredLease(at: 21)
        cache.finishRead(at: 20, observation: initial)
        XCTAssertFalse(cache.ready, "a superseded idle reply cannot make a held lease ready")
        XCTAssertFalse(cache.beginRead(at: 30, hasLease: false))
        XCTAssertTrue(cache.beginRead(at: 31, hasLease: false))
    }

    func testManagedReadinessSupersedesIdleReadsButNotNewerFailuresOrLeases() async {
        let missing = await ManagedHelperReadiness.check(enabled: { false }) {
            XCTFail("unregistered")
            return PowerReply(active: false, restorationBlocked: false)
        }
        for early in [true, false] {
            var cache = HelperReadinessCache()
            XCTAssertTrue(cache.beginRead(at: 0, hasLease: false))
            let pending = cache.beginManagedRead(at: 1)
            if early { cache.finishRead(at: 0, observation: missing) }
            XCTAssertFalse(cache.beginRead(at: 10, hasLease: false))
            XCTAssertTrue(cache.confirmIdleRead(since: pending, at: 11))
            if !early { cache.finishRead(at: 0, observation: missing) }
            XCTAssertFalse(cache.beginRead(at: 20, hasLease: false))
            cache.acquiredLease(at: 21)
            XCTAssertTrue(cache.ready)
            XCTAssertFalse(cache.beginRead(at: 40, hasLease: true))
        }

        for change in ["disabled", "failure", "lease", "unconfirmed"] {
            var cache = HelperReadinessCache()
            let pending = cache.beginManagedRead(at: 1)
            switch change {
            case "disabled": cache.observeRegistration(enabled: false)
            case "failure": cache.recordFailure(at: 2)
            case "lease": cache.acquiredLease(at: 2)
            default: cache.recordAcquireFailure(CancellationError(), at: 2)
            }
            XCTAssertFalse(cache.confirmIdleRead(since: pending, at: 3), change)
            XCTAssertFalse(cache.ready, change)
            if change == "unconfirmed" {
                let later = cache.beginManagedRead(at: 4)
                XCTAssertFalse(cache.confirmIdleRead(since: later, at: 5))
            }
        }
    }

    func testSampledReadinessRequiresCurrentRegistrationDuringAHeldLease() async {
        var cache = HelperReadinessCache()
        XCTAssertTrue(cache.beginRead(at: 0, hasLease: false))
        let confirmed = await ManagedHelperReadiness.check(enabled: { true }) {
            PowerReply(active: false, restorationBlocked: false).serviceStatus(registrationBuild: PowerServiceBuild.current)
        }
        cache.finishRead(at: 0, observation: confirmed)
        cache.acquiredLease(at: 1)
        XCTAssertFalse(cache.beginRead(at: 11, hasLease: true), "holding does not start a second status probe")
        cache.observeRegistration(enabled: true)
        XCTAssertTrue(cache.ready)

        cache.observeRegistration(enabled: false)
        XCTAssertFalse(cache.ready, "an old signed reply and a held lease cannot bypass current registration")
        cache.observeRegistration(enabled: true)
        XCTAssertFalse(cache.ready, "reenabling cannot revive the invalidated signed observation")
        XCTAssertFalse(cache.beginRead(at: 12, hasLease: true))

        XCTAssertTrue(cache.beginRead(at: 13, hasLease: false))
        cache.finishRead(at: 13, observation: confirmed)
        XCTAssertTrue(cache.ready, "a newly verified idle read can establish readiness after release")
    }

    func testAcquireDeadlineInvalidatesReadinessDespiteDelayedSuccessAndHealthySetup() async throws {
        let setup = await ManagedHelperReadiness.check(enabled: { true }) {
            PowerReply(active: false, restorationBlocked: false).serviceStatus(registrationBuild: PowerServiceBuild.current)
        }
        var cache = HelperReadinessCache()
        XCTAssertTrue(cache.beginRead(at: 0, hasLease: false))
        cache.finishRead(at: 0, observation: setup)
        XCTAssertTrue(cache.ready)
        XCTAssertTrue(cache.beginRead(at: 10, hasLease: false))

        let acquire = ScheduledPowerAcquire()
        var failure: Error?
        var deliveries = 0
        acquire.start { reply in
            deliveries += 1
            XCTAssertTrue(acquire.retired, "the old connection must retire before failure is visible")
            if case .failure(let error) = reply { failure = error }
        }
        acquire.reachDeadline()
        let timeout = try XCTUnwrap(failure) as NSError
        XCTAssertEqual(timeout.code, 2)
        cache.recordAcquireFailure(timeout, at: 15)
        acquire.deliver(.success(.init(active: true, restorationBlocked: false, lease: "delayed")))
        XCTAssertEqual(deliveries, 1)

        cache.finishRead(at: 10, observation: setup)
        cache.observeRegistration(enabled: false)
        cache.observeRegistration(enabled: true)
        XCTAssertTrue(setup.ready, "the desktop may get a healthy independent signed response")
        XCTAssertFalse(cache.beginRead(at: 100, hasLease: false))
        XCTAssertFalse(cache.ready)
        XCTAssertNotNil(cache.unacknowledgedAcquire)

        var retryable = HelperReadinessCache()
        let rejection = NSError(domain: timeout.domain, code: 1, userInfo: [NSLocalizedDescriptionKey: "busy"])
        retryable.recordAcquireFailure(rejection, at: 15)
        XCTAssertNil(retryable.unacknowledgedAcquire, "an ordered helper rejection can be restored")
        XCTAssertTrue(retryable.beginRead(at: 25, hasLease: false))
        retryable.finishRead(at: 25, observation: setup)
        XCTAssertTrue(retryable.ready)
    }

    func testSSIDValidationPreservesSpacesAndCanonicalSpellings() {
        XCTAssertTrue(validSSID("   "))
        XCTAssertTrue(validSSID(" Network "))
        XCTAssertFalse(validSSID(""))
        XCTAssertFalse(validSSID("bad\nname"))
        XCTAssertFalse(validSSID(String(repeating: "é", count: 17)))
        XCTAssertFalse(sameSSID("é", "e\u{301}"))
        XCTAssertFalse(sameSSID("Network", "network"))
    }
    func testCompleteFreshScanIsRequiredForNotSeen() {
        let now = Date()
        for state in [DiscoveryState.failed, .permission, .denied, .disabled, .off, .unavailable] {
            XCTAssertEqual(NetworkObservation(state: state, observedAt: now).availability(of: "test", now: now), "Availability unknown")
        }
        let observed = NetworkObservation(state: .complete, observedAt: now)
        XCTAssertEqual(observed.availability(of: "test", now: now), "Not seen")
        XCTAssertEqual(observed.availability(of: "test", now: now.addingTimeInterval(31)), "Availability unknown")
    }
    func testNetworksDeduplicateExactBytesAndSortCurrentThenSignal() {
        let input = [NetworkRecord(ssid: "a", signal: -10), NetworkRecord(ssid: "a", signal: -20),
                     NetworkRecord(ssid: "A", signal: -30), NetworkRecord(ssid: " a", signal: -40),
                     NetworkRecord(ssid: "current", signal: -90, current: true),
                     NetworkRecord(ssid: "é", signal: -50), NetworkRecord(ssid: "e\u{301}", signal: -60)]
        let sorted = NetworkObservation.ordered(input)
        XCTAssertEqual(sorted.count, 6)
        XCTAssertEqual(sorted.first?.ssid, "current")
        XCTAssertEqual(sorted[1].signal, -10)
        XCTAssertEqual(Set(sorted.map(\.id)).count, 6)
    }
    func testCredentialFailureDoesNotCommitConfiguration() throws {
        let store = MemoryCredentials(); store.failWrite = true
        var saved = false
        XCTAssertThrowsError(try CredentialTransaction(store: store).commit(edit: .password(ssid: " test ", data: Data("secret".utf8))) { saved = true })
        XCTAssertFalse(saved)
        XCTAssertTrue(store.entries.isEmpty)
    }
    func testConfigurationFailureRollsCredentialBack() throws {
        let store = MemoryCredentials(); store.entries[ssidIdentity("test")] = Data("old".utf8)
        XCTAssertThrowsError(try CredentialTransaction(store: store).commit(edit: .password(ssid: "test", data: Data("new".utf8))) { throw TestFailure.failure })
        XCTAssertEqual(store.entries[ssidIdentity("test")], Data("old".utf8))
        XCTAssertThrowsError(try CredentialTransaction(store: store).commit(edit: .explicitOpen(ssid: "test")) { throw TestFailure.failure })
        XCTAssertEqual(store.entries[ssidIdentity("test")], Data("old".utf8))
    }
    func testUnchangedSelectionNeverMutatesCredentials() throws {
        let store = MemoryCredentials(); store.failWrite = true
        var saved = false
        try CredentialTransaction(store: store).commit(edit: .unchanged) { saved = true }
        XCTAssertTrue(saved)
        XCTAssertTrue(store.entries.isEmpty)
    }
    func testActivityRequiresWorkRatherThanProcessOrCPU() {
        let now = Date(); var detector = AgentActivity()
        let process = "100 1 /usr/local/bin/codex\n200 1 /bin/zsh"
        XCTAssertFalse(detector.observe(processes: process, assertions: "", network: "codex.100,0,0\ntcp4 socket,100,100", now: now))
        XCTAssertFalse(detector.observe(processes: process, assertions: "", network: "codex.100,0,0\ntcp4 socket,200,200", now: now.addingTimeInterval(5)))
        XCTAssertTrue(detector.observe(processes: process, assertions: "", network: "codex.100,0,0\ntcp4 socket,50000,50000", now: now.addingTimeInterval(10)))
        XCTAssertFalse(AgentActivity.isAgent("/Applications/Other.app/Contents/MacOS/codex"))
        XCTAssertTrue(AgentActivity.isAgent("/Applications/ChatGPT.app/Contents/MacOS/codex"))
    }
    func testAllCodingAgentLaunchersRequireTrafficAfterBaseline() throws {
        let commands = [
            "claude", "codex", "cursor-agent", "opencode", "aider", "ori",
            "t-opencode", "t-aider", "t-ori", "opencode-darwin-arm64",
            "opencode-darwin-x64", "opencode-darwin-x64-baseline"
        ]
        let now = Date()
        for command in commands {
            let processes = "100 1 /usr/local/bin/\(command)"
            let filters = try XCTUnwrap(AgentActivity.networkSampleArguments(processes: processes))
            XCTAssertTrue(filters.contains("100"), command)
            var detector = AgentActivity()
            func observe(_ bytes: Int, after seconds: TimeInterval) -> AgentObservation {
                detector.observeState(processes: processes, assertions: "",
                    network: "\(command).100,,,\ntcp4 socket,\(bytes),0,",
                    now: now.addingTimeInterval(seconds))
            }
            XCTAssertEqual(observe(100, after: 0), .checking, command)
            XCTAssertEqual(observe(4_196, after: 30), .idle, command)
            XCTAssertEqual(observe(69_732, after: 60), .active, command)
            XCTAssertEqual(observe(69_732, after: 90), .idle, command)
        }
        for command in ["aider-helper", "opencode-server", "t-ori-helper", "python3", "node",
                        "/Applications/Other.app/Contents/MacOS/ori"] {
            XCTAssertFalse(AgentActivity.isAgent(command), command)
        }
    }
    func testInterpreterEntryPointsSelectOnlyAgentPIDs() throws {
        let processes = """
        10 1 /usr/bin/python3.12
        11 1 Python
        12 1 node
        13 1 python3
        14 1 node
        15 1 /Applications/Other.app/Contents/MacOS/Python
        16 1 /usr/bin/curl
        """
        let arguments = """
        10 /usr/bin/python3.12 /bin/aider --model sample
        11 Python -m aider
        12 node /bin/opencode
        13 python3 report.py aider
        14 node server.js opencode
        15 Python -m aider
        16 python3 -m aider
        """
        XCTAssertEqual(AgentActivity.interpreterPIDs(processes: processes), [10, 11, 12, 13, 14])
        let resolved = AgentActivity.resolveInterpreters(processes: processes, arguments: arguments)
        let filters = try XCTUnwrap(AgentActivity.networkSampleArguments(processes: resolved))
        XCTAssertEqual(filters, ["-x", "-n", "-s", "1", "-L", "1", "-p", "10", "-p", "11", "-p", "12", "-J", "bytes_in,bytes_out"])
        var detector = AgentActivity()
        let now = Date()
        XCTAssertFalse(detector.observe(processes: resolved, assertions: "", network: "", now: now))
        XCTAssertFalse(detector.observe(processes: resolved, assertions: "", network: "python3.13,,,\ntcp4 socket,65536,0,", now: now.addingTimeInterval(30)))
        XCTAssertTrue(detector.observe(processes: resolved, assertions: "", network: "Python.11,,,\ntcp4 socket,65536,0,", now: now.addingTimeInterval(60)))
    }
    func testAgentCatalogRefreshesBetweenProbes() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("agents.tsv").path
        let processes = "10 1 /bin/sample-cli\n11 1 t-sample\n12 1 sample-cli-helper\n13 1 /Applications/Other.app/Contents/MacOS/sample-cli"
        let before = AgentCatalog.load(path: path)
        XCTAssertTrue(before.contains("aider"))
        XCTAssertNil(AgentActivity.networkSampleArguments(processes: processes, catalog: before))
        let entries = "t-agents-v1\nsample-cli\tsample\nt-sample\tsample\n"
        try Data(entries.utf8).write(to: URL(fileURLWithPath: path))
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
        let catalog = AgentCatalog.load(path: path)
        let filters = try XCTUnwrap(AgentActivity.networkSampleArguments(processes: processes, catalog: catalog))
        XCTAssertEqual(filters, ["-x", "-n", "-s", "1", "-L", "1", "-p", "10", "-p", "11", "-J", "bytes_in,bytes_out"])
        try FileManager.default.removeItem(atPath: path)
        var detector = AgentActivity()
        let now = Date()
        XCTAssertEqual(detector.observeState(processes: processes, assertions: "", network: "", now: now, catalog: catalog), .checking)
        let network = "sample-cli.10,,,\ntcp4 socket,65536,0,"
        XCTAssertEqual(detector.observeState(processes: processes, assertions: "", network: network, now: now.addingTimeInterval(30), catalog: catalog), .active)
        XCTAssertEqual(detector.observeState(processes: processes, assertions: "", network: network, now: now.addingTimeInterval(60), catalog: .load(path: path)), .idle)
    }
    func testInvalidAgentCatalogUsesBundledAgents() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("agents.tsv")
        let valid = "t-agents-v1\ncustom\tcustom\n"
        for content in ["t-agents-v2\ncustom\tcustom\n", valid + "../other\tother\n",
                        valid + "custom\tother\n", String(valid.dropLast()), valid + String(repeating: "x", count: 16_384)] {
            try Data(content.utf8).write(to: file)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            let catalog = AgentCatalog.load(path: file.path)
            XCTAssertTrue(catalog.contains("aider"))
            XCTAssertFalse(catalog.contains("custom"))
        }
        try Data(valid.utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
        XCTAssertFalse(AgentCatalog.load(path: file.path).contains("custom"))
    }
    func testClaudeChildAndDesktopAssertionsCount() {
        var detector = AgentActivity()
        XCTAssertTrue(detector.observe(processes: "10 1 /bin/claude\n20 10 /usr/bin/caffeinate", assertions: "", network: "", now: Date()))
        XCTAssertTrue(detector.observe(processes: "", assertions: "pid 12(Claude): [0x0] 00:01:01 PreventUserIdleSystemSleep named: Electron", network: "", now: Date()))
        XCTAssertFalse(detector.observe(processes: "", assertions: "pid 12(ChatGPT): [0x0] PreventUserIdleDisplaySleep named: Capturing", network: "", now: Date()))
    }
    func testActivitySamplingAboveNettopFilterLimitIncludesEveryAgent() throws {
        let twenty = (100..<120).map { "\($0) 1 /usr/local/bin/codex" }.joined(separator: "\n")
        let processes = twenty + "\n120 1 /usr/local/bin/codex\n200 1 /usr/bin/curl"
        XCTAssertNil(AgentActivity.networkSampleArguments(processes: "200 1 /usr/bin/curl"))
        let filtered = try XCTUnwrap(AgentActivity.networkSampleArguments(processes: twenty))
        XCTAssertEqual(filtered.filter { $0 == "-p" }.count, 20)
        let unfiltered = try XCTUnwrap(AgentActivity.networkSampleArguments(processes: processes))
        XCTAssertEqual(unfiltered, ["-x", "-n", "-s", "1", "-L", "1", "-J", "bytes_in,bytes_out"])

        func sample(agent: Int, unrelated: Int) -> String {
            "codex.120,,,\ntcp4 agent,\(agent),0,\ncurl.200,,,\ntcp4 unrelated,\(unrelated),0,"
        }
        var detector = AgentActivity()
        let now = Date()
        XCTAssertFalse(detector.observe(processes: processes, assertions: "", network: sample(agent: 100, unrelated: 100), now: now))
        XCTAssertFalse(detector.observe(processes: processes, assertions: "", network: sample(agent: 100, unrelated: 60_000), now: now.addingTimeInterval(5)))
        XCTAssertTrue(detector.observe(processes: processes, assertions: "", network: sample(agent: 60_000, unrelated: 60_000), now: now.addingTimeInterval(10)))
    }
    func testMetadataFailureRollsBackAndRetainsExactSecurityClassifications() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = NetworkSecurityStore(url: directory.appendingPathComponent("security.json"))
        try store.replacing(ssid: "é", security: .password) {}
        try store.replacing(ssid: "e\u{301}", security: .open) {}
        XCTAssertEqual(try store.load().count, 2)
        XCTAssertEqual(try store.security(ssid: "é"), .password)
        XCTAssertEqual(try store.security(ssid: "e\u{301}"), .open)
        XCTAssertThrowsError(try store.replacing(ssid: "é", security: .open) { throw TestFailure.failure })
        XCTAssertEqual(try store.security(ssid: "é"), .password)
    }
    func testOwnedProcessTimeoutAndCancellationAreBounded() throws {
        let started = Date()
        XCTAssertThrowsError(try BoundedProcess().run(executable: URL(fileURLWithPath: "/bin/sleep"), arguments: ["5"], timeout: 0.1))
        XCTAssertLessThan(Date().timeIntervalSince(started), 2)
        let process = BoundedProcess()
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.1) { process.cancel() }
        let cancelled = Date()
        XCTAssertThrowsError(try process.run(executable: URL(fileURLWithPath: "/bin/sleep"), arguments: ["5"], timeout: 5))
        XCTAssertLessThan(Date().timeIntervalSince(cancelled), 2)
    }

    func testHotspotNotificationWaitEndsOnCancellationOrMissingReply() async {
        let (callbacks, capture) = AsyncStream<@Sendable (Bool) -> Void>.makeStream()
        let started = expectation(description: "Notification settings requested")
        let finished = expectation(description: "Cancelled lookup finished before the reply")
        let lookup = Task {
            let result = await HotspotNotificationReply.wait(timeout: .seconds(15)) { reply in
                capture.yield(reply)
                capture.finish()
                started.fulfill()
            }
            finished.fulfill()
            return result
        }
        defer { lookup.cancel(); capture.finish() }
        await fulfillment(of: [started], timeout: 2)
        lookup.cancel()
        await fulfillment(of: [finished], timeout: 2)
        for await lateReply in callbacks { lateReply(true) }
        let cancelled = await lookup.value
        XCTAssertFalse(cancelled)

        let missing = await HotspotNotificationReply.wait(timeout: .milliseconds(10)) { _ in }
        XCTAssertFalse(missing)
        let allowed = await HotspotNotificationReply.wait { reply in reply(true) }
        XCTAssertTrue(allowed)
    }

    func testCancelledJoinReapsAWorkerThatIgnoresTermination() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let executable = directory.appendingPathComponent("synthetic-worker")
        try """
        #!/bin/sh
        [ "$1" = join ] || exit 1
        trap '' TERM
        echo "$$" > "$0.pid"
        exec /bin/sleep 10

        """.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let worker = NetworkWorkerClient(executable: executable)
        let process = BoundedProcess()
        let job = Task.detached { try worker.join(ssid: "Synthetic", timeout: 5, process: process) }
        defer { process.cancel() }
        let pidFile = executable.appendingPathExtension("pid")
        for _ in 0..<200 {
            if let pid = try? String(contentsOf: pidFile, encoding: .utf8), !pid.isEmpty { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let pid = try XCTUnwrap(Int32(try String(contentsOf: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
        XCTAssertEqual(kill(pid, 0), 0)
        process.cancel()
        do {
            _ = try await job.value
            XCTFail("a cancelled worker must not complete the join")
        } catch NativeOperationError.cancelled {}
        let probe = kill(pid, 0)
        let code = errno
        XCTAssertEqual(probe, -1)
        XCTAssertEqual(code, ESRCH, "worker still exists after the join returned")
    }

    func testCredentialAccessPolicyTrustsOnlyThreeFixedSignedPrograms() throws {
        var inspected: [URL] = []
        let paths = try CredentialAccessPolicy.trustedPrograms(teamID: "ABCDE12345") { path in
            inspected.append(path)
            let identity = path == CredentialAccessPolicy.application ? "ai.nightr.app" : (path == CredentialAccessPolicy.worker ? "ai.nightr.networkworker" : "ai.nightr.controller")
            return .init(identifier: identity, teamID: "ABCDE12345", validDeveloperID: true)
        }
        XCTAssertEqual(paths, [CredentialAccessPolicy.application, CredentialAccessPolicy.worker, CredentialAccessPolicy.controller])
        XCTAssertEqual(inspected, paths)
        XCTAssertFalse(paths.contains(URL(fileURLWithPath: "/usr/bin/security")))
        XCTAssertThrowsError(try CredentialAccessPolicy.trustedPrograms(teamID: "untrusted") { _ in XCTFail("Invalid team must fail before inspection"); throw TestFailure.failure })
        for invalid in [CredentialProgramSignature(identifier: "ai.nightr.app", teamID: "ZZZZZ99999", validDeveloperID: true),
                        .init(identifier: "other.app", teamID: "ABCDE12345", validDeveloperID: true),
                        .init(identifier: "ai.nightr.app", teamID: "ABCDE12345", validDeveloperID: false)] {
            XCTAssertThrowsError(try CredentialAccessPolicy.trustedPrograms(teamID: "ABCDE12345") { _ in invalid })
        }
    }
    func testAccessPolicyFailurePreventsCredentialCreationAndConfigCommit() {
        var created = false, configSaved = false
        final class AccessFailureStore: CredentialStore {
            var create: () -> Void
            init(create: @escaping () -> Void) { self.create = create }
            func read(ssid: String) throws -> Data? { nil }
            func write(ssid: String, password: Data) throws {
                try CredentialWritePolicy.write(updateExisting: { false }, createAccess: { () throws -> Int in throw CredentialAccessFailure.invalidTrustedApplication }) { _ in self.create() }
            }
            func remove(ssid: String) throws {}
            func savedSSIDs() throws -> [String] { [] }
        }
        let store = AccessFailureStore { created = true }
        XCTAssertThrowsError(try CredentialTransaction(store: store).commit(edit: .password(ssid: "exact ", data: Data("synthetic".utf8))) { configSaved = true })
        XCTAssertFalse(created); XCTAssertFalse(configSaved)
    }
    func testExistingPasswordWriteDoesNotSilentlyExpandLegacyACL() throws {
        var updated = false, shared = false
        try CredentialWritePolicy.write(updateExisting: { updated = true; return true }, createAccess: { shared = true; return 1 }) { _ in XCTFail("Existing item must not be recreated") }
        XCTAssertTrue(updated); XCTAssertFalse(shared)
        var repaired = false
        try CredentialWritePolicy.repair(createAccess: { shared = true; return 1 }) { _ in repaired = true }
        XCTAssertTrue(shared); XCTAssertTrue(repaired)
    }
    func testSavedWiFiPasswordFallbackRequiresAbsentNightrCredential() throws {
        var lookedUp = false
        let first = try SavedCredentialPolicy.password(primary: { Data("nightr".utf8) }, savedWiFi: { lookedUp = true; return Data("system".utf8) })
        XCTAssertEqual(first, Data("nightr".utf8)); XCTAssertFalse(lookedUp)
        let fallback = try SavedCredentialPolicy.password(primary: { nil }, savedWiFi: { lookedUp = true; return Data("system".utf8) })
        XCTAssertEqual(fallback, Data("system".utf8)); XCTAssertTrue(lookedUp)
        lookedUp = false
        XCTAssertThrowsError(try SavedCredentialPolicy.password(primary: { throw TestFailure.failure }, savedWiFi: { lookedUp = true; return nil }))
        XCTAssertFalse(lookedUp)
    }

}

#if os(macOS)
final class DisplayRestorationTests: XCTestCase {
    func testDockedLidReportsClosedWithoutApplyingClosedLidActions() throws {
        let docked = LidObservation(closed: true, causesSleep: false)
        XCTAssertTrue(docked.closed)
        XCTAssertFalse(docked.appliesClosedLidPolicy)
        XCTAssertFalse(LidObservation(closed: false, causesSleep: true).appliesClosedLidPolicy)
        XCTAssertTrue(LidObservation(closed: true, causesSleep: true).appliesClosedLidPolicy)

        let display = SyntheticDisplayBrightness()
        let owner = DisplayActions(directory: try makeRuntimeDirectory(), brightness: display)
        var settings = Settings()
        settings.lock = true
        settings.dim = true
        var assertions: [Bool] = []
        // This fixture has no lock service. Entering the lock path would throw.
        try owner.applyPolicy(
            settings: settings, lidClosed: docked.appliesClosedLidPolicy, authorization: ProtectionAuthorization(),
            setDisplayAssertion: { assertions.append($0) },
            sleepDisplay: { XCTFail("A docked Mac must not put the external display to sleep") }
        )
        XCTAssertEqual(assertions, [true])
        XCTAssertTrue(display.writes.isEmpty)
    }

    func testDockingDimmedPanelKeepsBrightnessRecord() throws {
        let directory = try makeRuntimeDirectory()
        let display = SyntheticDisplayBrightness()
        let original = try display.read()
        let owner = DisplayActions(directory: directory, brightness: display)
        let authorization = ProtectionAuthorization()
        var dim = Settings()
        dim.dim = true
        dim.lock = false
        var assertions: [Bool] = []

        try owner.applyPolicy(
            settings: dim, lidClosed: true, authorization: authorization,
            setDisplayAssertion: { assertions.append($0) }, sleepDisplay: { XCTFail("Dim requested display sleep") }
        )
        display.displayID = nil
        XCTAssertNoThrow(try owner.applyPolicy(
            settings: dim, lidClosed: false, authorization: authorization,
            setDisplayAssertion: { assertions.append($0) }, sleepDisplay: { XCTFail("Docking requested display sleep") }
        ))
        XCTAssertEqual(assertions, [true], "the existing display assertion should stay in place")
        XCTAssertEqual(display.writes, [0])
        XCTAssertEqual(try DisplayRestorationStore.load(directory: directory), original)
    }

    func testDockedDimRestoresOnUnchangedLidAndPreservesManualBrightness() throws {
        for userBrightness in [nil, 0.25] as [Float?] {
            let fixture = try DockedDimFixture(directory: makeRuntimeDirectory())
            try fixture.apply(onlyIfDeferred: true)
            try fixture.apply(onlyIfDeferred: true)
            XCTAssertEqual(fixture.effects, [.assertion(true, fixture.original.brightness)])
            XCTAssertEqual(fixture.display.writes, [0])
            XCTAssertEqual(try DisplayRestorationStore.load(directory: fixture.directory), fixture.original)

            fixture.display.displayID = fixture.original.displayID
            if let userBrightness { fixture.display.level = userBrightness }
            try fixture.apply(onlyIfDeferred: true)
            let expectedLevel = userBrightness ?? fixture.original.brightness
            XCTAssertEqual(fixture.display.level, expectedLevel)
            XCTAssertEqual(fixture.display.writes, userBrightness == nil ? [0, expectedLevel] : [0])
            XCTAssertNil(try DisplayRestorationStore.load(directory: fixture.directory))

            fixture.display.beforeRead = { XCTFail("a settled policy read brightness again") }
            try fixture.apply(onlyIfDeferred: true)
            XCTAssertEqual(fixture.effects, [.assertion(true, fixture.original.brightness), .assertion(true, expectedLevel)])
        }
    }

    func testDeferredClosedLidOffWaitsForRestorationAndSleepsOnce() throws {
        let fixture = try DockedDimFixture(directory: makeRuntimeDirectory())
        var off = Settings()
        off.lock = true
        // The synthetic owner cannot lock the Mac. Reaching lock would fail.
        try fixture.apply(settings: off, lidClosed: true)
        try fixture.apply(settings: off, lidClosed: true, onlyIfDeferred: true)
        XCTAssertEqual(fixture.effects, [.assertion(true, fixture.original.brightness)])

        off.lock = false
        try fixture.apply(settings: off, lidClosed: true)
        fixture.display.displayID = fixture.original.displayID
        try fixture.apply(settings: off, lidClosed: true, onlyIfDeferred: true)
        try fixture.apply(settings: off, lidClosed: true, onlyIfDeferred: true)
        XCTAssertEqual(fixture.effects, [
            .assertion(true, fixture.original.brightness),
            .assertion(false, fixture.original.brightness),
            .sleep(fixture.original.brightness)
        ])
        XCTAssertNil(try DisplayRestorationStore.load(directory: fixture.directory))
    }

    func testDeferredDimResumesClosedLidPolicyWithoutASecondDimWrite() throws {
        for userBrightness in [nil, 0.25] as [Float?] {
            let fixture = try DockedDimFixture(directory: makeRuntimeDirectory())
            try fixture.apply(lidClosed: true)
            fixture.display.displayID = fixture.original.displayID
            if let userBrightness { fixture.display.level = userBrightness }
            try fixture.apply(lidClosed: true, onlyIfDeferred: true)
            XCTAssertEqual(fixture.display.level, userBrightness ?? 0)
            XCTAssertEqual(fixture.display.writes, [0])
            XCTAssertEqual(try DisplayRestorationStore.load(directory: fixture.directory),
                           userBrightness == nil ? fixture.original : nil)

            try fixture.apply()
            XCTAssertEqual(fixture.display.level, userBrightness ?? fixture.original.brightness)
            XCTAssertNil(try DisplayRestorationStore.load(directory: fixture.directory))
        }
    }

    func testHeldDimRefreshCanWaitForThePanelBeforeALogicalLidChange() throws {
        let fixture = try DockedDimFixture(directory: makeRuntimeDirectory(), dock: false)
        fixture.display.displayID = nil
        try fixture.apply(lidClosed: true)
        try fixture.apply(lidClosed: true, onlyIfDeferred: true)
        XCTAssertEqual(fixture.effects, [.assertion(true, fixture.original.brightness)])
        XCTAssertEqual(try DisplayRestorationStore.load(directory: fixture.directory), fixture.original)

        fixture.display.displayID = fixture.original.displayID
        try fixture.apply()
        XCTAssertEqual(fixture.display.writes, [0, fixture.original.brightness])
        XCTAssertNil(try DisplayRestorationStore.load(directory: fixture.directory))
    }

    func testDeferredDimTreatsBadReadsAndWrongIdentityAsRestorationFailures() throws {
        let badObservations: [(SyntheticDisplayBrightness) -> Void] = [
            { $0.beforeRead = { throw TestFailure.failure } },
            { $0.level = .nan },
            { $0.displayID = UUID() }
        ]
        for change in badObservations {
            let fixture = try DockedDimFixture(directory: makeRuntimeDirectory())
            fixture.display.displayID = fixture.original.displayID
            change(fixture.display)
            XCTAssertThrowsError(try fixture.apply(onlyIfDeferred: true)) { error in
                guard let failure = error as? ProtectionFailure, case .localRestoration = failure else {
                    return XCTFail("Unexpected error: \(error)")
                }
            }
            XCTAssertFalse(fixture.owner.restore())
            XCTAssertEqual(fixture.effects, [.assertion(true, fixture.original.brightness)])
            XCTAssertEqual(fixture.display.writes, [0])
            XCTAssertEqual(try DisplayRestorationStore.load(directory: fixture.directory), fixture.original)
        }
    }

    func testDeferredDimTreatsOfflineWriteAndReadbackAsRestorationFailures() throws {
        for disappearsAfterWrite in [false, true] {
            let fixture = try DockedDimFixture(directory: makeRuntimeDirectory())
            let display = fixture.display
            let original = fixture.original
            display.displayID = original.displayID
            display.beforeWrite = { [weak display] _ in
                guard disappearsAfterWrite else { throw DisplayBrightnessError.panelOffline }
                display?.displayID = nil
            }
            XCTAssertThrowsError(try fixture.apply(onlyIfDeferred: true)) { error in
                guard let failure = error as? ProtectionFailure, case .localRestoration = failure else {
                    return XCTFail("Unexpected error: \(error)")
                }
            }
            XCTAssertEqual(fixture.effects, [.assertion(true, original.brightness)])
            XCTAssertEqual(display.writes, [0, original.brightness])
            XCTAssertEqual(try DisplayRestorationStore.load(directory: fixture.directory), original)

            display.beforeWrite = nil
            display.displayID = original.displayID
            let replacement = DisplayActions(directory: fixture.directory, brightness: display)
            XCTAssertTrue(replacement.restore())
            let writeAttempts = [0, original.brightness]
            XCTAssertEqual(display.writes, disappearsAfterWrite ? writeAttempts : writeAttempts + [original.brightness])
            XCTAssertEqual(display.level, original.brightness)
            XCTAssertNil(try DisplayRestorationStore.load(directory: fixture.directory))
        }
    }

    func testDeferredDimKeepsRecordWhenJournalCleanupCannotBeConfirmed() throws {
        let fixture = try DockedDimFixture(directory: makeRuntimeDirectory())
        let journal = fixture.directory.appendingPathComponent("display.json")
        let record = try Data(contentsOf: journal)
        fixture.display.displayID = fixture.original.displayID
        fixture.display.beforeWrite = { _ in
            try FileManager.default.setAttributes([.posixPermissions: 0o400], ofItemAtPath: journal.path)
        }
        XCTAssertThrowsError(try fixture.apply(onlyIfDeferred: true)) { error in
            guard let failure = error as? ProtectionFailure, case .localRestoration = failure else {
                return XCTFail("Unexpected error: \(error)")
            }
        }
        XCTAssertEqual(fixture.effects, [.assertion(true, fixture.original.brightness)])
        XCTAssertEqual(fixture.display.level, fixture.original.brightness)
        XCTAssertEqual(try Data(contentsOf: journal), record)

        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: journal.path)
        fixture.display.beforeWrite = nil
        XCTAssertTrue(fixture.owner.restore())
        XCTAssertEqual(fixture.display.writes, [0, fixture.original.brightness])
        XCTAssertNil(try DisplayRestorationStore.load(directory: fixture.directory))
    }

    func testDeferredDimHonorsRevokedAuthorizationAndRequiresStrictStopAndStartup() throws {
        for panelReturned in [false, true] {
            let fixture = try DockedDimFixture(directory: makeRuntimeDirectory())
            let original = fixture.original
            if panelReturned { fixture.display.displayID = original.displayID }
            fixture.display.beforeRead = { [authorization = fixture.authorization] in authorization.revoke() }
            XCTAssertThrowsError(try fixture.apply(onlyIfDeferred: true)) { error in
                XCTAssertTrue(error is CancellationError)
            }
            XCTAssertEqual(fixture.effects, [.assertion(true, original.brightness)])
            XCTAssertEqual(fixture.display.writes, [0])
            XCTAssertEqual(try DisplayRestorationStore.load(directory: fixture.directory), original)

            fixture.display.beforeRead = nil
            fixture.display.displayID = nil
            // Stop and previous-owner confirmation share this strict restore.
            XCTAssertFalse(fixture.owner.restore())
            let replacement = DisplayActions(directory: fixture.directory, brightness: fixture.display)
            XCTAssertFalse(replacement.restore())
            XCTAssertThrowsError(try replacement.applyPolicy(
                settings: Settings(), lidClosed: false, authorization: ProtectionAuthorization(),
                setDisplayAssertion: { _ in XCTFail("startup left previous brightness unresolved") },
                sleepDisplay: { XCTFail("startup requested sleep with outstanding restoration") }
            )) { error in
                guard let failure = error as? ProtectionFailure, case .localRestoration = failure else {
                    return XCTFail("Unexpected error: \(error)")
                }
            }
            XCTAssertEqual(try DisplayRestorationStore.load(directory: fixture.directory), original)

            fixture.display.displayID = original.displayID
            try fixture.apply(onlyIfDeferred: true)
            XCTAssertEqual(fixture.display.writes, [0], "the retired policy cannot retry after Stop")
            XCTAssertTrue(replacement.restore())
            XCTAssertEqual(fixture.display.writes, [0, original.brightness])
            XCTAssertNil(try DisplayRestorationStore.load(directory: fixture.directory))
        }
    }

    func testDisplayRestorationSurvivesFailedWriteAndReplacement() throws {
        let directory = try makeRuntimeDirectory()
        let display = SyntheticDisplayBrightness()
        let original = display.level
        let displayID = try XCTUnwrap(display.displayID)
        var owner: DisplayActions? = DisplayActions(directory: directory, brightness: display)
        display.beforeWrite = { _ in
            let saved = try XCTUnwrap(try DisplayRestorationStore.load(directory: directory))
            XCTAssertEqual(saved.displayID, displayID)
            XCTAssertEqual(saved.brightness, original)
        }
        try XCTUnwrap(owner).dim()
        try XCTUnwrap(owner).dim()
        XCTAssertEqual(display.writes, [0])

        display.beforeWrite = { _ in throw TestFailure.failure }
        XCTAssertFalse(try XCTUnwrap(owner).restore())
        XCTAssertEqual(try DisplayRestorationStore.load(directory: directory)?.brightness, original)

        display.beforeWrite = nil
        owner = nil
        XCTAssertEqual(display.writes, [0, original])
        XCTAssertEqual(display.level, 0)

        let replacement = DisplayActions(directory: directory, brightness: display)
        XCTAssertTrue(replacement.restore())
        XCTAssertEqual(display.level, original)
        XCTAssertEqual(display.writes, [0, original, original])
        XCTAssertNil(try DisplayRestorationStore.load(directory: directory))
    }

    func testDisplayRestorationRequiresSuccessfulReadback() throws {
        let directory = try makeRuntimeDirectory()
        let display = SyntheticDisplayBrightness()
        let original = display.level
        let owner = DisplayActions(directory: directory, brightness: display)
        try owner.dim()

        display.applyWrites = false
        XCTAssertFalse(owner.restore())
        XCTAssertEqual(display.level, 0)
        XCTAssertEqual(try DisplayRestorationStore.load(directory: directory)?.brightness, original)

        display.applyWrites = true
        XCTAssertTrue(owner.restore())
        XCTAssertEqual(display.level, original)
        XCTAssertNil(try DisplayRestorationStore.load(directory: directory))
    }

    func testDisplayRestorationRejectsIncorrectReadbackAfterWrite() throws {
        let saved: Float = 0.625
        let cases: [(label: String, saved: Float, readback: Float, changedPanel: Bool)] = [
            ("unchanged zero", Float.ulpOfOne / 2, 0, false),
            ("outside rounding", saved, saved - 2 * Float.ulpOfOne, false),
            ("invalid data", saved, .nan, false),
            ("different panel", saved, saved.nextDown, true),
        ]
        for test in cases {
            let directory = try makeRuntimeDirectory()
            let display = SyntheticDisplayBrightness()
            display.level = test.saved
            let original = try display.read()
            let owner = DisplayActions(directory: directory, brightness: display)
            try owner.dim()
            display.applyWrites = false
            display.beforeWrite = { [weak display] _ in
                display?.level = test.readback
                if test.changedPanel { display?.displayID = UUID() }
            }

            XCTAssertFalse(owner.restore(), test.label)
            XCTAssertThrowsError(try owner.requireRestored(), test.label)
            XCTAssertEqual(display.writes, [0, test.saved], test.label)
            XCTAssertEqual(try DisplayRestorationStore.load(directory: directory), original, test.label)
        }
    }

    func testDisplayRestorationPreservesManualBrightness() throws {
        let directory = try makeRuntimeDirectory()
        let display = SyntheticDisplayBrightness()
        let owner = DisplayActions(directory: directory, brightness: display)
        try owner.dim()

        display.level = 0.125
        XCTAssertThrowsError(try owner.dim())
        let replacement = DisplayActions(directory: directory, brightness: display)
        XCTAssertTrue(replacement.restore())
        XCTAssertEqual(display.level, 0.125)
        XCTAssertEqual(display.writes, [0])
        XCTAssertNil(try DisplayRestorationStore.load(directory: directory))
    }

    func testDisplayRestorationRequiresMatchingBuiltInIdentity() throws {
        let directory = try makeRuntimeDirectory()
        let display = SyntheticDisplayBrightness()
        let displayID = try XCTUnwrap(display.displayID)
        try DisplayActions(directory: directory, brightness: display).dim()

        let replacement = DisplayActions(directory: directory, brightness: display)
        display.displayID = nil
        XCTAssertFalse(replacement.restore())
        display.displayID = UUID()
        XCTAssertFalse(replacement.restore())
        XCTAssertThrowsError(try replacement.dim())
        XCTAssertEqual(display.writes, [0])
        XCTAssertEqual(try DisplayRestorationStore.load(directory: directory)?.displayID, displayID)

        display.displayID = displayID
        XCTAssertTrue(replacement.restore())
        XCTAssertNil(try DisplayRestorationStore.load(directory: directory))
    }

    func testDisplayRestorationReplayLeavesNewerRecordIntact() throws {
        let directory = try makeRuntimeDirectory()
        let display = SyntheticDisplayBrightness()
        let original = display.level
        var priorOwner: DisplayActions? = DisplayActions(directory: directory, brightness: display)
        try XCTUnwrap(priorOwner).dim()

        // Simulate a crash after the hardware restore and before journal cleanup.
        display.level = original
        let replacement = DisplayActions(directory: directory, brightness: display)
        XCTAssertTrue(replacement.restore())
        XCTAssertTrue(replacement.restore())
        XCTAssertEqual(display.writes, [0])
        XCTAssertNil(try DisplayRestorationStore.load(directory: directory))

        let newerLevel: Float = 0.375
        display.level = newerLevel
        try replacement.dim()
        priorOwner = nil
        XCTAssertEqual(display.level, 0)
        XCTAssertEqual(display.writes, [0, 0])
        XCTAssertEqual(try DisplayRestorationStore.load(directory: directory)?.brightness, newerLevel)
        XCTAssertTrue(replacement.restore())
        XCTAssertEqual(display.level, newerLevel)
    }

    func testDisplayRestorationSurvivesPartialDimWrite() throws {
        let directory = try makeRuntimeDirectory()
        let display = SyntheticDisplayBrightness()
        let original = display.level
        display.beforeWrite = { [weak display] attemptedLevel in
            display?.level = attemptedLevel
            throw TestFailure.failure
        }
        XCTAssertThrowsError(try DisplayActions(directory: directory, brightness: display).dim())
        XCTAssertEqual(display.level, 0)
        XCTAssertEqual(try DisplayRestorationStore.load(directory: directory)?.brightness, original)

        display.beforeWrite = nil
        XCTAssertTrue(DisplayActions(directory: directory, brightness: display).restore())
        XCTAssertEqual(display.level, original)
    }

    func testCancelledDimExitGuardsBrightnessWritesAndLaterDisplayEffects() throws {
        for cancelDuringWrite in [false, true] {
            let directory = try makeRuntimeDirectory()
            let display = SyntheticDisplayBrightness()
            let original = try display.read()
            let owner = DisplayActions(directory: directory, brightness: display)
            try owner.dim()

            let authorization = ProtectionAuthorization()
            if cancelDuringWrite {
                display.beforeWrite = { _ in authorization.revoke() }
            } else {
                display.beforeRead = { authorization.revoke() }
            }
            var off = Settings()
            off.lock = false
            XCTAssertThrowsError(try owner.applyPolicy(
                settings: off, lidClosed: true, authorization: authorization,
                setDisplayAssertion: { _ in XCTFail("a revoked policy changed the display assertion") },
                sleepDisplay: { XCTFail("a revoked policy requested display sleep") }
            )) { error in
                XCTAssertTrue(error is CancellationError)
            }

            if cancelDuringWrite {
                XCTAssertEqual(display.level, original.brightness)
                XCTAssertEqual(display.writes, [0, original.brightness])
                XCTAssertNil(try DisplayRestorationStore.load(directory: directory))
            } else {
                XCTAssertEqual(display.level, 0)
                XCTAssertEqual(display.writes, [0])
                XCTAssertEqual(try DisplayRestorationStore.load(directory: directory), original)
            }

            display.beforeRead = nil
            display.beforeWrite = nil
            XCTAssertTrue(owner.restore())
            XCTAssertEqual(display.level, original.brightness)
            XCTAssertEqual(display.writes, [0, original.brightness])
            XCTAssertNil(try DisplayRestorationStore.load(directory: directory))
        }
    }

    func testDimEntryUsesLatestNonzeroObservationDuringRamp() throws {
        let directory = try makeRuntimeDirectory()
        let display = SyntheticDisplayBrightness()
        let original = try display.read()
        let owner = DisplayActions(directory: directory, brightness: display)
        var reads = 0
        display.beforeRead = { [weak display] in
            reads += 1
            if reads == 2 { display?.level = 0.375 }
        }
        let latest = DisplayRestoration(displayID: original.displayID, brightness: 0.375)
        display.beforeWrite = { _ in
            XCTAssertEqual(try DisplayRestorationStore.load(directory: directory), latest)
        }

        try owner.dim()

        XCTAssertEqual(display.level, 0)
        XCTAssertEqual(display.writes, [0])
        XCTAssertEqual(try DisplayRestorationStore.load(directory: directory), latest)
        XCTAssertTrue(owner.restore())
        XCTAssertEqual(display.level, latest.brightness)
        XCTAssertNil(try DisplayRestorationStore.load(directory: directory))
    }

    func testDimEntryLeavesUserZeroWithoutJournal() throws {
        let directory = try makeRuntimeDirectory()
        let display = SyntheticDisplayBrightness()
        let owner = DisplayActions(directory: directory, brightness: display)
        var reads = 0
        display.beforeRead = { [weak display] in
            reads += 1
            if reads == 2 { display?.level = 0 }
        }

        try owner.dim()

        XCTAssertEqual(display.level, 0)
        XCTAssertTrue(display.writes.isEmpty)
        XCTAssertNil(try DisplayRestorationStore.load(directory: directory))
    }

    func testFirstDimDefersOfflinePanelAndRetriesOnUnchangedLid() throws {
        let directory = try makeRuntimeDirectory()
        let display = SyntheticDisplayBrightness()
        let original = try display.read()
        let owner = DisplayActions(directory: directory, brightness: display)
        let authorization = ProtectionAuthorization()
        var dim = Settings()
        dim.dim = true
        dim.lock = false
        var assertions: [Bool] = []
        let apply = { (onlyIfDeferred: Bool) throws in
            try owner.applyPolicy(
                settings: dim, lidClosed: true, authorization: authorization,
                onlyIfDeferred: onlyIfDeferred,
                setDisplayAssertion: { assertions.append($0) },
                sleepDisplay: { XCTFail("Dim requested display sleep") }
            )
        }

        display.displayID = nil
        try apply(false)
        XCTAssertEqual(assertions, [true])
        XCTAssertTrue(display.writes.isEmpty)
        XCTAssertNil(try DisplayRestorationStore.load(directory: directory))

        // The same logical lid can retry only through the deferred path.
        try apply(true)
        XCTAssertTrue(display.writes.isEmpty)
        display.displayID = original.displayID
        try apply(false)
        XCTAssertEqual(assertions, [true])
        XCTAssertTrue(display.writes.isEmpty)
        try apply(true)
        XCTAssertEqual(assertions, [true], "the deferred retry must not repeat assertion or lock effects")
        XCTAssertEqual(display.writes, [0])
        XCTAssertEqual(try DisplayRestorationStore.load(directory: directory), original)

        // Release retires the deferred state; it cannot write or assert again.
        XCTAssertTrue(owner.restore())
        let assertionCount = assertions.count
        display.beforeRead = { XCTFail("deferred dim retried after release") }
        try apply(true)
        XCTAssertEqual(assertions.count, assertionCount)
        XCTAssertEqual(display.writes, [0, original.brightness])
    }

    func testDockingDuringDimEntryCannotReplayAfterPolicyChangeOrStop() throws {
        for stop in [false, true] {
            let directory = try makeRuntimeDirectory()
            let display = SyntheticDisplayBrightness()
            let original = try display.read()
            let owner = DisplayActions(directory: directory, brightness: display)
            let authorization = ProtectionAuthorization()
            var dim = Settings()
            dim.dim = true
            dim.lock = false
            var assertions: [Bool] = []
            func apply(_ policy: Settings, retry: Bool) throws {
                try owner.applyPolicy(
                    settings: policy, lidClosed: true, authorization: authorization, onlyIfDeferred: retry,
                    setDisplayAssertion: { assertions.append($0) },
                    sleepDisplay: { XCTFail("unexpected display sleep") }
                )
            }
            var reads = 0
            display.beforeRead = { [weak display] in
                reads += 1
                if reads == 2 { display?.displayID = nil }
            }
            try apply(dim, retry: false)
            XCTAssertEqual(reads, 2)
            XCTAssertNil(try DisplayRestorationStore.load(directory: directory))
            if stop {
                XCTAssertTrue(owner.restore())
            } else {
                var on = dim
                on.dim = false
                on.displayOn = true
                try apply(on, retry: false)
            }
            display.displayID = original.displayID
            try apply(dim, retry: true)
            XCTAssertEqual(reads, 2)
            XCTAssertEqual(assertions, stop ? [true] : [true, true])
            XCTAssertTrue(display.writes.isEmpty)
            XCTAssertNil(try DisplayRestorationStore.load(directory: directory))
        }
    }

    func testDeferredInitialDimHonorsRevocationWithoutRepeatingEffects() throws {
        let directory = try makeRuntimeDirectory()
        let display = SyntheticDisplayBrightness()
        let original = try display.read()
        let owner = DisplayActions(directory: directory, brightness: display)
        let authorization = ProtectionAuthorization()
        var dim = Settings()
        dim.dim = true
        dim.lock = false
        var assertions: [Bool] = []
        let apply = { (onlyIfDeferred: Bool) throws in
            try owner.applyPolicy(
                settings: dim, lidClosed: true, authorization: authorization,
                onlyIfDeferred: onlyIfDeferred,
                setDisplayAssertion: { assertions.append($0) },
                sleepDisplay: { XCTFail("Dim requested display sleep") }
            )
        }

        display.displayID = nil
        try apply(false)
        XCTAssertEqual(assertions, [true])
        authorization.revoke()
        display.displayID = original.displayID

        XCTAssertThrowsError(try apply(true)) { error in
            XCTAssertTrue(error is CancellationError)
        }
        XCTAssertEqual(assertions, [true])
        XCTAssertTrue(display.writes.isEmpty)
        XCTAssertNil(try DisplayRestorationStore.load(directory: directory))
    }

    func testFirstDimWithOutstandingRecordDoesNotDeferOfflinePanel() throws {
        let directory = try makeRuntimeDirectory()
        let display = SyntheticDisplayBrightness()
        let original = try display.read()
        display.level = 0
        try DisplayRestorationStore.save(original, directory: directory)
        display.displayID = nil
        let owner = DisplayActions(directory: directory, brightness: display)
        var dim = Settings()
        dim.dim = true
        dim.lock = false

        XCTAssertThrowsError(try owner.applyPolicy(
            settings: dim, lidClosed: true, authorization: ProtectionAuthorization(),
            setDisplayAssertion: { _ in }, sleepDisplay: { XCTFail("Dim requested display sleep") }
        )) { error in
            guard let failure = error as? ProtectionFailure, case .setup = failure else {
                return XCTFail("Unexpected error: \(error)")
            }
        }
        XCTAssertTrue(display.writes.isEmpty)
        XCTAssertEqual(try DisplayRestorationStore.load(directory: directory), original)
    }

    func testDimEntryDoesNotDeferGenuineReadOrWriteFailures() throws {
        for fault in ["read", "second-read", "write"] {
            let directory = try makeRuntimeDirectory()
            let display = SyntheticDisplayBrightness()
            let original = try display.read()
            let owner = DisplayActions(directory: directory, brightness: display)
            var reads = 0
            if fault == "read" {
                display.beforeRead = { throw TestFailure.failure }
            } else if fault == "second-read" {
                display.beforeRead = {
                    reads += 1
                    if reads == 2 { throw TestFailure.failure }
                }
            } else {
                display.beforeWrite = { _ in throw TestFailure.failure }
            }

            XCTAssertThrowsError(try owner.dim()) { error in
                XCTAssertTrue(error is TestFailure)
            }
            XCTAssertEqual(display.writes, fault == "write" ? [0] : [])
            if fault == "write" {
                XCTAssertEqual(try DisplayRestorationStore.load(directory: directory), original)
            } else {
                XCTAssertNil(try DisplayRestorationStore.load(directory: directory))
            }
        }
    }

    func testDimEntryRejectsIdentityChangeBeforeWrite() throws {
        let directory = try makeRuntimeDirectory()
        let display = SyntheticDisplayBrightness()
        let owner = DisplayActions(directory: directory, brightness: display)
        var reads = 0
        display.beforeRead = { [weak display] in
            reads += 1
            if reads == 2 { display?.displayID = UUID() }
        }

        XCTAssertThrowsError(try owner.dim())
        XCTAssertTrue(display.writes.isEmpty)
        XCTAssertNil(try DisplayRestorationStore.load(directory: directory))
    }

    func testDimEntryRevocationBeforeWriteLeavesNoJournal() throws {
        let directory = try makeRuntimeDirectory()
        let display = SyntheticDisplayBrightness()
        let owner = DisplayActions(directory: directory, brightness: display)
        let authorization = ProtectionAuthorization()
        var reads = 0
        display.beforeRead = {
            reads += 1
            if reads == 2 { authorization.revoke() }
        }

        XCTAssertThrowsError(try owner.dim(authorization: authorization)) { error in
            XCTAssertTrue(error is CancellationError)
        }
        XCTAssertTrue(display.writes.isEmpty)
        XCTAssertNil(try DisplayRestorationStore.load(directory: directory))
    }

    func testDisplayDimFailsClosedForInvalidBrightnessOrUnavailableJournal() throws {
        let directory = try makeRuntimeDirectory()
        let display = SyntheticDisplayBrightness()
        let owner = DisplayActions(directory: directory, brightness: display)
        for invalid in [Float.nan, .infinity, -0.125, 1.125] {
            display.level = invalid
            XCTAssertThrowsError(try owner.dim())
        }
        XCTAssertNil(try DisplayRestorationStore.load(directory: directory))

        display.level = 0.625
        let blockedDirectory = directory.appendingPathComponent("blocked")
        try Data().write(to: blockedDirectory)
        XCTAssertThrowsError(try DisplayActions(directory: blockedDirectory, brightness: display).dim())
        XCTAssertTrue(display.writes.isEmpty)
    }

    private func makeRuntimeDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]
        )
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        return directory
    }
}

private final class DockedDimFixture {
    enum Effect: Equatable {
        case assertion(Bool, Float)
        case sleep(Float)
    }

    let directory: URL
    let display: SyntheticDisplayBrightness
    let owner: DisplayActions
    let authorization = ProtectionAuthorization()
    let original: DisplayRestoration
    private var dim = Settings()
    private(set) var effects: [Effect] = []

    init(directory: URL, dock: Bool = true) throws {
        self.directory = directory
        let display = SyntheticDisplayBrightness()
        self.display = display
        owner = DisplayActions(directory: directory, brightness: display)
        original = try display.read()
        dim.dim = true
        dim.lock = false
        try apply(lidClosed: true)
        if dock {
            display.displayID = nil
            try apply()
        }
    }

    func apply(settings: Settings? = nil, lidClosed: Bool = false, onlyIfDeferred: Bool = false) throws {
        try owner.applyPolicy(
            settings: settings ?? dim, lidClosed: lidClosed, authorization: authorization,
            onlyIfDeferred: onlyIfDeferred, setDisplayAssertion: { effects.append(.assertion($0, display.level)) },
            sleepDisplay: { effects.append(.sleep(display.level)) }
        )
    }
}

final class SyntheticDisplayBrightness: DisplayBrightnessBackend {
    var displayID: UUID? = UUID()
    var level: Float = 0.625
    var beforeRead: (() throws -> Void)?
    var beforeWrite: ((Float) throws -> Void)?
    var applyWrites = true
    private(set) var writes: [Float] = []

    func read() throws -> DisplayRestoration {
        try beforeRead?()
        guard let displayID else { throw DisplayBrightnessError.panelOffline }
        return DisplayRestoration(displayID: displayID, brightness: level)
    }

    func set(_ brightness: Float, on displayID: UUID) throws {
        writes.append(brightness)
        guard displayID == self.displayID else { throw TestFailure.failure }
        try beforeWrite?(brightness)
        if applyWrites { level = brightness }
    }
}
#endif
