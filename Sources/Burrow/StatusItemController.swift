import AppKit
import BurrowCore

/// Owns the menu bar icon and its native NSMenu. The menu is rebuilt from the
/// current config every time it opens, so file edits show up immediately.
@MainActor
final class StatusItemController: NSObject, NSMenuDelegate {
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let configStore: ConfigStore
    private let onOpen: () -> Void
    private let onQuit: () -> Void

    init(configStore: ConfigStore, onOpen: @escaping () -> Void, onQuit: @escaping () -> Void) {
        self.configStore = configStore
        self.onOpen = onOpen
        self.onQuit = onQuit
        super.init()

        if let button = statusItem.button {
            let image = NSImage(systemSymbolName: "hare", accessibilityDescription: "Burrow")
            image?.isTemplate = true
            button.image = image
            button.toolTip = "Burrow"
        }
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.delegate = self
        statusItem.menu = menu
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let config = configStore.config

        if let error = configStore.loadError {
            let item = NSMenuItem(title: "Config error: using last good config", action: nil, keyEquivalent: "")
            item.image = NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: "Error")
            item.toolTip = error.description
            item.isEnabled = false
            menu.addItem(item)
            for line in error.description.split(separator: "\n").prefix(3) {
                menu.addItem(placeholder("  " + line, indent: 1))
            }
            let reveal = NSMenuItem(title: "Show Config File in Finder", action: #selector(revealConfig), keyEquivalent: "")
            reveal.target = self
            menu.addItem(reveal)
            menu.addItem(.separator())
        }

        // Toggling projects arrives with the SSH engine (milestone 3).
        menu.addItem(.sectionHeader(title: "Projects"))
        if config.projects.isEmpty {
            menu.addItem(placeholder("No projects yet"))
        } else {
            for project in config.projects {
                let enabled = project.tunnels.filter(\.enabled).count
                let item = placeholder(project.name)
                item.toolTip = "\(enabled) of \(project.tunnels.count) tunnels enabled"
                menu.addItem(item)
            }
        }
        menu.addItem(.separator())

        menu.addItem(.sectionHeader(title: "Machines"))
        if config.machines.isEmpty {
            menu.addItem(placeholder("No machines yet"))
        } else {
            for machine in config.machines {
                let item = placeholder(machine.name)
                item.image = NSImage(systemSymbolName: "circle", accessibilityDescription: "Idle")
                item.toolTip = "Idle"
                menu.addItem(item)
            }
        }
        menu.addItem(.separator())

        let open = NSMenuItem(title: "Open Burrow…", action: #selector(openBurrow), keyEquivalent: ",")
        open.target = self
        menu.addItem(open)

        let quit = NSMenuItem(title: "Quit Burrow", action: #selector(quitBurrow), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)
    }

    private func placeholder(_ title: String, indent: Int = 0) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        item.indentationLevel = indent
        return item
    }

    @objc private func openBurrow() { onOpen() }
    @objc private func quitBurrow() { onQuit() }

    @objc private func revealConfig() {
        NSWorkspace.shared.activateFileViewerSelecting([configStore.fileURL])
    }
}
