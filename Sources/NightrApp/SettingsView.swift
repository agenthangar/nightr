#if os(macOS)
import SwiftUI
import AppKit
import UserNotifications
import NightrCore
import NightrController
import NightrPlatform

struct SettingsHost: View {
    @ObservedObject var model: AppModel
    @ObservedObject private var updater: DesktopUpdater
    let close: () -> Void
    init(model: AppModel, close: @escaping () -> Void) {
        self.model = model
        self.updater = model.updater
        self.close = close
    }
    var body: some View {
        SettingsView(section: $model.presentation.section, feedback: model.feedback, store: model.store,
                     updates: updater.presentation, automaticUpdates: updater.automatic,
                     saveAutomaticUpdates: updater.saveAutomatic, checkForUpdates: updater.check, installUpdate: updater.install,
                     setForceMode: { model.command($0 ? .beginForce : .endForce) }, apply: { try await model.applySettingsForSave($0) }, close: close)
    }
}

struct SettingsView: View {
    private static let pendingLoginNotice = "Settings saved; login removal incomplete."
    @Binding var section: NightrSettingsSection
    let feedback: GUIControllerFeedback
    private var status: ControllerStatus? { feedback.status }
    let store: SettingsStore?
    let initialDraft: NightrCore.Settings?
    let apply: (SettingsStore.Commit) async throws -> Void
    let close: () -> Void
    let setForceMode: (Bool) -> Void
    let updates: DesktopUpdatePresentation
    let automaticUpdates: Bool
    let saveAutomaticUpdates: (Bool) -> Void
    let checkForUpdates: () -> Void
    let installUpdate: () -> Void
    @State private var draft = NightrCore.Settings()
    @State private var original = NightrCore.Settings()
    @State private var expected: Data?
    @State private var loaded = false
    @State private var chooser = false
    @State private var credential: CredentialEdit = .unchanged
    @State private var networkSecurity: NetworkSecurity?
    @State private var error: String?
    @State private var conditionsEdited = false
    let readHotspotMode: () -> HotspotJoinMode
    @State private var hotspotMode = HotspotJoinMode.unknown
    @State private var saving = false
    @State private var savedApprovalNotice = false
    @State private var notificationStatus: UNAuthorizationStatus?
    @State private var automaticUpdatesDraft: Bool
    @State private var saveBeforeUpdate = false
    @State private var confirmUpdate = false
    @State private var updateTargetVersion: String?
    @Environment(\.controlActiveState) private var activeState
    @StateObject private var numbers = NumericDrafts()
    @FocusState private var saveFocused: Bool
    init(section: Binding<NightrSettingsSection>, feedback: GUIControllerFeedback, store: SettingsStore? = nil,
         initialDraft: NightrCore.Settings? = nil, initialLoginRemovalPending: Bool = false,
         notificationStatus: UNAuthorizationStatus? = nil,
         updates: DesktopUpdatePresentation = .sample, automaticUpdates: Bool = true,
         saveAutomaticUpdates: @escaping (Bool) -> Void = { _ in },
         checkForUpdates: @escaping () -> Void = {}, installUpdate: @escaping () -> Void = {},
         readHotspotMode: @escaping () -> HotspotJoinMode = HotspotJoinMode.current, setForceMode: @escaping (Bool) -> Void = { _ in }, apply: @escaping (SettingsStore.Commit) async throws -> Void = { _ in }, close: @escaping () -> Void = {}) {
        self.readHotspotMode = readHotspotMode; self.setForceMode = setForceMode
        _section = section; self.feedback = feedback; self.store = store; self.initialDraft = initialDraft
        self.apply = apply; self.close = close
        self.updates = updates; self.automaticUpdates = automaticUpdates; self.saveAutomaticUpdates = saveAutomaticUpdates
        self.checkForUpdates = checkForUpdates; self.installUpdate = installUpdate
        _notificationStatus = State(initialValue: notificationStatus)
        _automaticUpdatesDraft = State(initialValue: automaticUpdates)
        if let initialDraft {
            _draft = State(initialValue: initialDraft); _original = State(initialValue: initialDraft); _loaded = State(initialValue: true)
            if initialLoginRemovalPending { _error = State(initialValue: Self.pendingLoginNotice) }
        }
    }
    var body: some View {
        VStack(spacing: 0) {
            SettingsWindowTitle().frame(height: 21).padding(.top, 14)
            SettingsToolbar(selection: $section).disabled(saving)
            Divider()
            ScrollView {
                CompactSettingsForm(draft: $draft, section: section,
                                    notifications: Binding(get: { notificationsAllowed }, set: { _ in manageNotifications() }),
                                    notificationsReady: notificationStatus != nil, condition: condition,
                                    internet: internet, mode: hotspotMode, feedback: feedback, setForceMode: setForceMode, outage: outage,
                                    repair: needsCredential ? repairAccess : nil, updates: updates,
                                    automaticUpdates: $automaticUpdatesDraft, updateAction: updateAction) {
                    Button(draft.hotspotSSID.isEmpty ? "Choose network…" : draft.hotspotSSID) { chooser = true }
                        .lineLimit(1).accessibilityLabel("Choose hotspot").help(draft.hotspotSSID)
                }
            }
            .disabled(saving)
            Divider()
            if let error { Text(error).font(.system(size: 13)).foregroundStyle(.red).textSelection(.enabled).padding(.horizontal, 18).padding(.top, 10) }
            HStack {
                Button("Reset") { draft = NightrCore.Settings(); automaticUpdatesDraft = true; credential = .unchanged; conditionsEdited = false; networkSecurity = nil; error = nil; numbers.reset() }.buttonStyle(SettingsActionStyle()).disabled(saving)
                Spacer()
                Button("Cancel") { credential = .unchanged; close() }.buttonStyle(SettingsActionStyle()).disabled(saving).keyboardShortcut(.cancelAction)
                Button { Task { await save() } } label: {
                    Text(error == nil ? "Save" : "Retry Save")
                }.buttonStyle(SettingsActionStyle(primary: true)).keyboardShortcut(.defaultAction).focused($saveFocused).disabled(saving || !loaded || !numbers.invalid.isEmpty)
            }.padding(.horizontal, SettingsLayout.formInset).padding(.vertical, 12)
        }.frame(width: SettingsLayout.width, height: SettingsLayout.bodyHeight)
        .background(Color.nightrSurface)
        .ignoresSafeArea(.container, edges: .top)
        .foregroundStyle(Color.nightrInk)
        .toggleStyle(.checkbox)
        .tint(.nightrAmber)
        .environmentObject(numbers)
        .onAppear(perform: load)
        .sheet(isPresented: $chooser) {
            NetworkChooser(configured: draft.hotspotSSID, pending: credential, pendingSecurity: networkSecurity) { ssid, edit, security in
                draft.hotspotSSID = ssid; draft.hotspot = !ssid.isEmpty; credential = edit; networkSecurity = security
            }
        }
        .alert("Login setting saved", isPresented: $savedApprovalNotice) {
            Button("OK") { close() }
        } message: { Text(DesktopSetup.approvalGuidance) }
        .confirmationDialog("Save changes before updating?", isPresented: $saveBeforeUpdate, titleVisibility: .visible) {
            Button("Save and Continue") { Task { if await save(dismiss: false) { confirmUpdate = true } } }
            Button("Discard and Continue", role: .destructive) { discardChanges(); confirmUpdate = true }
            Button("Keep Editing", role: .cancel) { }
        } message: { Text("Updating will close Settings.") }
        .alert("Install Nightr \(updateTargetVersion ?? "")?", isPresented: $confirmUpdate) {
            Button("Cancel", role: .cancel) { }
            Button("Continue in Terminal") {
                if updates.phase.readyVersion == updateTargetVersion { installUpdate() }
                else { error = "The available update changed. Check again." }
            }
        } message: { Text("Nightr will reopen after installation. Terminal will ask for administrator approval.") }
        .onChange(of: section) { if $0 == .connectivity { hotspotMode = readHotspotMode() } }
        .task(id: activeState) {
            hotspotMode = readHotspotMode()
            await refreshNotifications()
        }
    }
    private func updateAction() {
        guard let version = updates.phase.readyVersion else { checkForUpdates(); return }
        updateTargetVersion = version
        let credentialChanged: Bool
        if case .unchanged = credential { credentialChanged = false } else { credentialChanged = true }
        if draft != original || automaticUpdatesDraft != automaticUpdates || credentialChanged || networkSecurity != nil || !numbers.invalid.isEmpty {
            saveBeforeUpdate = true
        } else { confirmUpdate = true }
    }
    private func discardChanges() {
        draft = original; automaticUpdatesDraft = automaticUpdates
        credential = .unchanged; networkSecurity = nil; conditionsEdited = false; error = nil; numbers.reset()
    }
    private var internet: String {
        if status?.forceMode == true { return "Checks paused" }
        if status?.state.internet == .verified { return "Connected" }
        return GUIProtectionSummary(status: status).internet
    }
    private var outage: String? {
        guard let outage = status?.state.outage else { return nil }
        return "\(outage.consumed) of \(outage.capturedLimit) hotspot attempts used"
    }
    private var needsCredential: Bool {
        status?.state.outage?.repairRequired == .missingCredential && !draft.hotspotSSID.isEmpty
    }
    private func repairAccess() {
        do { try KeychainCredentials().repairAccess(ssid: draft.hotspotSSID); error = nil }
        catch { self.error = "Hotspot access was not authorized. Unlock Keychain and retry." }
    }
    private var notificationsAllowed: Bool {
        notificationStatus == .authorized || notificationStatus == .provisional
    }

    private func manageNotifications() {
        guard let notificationStatus else { return }
        if notificationStatus == .notDetermined {
            Task {
                do { try await DesktopSetup.notifications() } catch { self.error = error.localizedDescription }
                await refreshNotifications()
            }
        } else {
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension")!)
        }
    }

    private func refreshNotifications() async {
        guard store != nil else { return }
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        if !Task.isCancelled { notificationStatus = settings.authorizationStatus }
    }
    private func condition(_ key: WritableKeyPath<NightrCore.Settings, Bool>) -> Binding<Bool> {
        Binding(get: { draft[keyPath: key] }, set: {
            draft.setProtectionCondition(key, enabled: $0)
            conditionsEdited = true
        })
    }
    private func load() {
        guard !loaded else { return }
        do {
            if let initialDraft { draft = initialDraft }
            else if let store {
                let snapshot = try store.loadForEditing()
                draft = snapshot.settings; expected = snapshot.bytes
                if snapshot.pendingLoginRemoval != nil { error = Self.pendingLoginNotice }
            }
            original = draft; loaded = true
        } catch { self.error = error.localizedDescription }
    }
    @discardableResult private func save(dismiss: Bool = true) async -> Bool {
        guard let store, !saving else { return false }
        saving = true
        defer { saving = false }
        var committed: SettingsStore.Commit?
        var loginRemovalFinished = false
        func commitDraft() throws -> SettingsStore.Commit {
            var saved: SettingsStore.Commit?
            try CredentialTransaction(store: KeychainCredentials()).commit(edit: credential) {
                if let networkSecurity {
                    try NetworkSecurityStore().replacing(ssid: draft.hotspotSSID, security: networkSecurity) {
                        saved = try store.commit(draft, expected: expected)
                    }
                } else { saved = try store.commit(draft, expected: expected) }
            }
            guard let saved else { throw CocoaError(.fileWriteUnknown) }
            return saved
        }
        do {
            guard numbers.invalid.isEmpty else { throw SettingsError.invalid("Correct the highlighted integer fields before saving.") }
            try draft.validate()
            try draft.validateProtectionSelection(edited: conditionsEdited)
            let enabling = draft.launchAtLogin && !original.launchAtLogin
            let snapshot = try store.loadForEditing()
            let saved: SettingsStore.Commit
            let approvalPending: Bool
            if let pending = snapshot.pendingLoginRemoval, draft == original, networkSecurity == nil, case .unchanged = credential {
                // Deliver the desktop receipt without rewriting newer defaults.
                saved = pending
                draft = snapshot.settings; expected = snapshot.bytes
                approvalPending = false
            } else {
                if enabling {
                    let registration = try DesktopSetup.enableLoginAndSave(
                        failureGuidance: " Your preferences remain pending. Resolve the login setting, then retry Save."
                    ) { try commitDraft() }
                    saved = registration.saved
                    approvalPending = registration.approvalPending
                } else {
                    saved = try commitDraft()
                    approvalPending = false
                }
                expected = saved.bytes
            }
            committed = saved
            credential = .unchanged; networkSecurity = nil
            original = draft
            try await DesktopSetup.finishSettingsDelivery(saved, in: store, apply: apply) { loginRemovalFinished = true }
            saveAutomaticUpdates(automaticUpdatesDraft)
            error = nil
            if approvalPending, (try? store.loadForEditing().settings.launchAtLogin) == true {
                savedApprovalNotice = true
                return false
            }
            if dismiss { close() }
            return true
        } catch {
            if let committed, store.canFinishSaveWithPendingRemoval(committed, error: error) {
                // Only login removal is unfinished. The update can continue
                // while ordinary Settings stays open with Retry Save.
                saveAutomaticUpdates(automaticUpdatesDraft)
                let detail = error is ControllerUnavailableError
                    ? "Open Nightr from Applications, then retry removal in Settings."
                    : error.localizedDescription
                self.error = Self.pendingLoginNotice + " " + detail
                saveFocused = true
                return !dismiss
            }
            if !loginRemovalFinished, let committed {
                self.error = "Settings saved; " + (committed.loginRemovalPending ? "login removal incomplete. " : "controller update incomplete. ") + error.localizedDescription
            } else { self.error = error.localizedDescription }
            saveFocused = true
            return false
        }
    }

}

#endif
