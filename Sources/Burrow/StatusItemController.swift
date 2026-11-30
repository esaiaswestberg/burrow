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
    private let onSettings: () -> Void
    private let onQuit: () -> Void

    init(configStore: ConfigStore, tunnelManager: TunnelManager,
         onOpen: @escaping () -> Void, onSettings: @escaping () -> Void, onQuit: @escaping () -> Void) {
        self.configStore = configStore
        self.tunnelManager = tunnelManager
        self.onOpen = onOpen
        self.onSettings = onSettings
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

    enum Badge {
        case warning, error

        var color: NSColor { self == .error ? .systemRed : .systemOrange }
    }

    /// Outline when idle, filled while any project is active. A red dot means
    /// something failed (a machine, a tunnel, the config file); an orange dot
    /// means tunnels were skipped because their port was taken, or a machine
    /// is reconnecting.
    private func updateIcon() {
        let active = !tunnelManager.activeProjectIDs.isEmpty
        let states = tunnelManager.tunnelStates.values
        let badge: Badge?
        if configStore.loadError != nil
            || tunnelManager.machineStates.values.contains(where: { if case .failed = $0 { true } else { false } })
            || states.contains(where: { if case .failed = $0 { true } else { false } }) {
            badge = .error
        } else if states.contains(where: { if case .conflict = $0 { true } else { false } })
                    || tunnelManager.machineStates.values.contains(where: {
                        switch $0 {
                        case .reconnecting, .waitingForNetwork: true
                        default: false
                        }
                    }) {
            badge = .warning
        } else {
            badge = nil
        }

        let description = ["Burrow", active ? "tunnels active" : nil,
                           badge == .error ? "problem" : badge == .warning ? "needs attention" : nil]
            .compactMap { $0 }.joined(separator: ", ")
        statusItem.button?.image = Self.icon(active: active, badge: badge, description: description)
    }

    static func icon(active: Bool, badge: Badge?, description: String) -> NSImage? {
        let symbol = BurrowGlyph.image(active: active, accessibilityDescription: description)
        guard let badge else { return symbol }

        // A template image can't carry colour, so draw the hare in the menu
        // bar's label colour ourselves (resolved per appearance at draw time),
        // then punch out a corner and add the dot.
        let size = NSSize(width: symbol.size.width + 3, height: max(symbol.size.height, 16))
        let image = NSImage(size: size, flipped: false) { rect in
            let glyph = NSRect(x: 0, y: (rect.height - symbol.size.height) / 2,
                               width: symbol.size.width, height: symbol.size.height)
            symbol.draw(in: glyph)
            NSColor.labelColor.set()
            glyph.fill(using: .sourceAtop)

            let dot = NSRect(x: rect.maxX - 7, y: 1, width: 7, height: 7)
            NSGraphicsContext.current?.compositingOperation = .clear
            NSBezierPath(ovalIn: dot.insetBy(dx: -1.5, dy: -1.5)).fill()
            NSGraphicsContext.current?.compositingOperation = .sourceOver
            badge.color.setFill()
            NSBezierPath(ovalIn: dot).fill()
            return true
        }
        image.accessibilityDescription = description
        return image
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

        let warnings = configStore.warnings
        if !warnings.isEmpty {
            let item = NSMenuItem(title: "\(warnings.count) config warning\(warnings.count == 1 ? "" : "s")",
                                  action: nil, keyEquivalent: "")
            item.image = symbol("exclamationmark.triangle", color: .secondaryLabelColor)
            let submenu = NSMenu()
            for warning in warnings {
                let line = disabled(warning.description)
                line.toolTip = warning.description
                submenu.addItem(line)
            }
            submenu.addItem(.separator())
            submenu.addItem(action("Show Config File in Finder", #selector(revealConfig)))
            item.submenu = submenu
            menu.addItem(item)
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
        open.keyEquivalent = "o"
        menu.addItem(open)
        let settings = action("Settings…", #selector(openSettings))
        settings.keyEquivalent = ","
        menu.addItem(settings)
        if Updater.shared.isAvailable {
            let update = NSMenuItem(title: "Check for Updates…", action: #selector(Updater.checkForUpdates(_:)), keyEquivalent: "")
            update.target = Updater.shared
            menu.addItem(update)
        }
        let quit = action("Quit Burrow", #selector(quitBurrow))
        quit.keyEquivalent = "q"
        menu.addItem(quit)
    }

    /// "https://…" items that open the project's HTTPS domains (not wildcards).
    private func addSiteLinks(_ project: Project, config: BurrowConfig, to menu: NSMenu) {
        let https = config.preferences.localHTTPS
        guard https.enabled else { return }
        let routes = project.tunnels.filter { $0.enabled && $0.kindName == .local }.compactMap(\.https)
            + project.sites.filter(\.enabled).map(\.route)
        for route in routes {
            guard let url = route.url(httpsPort: https.httpsPort) else { continue }
            let item = action("https://" + route.displayName, #selector(openSite(_:)))
            item.indentationLevel = 1
            item.representedObject = url
            item.image = symbol("safari", color: .secondaryLabelColor)
            item.toolTip = "Open in your browser"
            menu.addItem(item)
        }
    }

    @objc private func openSite(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        NSWorkspace.shared.open(url)
    }

    private func addProject(_ project: Project, config: BurrowConfig, to menu: NSMenu) {
        let item = action(project.name, #selector(toggleProject(_:)))
        item.representedObject = project.id
        // Show the project's global hotkey on the right (letters and digits only;
        // NSMenuItem can't display named keys like F5 this way).
        if let text = project.hotkey, let hotkey = try? Hotkey(parsing: text), hotkey.key.count == 1 {
            item.keyEquivalent = hotkey.key
            var mask: NSEvent.ModifierFlags = []
            if hotkey.modifiers.contains(.control) { mask.insert(.control) }
            if hotkey.modifiers.contains(.option) { mask.insert(.option) }
            if hotkey.modifiers.contains(.shift) { mask.insert(.shift) }
            if hotkey.modifiers.contains(.command) { mask.insert(.command) }
            item.keyEquivalentModifierMask = mask
        }
        let enabled = project.tunnels.filter(\.enabled)
        // A project with only local sites (no tunnels) can still be turned on.
        item.isEnabled = !enabled.isEmpty || project.sites.contains(where: \.enabled)

        switch tunnelManager.status(of: project) {
        case .inactive:
            item.state = .off
            item.toolTip = enabled.isEmpty
                ? (project.sites.contains(where: \.enabled) ? "Click to serve its sites" : "No enabled tunnels")
                : "\(enabled.count) tunnel\(enabled.count == 1 ? "" : "s"): click to connect"
        case .starting:
            item.state = .mixed
            item.toolTip = "Connecting…"
        case .up:
            item.state = .on
            item.toolTip = "All \(enabled.count) tunnels up"
        case .degraded(let failed, let conflicts, let total):
            item.state = .on
            item.image = failed > 0
                ? symbol("xmark.octagon.fill", color: .systemRed)
                : symbol("exclamationmark.triangle.fill", color: .systemOrange)
            item.toolTip = [
                failed > 0 ? "\(failed) failed" : nil,
                conflicts > 0 ? "\(conflicts) skipped (port in use)" : nil,
            ].compactMap { $0 }.joined(separator: ", ") + " of \(total) tunnels"
        }
        menu.addItem(item)

        // Explain problems right under the project.
        guard tunnelManager.isActive(project.id) else { return }
        addSiteLinks(project, config: config, to: menu)
        for tunnel in enabled {
            let line: NSMenuItem
            switch tunnelManager.tunnelStates[tunnel.id] {
            case .conflict(let reason):
                line = disabled("\(tunnel.name) skipped: \(reason)", indent: 1)
                line.image = symbol("exclamationmark.triangle.fill", color: .systemOrange)
                line.toolTip = reason
            case .failed(let reason):
                line = disabled("\(tunnel.name) failed: \(reason)", indent: 1)
                line.image = symbol("xmark.circle.fill", color: .systemRed)
                line.toolTip = reason
            default:
                continue
            }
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
        case .reconnecting(let attempt, let reason):
            var title = "\(machine.name): reconnecting"
            if let next = tunnelManager.nextAttempt(for: machine.id), next > .now {
                let seconds = Int((next - .now).components.seconds) + 1
                title += " in \(seconds)s"
            }
            item = disabled(title + (attempt > 1 ? " (attempt \(attempt))" : "") + "…")
            item.image = symbol("arrow.triangle.2.circlepath", color: .systemOrange)
            item.toolTip = reason
        case .waitingForNetwork:
            item = disabled("\(machine.name): waiting for network…")
            item.image = symbol("wifi.slash", color: .systemOrange)
            item.toolTip = "Reconnects when the Mac is back online"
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
    @objc private func openSettings() { onSettings() }

    /// Pops the menu open, for the "open the menu" hotkey.
    func openMenu() {
        statusItem.button?.performClick(nil)
    }
    @objc private func quitBurrow() { onQuit() }

    @objc private func revealConfig() {
        NSWorkspace.shared.activateFileViewerSelecting([configStore.fileURL])
    }
}
