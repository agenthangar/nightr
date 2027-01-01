import Foundation

/// The desktop shows observed protection separately from enabled intent.
public struct GUIProtectionSummary {
    public private(set) var activelyProtecting = false
    public let label: String
    public let symbol: String
    public let detail: String
    public let internet: String
    public let showsActiveAgent: Bool
    public init(status: ControllerStatus?, error: String? = nil) {
        let restartRequired = status?.controllerRestartRequired == true
        if let status, error == nil, !restartRequired, status.forceMode != true, status.state.pause != .asleep, status.state.pause != .maintenanceWake {
            showsActiveAgent = status.sample.agentObservation.map { $0 == .active } ?? status.sample.agentActive
        } else { showsActiveAgent = false }
        if error != nil || restartRequired {
            internet = "Not checked"
        } else if status?.forceMode == true || status?.state.pause == .asleep || status?.state.pause == .maintenanceWake || status?.state.pause == .battery {
            internet = "Checks paused"
        } else {
            switch status?.state.internet {
            case .verified: internet = "Verified"
            case .checking: internet = "Checking…"
            case .unavailable: internet = "Unavailable"
            case .stale: internet = "Stale observation"
            case .unknown: internet = "Not checked"
            case nil: internet = "Checking…"
            }
        }
        guard let status else {
            if error == nil {
                label = "Checking…"
                symbol = "clock"
                detail = "Checking protection status."
            } else {
                label = "Error"
                symbol = "exclamationmark.triangle"
                detail = "Controller status is unavailable."
            }
            return
        }
        let checkingAgent = status.settings.monitoring && status.settings.agent && status.sample.agentObservation == .checking
        if restartRequired {
            label = "Error"; symbol = "exclamationmark.triangle"; detail = "Restart Nightr before starting protection."
        } else if status.state.desiredEnabled && status.state.forceRequiresStart {
            label = error == nil ? "Paused" : "Error"
            symbol = error == nil ? "pause.circle" : "exclamationmark.triangle"
            detail = "Choose Start to restore protection before using Force mode."
        } else if error != nil || status.state.pause.map({ [PauseReason.setup, .ownership, .crashLimit].contains($0) }) == true {
            label = "Error"; symbol = "exclamationmark.triangle"; detail = "Protection needs attention. Review the details below."
        } else if status.holding {
            activelyProtecting = true
            label = status.forceMode == true ? "Force mode" : "On"
            symbol = status.forceMode == true ? "bolt.circle.fill" : "checkmark.circle.fill"
            if status.forceMode == true { detail = "Automatic checks are paused." }
            else if status.settings.localInference && !status.settings.forever && status.sample.activity?.hasActiveInference(at: Date()) == true {
                detail = "Local inference is keeping your Mac awake."
            } else if checkingAgent {
                detail = "Your Mac is being kept awake while agent activity is checked."
            } else { detail = "Your Mac is being kept awake." }
        } else if !status.state.desiredEnabled {
            label = "Off"; symbol = "minus.circle"; detail = "Protection is stopped. Start when you’re ready."
        } else if status.verificationEligible && status.state.internet == .checking {
            label = "Recovering"; symbol = "arrow.clockwise"
            detail = checkingAgent ? "Checking internet and agent activity." : "Checking internet before protection can resume."
        } else if status.state.pause == nil && checkingAgent && status.forceMode != true {
            label = "Checking…"; symbol = "clock"; detail = "Checking for agent activity."
        } else {
            label = "Paused"; symbol = "pause.circle"
            switch status.state.pause {
            case .battery:
                let reading = status.sample.batteryReading
                if reading.onBattery == nil || (reading.onBattery == true && reading.percent == nil) {
                    detail = "Battery information is unavailable. Waiting for a safe reading."
                } else if reading.onBattery == true, let charge = reading.percent, charge < status.settings.batteryBelow {
                    detail = "Battery is below your cutoff. Plug in or recharge to resume."
                } else {
                    detail = "Checking battery safety before protection can resume."
                }
            case .asleep, .maintenanceWake: detail = "Your Mac is asleep. Checks are paused."
            case .loginOptOut: detail = "Login resume is disabled. Start to enable protection."
            case .inactivity: detail = "No agent activity observed. Waiting for normal wake."
            case .connectivity: detail = "Waiting for verified internet."
            default: detail = status.settings.requiresLocalInference ? "Waiting for local model activity." : "Protection is enabled and waiting for its conditions."
            }
        }
    }
}

extension ControllerState {
    // A login opt-out needs an explicit Start for automatic protection, but
    // it can still be overridden temporarily from Protection settings.
    var requiresProtectionRecovery: Bool {
        desiredEnabled && (forceRequiresStart || ownershipRecoveryPending == true || pause == .loginOptOut)
    }
}

/// Ordered actions for the menu bar protection pane, including controls that
/// are visible while setup or the current controller state is being checked.
public struct GUIProtectionActions {
    public struct Action {
        public let command: ControllerCommand
        public let title: String
        public var isPrimary: Bool { command == .start || command == .endForce }
        public let isEnabled: Bool
        public let help: String?

        fileprivate init(_ command: ControllerCommand, _ title: String, enabled: Bool = true, help: String? = nil) {
            self.command = command
            self.title = title
            self.isEnabled = enabled
            self.help = help
        }
    }

    public let leading: Action
    public let trailing: Action

    public init(status: ControllerStatus?, error: String? = nil, helper: GUIHelperSetupState) {
        if status?.controllerRestartRequired == true {
            leading = Action(.stop, "Stop protection")
            trailing = Action(.start, "Start protection", enabled: false, help: status?.message)
            return
        }
        let canRequest = status != nil || error != nil
        let start = Action(.start, "Start protection", enabled: canRequest && helper.allows(.start))
        leading = status?.state.desiredEnabled == true ? Action(.stop, "Stop protection") : start

        if status?.state.requiresProtectionRecovery == true &&
            (status?.forceMode != true || status?.state.forceRequiresStart == true) {
            trailing = start
        } else if status?.forceMode == true {
            trailing = Action(.endForce, "End force mode", help: "Return to your previous protection state")
        } else {
            let pause = status?.state.pause
            trailing = Action(.beginForce, "Force mode",
                              enabled: canRequest && helper.allows(.beginForce) && pause != .ownership && pause != .crashLimit,
                              help: "Keep awake until stopped")
        }
    }
}

#if os(macOS)
import AppKit

extension MoonSparkArtwork {
    public static func menuImage(for summary: GUIProtectionSummary) -> NSImage {
        if summary.activelyProtecting && summary.symbol == "bolt.circle.fill" {
            return forceMenuImage
        }
        return summary.activelyProtecting ? activeMenuImage : menuImage
    }
    private static let forceMenuImage: NSImage = {
        let image = NSImage(systemSymbolName: "bolt.circle.fill", accessibilityDescription: "Nightr, Force mode")!
        image.isTemplate = true
        return image
    }()
}
#endif
