#if os(macOS)
import SwiftUI
import NightrCore

/// Presentation accepts observations and actions only. Offscreen fixtures use
/// this same view without constructing an app, controller or settings store.
struct NightrPopover: View {
    let status: ControllerStatus?
    let error: String?
    var helperStatus = GUIHelperSetupState.checking
    var command: (ControllerCommand) -> Void = { _ in }
    var settings: () -> Void = {}
    var setup: () -> Void = {}
    var setupHelper: () -> Void = {}
    var quit: () -> Void = {}
    var wifiSettings: () -> Void = {}
    private var state: GUIProtectionSummary { GUIProtectionSummary(status: status, error: error) }
    var body: some View {
        let actions = GUIProtectionActions(status: status, error: error, helper: helperStatus)
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                NightrAppIcon().frame(width: 23, height: 23)
                Text("Nightr").font(.system(size: 16, weight: .semibold))
                Spacer()
            }
            VStack(alignment: .leading, spacing: 5) {
                Text(state.label)
                    .font(.system(size: 26, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                    .padding(.leading, 31)
                    .overlay(alignment: .leading) {
                        Image(systemName: state.symbol).font(.system(size: 21))
                            .frame(width: 23).accessibilityHidden(true)
                    }
                Text(state.detail).font(.system(size: 13)).foregroundStyle(Color.nightrMuted)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(minHeight: 32, alignment: .topLeading)
                    .padding(.leading, 31)
            }
            .foregroundStyle(status?.forceMode == true && state.activelyProtecting ? Color.nightrAmber : Color.nightrInk)
            .padding(.top, 22).padding(.bottom, 14)
            HStack(spacing: 8) {
                protectionButton(actions.leading)
                protectionButton(actions.trailing)
            }
            if let detail = helperStatus.detail {
                VStack(alignment: .leading, spacing: 8) {
                    Text(detail).font(.system(size: 13)).foregroundStyle(Color.nightrMuted)
                        .fixedSize(horizontal: false, vertical: true)
                    if let action = helperStatus.paneAction {
                        Button(action.rawValue, action: setupHelper).controlSize(.small)
                    }
                }.padding(.top, 12)
            }
            Divider().padding(.vertical, 20)
            LocalModelsView(observation: status?.sample.activity)
            Divider().padding(.top, 20)
            VStack(spacing: 14) {
                diagnostic("Internet", state.internet == "Verified" ? "Connected" : state.internet,
                           verified: state.internet == "Verified", pending: state.internet == "Checking…")
                if state.showsActiveAgent { diagnostic("Agent", "Active", verified: true) }
                diagnostic("Battery", status?.sample.batteryPercent.map { "\($0)%, \(status?.sample.onBattery == true ? "Battery" : "Power adapter")" } ?? "Not checked")
                diagnostic("Lid", status.map { $0.sample.lidClosed ? "Closed" : "Open" } ?? "Not checked")
                HardwareMeters(observation: status?.sample.activity)
            }.padding(.top, 20)
            if let outage = status?.state.outage {
                Divider().padding(.vertical, 20)
                Text("Hotspot: \(outage.consumed) of \(outage.capturedLimit) attempts used").font(.system(size: 13, weight: .medium))
                Text(status?.verificationEligible == true ? "Internet checks continue." : "Internet checks are paused.")
                    .font(.system(size: 13)).foregroundStyle(Color.nightrMuted).padding(.top, 4)
                Text("Turn on Personal Hotspot on your phone if the saved network is not broadcasting.")
                    .font(.system(size: 13)).foregroundStyle(Color.nightrMuted).fixedSize(horizontal: false, vertical: true).padding(.top, 6)
                HStack {
                    Button(outage.consumed >= outage.capturedLimit ? "Try again" : "Retry now") {
                        command(outage.consumed >= outage.capturedLimit ? .tryAgain : .retryNow)
                    }
                    Button("Skip fallback") { command(.skipFallback) }
                }.controlSize(.small).padding(.top, 12)
                Button("Wi-Fi settings…", action: wifiSettings).controlSize(.small).padding(.top, 6)
            }
            if let message = error ?? status?.message {
                Text(message).font(.system(size: 13)).foregroundStyle(.red).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true).padding(.top, 12)
            }
            Divider().padding(.vertical, 20)
            HStack {
                Button("Set Up…", action: setup)
                Button("Settings…", action: settings).keyboardShortcut(",")
                Spacer()
                Button("Stop and Quit", action: quit).keyboardShortcut("q")
            }.buttonStyle(.plain).font(.system(size: 12)).foregroundStyle(Color.nightrMuted)
        }.padding(.horizontal, 18).padding(.vertical, 22).frame(width: 318).background(Color.nightrSurface)
    }
    @ViewBuilder private func protectionButton(_ action: GUIProtectionActions.Action) -> some View {
        let button = Button { command(action.command) } label: {
            Group {
                if action.command == .beginForce { Label(action.title, systemImage: "bolt.fill") }
                else { Text(action.title) }
            }.frame(maxWidth: .infinity)
        }.buttonStyle(SettingsActionStyle(primary: action.isPrimary))
            .disabled(!action.isEnabled)
        if let help = action.help { button.help(help) }
        else { button }
    }

    private func diagnostic(_ name: String, _ value: String, verified: Bool = false, pending: Bool = false) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Text(name).foregroundStyle(Color.nightrMuted)
            Spacer(minLength: 6)
            NightrStatusLabel(text: value, tone: verified ? .confirmed : pending ? .checking : .neutral)
                .multilineTextAlignment(.trailing).fixedSize(horizontal: false, vertical: true)
        }.font(.system(size: 14))
    }
}

extension GUIHelperSetupState {
    enum PaneAction: String {
        case finish = "Finish setup", retry = "Retry setup"
    }

    var paneAction: PaneAction? {
        switch self {
        case .needsRegistration, .requiresApproval: return .finish
        case .registrationFailed, .verificationFailed, .restorationBlocked: return .retry
        default: return nil
        }
    }

    var detail: String? {
        switch self {
        case .checking: return "Checking the power helper…"
        case .needsRegistration: return "Set up the power helper before starting protection."
        case .requiresApproval: return "In Login Items, allow Nightr to run in the background."
        case .enabled: return nil
        case .missingFiles: return "Power helper files are missing. Reinstall Nightr to continue."
        case .registrationFailed(let error): return error
        case .outdated: return GUIHelperVerification.refreshGuidance
        case .verificationFailed: return "The power helper didn’t respond. If retrying fails, choose Stop and Quit, then run nightr setup in Terminal."
        case .restorationBlocked: return "Nightr still needs to restore power settings from an earlier run."
        case .untrustedInstallation: return "Reinstall the signed copy of Nightr to verify the power helper."
        }
    }
}

struct NightrAppIcon: View {
    private static let icon: NSImage = {
        if let icon = Bundle.main.image(forResource: "Nightr") { return icon }
        return NSImage(size: NSSize(width: 32, height: 32), flipped: false) { rect in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            MoonSparkArtwork.drawAppIcon(in: context, rect: rect)
            return true
        }
    }()
    var body: some View {
        Image(nsImage: Self.icon).renderingMode(.original).resizable().scaledToFit().accessibilityHidden(true)
    }
}
#endif
