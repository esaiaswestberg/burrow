import AppKit
import BurrowCore
import SwiftUI

/// Owns the configuration window and switches the Dock policy as it opens and closes.
@MainActor
final class MainWindowController: NSObject, NSWindowDelegate {
    private var window: NSWindow?
    private let model: MainViewModel

    init(model: MainViewModel) {
        self.model = model
    }

    func show() {
        let window = self.window ?? makeWindow()
        self.window = window
        WindowPresence.shared.opened(window)
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    /// Don't lose unsaved edits by closing the window.
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard model.hasUnsavedChanges else { return true }
        let alert = NSAlert()
        alert.messageText = "Save your changes before closing?"
        alert.informativeText = "The item you're editing has changes that haven't been saved."
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Discard Changes")
        alert.beginSheetModal(for: sender) { [weak self] response in
            guard let self else { return }
            switch response {
            case .alertFirstButtonReturn:
                if self.model.save() { sender.close() }
            case .alertThirdButtonReturn:
                self.model.revert()
                sender.close()
            default:
                break
            }
        }
        return false
    }

    func windowWillClose(_ notification: Notification) {
        if let window { WindowPresence.shared.closed(window) }
    }

    private func makeWindow() -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1000, height: 680),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = BurrowInfo.name
        window.isReleasedWhenClosed = false
        window.contentMinSize = NSSize(width: 760, height: 480)
        let hosting = NSHostingController(rootView: MainView(model: model))
        // Only enforce SwiftUI's minimum size. The default (.preferredContentSize)
        // shrinks the window to its smallest fitting size on first open.
        hosting.sizingOptions = [.minSize]
        window.contentViewController = hosting
        window.setContentSize(NSSize(width: 1000, height: 680))
        window.center()
        window.setFrameAutosaveName("MainWindow")
        window.delegate = self
        return window
    }
}
