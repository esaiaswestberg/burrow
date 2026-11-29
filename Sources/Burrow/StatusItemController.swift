import AppKit

/// Owns the menu bar icon and its native NSMenu.
@MainActor
final class StatusItemController: NSObject {
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let onOpen: () -> Void
    private let onQuit: () -> Void

    init(onOpen: @escaping () -> Void, onQuit: @escaping () -> Void) {
        self.onOpen = onOpen
        self.onQuit = onQuit
        super.init()

        if let button = statusItem.button {
            let image = NSImage(systemSymbolName: "hare", accessibilityDescription: "Burrow")
            image?.isTemplate = true
            button.image = image
            button.toolTip = "Burrow"
        }
        statusItem.menu = makeMenu()
    }

    private func makeMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false

        // Placeholders until projects and machines are loaded from config (milestone 2+).
        menu.addItem(.sectionHeader(title: "Projects"))
        menu.addItem(placeholder("No projects yet"))
        menu.addItem(.separator())
        menu.addItem(.sectionHeader(title: "Machines"))
        menu.addItem(placeholder("No machines yet"))
        menu.addItem(.separator())

        let open = NSMenuItem(title: "Open Burrow…", action: #selector(openBurrow), keyEquivalent: ",")
        open.target = self
        menu.addItem(open)

        let quit = NSMenuItem(title: "Quit Burrow", action: #selector(quitBurrow), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)

        return menu
    }

    private func placeholder(_ title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }

    @objc private func openBurrow() { onOpen() }
    @objc private func quitBurrow() { onQuit() }
}
