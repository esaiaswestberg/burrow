import AppKit

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let windowController = MainWindowController()
    private var statusItemController: StatusItemController?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.mainMenu = MainMenu.make()
        statusItemController = StatusItemController(
            onOpen: { [weak self] in self?.windowController.show() },
            onQuit: { NSApp.terminate(nil) }
        )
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
