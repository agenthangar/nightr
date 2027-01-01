#if os(macOS)
import Foundation
import NightrCore
import NightrController
import NightrPlatform
import ServiceManagement
import SwiftUI
import UserNotifications

extension DiscoveryPermission: SetupLocationProvider {}

@MainActor struct GuidedSetup: View {
    enum Step: String {
        case welcome = "Set up Nightr"
        case helper = "Allow the power helper"
        case features = "Choose your features"
        case notifications = "Allow hotspot notifications"
        case location = "Allow nearby Wi-Fi discovery"
        case finish = "Nightr is ready"
    }

    @ObservedObject var model: AppModel
    let helperOnly: Bool
    let later: () -> Void
    let finish: () -> Void
    @State private var step: Step
    @State private var login = SettingsStore.GuidedLoginChoice(enabled: false)
    @State private var choices = SetupChoices()
    @State private var loaded = false
    @State private var deliveredLoginRemovalID: UUID?
    @State private var working = false
    @State private var notice = ""
    @State private var authorization = UNAuthorizationStatus.notDetermined
    @StateObject private var location = SetupLocationAccess(provider: DiscoveryPermission())

    init(model: AppModel, entry: GUISetupEntry,
         later: @escaping () -> Void, finish: @escaping () -> Void) {
        self.model = model
        helperOnly = entry == .helperOnly
        self.later = later
        self.finish = finish
        _step = State(initialValue: entry == .welcome ? .welcome : .helper)
    }

    private var steps: [Step] {
        [.welcome, .helper, .features] + (choices.alerts ? [.notifications] : []) +
            (choices.nearby ? [.location] : []) + [.finish]
    }
    private var index: Int { steps.firstIndex(of: step) ?? 0 }
    private var allowed: Bool {
        switch step {
        case .notifications: return [.authorized, .provisional].contains(authorization)
        case .location: return location.canContinue
        case .finish: return model.helperState == .enabled
        default: return true
        }
    }
    private var helperAdvance: (() -> Void)? {
        if helperOnly { return finish }
        guard loaded, step == .helper else { return nil }
        return {
            if model.helperState == .enabled { move(1) }
        }
    }
    private var description: String {
        switch step {
        case .welcome: return "Nightr keeps your Mac awake while your agents work. Set up the power helper, then choose the features you want."
        case .helper: return ""
        case .features: return "You can change these later in Settings."
        case .notifications: return "Allow Nightr to send you notifications about hotspot recovery."
        case .location: return "macOS requires Location access to show nearby Wi-Fi names. You can also enter your hotspot’s name yourself."
        case .finish: return "Open Nightr in the menu bar to see your protection status."
        }
    }
    var body: some View {
        VStack(spacing: 0) {
            if !helperOnly {
                VStack(alignment: .leading) {
                    HStack { ForEach(steps.indices, id: \.self) { i in
                        Capsule().fill(i <= index ? Color.accentColor : Color.secondary.opacity(0.3)).frame(height: 4)
                    } }
                    Text("Step \(index + 1) of \(steps.count)").foregroundStyle(.secondary)
                }.padding(24)
            }
            if step == .helper || (step == .finish && !allowed) {
                GuidedPowerHelperStep(state: model.helperState, notice: notice,
                                      back: helperOnly ? nil : { move(-1) }, later: later,
                                      action: { model.performHelperSetupAction() },
                                      advanceTitle: helperOnly ? "Done" : "Continue",
                                      advance: helperAdvance)
            } else {
                Spacer()
                VStack(spacing: 14) {
                    NightrAppIcon().frame(width: 56, height: 56)
                    Text(step.rawValue).font(.title.bold())
                    Text(description).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    controls
                    if !notice.isEmpty { Text(notice).foregroundStyle(.secondary).multilineTextAlignment(.center) }
                }.frame(maxWidth: 460)
                Spacer()
                Divider()
                HStack {
                    Button("Back") { move(-1) }.disabled(index == 0)
                    if (step == .notifications && !allowed) || (step == .location && location.canSkip) {
                        Button("Skip for Now") { move(1) }
                    }
                    Spacer()
                    Button(step == .finish ? "Open Nightr" : "Continue") {
                        guard allowed else { return }
                        if step == .finish { finish() }
                        else if step == .features { Task { await applyLogin() } }
                        else { move(1) }
                    }.keyboardShortcut(.defaultAction).disabled(!allowed || !loaded)
                }.padding(18)
            }
        }.frame(width: helperOnly ? GuidedPowerHelperStep.width : 630, height: helperOnly ? GuidedPowerHelperStep.height : 465)
        .disabled(working)
        .task {
            model.refreshHelper()
            guard !helperOnly else { return }
            await refreshPermissions()
            guard !Task.isCancelled else { return }
            if !loaded {
                do {
                    login = try .init(enabled: model.store.loadForEditing().settings.launchAtLogin)
                    choices = SetupChoices(notificationsAllowed: [.authorized, .provisional].contains(authorization),
                                           locationAllowed: location.canContinue)
                    loaded = true
                } catch { notice = error.localizedDescription }
            }
            while !Task.isCancelled {
                do { try await Task.sleep(nanoseconds: 1_000_000_000) } catch { return }
                await refreshPermissions()
            }
        }
    }
    private var loginBinding: Binding<Bool> {
        Binding(get: { login.enabled }, set: {
            login.enabled = $0
            deliveredLoginRemovalID = nil
            notice = ""
        })
    }
    @ViewBuilder private var controls: some View {
        switch step {
        case .features:
            VStack(alignment: .leading, spacing: 10) {
                Toggle(isOn: loginBinding) { Text("Open Nightr at login"); Text("Show Nightr in the menu bar when you sign in.") }
                Toggle(isOn: $choices.alerts) { Text("Hotspot notifications"); Text("Get updates about hotspot recovery.") }
                Toggle(isOn: $choices.nearby) { Text("Nearby Wi-Fi networks"); Text("Find a backup hotspot by name.") }
                if login.enabled && DesktopSetup.loginPending {
                    Button("Review in Login Items") { SMAppService.openSystemSettingsLoginItems() }
                }
            }
        case .notifications, .location:
            if allowed { Label("Allowed", systemImage: "checkmark.circle.fill").foregroundStyle(.green) }
            else if step == .notifications {
                Button(authorization == .denied ? "Open Notification Settings" : "Allow Notifications") {
                    if authorization == .denied { open("com.apple.Notifications-Settings.extension") }
                    else { Task { do { try await DesktopSetup.notifications() } catch { notice = error.localizedDescription }; await refreshPermissions() } }
                }
            } else {
                Button(location.actionTitle) {
                    notice = ""
                    location.activate {
                        if !open("com.apple.preference.security?Privacy_LocationServices") {
                            notice = "In System Settings, open Privacy & Security and choose Location Services."
                        }
                    }
                }.disabled(location.state == .waiting)
            }
        default: EmptyView()
        }
    }
    @discardableResult private func open(_ pane: String) -> Bool {
        guard let url = URL(string: "x-apple.systempreferences:" + pane) else { return false }
        return NSWorkspace.shared.open(url)
    }
    private func refreshPermissions() async {
        authorization = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
        location.refresh()
    }
    private func move(_ offset: Int) {
        if step == .location { location.leaveStep() }
        notice = ""
        deliveredLoginRemovalID = nil
        step = steps[index + offset]
    }
    private func applyLogin() async {
        guard !working else { return }
        working = true
        defer { working = false }
        // A second Continue still delivers the receipt. Only a repeated
        // same-receipt removal warning may advance; config and controller
        // failures continue to block it.
        var savedCommit: SettingsStore.Commit?
        do {
            let result = try DesktopSetup.prepareGuidedLogin(&login, in: model.store)
            if let saved = result.commit {
                savedCommit = saved
                try await DesktopSetup.finishSettingsDelivery(saved, in: model.store, apply: model.applySettingsForSave)
                login.didDeliver(saved)
            }
            deliveredLoginRemovalID = nil
            let current = try? model.store.loadForEditing().settings.launchAtLogin
            if result.approvalPending, current == true { notice = DesktopSetup.approvalGuidance }
            else {
                if let current { login = .init(enabled: current) }
                move(1)
            }
        } catch let pending as SettingsStore.LoginRemovalPendingError {
            guard let savedCommit, !login.enabled, model.store.canFinishSaveWithPendingRemoval(savedCommit, error: pending) else {
                deliveredLoginRemovalID = nil
                notice = pending.localizedDescription
                return
            }
            login.didDeliver(savedCommit)
            if deliveredLoginRemovalID == pending.commitID {
                move(1)
            } else {
                deliveredLoginRemovalID = pending.commitID
                notice = "Settings saved; login removal incomplete. " + pending.localizedDescription +
                    " You can continue setup and retry removal in Settings."
            }
        } catch {
            deliveredLoginRemovalID = nil
            notice = error.localizedDescription
        }
    }
}

/// The guide and the offscreen fixture render the same helper step.
struct GuidedPowerHelperStep: View {
    static let width: CGFloat = 390
    static let height: CGFloat = 310

    let state: GUIHelperSetupState
    var notice = ""
    var back: (() -> Void)?
    var later: () -> Void = {}
    var action: () -> Void = {}
    var advanceTitle = "Done"
    var advance: (() -> Void)?

    private var actionTitle: String? {
        switch state {
        case .requiresApproval: return "Open System Settings"
        case .needsRegistration: return "Set Up Helper"
        case .registrationFailed: return "Retry Setup"
        case .verificationFailed, .restorationBlocked: return "Check Again"
        default: return nil
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 12)
            VStack(spacing: 12) {
                NightrAppIcon().frame(width: 56, height: 56)
                Text(state == .requiresApproval ? "Allow Nightr to keep your Mac awake" : "Allow the power helper")
                    .font(.title.bold())
                    .accessibilityAddTraits(.isHeader)
                Text("Nightr’s background helper keeps your Mac awake and restores your power settings when protection ends.")
                    .foregroundStyle(.secondary)
                if let detail = state.detail { Text(detail).foregroundStyle(.secondary) }
                if state == .enabled { Label("Ready", systemImage: "checkmark.circle.fill").foregroundStyle(.green) }
                if !notice.isEmpty { Text(notice).foregroundStyle(.secondary) }
            }.multilineTextAlignment(.center).frame(maxWidth: 460).padding(.horizontal, 24)
            Spacer(minLength: 12)
            Divider()
            HStack {
                if let back { Button("Back", action: back) }
                Spacer()
                Button("Later", action: later).keyboardShortcut(.cancelAction)
                if let actionTitle {
                    Button(actionTitle, action: action).keyboardShortcut(.defaultAction)
                } else if state == .enabled, let advance {
                    Button(advanceTitle, action: advance).keyboardShortcut(.defaultAction)
                }
            }.padding(18)
        }.background(Color(nsColor: .windowBackgroundColor))
    }
}
#endif
