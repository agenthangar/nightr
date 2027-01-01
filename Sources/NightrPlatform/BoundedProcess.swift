import Foundation
import NightrCore
#if os(macOS)
import Darwin
#else
import Glibc
#endif

public enum NativeOperationError: Error { case unavailable, timedOut, cancelled, failed, malformed }

/// A dedicated app process owns all maintenance locks, including during
/// asynchronous Service Management callbacks. Success here is never evidence
/// of readiness: the new owner still checks the signed daemon independently.
package enum InstalledServiceRefresh {
    package static func attempt(appExecutable: URL, timeout: TimeInterval = DesktopServiceRefreshBudget.maximumSeconds) async -> Bool {
        let process = BoundedProcess()
        return await attempt(timeout: timeout, environment: ProcessInfo.processInfo.environment,
                             cancel: { process.cancel() }) { deadline, environment in
            _ = try process.run(executable: appExecutable, arguments: DesktopServiceRefreshInvocation.arguments,
                                deadline: deadline, environment: environment)
        }
    }

    static func attempt(timeout: TimeInterval, environment: [String: String], cancel: @escaping @Sendable () -> Void,
                        run: @escaping @Sendable (DispatchTime, [String: String]) throws -> Void) async -> Bool {
        guard timeout > 0, timeout <= DesktopServiceRefreshBudget.maximumSeconds else { return false }
        let deadline = DispatchTime.now() + timeout
        var environment = environment
        environment[DesktopServiceRefreshBudget.environmentKey] = String(deadline.uptimeNanoseconds)
        let completed = await withTaskCancellationHandler {
            await Task.detached { [environment] in
                do {
                    try run(deadline, environment)
                    return true
                } catch { return false }
            }.value
        } onCancel: { cancel() }
        return completed && !Task.isCancelled
    }

    /// An XPC timeout alone never means that a daemon is safe to replace.
    /// Only explicit setup may use an existing Terminal authorization for
    /// the signed guard's read-only launchd and power journal checks.
    package static func confirmUnloaded(
        arguments: [String], verifyGuard: (URL) throws -> Void,
        run: (URL, [String], TimeInterval) throws -> Void = { executable, args, timeout in
            _ = try BoundedProcess().run(executable: executable, arguments: args, timeout: timeout,
                                         environment: ["PATH": "/usr/bin:/bin", "LC_ALL": "C"])
        }
    ) throws {
        guard DesktopSetupInvocation(arguments: arguments) != nil else {
            throw DesktopServiceError("Couldn’t reach the power helper. Choose Stop and Quit, then run nightr setup in Terminal.")
        }
        let guardURL = URL(fileURLWithPath: "/Library/PrivilegedHelperTools/ai.nightr.installguard")
        try verifyGuard(guardURL)
        do {
            try run(URL(fileURLWithPath: "/usr/bin/sudo"),
                    ["-n", "--", guardURL.path, "uninstall-check-inactive-helper"], 20)
        } catch {
            throw DesktopServiceError("Couldn’t verify that the power helper is unloaded and power settings are restored. " +
                "Run sudo -v in Terminal, then retry the same setup command there. If this persists, check Nightr’s power warning before retrying.")
        }
    }
}

private final class ProcessOutput: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    func set(_ value: Data) { lock.lock(); data = value; lock.unlock() }
    func get() -> Data { lock.lock(); defer { lock.unlock() }; return data }
}

// One owned process per operation. Terminate, then kill and reap it before
// returning; cancellation never leaves a Wi-Fi join running.
public final class BoundedProcess: @unchecked Sendable {
    private let lock = NSLock()
    private var child: Process?
    private var cancelled = false
    public init() {}
    public func cancel() {
        lock.lock(); cancelled = true
        let running = child
        lock.unlock()
        if let running, running.isRunning { running.terminate() }
    }
    public func run(executable: URL, arguments: [String], input: Data = Data(), timeout: TimeInterval,
                    environment: [String: String]? = nil) throws -> Data {
        guard !timeout.isNaN else { throw NativeOperationError.malformed }
        let deadline = DispatchTime.now() + max(0.1, min(timeout, 120))
        return try run(executable: executable, arguments: arguments, input: input, deadline: deadline, environment: environment)
    }

    func run(executable: URL, arguments: [String], input: Data = Data(), deadline: DispatchTime,
             environment: [String: String]? = nil) throws -> Data {
        let process = Process()
        process.executableURL = executable; process.arguments = arguments
        process.environment = (environment ?? ProcessInfo.processInfo.environment).filter { !$0.key.hasPrefix("COV_CORE_") }
        let inbound = Pipe(), outbound = Pipe()
        process.standardInput = inbound; process.standardOutput = outbound
        process.standardError = FileHandle.nullDevice
        lock.lock()
        guard !cancelled else { lock.unlock(); throw NativeOperationError.cancelled }
        guard DispatchTime.now() < deadline else { lock.unlock(); throw NativeOperationError.timedOut }
        do { try process.run(); child = process; lock.unlock() }
        catch { lock.unlock(); throw NativeOperationError.unavailable }
        defer { lock.lock(); child = nil; lock.unlock() }
        // Drain concurrently so a full pipe cannot deadlock a trusted worker.
        let output = ProcessOutput(), drained = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .utility).async {
            let handle = outbound.fileHandleForReading
            var data = Data()
            while let bytes = try? handle.read(upToCount: 64 * 1024), !bytes.isEmpty {
                if data.count <= 512 * 1024 { data.append(bytes) }
            }
            try? handle.close()
            output.set(data)
            drained.signal()
        }
        // Worker requests are small, bounded metadata. There are no credential bytes here.
        try? inbound.fileHandleForWriting.write(contentsOf: input)
        try? inbound.fileHandleForWriting.close()
        var stopped: NativeOperationError?
        while process.isRunning {
            if let reason = interruption(until: deadline) {
                stopped = reason
                break
            }
            Thread.sleep(forTimeInterval: 0.02)
        }
        if stopped != nil, process.isRunning {
            process.terminate()
            let grace = DispatchTime.now() + .milliseconds(500)
            while process.isRunning && DispatchTime.now() < grace { Thread.sleep(forTimeInterval: 0.01) }
            if process.isRunning { _ = kill(process.processIdentifier, SIGKILL) }
        }
        process.waitUntilExit()
        if let reason = stopped ?? interruption(until: deadline) { throw reason }
        guard process.terminationReason == .exit, process.terminationStatus == 0 else { throw NativeOperationError.failed }
        guard drained.wait(timeout: deadline) == .success else { throw NativeOperationError.timedOut }
        let result = output.get()
        // A child that exits zero in response to cancellation still failed the operation.
        if let reason = interruption(until: deadline) { throw reason }
        guard result.count <= 512 * 1024 else { throw NativeOperationError.malformed }
        return result
    }

    private func interruption(until deadline: DispatchTime) -> NativeOperationError? {
        lock.lock(); let stopped = cancelled; lock.unlock()
        if stopped { return .cancelled }
        return DispatchTime.now() >= deadline ? .timedOut : nil
    }
}
