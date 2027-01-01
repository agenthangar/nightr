import Foundation
#if os(macOS)
@objc public protocol NightrPowerXPC {
    func acquire(_ threshold: Int, reply: @escaping (String?, String?) -> Void)
    func acquireV2(_ threshold: Int, expectedBuild: String, observation: String?, reply: @escaping (String?, String?) -> Void)
    func renew(_ generation: String, threshold: Int, reply: @escaping (String?) -> Void)
    func release(_ generation: String, reply: @escaping (String?) -> Void)
    func status(reply: @escaping (String) -> Void)
}
#endif
public struct PowerReply: Codable, Sendable {
    public let active: Bool
    public let restorationBlocked: Bool
    public let lease: String?
    public let ownershipReset: UUID?
    public let helperBuild: String?
    public let registrationBuild: String?
    public init(active: Bool, restorationBlocked: Bool, lease: String? = nil, ownershipReset: UUID? = nil,
                helperBuild: String? = nil, registrationBuild: String? = nil) {
        self.active = active; self.restorationBlocked = restorationBlocked; self.lease = lease
        self.ownershipReset = ownershipReset
        self.helperBuild = helperBuild; self.registrationBuild = registrationBuild
    }
    /// Only the running daemon stamps status. Legacy status can still prove
    /// restoration, but cannot authorize protection or establish readiness.
    public func serviceStatus(registrationBuild: String?) -> Self {
        Self(active: active, restorationBlocked: restorationBlocked, lease: lease, ownershipReset: ownershipReset,
             helperBuild: PowerServiceBuild.current, registrationBuild: registrationBuild)
    }
    public var isCurrentHelper: Bool {
        helperBuild == PowerServiceBuild.current && registrationBuild == PowerServiceBuild.current
    }
}

public extension PowerServiceBuild {
    /// Check at the point of mutation as well as on status: launchd can
    /// replace the daemon between two calls, even on the same connection.
    static func authorize(expectedBuild: String, registrationBuild: String?, observation: String?) throws -> UUID? {
        guard expectedBuild == current, registrationBuild == current else { throw PowerError.incompatibleService }
        guard let observation else { return nil }
        guard let id = UUID(uuidString: observation) else { throw PowerError.ownershipResetRequired }
        return id
    }
}
