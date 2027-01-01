import Foundation

public enum ControllerCommand: String, Codable, Sendable { case status, start, stop, beginForce, endForce, applySettings, retryNow, tryAgain, skipFallback, prepareUpdate, inferenceBegin, inferenceHeartbeat, inferenceEnd }
/// Capture before bootstrap, not at dispatch. A delayed Start cannot consent
/// to a Stop, ownership reset or crash limit it has never seen.
public struct ControllerStartIntent: Codable, Equatable, Sendable {
    public let lastStop: String?
    public let lastPowerOwnershipLoss: UUID?
    public let lastCrashLimit: UUID?
    public init(lastStop: String?, lastPowerOwnershipLoss: UUID? = nil, lastCrashLimit: UUID? = nil) {
        self.lastStop = lastStop
        self.lastPowerOwnershipLoss = lastPowerOwnershipLoss
        self.lastCrashLimit = lastCrashLimit
    }
}
public struct ControllerRequest: Codable, Sendable {
    public static let version = 1
    public var version: Int = Self.version
    public var command: ControllerCommand
    public var settings: Settings?
    /// Explicit options only, so a cold Start can use defaults at dispatch.
    /// An empty list requests saved defaults; nil preserves explicit settings
    /// requests and the menu's Start of an already configured run.
    public var runOptions: [String]?
    /// Identity of the resolved config filename, independent of its contents
    /// and inode. This is only compared, never interpreted as a file path.
    /// Untagged v1 requests retain their existing behavior.
    public var configSource: Data?
    /// The desktop commit whose defaults this applySettings message delivers.
    /// Older clients send untagged settings.
    public var desktopSaveID: UUID?
    public var startIntent: ControllerStartIntent?
    // A v1 client without this capability treats "controller stopping" as
    // terminal. Only one side of the connection should retry a Stop.
    public var retriesStop: Bool?
    /// Only a visible launch requests the compatibility offer on its status read.
    public var claimDesktopHandoff: Bool?
    /// Only the package handoff asks the owner to commit a failed resume.
    /// Ordinary status reads never change consent.
    package var confirmManagedResume: Bool?
    /// Only the Settings installer needs a one-shot offer for its visible reopen.
    package var offerDesktopHandoff: Bool?
    /// An explicit setup retry can ask an idle headless owner to stand
    /// down. Never send this as an unconditional prepare to a v1 receiver.
    package var onlyIfStopped: Bool?
    public var inference: InferenceMetadata?
    public var inferenceToken: UUID?
    public init(command: ControllerCommand, settings: Settings? = nil, startIntent: ControllerStartIntent? = nil,
                 runOptions: [String]? = nil, configSource: Data? = nil,
                 inference: InferenceMetadata? = nil, inferenceToken: UUID? = nil) {
        self.command = command; self.settings = settings; self.inference = inference; self.inferenceToken = inferenceToken
        self.startIntent = startIntent
        self.runOptions = runOptions
        self.configSource = configSource
    }
}
public struct ControllerStatus: Codable, Sendable {
    public var state: ControllerState
    public var settings: Settings
    public var forceMode: Bool?
    public var holding: Bool
    public var verificationEligible: Bool
    public var sample: MachineSample
    public var message: String?
    /// The live owner must retire before another attempt. Absent in older v1 replies.
    public var controllerRestartRequired: Bool?
    public init(engine: MonitorEngine, message: String? = nil, holding: Bool? = nil, controllerRestartRequired: Bool? = nil) {
        forceMode = engine.forceMode
        state = engine.state; settings = engine.settings; self.holding = holding ?? engine.holding
        verificationEligible = engine.verificationEligible; sample = engine.sample; self.message = message
        self.controllerRestartRequired = controllerRestartRequired
    }
}
public struct ControllerResponse: Codable, Sendable {
    public var version: Int = ControllerRequest.version
    public var status: ControllerStatus?
    public var error: String?
    public var inferenceToken: UUID?
    public var desktopHandoff: Bool?
    public init(status: ControllerStatus? = nil, error: String? = nil, inferenceToken: UUID? = nil) { self.status = status; self.error = error; self.inferenceToken = inferenceToken }
}
public enum IPCError: Error, LocalizedError {
    public static let configSourceMismatchMessage = "Start rejected: the client and controller use different configuration files. Use the same XDG_CONFIG_HOME as the controller."
    case invalid(String)
    public var errorDescription: String? { if case .invalid(let text) = self { return text }; return nil }
}
/// Four byte network-order length prefix, with a strict 64 KiB maximum.
public enum FrameCodec {
    public static let maximumBytes = 65_536
    public static func encode<T: Encodable>(_ value: T) throws -> Data {
        let json = try JSONEncoder().encode(value)
        guard json.count > 0, json.count <= maximumBytes else { throw IPCError.invalid("IPC frame is too large") }
        var size = UInt32(json.count).bigEndian
        var data = withUnsafeBytes(of: &size) { Data($0) }; data.append(json); return data
    }
    public static func payloadLength(_ header: Data) throws -> Int {
        guard header.count == 4 else { throw IPCError.invalid("invalid IPC frame header") }
        let length = header.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        guard length > 0 && length <= UInt32(maximumBytes) else { throw IPCError.invalid("invalid IPC frame length") }
        return Int(length)
    }
}
