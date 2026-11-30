import AppKit
import BurrowCore

/// Owns the menu bar icon and its native NSMenu. The menu is rebuilt from the
/// current config and tunnel state every time it opens.
@MainActor
final class StatusItemController: NSObject, NSMenuDelegate {
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let configStore: ConfigStore
    private let tunnelManager: TunnelManager
    private let onOpen: () -> Void
    private let onQuit: () -> Void

    init(configStore: ConfigStore, tunnelManager: TunnelManager,
         onOpen: @escaping () -> Void, onQuit: @escaping () -> Void) {
        self.configStore = configStore
        self.tunnelManager = tunnelManager
        self.onOpen = onOpen
        self.onQuit = onQuit
        super.init()

        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.delegate = self
        statusItem.menu = menu
        statusItem.button?.toolTip = "Burrow"

        trackChanges { [weak self] in self?.updateIcon() }
    }

    // MARK: Icon

    /// Outline when idle, filled while any project is active.
    /// Warning and error badges come with collision detection (milestone 5).
    private func updateIcon() {
        let active = !tunnelManager.activeProjectIDs.isEmpty
        let image = NSImage(systemSymbolName: active ? "hare.fill" : "hare",
                            accessibilityDescription: active ? "Burrow, tunnels active" : "Burrow")
        image?.isTemplate = true
        statusItem.button?.image = image
    }

    // MARK: Menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let config = configStore.config

        if let error = configStore.loadError {
            let item = disabled("Config error: using last good config")
            item.image = symbol("exclamationmark.triangle.fill", color: .systemOrange)
            item.toolTip = error.description
            menu.addItem(item)
            for line in error.description.split(separator: "\n").prefix(3) {
                menu.addItem(disabled(String(line), indent: 1))
            }
            menu.addItem(action("Show Config File in Finder", #selector(revealConfig)))
            menu.addItem(.separator())
        }

        menu.addItem(.sectionHeader(title: "Projects"))
        if config.projects.isEmpty {
            menu.addItem(disabled("No projects yet"))
        }
        for project in config.projects {
            addProject(project, config: config, to: menu)
        }
        menu.addItem(.separator())

        menu.addItem(.sectionHeader(title: "Machines"))
        if config.machines.isEmpty {
            menu.addItem(disabled("No machines yet"))
        }
        for machine in config.machines {
            addMachine(machine, to: menu)
        }
        menu.addItem(.separator())

        let open = action("Open Burrow…", #selector(openBurrow))
        open.keyEquivalent = ","
        menu.addItem(open)
        let quit = action("Quit Burrow", #selector(quitBurrow))
        quit.keyEquivalent = "q"
        menu.addItem(quit)
    }

    private func addProject(_ project: Project, config: BurrowConfig, to menu: NSMenu) {
        let item = action(project.name, #selector(toggleProject(_:)))
        item.representedObject = project.id
        let enabled = project.tunnels.filter(\.enabled)
        item.isEnabled = !enabled.isEmpty

        switch tunnelManager.status(of: project) {
        case .inactive:
            item.state = .off
            item.toolTip = enabled.isEmpty
                ? "No enabled tunnels"
                : "\(enabled.count) tunnel\(enabled.count == 1 ? "" : "s"): click to connect"
        case .starting:
            item.state = .mixed
            item.toolTip = "Connecting…"
        case .up:
            item.state = .on
            item.toolTip = "All \(enabled.count) tunnels up"
        case .degraded(let failed, let total):
            item.state = .on
            item.image = symbol("exclamationmark.triangle.fill", color: .systemOrange)
            item.toolTip = "\(failed) of \(total) tunnels failed"
        }
        menu.addItem(item)

        // Explain failures right under the project.
        guard tunnelManager.isActive(project.id) else { return }
        for tunnel in enabled {
            guard case .failed(let reason) = tunnelManager.tunnelStates[tunnel.id] else { continue }
            let line = disabled("\(tunnel.name): \(reason)", indent: 1)
            line.toolTip = reason
            menu.addItem(line)
        }
    }

    private func addMachine(_ machine: Machine, to menu: NSMenu) {
        let item: NSMenuItem
        switch tunnelManager.machineStates[machine.id] {
        case nil:
            item = disabled(machine.name)
            item.image = symbol("circle", color: .tertiaryLabelColor)
            item.toolTip = "Idle"
        case .connecting:
            item = disabled("\(machine.name): connecting…")
            item.image = symbol("circle.dotted", color: .systemYellow)
        case .connected:
            item = disabled("\(machine.name): connected")
            item.image = symbol("circle.fill", color: .systemGreen)
        case .failed(let reason):
            item = disabled("\(machine.name): \(reason)")
            item.image = symbol("xmark.circle.fill", color: .systemRed)
            item.toolTip = reason
        }
        menu.addItem(item)
    }

    // MARK: Helpers

    private func action(_ title: String, _ selector: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: selector, keyEquivalent: "")
        item.target = self
        return item
    }

    private func disabled(_ title: String, indent: Int = 0) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        item.indentationLevel = indent
        return item
    }

    private func symbol(_ name: String, color: NSColor) -> NSImage? {
        let config = NSImage.SymbolConfiguration(paletteColors: [color])
        return NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(config)
    }

    // MARK: Actions

    @objc private func toggleProject(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? EntityID else { return }
        tunnelManager.toggle(id)
    }

    @objc private func openBurrow() { onOpen() }
    @objc private func quitBurrow() { onQuit() }

    @objc private func revealConfig() {
        NSWorkspace.shared.activateFileViewerSelecting([configStore.fileURL])
    }
}
