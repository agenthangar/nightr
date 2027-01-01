import XCTest
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import NightrCore
@testable import NightrController
@testable import NightrPlatform

private func response(_ json: String, server: String? = nil, status: Int = 200) -> RuntimeHTTPResponse {
    RuntimeHTTPResponse(status: status, server: server, body: Data(json.utf8))
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func increment() -> Int { lock.lock(); defer { lock.unlock() }; value += 1; return value }
    func get() -> Int { lock.lock(); defer { lock.unlock() }; return value }
}

private actor BlockedObservation {
    let started = XCTestExpectation(description: "Observation started")
    let cancelled = XCTestExpectation(description: "Observation cancelled")
    let finished = Counter()
    private var waiter: CheckedContinuation<Void, Never>?
    private var released = false

    func run() async {
        await withTaskCancellationHandler {
            started.fulfill()
            if !released { await withCheckedContinuation { waiter = $0 } }
        } onCancel: { [cancelled] in cancelled.fulfill() }
        _ = finished.increment()
    }

    func release() {
        released = true
        waiter?.resume()
        waiter = nil
    }
}

private actor WakeActivityFixture: ControllerActivitySampling {
    let superseded = BlockedObservation()
    let fresh = BlockedObservation()
    private var snapshots = 0
    private(set) var drains = 0

    func snapshot(checkAgentActivity: Bool) async -> (AgentObservation, ActivityObservation) {
        snapshots += 1
        switch snapshots {
        case 1: return (.idle, .init(gpuPercent: 42))
        case 2:
            // Model a sampler that still returns a value after cancellation.
            await superseded.run()
            return (.active, .init(gpuPercent: 57))
        default:
            if snapshots == 3 { await fresh.run() }
            return (.active, .init(gpuPercent: 63))
        }
    }

    func drain() { drains += 1 }
}

private actor SamplingFixture: ControllerPlatform {
    nonisolated let activitySampler: (any ControllerActivitySampling)?
    private let firstSample: BlockedObservation?
    private var samples = 0
    var releases = 0
    private(set) var acquisitions = 0
    init(_ sampler: (any ControllerActivitySampling)? = nil, firstSample: BlockedObservation? = nil) {
        activitySampler = sampler
        self.firstSample = firstSample
    }
    func sample() async -> MachineSample {
        samples += 1
        if samples == 1 { await firstSample?.run() }
        var sample = MachineSample(batteryPercent: samples)
        sample.displayAwake = false
        return sample
    }
    func acquireProtection(settings: Settings) async throws { acquisitions += 1 }
    func releaseProtection() async { releases += 1 }
    func managedHelperReady() async -> Bool { true }
    func verifyInternet(timeout: TimeInterval) async -> Bool { false }
    func joinHotspot(ssid: String, timeout: TimeInterval) async -> JoinResult { .failed }
}

private final class SyntheticRuntimeProtocol: URLProtocol, @unchecked Sendable {
    enum Mode { case success, oversized, silent }
    private static let lock = NSLock()
    private static var mode: Mode = .success
    private static var captured: URLRequest?
    private static var stopExpectation: XCTestExpectation?
    private var stopped: XCTestExpectation?
    static func configure(_ mode: Mode, stopped: XCTestExpectation? = nil) {
        lock.lock(); self.mode = mode; captured = nil; stopExpectation = stopped; lock.unlock()
    }
    static func request() -> URLRequest? { lock.lock(); defer { lock.unlock() }; return captured }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.lock.lock()
        let mode = Self.mode
        stopped = Self.stopExpectation
        Self.stopExpectation = nil
        Self.captured = request
        Self.lock.unlock()
        if mode == .silent { return }
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Server": "synthetic", "Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        let bytes = mode == .oversized ? Data(repeating: 32, count: RuntimeHTTPRequest.maximumBytes + 1) : Data(#"{"version":"1.2.3"}"#.utf8)
        client?.urlProtocol(self, didLoad: bytes)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() { stopped?.fulfill() }
}

final class ActivityTelemetryTests: XCTestCase {
    func testCPUDeltasNeedBaselineAndBoundAcrossTickRollover() {
        var cpu = CPULoad()
        XCTAssertNil(cpu.observe(CPUTicks(user: 100, system: 100, idle: 800, nice: 0)))
        XCTAssertEqual(cpu.observe(CPUTicks(user: 120, system: 110, idle: 870, nice: 0)), 30)
        XCTAssertNil(cpu.observe(CPUTicks(user: 120, system: 110, idle: 870, nice: 0)))
        XCTAssertNil(cpu.observe(nil))
        XCTAssertNil(cpu.observe(CPUTicks(user: UInt32.max - 9, system: 0, idle: 10, nice: 0)))
        XCTAssertEqual(cpu.observe(CPUTicks(user: 0, system: 0, idle: 20, nice: 0)), 50)
    }

    func testGPUOnlyAcceptsFiniteMeasuredPercentages() {
        XCTAssertNil(SystemActivityMetrics.gpuPercentage(nil))
        XCTAssertNil(SystemActivityMetrics.gpuPercentage("72"))
        XCTAssertNil(SystemActivityMetrics.gpuPercentage(true))
        XCTAssertNil(SystemActivityMetrics.gpuPercentage(Double.nan))
        XCTAssertNil(SystemActivityMetrics.gpuPercentage(101))
        XCTAssertNil(SystemActivityMetrics.gpuPercentage(-1))
        XCTAssertEqual(SystemActivityMetrics.gpuPercentage(0), 0)
        XCTAssertEqual(SystemActivityMetrics.gpuPercentage(42.8), 43)
    }

    func testFailedProbePreservesBoundedStaleRosterWithoutRenewingEvidence() {
        let now = Date()
        let prior = RuntimeObservation(runtime: .ollama, observedAt: now,
                                      models: [LocalModelObservation(id: "synthetic", residency: .loaded)])
        let stale = ActivityTelemetry.retainingRecent(runtimes: [], previous: [prior], now: now.addingTimeInterval(20))
        XCTAssertEqual(stale, [prior]); XCTAssertFalse(stale[0].isFresh(at: now.addingTimeInterval(20)))
        XCTAssertTrue(ActivityTelemetry.retainingRecent(runtimes: [], previous: [prior], now: now.addingTimeInterval(60)).isEmpty)
        let empty = RuntimeObservation(runtime: .ollama, observedAt: now.addingTimeInterval(5), models: [])
        XCTAssertEqual(ActivityTelemetry.retainingRecent(runtimes: [empty], previous: [prior], now: now.addingTimeInterval(5)), [empty])
    }

    func testOllamaResidencyNeverImpliesInferenceAndOnlyVRAMIsMemory() async throws {
        let now = Date()
        let observer = LocalRuntimeObserver(fetch: { endpoint in
            switch endpoint {
            case .ollamaVersion: return response(#"{"version":"0.12.6"}"#)
            case .ollamaModels: return response(#"{"models":[{"model":"synthetic:7b","size":999,"size_vram":4096,"context_length":8192,"expires_at":"2099-01-01T00:00:00Z"},{"name":"cpu-only","size":123},{"name":"remote","remote_host":"https://example.invalid"}]}"#)
            default: throw NativeOperationError.unavailable
            }
        })
        let result = await observer.observe(now: now)
        let runtime = try XCTUnwrap(result.first)
        XCTAssertEqual(runtime.runtime, .ollama); XCTAssertEqual(runtime.version, "0.12.6")
        XCTAssertEqual(runtime.models.count, 2)
        XCTAssertEqual(runtime.models[0].residency, .loaded)
        XCTAssertEqual(runtime.models[0].memoryBytes, 4096)
        XCTAssertEqual(runtime.models[0].contextTokens, 8192)
        XCTAssertNil(runtime.models[1].memoryBytes)
        XCTAssertTrue(runtime.models.allSatisfy { $0.activity == .unknown && $0.inferenceExpiresAt == nil && $0.tokensPerSecond == nil && $0.startedAt == nil })
    }

    func testLMStudioLoadedInstancesAndContextDoNotUseDiskSize() async throws {
        let observer = LocalRuntimeObserver(fetch: { endpoint in
            guard endpoint == .lmStudioModels else { throw NativeOperationError.unavailable }
            return response(#"{"models":[{"key":"synthetic/loaded","display_name":"Synthetic Loaded","size_bytes":9000,"max_context_length":100000,"loaded_instances":[{"id":"private-instance","config":{"context_length":4096}}]},{"key":"synthetic/available","size_bytes":8000,"loaded_instances":[]}]}"#)
        }, lmStudioProcesses: { nil })
        let result = await observer.observe(now: Date())
        let runtime = try XCTUnwrap(result.first)
        XCTAssertEqual(runtime.runtime, .lmStudio)
        XCTAssertEqual(runtime.models.map(\.residency), [.loaded, .available])
        XCTAssertEqual(runtime.models[0].contextTokens, 4096)
        XCTAssertEqual(runtime.models[0].name, "Synthetic Loaded")
        XCTAssertTrue(runtime.models.allSatisfy { $0.memoryBytes == nil && $0.activity == .unknown })
    }

    func testLMStudioOnlyReportsActivityForLoadedLocalInstances() async throws {
        let runtime = response("""
        {"models":[{"key":"idle","loaded_instances":[{}]},
                   {"key":"active","loaded_instances":[{}]},
                   {"key":"prompt","loaded_instances":[{}]},
                   {"key":"remote","loaded_instances":[{}]},
                   {"key":"available","loaded_instances":[]}]}
        """)
        let now = Date()
        let observer = LocalRuntimeObserver(fetch: { endpoint in
            guard endpoint == .lmStudioModels else { throw NativeOperationError.unavailable }
            return runtime
        }, lmStudioProcesses: {
            Data("""
            [{"type":"llm","deviceIdentifier":null,"modelKey":"idle","status":"idle"},
             {"type":"llm","deviceIdentifier":null,"modelKey":"active","status":"idle"},
             {"type":"llm","deviceIdentifier":null,"modelKey":"active","status":"generating"},
             {"type":"llm","deviceIdentifier":null,"modelKey":"prompt","status":"processingPrompt"},
             {"type":"llm","deviceIdentifier":"sample-remote","modelKey":"remote","status":"generating"},
             {"type":"llm","modelKey":"remote","status":"generating"},
             {"type":"embedding","deviceIdentifier":null,"modelKey":"remote","status":"generating"},
             {"type":"llm","deviceIdentifier":null,"modelKey":"available","status":"generating"}]
            """.utf8)
        })
        let runtimes = await observer.observe(now: now)
        let models = try XCTUnwrap(runtimes.first).models
        XCTAssertEqual(models.map(\.activity), [.idle, .generating, .processing, .unknown, .unknown])
        XCTAssertTrue(models.allSatisfy { $0.tokensPerSecond == nil })
        let observation = ActivityObservation(runtimes: runtimes)
        XCTAssertTrue(observation.hasActiveInference(at: now))
        XCTAssertFalse(observation.hasActiveInference(at: now.addingTimeInterval(15)))
    }

    func testLlamaInventoryRequiresIdentityAndIgnoresPromptsPathsAndArguments() async throws {
        let observer = LocalRuntimeObserver(fetch: { endpoint in
            guard endpoint == .llamaModels else { throw NativeOperationError.unavailable }
            return response(#"{"data":[{"id":"synthetic","status":{"value":"loaded","args":["private arguments"]},"path":"/Users/private/model","prompt":"private prompt"},{"id":"sleeping","status":{"value":"sleeping"}},{"id":"/Users/private/model","status":{"value":"loaded"}}]}"#, server: "llama.cpp")
        })
        let result = await observer.observe(now: Date())
        let runtime = try XCTUnwrap(result.first)
        XCTAssertEqual(runtime.models.map(\.id), ["synthetic", "sleeping"])
        XCTAssertEqual(runtime.models.map(\.residency), [.loaded, .available])
        XCTAssertTrue(runtime.models.allSatisfy { $0.activity == .unknown })
        let wrongServer = LocalRuntimeObserver(fetch: { _ in response(#"{"data":[{"id":"synthetic"}]}"#, server: "Other") })
        let rejected = await wrongServer.observe(now: Date())
        XCTAssertTrue(rejected.isEmpty)
    }

    func testMLXNeedsVerifiedListenerAndInventoryIsNotLoaded() async throws {
        let requests = Counter()
        let observer = LocalRuntimeObserver(fetch: { endpoint in
            guard endpoint == .mlxModels else { throw NativeOperationError.unavailable }
            _ = requests.increment()
            return response(#"{"data":[{"id":"synthetic/mlx"},{"id":"/Users/private/model"}]}"#)
        })
        let unverified = await observer.observe(now: Date())
        XCTAssertTrue(unverified.isEmpty); XCTAssertEqual(requests.get(), 0)
        let verified = await observer.observe(now: Date(), mlxListenerVerified: true)
        let runtime = try XCTUnwrap(verified.first)
        XCTAssertEqual(runtime.runtime, .mlx); XCTAssertEqual(runtime.models.count, 1)
        XCTAssertEqual(runtime.models[0].residency, .available)
        XCTAssertEqual(runtime.models[0].activity, .unknown)
        XCTAssertFalse(ActivityTelemetry.mlxListenerVerified(listeners: "p100", processes: "100 1 /usr/bin/python3"))
        XCTAssertTrue(ActivityTelemetry.mlxListenerVerified(listeners: "p100", processes: "100 1 /bin/mlx_lm.server"))
        XCTAssertFalse(ActivityTelemetry.mlxListenerVerified(listeners: "p100\np200", processes: "100 1 /bin/mlx_lm.server"))
    }

    func testMalformedOversizedUnauthorizedAndTimeoutResponsesFailClosed() async {
        for bad in [response("{"), response("[]"), response(#"{"models":[]}"#, status: 401),
                    RuntimeHTTPResponse(status: 200, body: Data(repeating: 32, count: RuntimeHTTPRequest.maximumBytes + 1))] {
            let observer = LocalRuntimeObserver(fetch: { _ in bad })
            let result = await observer.observe(now: Date())
            XCTAssertTrue(result.isEmpty)
        }
        let observer = LocalRuntimeObserver(fetch: { _ in throw NativeOperationError.timedOut })
        let result = await observer.observe(now: Date())
        XCTAssertTrue(result.isEmpty)
        XCTAssertNil(LocalRuntimeObserver.positiveInt(true))
        XCTAssertNil(LocalRuntimeObserver.positiveInt(2.5))
        XCTAssertNil(LocalRuntimeObserver.modelID("private\ntext"))
        XCTAssertNil(LocalRuntimeObserver.modelID("../private"))
    }

    func testRuntimeRecordLimitAndEndpointAllowlist() async throws {
        let rows = (0..<100).map { #"{"key":"synthetic-\#($0)","loaded_instances":[]}"# }.joined(separator: ",")
        let body = response("{\"models\":[\(rows)]}")
        let observer = LocalRuntimeObserver(fetch: { endpoint in
            guard endpoint == .lmStudioModels else { throw NativeOperationError.unavailable }
            return body
        })
        let result = await observer.observe(now: Date())
        XCTAssertEqual(result.first?.models.count, RuntimeObservation.maximumModels)
        for endpoint in RuntimeEndpoint.allCases {
            XCTAssertEqual(endpoint.url.scheme, "http"); XCTAssertEqual(endpoint.url.host, "127.0.0.1")
            XCTAssertNil(endpoint.url.query); XCTAssertNil(endpoint.url.user); XCTAssertNil(endpoint.url.password)
            XCTAssertTrue([11434, 1234, 8080].contains(endpoint.url.port!))
        }
    }

    func testTransportStreamsWithLimitTimeoutAndNoCredentials() async throws {
        SyntheticRuntimeProtocol.configure(.success)
        let success = try await RuntimeHTTPRequest(protocolClasses: [SyntheticRuntimeProtocol.self]).fetch(.ollamaVersion)
        XCTAssertEqual(success.status, 200)
        XCTAssertEqual(success.server, "synthetic")
        let request = try XCTUnwrap(SyntheticRuntimeProtocol.request())
        XCTAssertEqual(request.url, RuntimeEndpoint.ollamaVersion.url)
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertNil(request.httpBody)
        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
        XCTAssertNil(request.value(forHTTPHeaderField: "Cookie"))
        SyntheticRuntimeProtocol.configure(.oversized)
        do {
            _ = try await RuntimeHTTPRequest(protocolClasses: [SyntheticRuntimeProtocol.self]).fetch(.ollamaModels)
            XCTFail("An oversized streaming body must fail")
        } catch {}
        SyntheticRuntimeProtocol.configure(.silent)
        let started = Date()
        do {
            _ = try await RuntimeHTTPRequest(protocolClasses: [SyntheticRuntimeProtocol.self]).fetch(.ollamaModels)
            XCTFail("A silent response must time out")
        } catch {}
        XCTAssertLessThan(Date().timeIntervalSince(started), 2)
    }

    func testTransportRejectsRedirect() {
        let operation = RuntimeHTTPRequest()
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let task = session.dataTask(with: RuntimeEndpoint.ollamaVersion.url)
        let redirect = HTTPURLResponse(url: RuntimeEndpoint.ollamaVersion.url, statusCode: 302, httpVersion: "HTTP/1.1", headerFields: ["Location": "https://example.invalid/"])!
        var called = false
        operation.urlSession(session, task: task, willPerformHTTPRedirection: redirect,
                             newRequest: URLRequest(url: URL(string: "https://example.invalid/")!)) { redirected in
            called = true; XCTAssertNil(redirected)
        }
        XCTAssertTrue(called)
    }

    func testCancelledRuntimeRequestJoinsTransportBeforeReturning() async throws {
        let stopped = expectation(description: "Synthetic request stopped")
        SyntheticRuntimeProtocol.configure(.silent, stopped: stopped)
        let delegates = OperationQueue()
        delegates.maxConcurrentOperationCount = 1
        let returned = Counter()
        let pending = Task {
            defer { _ = returned.increment() }
            return try await RuntimeHTTPRequest(protocolClasses: [SyntheticRuntimeProtocol.self], delegateQueue: delegates)
                .fetch(.ollamaVersion)
        }
        defer { delegates.isSuspended = false; pending.cancel() }
        for _ in 0..<100 {
            if SyntheticRuntimeProtocol.request() != nil { break }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertNotNil(SyntheticRuntimeProtocol.request())
        // URLProtocol.stopLoading and the session callbacks can arrive in
        // either order. Block the latter to test the owner's actual barrier.
        delegates.isSuspended = true
        pending.cancel()
        for _ in 0..<100 {
            if delegates.operationCount > 0 { break }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertGreaterThan(delegates.operationCount, 0)
        XCTAssertEqual(returned.get(), 0, "fetch returned with cancellation callbacks still pending")
        delegates.isSuspended = false
        do {
            _ = try await pending.value
            XCTFail("A cancelled request must not succeed")
        } catch NativeOperationError.cancelled {}
        await fulfillment(of: [stopped], timeout: 2)
        XCTAssertEqual(returned.get(), 1)
    }

    func testAgentStartsCheckingAndCoalescesHangingObservationWithoutBlocking() async {
        let gate = DispatchSemaphore(value: 0), calls = Counter()
        let monitor = AgentActivityMonitor(probe: { _ in
            _ = calls.increment(); gate.wait()
            return AgentProbe(processes: "200 1 /bin/zsh", assertions: "", network: "")
        })
        let now = Date(), started = Date()
        let first = await monitor.snapshot(now: now)
        let second = await monitor.snapshot(now: now.addingTimeInterval(5))
        XCTAssertEqual(first, .checking); XCTAssertEqual(second, .checking)
        XCTAssertLessThan(Date().timeIntervalSince(started), 0.5)
        gate.signal()
        var observed: AgentObservation = .checking
        for _ in 0..<1000 {
            observed = await monitor.snapshot(now: now)
            if observed != .checking { break }
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
        XCTAssertEqual(observed, .idle); XCTAssertEqual(calls.get(), 1)
        let stale = await monitor.snapshot(now: now.addingTimeInterval(16))
        XCTAssertEqual(stale, .checking)
        gate.signal()
    }

    func testAgentNeedsTwoComparableSamplesBeforeClaimingIdle() {
        let processes = "100 1 /usr/local/bin/codex"
        let now = Date()
        var active = AgentActivity(), idle = AgentActivity()
        let baseline = "codex.100,\ntcp4 test,1000,1000"
        let increased = "codex.100,\ntcp4 test,60000,1000"
        XCTAssertEqual(active.observeState(processes: processes, assertions: "", network: baseline, now: now), .checking)
        XCTAssertEqual(active.observeState(processes: processes, assertions: "", network: increased, now: now.addingTimeInterval(5)), .active)
        XCTAssertEqual(idle.observeState(processes: processes, assertions: "", network: baseline, now: now), .checking)
        XCTAssertEqual(idle.observeState(processes: processes, assertions: "", network: baseline, now: now.addingTimeInterval(5)), .idle)
    }

    func testPausedAgentMonitorSkipsProbesAndDiscardsAnInflightResult() async {
        let calls = Counter(), gate = DispatchSemaphore(value: 0)
        let monitor = AgentActivityMonitor(probe: { _ in
            let first = calls.increment() == 1
            if first { gate.wait() }
            return AgentProbe(processes: "", assertions: first ? "pid 123(Claude): PreventSystemSleep named" : "", network: "")
        })
        let now = Date()
        _ = await monitor.snapshot(enabled: false, now: now)
        XCTAssertEqual(calls.get(), 0)
        _ = await monitor.snapshot(now: now)
        _ = await monitor.snapshot(enabled: false, now: now)
        gate.signal()
        var resumed = AgentObservation.checking
        for _ in 0..<1000 {
            resumed = await monitor.snapshot(now: now)
            if resumed != .checking { break }
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
        XCTAssertEqual(resumed, .idle)
        XCTAssertEqual(calls.get(), 2)
    }

    func testAgentFailedObservationDoesNotBecomeIdle() async {
        let calls = Counter()
        let monitor = AgentActivityMonitor(probe: { _ in _ = calls.increment(); return nil })
        let now = Date()
        _ = await monitor.snapshot(now: now)
        for _ in 0..<100 {
            if calls.get() > 0 { break }
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
        let result = await monitor.snapshot(now: now)
        XCTAssertEqual(result, .checking); XCTAssertEqual(calls.get(), 1)
    }

    func testTelemetryReturnsImmediatelyAndCoalescesSlowRuntime() async {
        let gate = DispatchSemaphore(value: 0), calls = Counter()
        let telemetry = ActivityTelemetry(runtimeObserver: LocalRuntimeObserver(fetch: { _ in throw NativeOperationError.unavailable }), metrics: {
            _ = calls.increment(); gate.wait(); return (nil, 42)
        }, mlxIdentity: { _ in false })
        let now = Date(), start = Date()
        let first = await telemetry.snapshot(now: now)
        let second = await telemetry.snapshot(now: now.addingTimeInterval(5))
        XCTAssertNil(first.gpuPercent); XCTAssertNil(second.gpuPercent)
        XCTAssertLessThan(Date().timeIntervalSince(start), 0.5)
        gate.signal()
        var observed = ActivityObservation()
        for _ in 0..<1000 {
            observed = await telemetry.snapshot(now: now)
            if observed.gpuPercent != nil { break }
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
        XCTAssertEqual(observed.gpuPercent, 42); XCTAssertEqual(calls.get(), 1)
        let stale = await telemetry.snapshot(now: now.addingTimeInterval(16))
        XCTAssertNil(stale.gpuPercent)
        gate.signal()
    }

    func testMaintenanceWakeSuppressesStartupAndPeriodicProbesAndDrainsOnSleep() async throws {
        let agent = BlockedObservation(), runtime = BlockedObservation()
        let agentCalls = Counter(), runtimeCalls = Counter()
        let agentRestarted = expectation(description: "fresh agent probe after wake")
        let runtimeRestarted = expectation(description: "fresh runtime probe after wake")
        let agents = AgentActivityMonitor { _ in
            if agentCalls.increment() == 1 { await agent.run() }
            else { agentRestarted.fulfill() }
            return nil
        }
        let observer = LocalRuntimeObserver(fetch: { endpoint in
            if case .ollamaVersion = endpoint {
                if runtimeCalls.increment() == 1 { await runtime.run() }
                else { runtimeRestarted.fulfill() }
            }
            throw NativeOperationError.unavailable
        }, lmStudioProcesses: { nil })
        let telemetry = ActivityTelemetry(runtimeObserver: observer, metrics: { (nil, 42) }, mlxIdentity: { _ in false })
        let platform = SamplingFixture(ActivitySampler(agents: agents, telemetry: telemetry))
        let controller = try samplingController(platform, pause: .maintenanceWake)
        addTeardownBlock { await agent.release(); await runtime.release() }
        try await controller.start(afterUpdate: true)
        try await waitForPowerSample(2, controller: controller)
        let paused = await controller.status()
        XCTAssertTrue(paused.state.requiresNormalWake)
        XCTAssertNil(paused.sample.agentObservation)
        XCTAssertNil(paused.sample.activity)
        XCTAssertEqual(agentCalls.get(), 0)
        XCTAssertEqual(runtimeCalls.get(), 0)

        await controller.send(.normalWake)
        await fulfillment(of: [agent.started, runtime.started], timeout: 3)
        await controller.send(.sleep)
        await fulfillment(of: [agent.cancelled, runtime.cancelled], timeout: 2)
        await controller.send(.maintenanceWake)
        let dark = await controller.status()
        XCTAssertFalse(dark.holding)
        XCTAssertNil(dark.sample.agentObservation)
        XCTAssertNil(dark.sample.activity)
        try await waitForPowerSample((dark.sample.batteryPercent ?? 0) + 1, controller: controller)
        let releases = await platform.releases
        XCTAssertEqual(releases, 1, "release must not wait for blocked telemetry")
        await agent.release()
        await runtime.release()
        try await waitForPowerSample((dark.sample.batteryPercent ?? 0) + 2, controller: controller)
        XCTAssertEqual(agentCalls.get(), 1)
        XCTAssertEqual(runtimeCalls.get(), 1)
        await controller.send(.normalWake)
        await fulfillment(of: [agentRestarted, runtimeRestarted], timeout: 3)
        XCTAssertEqual(agentCalls.get(), 2)
        XCTAssertEqual(runtimeCalls.get(), 2)
    }

    func testSleepWhileInitialPowerSampleIsBlockedDoesNotStartActivity() async throws {
        let first = BlockedObservation(), probes = Counter()
        let agents = AgentActivityMonitor { _ in _ = probes.increment(); return nil }
        let observer = LocalRuntimeObserver(fetch: { _ in throw NativeOperationError.unavailable }, lmStudioProcesses: { nil })
        let telemetry = ActivityTelemetry(runtimeObserver: observer, metrics: { _ = probes.increment(); return (nil, nil) },
                                          mlxIdentity: { _ in false })
        let platform = SamplingFixture(ActivitySampler(agents: agents, telemetry: telemetry), firstSample: first)
        let controller = try samplingController(platform)
        let starting = Task { try await controller.start(afterUpdate: true) }
        addTeardownBlock { await first.release(); _ = await starting.result }
        await fulfillment(of: [first.started], timeout: 2)
        controller.receiveSystemEvent(.sleep)
        await first.release()
        try await starting.value
        let dark = await controller.status()
        XCTAssertTrue(dark.state.requiresNormalWake)
        XCTAssertNil(dark.sample.agentObservation)
        XCTAssertNil(dark.sample.activity)
        await controller.shutdown()
        XCTAssertEqual(probes.get(), 0)
    }

    func testUnpairedNormalWakeDiscardsCachedActivityBeforeEvaluatingConditions() {
        var settings = Settings()
        settings.requirement = .count(1)
        settings.localInference = true
        var state = ControllerState()
        state.desiredEnabled = true
        state.pause = .connectivity
        let now = Date(timeIntervalSince1970: 100)
        let model = LocalModelObservation(id: "synthetic", residency: .loaded, activity: .generating,
                                          inferenceExpiresAt: now.addingTimeInterval(10))
        let activity = ActivityObservation(gpuPercent: 42, runtimes: [
            RuntimeObservation(runtime: .mlx, observedAt: now, models: [model])
        ])
        let old = MachineSample(batteryPercent: 82, agentActive: true, agentObservation: .active, activity: activity)
        var engine = MonitorEngine(settings: settings, state: state, sample: old)
        XCTAssertTrue(activity.hasActiveInference(at: now))

        let effects = engine.handle(.normalWake, now: now)
        XCTAssertEqual(engine.state.pause, .connectivity)
        XCTAssertFalse(engine.holding)
        XCTAssertFalse(effects.contains(.acquireHold(settings)))
        XCTAssertNotNil(engine.verificationToken)
        XCTAssertEqual(engine.sample, MachineSample(batteryPercent: 82))
    }

    func testUnpairedNormalWakeDiscardsSupersededActivityBeforeConnectivityRecovery() async throws {
        let sampler = WakeActivityFixture()
        let platform = SamplingFixture(sampler)
        var settings = Settings()
        settings.requirement = .count(1)
        let controller = try samplingController(platform, pause: .connectivity, settings: settings)
        addTeardownBlock { await sampler.superseded.release(); await sampler.fresh.release() }
        try await controller.start(afterUpdate: true)
        await fulfillment(of: [sampler.superseded.started], timeout: 4)
        let before = await controller.status()
        XCTAssertEqual(before.state.pause, .connectivity)
        XCTAssertEqual(before.sample.activity?.gpuPercent, 42)
        XCTAssertFalse(before.state.lastInternetVerified)

        // No willSleep preceded this notification. Complete the pre-wake
        // snapshot while the first post-wake snapshot is still gated.
        await controller.send(.normalWake)
        let woke = await controller.status()
        await sampler.superseded.release()
        await fulfillment(of: [sampler.fresh.started], timeout: 4)
        let awaitingFresh = await controller.status()
        XCTAssertEqual(awaitingFresh.state.pause, .connectivity, "a late active agent is not a fresh observation")
        XCTAssertFalse(awaitingFresh.holding)
        XCTAssertFalse(awaitingFresh.state.lastInternetVerified)
        XCTAssertNil(awaitingFresh.sample.agentObservation)
        XCTAssertNil(awaitingFresh.sample.activity)
        XCTAssertNil(woke.sample.activity)
        let earlyAcquisitions = await platform.acquisitions
        XCTAssertEqual(earlyAcquisitions, 0)
        await fulfillment(of: [sampler.superseded.cancelled], timeout: 2)
        let drains = await sampler.drains
        XCTAssertEqual(drains, 1)

        await sampler.fresh.release()
        for _ in 0..<150 {
            if await controller.status().holding { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let recovered = await controller.status()
        XCTAssertTrue(recovered.holding)
        XCTAssertNil(recovered.state.pause)
        XCTAssertFalse(recovered.state.lastInternetVerified)
        XCTAssertEqual(recovered.sample.agentObservation, .active)
        XCTAssertEqual(recovered.sample.activity?.gpuPercent, 63)
    }

    func testUnpairedNormalWakeInvalidatesInferenceLease() async throws {
        var settings = Settings()
        settings.agent = false
        settings.internet = false
        settings.localInference = true
        let controller = try samplingController(SamplingFixture(), settings: settings)
        try await controller.start(afterUpdate: true)
        let peer = ControllerPeer(uid: getuid(), pid: getpid())
        let begun = await controller.request(.init(command: .inferenceBegin,
                                                   inference: .init(runtime: .mlx, model: "synthetic")), peer: peer)
        let token = try XCTUnwrap(begun.inferenceToken)
        XCTAssertEqual(begun.status?.sample.activity?.runtimes.first?.models.first?.name, "synthetic")

        await controller.send(.normalWake)
        let heartbeat = await controller.request(.init(command: .inferenceHeartbeat, inferenceToken: token), peer: peer)
        XCTAssertNotNil(heartbeat.error)
        let status = await controller.status()
        XCTAssertNil(status.sample.activity)
        XCTAssertFalse(status.holding)
    }

    private func samplingController(_ platform: SamplingFixture, pause: PauseReason? = nil,
                                    settings: Settings? = nil) throws -> ControllerService {
        let directory = URL(fileURLWithPath: "/tmp/na-" + UUID().uuidString.prefix(8))
        let run = directory.appendingPathComponent("run")
        try FileManager.default.createDirectory(at: run, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let store = SettingsStore(url: directory.appendingPathComponent("config.json"))
        var defaultSettings = Settings()
        defaultSettings.forever = true
        try store.save(settings ?? defaultSettings, expected: nil)
        var state = ControllerState()
        state.desiredEnabled = true
        state.pause = pause
        state.powerRestorationPending = false
        try StateJournal.saveOwned(state, directory: run, finished: true)
        let controller = try ControllerService(platform: platform, settingsStore: store, runtimeDirectory: run)
        addTeardownBlock { await controller.shutdown(); try FileManager.default.removeItem(at: directory) }
        return controller
    }

    private func waitForPowerSample(_ count: Int, controller: ControllerService) async throws {
        for _ in 0..<150 {
            if (await controller.status().sample.batteryPercent ?? 0) >= count { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw IPCError.invalid("power sampling stalled behind activity gate")
    }

    func testSleepDrainDiscardsCompletedActivityBeforeTheFirstWakeSample() async throws {
        let agents = AgentActivityMonitor { _ in AgentProbe(processes: "", assertions: "", network: "") }
        let observer = LocalRuntimeObserver(fetch: { _ in throw NativeOperationError.unavailable }, lmStudioProcesses: { nil })
        let telemetry = ActivityTelemetry(runtimeObserver: observer, metrics: { (nil, 42) }, mlxIdentity: { _ in false })
        let sampler = ActivitySampler(agents: agents, telemetry: telemetry)
        var cached = await sampler.snapshot(checkAgentActivity: true)
        for _ in 0..<100 {
            if cached.0 == .idle && cached.1.gpuPercent == 42 { break }
            try await Task.sleep(for: .milliseconds(10))
            cached = await sampler.snapshot(checkAgentActivity: true)
        }
        XCTAssertEqual(cached.0, .idle)
        XCTAssertEqual(cached.1.gpuPercent, 42)
        await sampler.drain()
        let resumed = await sampler.snapshot(checkAgentActivity: true)
        XCTAssertEqual(resumed.0, .checking)
        XCTAssertEqual(resumed.1, ActivityObservation())
        await sampler.drain()
    }

    func testAgentDrainCancelsAndJoinsProbeThenAllowsNewSampling() async {
        let blocked = BlockedObservation(), calls = Counter()
        let drained = expectation(description: "Agent drain returned")
        let restarted = expectation(description: "Replacement agent probe started")
        let monitor = AgentActivityMonitor(probe: { _ in
            if calls.increment() == 1 {
                await blocked.run()
            } else {
                restarted.fulfill()
            }
            return AgentProbe(processes: "200 1 /bin/zsh", assertions: "", network: "")
        })
        let now = Date()
        let initial = await monitor.snapshot(now: now)
        XCTAssertEqual(initial, .checking)
        await fulfillment(of: [blocked.started], timeout: 2)

        Task {
            await monitor.drain()
            XCTAssertEqual(blocked.finished.get(), 1, "Drain returned while the probe was blocked")
            drained.fulfill()
        }
        await fulfillment(of: [blocked.cancelled], timeout: 2)
        let duringDrain = await monitor.snapshot(now: now.addingTimeInterval(5))
        XCTAssertEqual(duringDrain, .checking)
        XCTAssertEqual(calls.get(), 1)
        await blocked.release()
        await fulfillment(of: [drained], timeout: 2)

        let afterDrain = await monitor.snapshot(now: now)
        XCTAssertEqual(afterDrain, .checking, "Cancelled observations must not update the cache")
        await fulfillment(of: [restarted], timeout: 2)
        XCTAssertEqual(calls.get(), 2)
        await monitor.drain()
    }

    func testTelemetryDrainCancelsAndJoinsRuntimeThenAllowsNewSampling() async {
        let blocked = BlockedObservation(), calls = Counter(), modelRequests = Counter()
        let drained = expectation(description: "Telemetry drain returned")
        let restarted = expectation(description: "Replacement runtime probe started")
        let observer = LocalRuntimeObserver(fetch: { endpoint in
            switch endpoint {
            case .ollamaVersion:
                if calls.increment() == 1 {
                    await blocked.run()
                } else {
                    restarted.fulfill()
                }
                return response(#"{"version":"1.2.3"}"#)
            case .ollamaModels:
                _ = modelRequests.increment()
                return response(#"{"models":[{"name":"synthetic"}]}"#)
            default:
                throw NativeOperationError.unavailable
            }
        })
        let telemetry = ActivityTelemetry(runtimeObserver: observer, metrics: { (nil, 42) }, mlxIdentity: { _ in false })
        let now = Date()
        let initial = await telemetry.snapshot(now: now)
        XCTAssertEqual(initial, ActivityObservation())
        await fulfillment(of: [blocked.started], timeout: 2)

        Task {
            await telemetry.drain()
            XCTAssertEqual(blocked.finished.get(), 1, "Drain returned while the runtime probe was blocked")
            drained.fulfill()
        }
        await fulfillment(of: [blocked.cancelled], timeout: 2)
        let duringDrain = await telemetry.snapshot(now: now.addingTimeInterval(5))
        XCTAssertEqual(duringDrain, ActivityObservation())
        XCTAssertEqual(calls.get(), 1)
        await blocked.release()
        await fulfillment(of: [drained], timeout: 2)
        XCTAssertEqual(modelRequests.get(), 0, "Cancellation must skip the follow-up model request")

        let afterDrain = await telemetry.snapshot(now: now)
        XCTAssertEqual(afterDrain, ActivityObservation(), "Cancelled observations must not update the cache")
        await fulfillment(of: [restarted], timeout: 2)
        XCTAssertEqual(calls.get(), 2)
        await telemetry.drain()
    }
}
