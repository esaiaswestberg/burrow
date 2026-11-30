import AppKit
import BurrowCore
import SwiftUI

/// Owns the configuration window and switches the Dock policy as it opens and closes.
@MainActor
final class MainWindowController: NSObject, NSWindowDelegate {
    private var window: NSWindow?
    private let model = MainViewModel()

    func show() {
        let window = self.window ?? makeWindow()
        self.window = window
        WindowPresence.shared.opened(window)
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    func windowWillClose(_ notification: Notification) {
        if let window { WindowPresence.shared.closed(window) }
    }

    private func makeWindow() -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 900, height: 560),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = BurrowInfo.name
        window.isReleasedWhenClosed = false
        window.contentMinSize = NSSize(width: 640, height: 400)
        let hosting = NSHostingController(rootView: MainView(model: model))
        // Only enforce SwiftUI's minimum size. The default (.preferredContentSize)
        // shrinks the window to its smallest fitting size on first open.
        hosting.sizingOptions = [.minSize]
        window.contentViewController = hosting
        window.setContentSize(NSSize(width: 900, height: 560))
        window.center()
        window.setFrameAutosaveName("MainWindow")
        window.delegate = self
        return window
    }
}
