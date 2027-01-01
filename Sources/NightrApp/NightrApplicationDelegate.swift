#if os(macOS)
import AppKit
import Combine
import SwiftUI
import NightrCore
import NightrController

@MainActor final class NightrApplicationDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private let model: AppModel
    private var statusItem: NSStatusItem?
    private var statusLabel: AnyCancellable?
    private var terminationSignal: DispatchSourceSignal?
    private var setupWindow: NSWindow?
    private var settingsWindow: NSWindow?
    private let popoverDismissal = MenuPopoverDismissal()
    private lazy var popover: NSPopover = {
        let popover = makeMenuPopover(hosting: PopoverHost(model: model,
                                                          setup: { [weak self] in self?.openSetup() },
                                                          setupHelper: { [weak self] in self?.openHelperSetup() },
                                                          settings: { [weak self] in self?.openSettings() }))
        popover.delegate = popoverDismissal
        return popover
    }()

    init(model: AppModel) {
        self.model = model
        super.init()
        GUIEventInbox.connect(self)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        terminationSignal = DesktopTermination.observeSignal { [weak self] in
            self?.model.requestTermination()
        }
        let event = NSAppleEventManager.shared().currentAppleEvent ?? (notification.userInfo?["NSAppleEvent"] as? NSAppleEventDescriptor)
        let launchedAtLogin = event?.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == keyAELaunchedAsLogInItem
        installApplicationMenu()
        insertStatusItemIfNeeded()
        let opened = event?.eventID == kAEOpenApplication
        Task { await finishLaunching(openApplication: opened, launchedAtLogin: launchedAtLogin) }
    }

    private func finishLaunching(openApplication: Bool, launchedAtLogin: Bool) async {
        let helperHandoff = await model.prepareHelperAfterHandoff(openApplication: openApplication, launchedAtLogin: launchedAtLogin)
        guard !model.isTerminating else { return }
        model.start()
        GUIEventInbox.didFinishLaunching()
        if helperHandoff {
            await presentHelperHandoff()
        } else if model.launch.startup == .controller && !model.launch.headless && !model.launch.hasDesktopHelperHandoff,
                  openApplication, !launchedAtLogin,
                  !UserDefaults.standard.bool(forKey: "guidedSetupCompleted") {
            openSetup()
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if model.readyToTerminate { return .terminateNow }
        model.requestTermination(replyTo: sender)
        return .terminateLater
    }

    private func presentHelperHandoff() async {
        if let verification = model.refreshHelper() { await verification.value }
        guard setupWindow == nil, settingsWindow?.isVisible != true else { return }
        if model.helperState == .requiresApproval {
            openHelperSetup()
        } else if model.helperState != .enabled, !popover.isShown {
            reopen()
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        GUIEventInbox.reopen()
        return false
    }

    func receive(_ route: GUISettingsRoute) { openSettings(route: route) }

    func reopen() {
        promotePresentation()
        NSApp.activate(ignoringOtherApps: true)
        if let button = statusItem?.button, !popover.isShown { showPane(at: button) }
    }

    private func promotePresentation(route: GUISettingsRoute? = nil) {
        var next = model.presentation
        if let route { next.receive(route) } else { next.reopen() }
        if next != model.presentation { model.presentation = next }
        insertStatusItemIfNeeded()
    }

    private func insertStatusItemIfNeeded() {
        guard model.presentation.menuVisible, statusItem == nil else { return }
        model.updater.start()
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem = item
        guard let button = item.button else { return }
        button.image = MoonSparkArtwork.menuImage
        button.target = self
        button.action = #selector(togglePopover(_:))
        statusLabel = model.$feedback
            .sink { [weak button] feedback in
                let state = GUIProtectionSummary(status: feedback.status, error: feedback.error)
                button?.image = MoonSparkArtwork.menuImage(for: state)
                button?.setAccessibilityLabel("Nightr, \(state.label)")
            }
    }

    @objc private func togglePopover(_ sender: NSStatusBarButton) {
        if popover.isShown {
            popover.close()
        } else {
            showPane(at: sender)
        }
    }

    private func showPane(at button: NSStatusBarButton) {
        settingsWindow?.orderOut(nil)
        model.refreshHelper()
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
    }

    @objc private func openSetup() {
        showSetup(.welcome)
    }

    private func openHelperSetup() {
        if setupWindow == nil && model.helperState.paneAction == .retry { model.retryHelperSetup() }
        showSetup(.resumeHelper(guideCompleted: UserDefaults.standard.bool(forKey: "guidedSetupCompleted")))
    }

    private func showSetup(_ entry: GUISetupEntry) {
        popover.close()
        settingsWindow?.orderOut(nil)
        if let setupWindow { front(setupWindow); return }
        let view = GuidedSetup(model: model, entry: entry, later: { [weak self] in
            self?.dismissSetup()
        }) { [weak self] in
            if entry != .helperOnly { UserDefaults.standard.set(true, forKey: "guidedSetupCompleted") }
            self?.dismissSetup()
        }
        let window = NSWindow(contentViewController: NSHostingController(rootView: view))
        window.styleMask = [.titled, .closable]
        window.title = "Set Up Nightr"
        window.isReleasedWhenClosed = false
        window.delegate = self
        setupWindow = window
        window.center()
        front(window)
    }

    private func dismissSetup() {
        setupWindow?.close()
        reopen()
    }
    @objc private func showSettings(_ sender: Any?) { openSettings() }

    private func openSettings(route: GUISettingsRoute = .general) {
        if popover.isShown { popover.close() }
        promotePresentation(route: route)
        if let settingsWindow {
            front(settingsWindow)
            return
        }
        let view = SettingsHost(model: model) { [weak self] in self?.settingsWindow?.close() }
        let window = makeSettingsWindow(hosting: view)
        window.delegate = self
        settingsWindow = window
        window.center()
        front(window)
    }

    private func front(_ window: NSWindow) {
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        if notification.object as? NSWindow === settingsWindow { settingsWindow = nil }
        if notification.object as? NSWindow === setupWindow { setupWindow = nil }
    }

    @objc private func stopAndQuit(_ sender: Any?) { model.quit() }

    private func installApplicationMenu() {
        let main = NSMenu()
        let appItem = main.addItem(withTitle: "Nightr", action: nil, keyEquivalent: "")
        let appMenu = NSMenu(title: "Nightr")
        appItem.submenu = appMenu
        appMenu.addItem(withTitle: "Set Up Nightr…", action: #selector(openSetup), keyEquivalent: "").target = self
        appMenu.addItem(withTitle: "Settings…", action: #selector(showSettings(_:)), keyEquivalent: ",").target = self
        appMenu.addItem(withTitle: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Stop and Quit", action: #selector(stopAndQuit(_:)), keyEquivalent: "q").target = self

        let editItem = main.addItem(withTitle: "Edit", action: nil, keyEquivalent: "")
        let edit = NSMenu(title: "Edit")
        editItem.submenu = edit
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        edit.addItem(.separator())
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        NSApp.mainMenu = main
    }
}

/// Shared by production presentation and full-window visual fixtures. Creating
/// this window does not activate the application or perform any system setup.
@MainActor func makeSettingsWindow<Content: View>(hosting content: Content) -> NSWindow {
    let host = NSHostingController(rootView: content)
    host.sizingOptions = []
    if #available(macOS 14.0, *) { host.safeAreaRegions = [] }
    let window = NSWindow(contentViewController: host)
    window.title = "Nightr Settings"
    window.styleMask = [.titled, .closable, .fullSizeContentView]
    window.titleVisibility = .hidden
    window.titlebarAppearsTransparent = true
    window.titlebarSeparatorStyle = .none
    window.backgroundColor = .nightrSurface
    host.view.layoutSubtreeIfNeeded()
    window.contentMinSize = .zero
    window.setFrame(NSRect(x: window.frame.minX, y: window.frame.minY,
                           width: SettingsLayout.width, height: SettingsLayout.bodyHeight), display: false)
    window.isReleasedWhenClosed = false
    return window
}

@MainActor func makeMenuPopover<Content: View>(hosting content: Content) -> NSPopover {
    let popover = NSPopover()
    popover.behavior = .transient
    // Complete a close before Settings opens, including during rapid handoffs.
    popover.animates = false

    let host = NSHostingController(rootView: content
        .fixedSize(horizontal: false, vertical: true)
        .onGeometryChange(for: CGSize.self, of: \.size) { [weak popover] size in
            let fitted = CGSize(width: ceil(size.width), height: ceil(size.height))
            guard let popover, fitted.width > 0, fitted.height > 0, fitted != popover.contentSize else { return }
            popover.contentSize = fitted
        })
    let initialSize = host.view.fittingSize
    host.view.frame.size = initialSize
    popover.contentViewController = host
    popover.contentSize = initialSize
    return popover
}

private struct PopoverHost: View {
    @ObservedObject var model: AppModel
    let setup: () -> Void
    let setupHelper: () -> Void
    let settings: () -> Void

    var body: some View {
        NightrPopover(status: model.status, error: model.error, helperStatus: model.helperState, command: { model.command($0) },
                      settings: settings, setup: setup, setupHelper: setupHelper,
                      quit: { model.quit() }, wifiSettings: { DesktopSetup.systemWiFi() })
    }
}
#endif
