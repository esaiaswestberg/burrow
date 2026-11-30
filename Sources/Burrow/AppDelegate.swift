import AppKit
import BurrowCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let configStore = ConfigStore()
    private let logs = LogStore()
    private let prompts = PromptWindowController()
    private lazy var tunnelManager = TunnelManager(logs: logs, auth: makeAuth()) { [configStore] in configStore.config }
    private lazy var windowModel = MainViewModel(store: configStore, tunnels: tunnelManager)
    private lazy var windowController = MainWindowController(model: windowModel)
    private var statusItemController: StatusItemController?
    private var networkMonitor: NetworkMonitor?
    private lazy var notifier = Notifier(store: configStore, tunnels: tunnelManager)
    private lazy var localHTTPS = LocalHTTPS(ca: LocalCA(keys: KeychainRootKeyStore()), logs: logs)
    private lazy var localHTTPSController = LocalHTTPSWindowController(service: localHTTPS)
    private lazy var preferencesController = PreferencesWindowController(
        model: PreferencesModel(store: configStore, logs: logs),
        onLocalHTTPS: { [weak self] in self?.localHTTPSController.show() })
    /// Active projects, saved so they come back on the next launch.
    private static let activeProjectsKey = "activeProjects"

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Before the menus, which only offer updates when this build can update.
        Updater.shared.start()
        // Quit requests from macOS (the Dock, logout, restart) go through the
        // same path as the Quit menu items, so an open sheet can't block them.
        NSAppleEventManager.shared().setEventHandler(
            self, andSelector: #selector(handleQuitEvent(_:withReply:)),
            forEventClass: AEEventClass(kCoreEventClass), andEventID: AEEventID(kAEQuitApplication))
        NSApp.mainMenu = MainMenu.make()
        configStore.load()
        configStore.startWatching()

        // Apply config edits to active projects as soon as they load.
        var lastRevision = configStore.revision
        trackChanges { [configStore, tunnelManager] in
            let revision = configStore.revision
            if revision != lastRevision {
                lastRevision = revision
                tunnelManager.configDidChange()
                self.applyPreferences()
            }
        }
        tunnelManager.onEvent = { [notifier] event in notifier.handle(event) }

        // Local HTTPS follows the config, the active projects and tunnel states.
        _ = localHTTPSController
        trackChanges { [configStore, tunnelManager, localHTTPS] in
            localHTTPS.update(config: configStore.config, activeProjects: tunnelManager.activeProjectOrder,
                              tunnelStates: tunnelManager.tunnelStates)
            _ = tunnelManager.activeProjectIDs // activeProjectOrder isn't observed itself.
        }
        HotkeyRecorder.shared.logs = logs

        // Bring back what was active when Burrow last quit.
        let saved = UserDefaults.standard.stringArray(forKey: Self.activeProjectsKey) ?? []
        tunnelManager.onActiveProjectsChanged = { ids in
            UserDefaults.standard.set(ids.map(\.rawValue), forKey: Self.activeProjectsKey)
        }
        tunnelManager.restore(saved.map(EntityID.init(rawValue:)))

        // Connections often die during sleep or when the network changes;
        // check them right away instead of waiting for ssh's keepalives.
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [tunnelManager] _ in
            MainActor.assumeIsolated { tunnelManager.systemDidWake() }
        }
        networkMonitor = NetworkMonitor { [tunnelManager] available in
            tunnelManager.networkDidChange(available: available)
        }

        statusItemController = StatusItemController(
            configStore: configStore,
            tunnelManager: tunnelManager,
            onOpen: { [weak self] in self?.windowController.show() },
            onSettings: { [weak self] in self?.preferencesController.show() },
            onQuit: { AppDelegate.quit() }
        )
        applyPreferences()

        // First run with nothing set up: open the window with the guide.
        windowModel.startOnboardingIfNeeded()
        if windowModel.onboarding != nil { windowController.show() }
    }

    /// Login item and hotkeys follow the config; called at launch and on every change.
    private func applyPreferences() {
        let config = configStore.config
        if let problem = LoginItem.apply(config.preferences.launchAtLogin) {
            logs.add(.warning, problem)
        }

        var bindings: [HotkeyCenter.Binding] = []
        var used: Set<Hotkey> = []
        func add(_ text: String?, _ label: String, _ action: @escaping @MainActor () -> Void) {
            guard let text, let hotkey = try? Hotkey(parsing: text), used.insert(hotkey).inserted else { return }
            bindings.append(.init(hotkey: hotkey, label: label, action: action))
        }
        add(config.preferences.menuHotkey, "the Burrow menu") { [weak self] in self?.statusItemController?.openMenu() }
        for project in config.projects {
            add(project.hotkey, project.name) { [weak self] in self?.tunnelManager.toggle(project.id) }
        }
        HotkeyCenter.shared.register(bindings, logs: logs)
    }

    /// Answers ssh's login prompts through dialogs. Without the bundled
    /// helper, ssh runs in BatchMode and only agent keys work.
    private func makeAuth() -> AuthCoordinator? {
        guard let helper = AuthCoordinator.bundledHelperPath() else {
            logs.add(.error, "burrow-askpass is missing from the app bundle; password and passphrase prompts are off")
            return nil
        }
        do {
            let directory = ControlDirectory.default
            try directory.prepare()
            let auth = try AuthCoordinator(helperPath: helper, socketPath: "\(directory.path)/askpass", logs: logs)
            auth.presenter = prompts
            return auth
        } catch {
            logs.add(.error, "Couldn't start the prompt handler: \(error)")
            return nil
        }
    }

    /// Quits even while a sheet is open (the welcome guide, an import, an
    /// alert): AppKit refuses to terminate an app with an attached sheet.
    static func quit() {
        for window in NSApp.windows {
            while let sheet = window.attachedSheet {
                window.endSheet(sheet)
            }
        }
        NSApp.terminate(nil)
    }

    @objc func quit(_ sender: Any?) {
        Self.quit()
    }

    @objc private func handleQuitEvent(_ event: NSAppleEventDescriptor, withReply reply: NSAppleEventDescriptor) {
        Self.quit()
    }

    /// Close every tunnel before quitting, so no ssh processes are left behind.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !tunnelManager.machineStates.isEmpty else { return .terminateNow }
        // Whichever comes first: a clean shutdown, or 3 seconds. Then kill
        // anything still running and quit.
        let finish = OneShot { [tunnelManager] in
            tunnelManager.terminateNow()
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        Task { [tunnelManager] in
            await tunnelManager.shutdown()
            finish.fire()
        }
        Task {
            try? await Task.sleep(for: .seconds(3))
            finish.fire()
        }
        return .terminateLater
    }

    // MARK: Menus

    @objc func showLocalHTTPS(_ sender: Any?) {
        localHTTPSController.show()
    }

    @objc func showSettings(_ sender: Any?) {
        preferencesController.show()
    }

    @objc func importProject(_ sender: Any?) {
        windowController.show()
        windowModel.importProject()
    }

    @objc func exportProject(_ sender: Any?) {
        windowController.show()
        if case .project(let id)? = windowModel.selection {
            windowModel.exportProject(id)
        } else {
            windowModel.alert = "Select a project in the sidebar first."
        }
    }

    @objc func newProject(_ sender: Any?) {
        windowController.show()
        windowModel.newProject()
    }

    @objc func newMachine(_ sender: Any?) {
        windowController.show()
        windowModel.newMachine()
    }

    @objc func importFromSSHConfig(_ sender: Any?) {
        windowController.show()
        windowModel.showingImport = true
    }

    @objc func revealConfig(_ sender: Any?) {
        NSWorkspace.shared.activateFileViewerSelecting([configStore.fileURL])
    }

    /// Clicking the Dock icon (while visible) or re-launching the app opens the main window.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        windowController.show()
        return true
    }

    /// Closing the window returns Burrow to the menu bar; it keeps running.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }
}
