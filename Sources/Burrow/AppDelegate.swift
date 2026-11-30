import AppKit
import BurrowCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let configStore = ConfigStore()
    private lazy var tunnelManager = TunnelManager { [configStore] in configStore.config }
    private let windowController = MainWindowController()
    private var statusItemController: StatusItemController?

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

        statusItemController = StatusItemController(
            configStore: configStore,
            tunnelManager: tunnelManager,
            onOpen: { [weak self] in self?.windowController.show() },
            onQuit: { NSApp.terminate(nil) }
        )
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
