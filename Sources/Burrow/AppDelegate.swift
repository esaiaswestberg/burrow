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
    /// Active projects, saved so they come back on the next launch.
    private static let activeProjectsKey = "activeProjects"

    func applicationDidFinishLaunching(_ notification: Notification) {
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
            }
        }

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
            onQuit: { NSApp.terminate(nil) }
        )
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

    // MARK: File menu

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
