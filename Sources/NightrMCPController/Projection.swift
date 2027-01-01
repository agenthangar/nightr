import Foundation
import NightrCore
import NightrMCP

/// Whitelists only product state. Never serialize raw IPC/journals or arbitrary errors.
public enum MCPProjection {
    public static func helperSetup(registrationEnabled: Bool, restorationBlocked: Bool?) -> MCPToolResult {
        var data: [String: JSON] = ["scope": .string("shared_per_user"),
                                    "guidance": .string("Use nightr setup for explicit machine setup and authorization.")]
        guard registrationEnabled else {
            data["helperReadiness"] = .string("needs_attention")
            return .init("Power helper registration needs attention. No setup or protection was started.", data: data)
        }
        guard let restorationBlocked else {
            data["helperReadiness"] = .string("unknown")
            data["guidance"] = .string("Nightr requires macOS 13 or later and a signed canonical installation. Run nightr setup explicitly to repair readiness.")
            return .init("Signed power helper readiness is unknown. No setup or protection was started.", data: data)
        }
        data["helperReadiness"] = .string(restorationBlocked ? "needs_attention" : "ready")
        data["restorationBlocked"] = .bool(restorationBlocked)
        return .init(restorationBlocked ? "Power helper restoration needs attention." :
                     "Signed power helper is ready. No protection was started.", data: data)
    }

    public static func policy(_ s: Settings) -> JSON {
        let requirement: JSON
        switch s.requirement { case .all: requirement = .string("all"); case .none: requirement = .string("none"); case .count(let count): requirement = .integer(count) }
        return .object(["keepAwake": .string(s.forever ? "until_stopped" : "automatic"), "agentCondition": .bool(s.agent), "internetCondition": .bool(s.internet),
                        "requirement": requirement, "display": .string(s.dim ? "dim" : s.displayOn ? "on" : "off"), "lockOnClose": .bool(s.lock),
                        "checkEverySeconds": .integer(s.every), "graceSeconds": .integer(s.grace), "extraConditionRetries": .integer(s.retries), "firstRetryDelaySeconds": .integer(s.backoff),
                        "batteryProtection": .bool(s.batteryProtection), "batteryBelowPercent": .integer(s.batteryBelow), "launchAtLogin": .bool(s.launchAtLogin),
                        "savedHotspotEnabled": .bool(s.hotspot), "hotspotConfigured": .bool(!s.hotspotSSID.isEmpty), "hotspotAfterSeconds": .integer(s.hotspotAfter),
                        "hotspotAttemptTimeoutSeconds": .integer(s.hotspotTimeout), "nextCycleAttemptLimit": .integer(s.hotspotAttempts)])
    }
    public static func status(_ s: ControllerStatus) -> [String: JSON] {
        var data: [String: JSON] = ["scope": .string("shared_per_user"), "controllerAvailability": .string("available"),
                                   "desiredEnabled": .bool(s.state.desiredEnabled), "holding": .bool(s.holding), "pauseReason": s.state.pause.map { .string($0.rawValue) } ?? .null,
                                   "internet": .string(s.state.internet.rawValue), "internetChecksEligible": .bool(s.verificationEligible), "agentActive": .bool(s.sample.agentActive),
                                   "battery": .object(["onBattery": s.sample.batteryReading.onBattery.map(JSON.bool) ?? .null, "percent": s.sample.batteryPercent.map(JSON.integer) ?? .null]),
                                   "setupReady": .bool(s.sample.setupReady), "activePolicy": policy(s.settings), "controllerReportedIssue": .bool(s.message != nil)]
        if s.controllerRestartRequired == true {
            data["controllerRestartRequired"] = .bool(true)
            data["guidance"] = .string("Stop the current controller and wait for it to exit before explicitly starting protection again.")
        }
        if let outage = s.state.outage {
            data["hotspotCycle"] = .object(["capturedAttemptLimit": .integer(outage.capturedLimit), "attemptsConsumed": .integer(outage.consumed),
                                            "attemptsRemaining": .integer(max(0, outage.capturedLimit - outage.consumed)), "skipped": .bool(outage.skipped),
                                            "exhausted": .bool(outage.consumed >= outage.capturedLimit), "repairRequired": outage.repairRequired.map { .string($0.rawValue) } ?? .null,
                                            "internetChecksEligible": .bool(s.verificationEligible)])
        } else { data["hotspotCycle"] = .null }
        return data
    }
}
