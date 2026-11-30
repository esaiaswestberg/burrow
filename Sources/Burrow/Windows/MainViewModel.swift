import AppKit
import BurrowCore
import Observation

/// What the sidebar can show.
enum SidebarItem: Hashable {
    case project(EntityID)
    case machine(EntityID)
    case ports
    case logs
}

/// State for the main window: what's selected, the machine or project being
/// edited (as a draft that's only written on Save), and pending questions.
@MainActor @Observable
final class MainViewModel {
    let store: ConfigStore
    let tunnels: TunnelManager

    private(set) var selection: SidebarItem?
    private(set) var machineDraft: MachineDraft?
    private(set) var projectDraft: ProjectDraft?

    /// Set when the user picks another item while the current one has unsaved changes.
    var pendingSelection: SidebarItem?
    var showingImport = false
    /// Shown as an alert, e.g. when saving fails.
    var alert: String?
    /// Confirm-before-delete question.
    var pendingDelete: SidebarItem?

    /// View state that has to outlive SwiftUI rebuilding the views (there's
    /// no @State with the Command Line Tools toolchain).
    var importChoices: Set<String> = []
    var portSortOrder = [KeyPathComparator(\PortOverview.PortRow.port)]
    var logMachine: EntityID?? = .none
    var logProblemsOnly = false
    var logSearch = ""
    /// Host aliases from ~/.ssh/config, read when the window opens.
    private(set) var sshAliases: [String] = []

    func reloadSSHAliases() {
        sshAliases = SSHConfigReader.hostAliases()
    }

    /// Other programs' listening sockets, refreshed while the window is open,
    /// for the editors' "port in use" markers.
    private(set) var listeners: [PortListener] = []
    @ObservationIgnored private var refresh: Task<Void, Never>?

    init(store: ConfigStore, tunnels: TunnelManager) {
        self.store = store
        self.tunnels = tunnels
        if let first = store.config.projects.first {
            apply(.project(first.id))
        } else if let first = store.config.machines.first {
            apply(.machine(first.id))
        } else {
            apply(.ports)
        }
    }

    var config: BurrowConfig { store.config }

    var hasUnsavedChanges: Bool {
        machineDraft?.isDirty == true || projectDraft?.isDirty == true
    }

    // MARK: Selection

    /// Selects an item, asking first if the current one has unsaved changes.
    func select(_ item: SidebarItem?) {
        guard item != selection else { return }
        if hasUnsavedChanges {
            pendingSelection = item
            return
        }
        apply(item)
    }

    /// Answers the unsaved-changes question.
    func resolvePending(save: Bool?) {
        guard let next = pendingSelection else { return }
        pendingSelection = nil
        switch save {
        case true?:
            if self.save() { apply(next) }
        case false?:
            apply(next)
        case nil:
            break // Cancel: stay.
        }
    }

    private func apply(_ item: SidebarItem?) {
        selection = item
        machineDraft = nil
        projectDraft = nil
        switch item {
        case .machine(let id):
            if let machine = config.machine(id) { machineDraft = MachineDraft(machine, isNew: false) }
        case .project(let id):
            if let project = config.project(id) { projectDraft = ProjectDraft(project, isNew: false) }
        default:
            break
        }
    }

    // MARK: Creating

    func newMachine() {
        guard !hasUnsavedChanges else {
            alert = "Save or revert your changes first."
            return
        }
        let id = config.unusedID(preferring: "machine")
        let machine = Machine(id: id, name: "New Machine", source: .manual(.init(hostname: "")))
        selection = nil
        projectDraft = nil
        machineDraft = MachineDraft(machine, isNew: true)
    }

    func newProject() {
        guard !hasUnsavedChanges else {
            alert = "Save or revert your changes first."
            return
        }
        let id = config.unusedID(preferring: "project")
        selection = nil
        machineDraft = nil
        projectDraft = ProjectDraft(Project(id: id, name: "New Project"), isNew: true)
    }

    /// Adds machines for ~/.ssh/config aliases.
    func importAliases(_ aliases: [String]) {
        var edited = config
        var lastID: EntityID?
        for alias in aliases {
            let id = edited.unusedID(preferring: alias)
            edited.upsert(Machine(id: id, name: alias, source: .sshConfigAlias(alias)))
            lastID = id
        }
        guard write(edited) else { return }
        if let lastID { apply(.machine(lastID)) }
    }

    // MARK: Saving

    /// Writes the current draft. Returns false (and explains) if it can't.
    @discardableResult
    func save() -> Bool {
        var edited = config
        if let draft = machineDraft {
            edited.upsert(draft.machine)
            guard write(edited) else { return false }
            draft.didSave()
            selection = .machine(draft.machine.id)
            return true
        }
        if let draft = projectDraft {
            if let problem = draft.commitTexts() {
                alert = problem
                return false
            }
            edited.upsert(draft.project)
            guard write(edited) else { return false }
            draft.didSave()
            selection = .project(draft.project.id)
            return true
        }
        return true
    }

    func revert() {
        if let draft = machineDraft {
            draft.isNew ? apply(selection) : apply(.machine(draft.machine.id))
        } else if let draft = projectDraft {
            draft.isNew ? apply(selection) : apply(.project(draft.project.id))
        }
    }

    private func write(_ edited: BurrowConfig) -> Bool {
        do {
            try store.save(edited)
            return true
        } catch {
            alert = "Couldn't save:\n\(error.description)"
            return false
        }
    }

    // MARK: Deleting

    func confirmDelete() {
        guard let item = pendingDelete else { return }
        pendingDelete = nil
        var edited = config
        switch item {
        case .machine(let id):
            edited.removeMachine(id)
            tunnels.auth?.keychain.deleteAll(for: id)
        case .project(let id):
            if tunnels.isActive(id) { tunnels.setActive(id, false) }
            edited.removeProject(id)
        default:
            return
        }
        machineDraft = nil
        projectDraft = nil
        guard write(edited) else { return }
        apply(edited.projects.first.map { .project($0.id) } ?? edited.machines.first.map { .machine($0.id) } ?? .ports)
    }

    /// What deleting would break, for the confirmation.
    func deleteMessage(for item: SidebarItem) -> String {
        switch item {
        case .machine(let id):
            let users = config.tunnels(using: id)
            let saved = tunnels.auth?.keychain.contains(id, .password) == true
                || tunnels.auth?.keychain.contains(id, .passphrase) == true
            var parts: [String] = []
            if !users.isEmpty {
                let names = users.prefix(4).map { "\($0.tunnel.name) (\($0.project.name))" }.joined(separator: ", ")
                parts.append("\(users.count) tunnel\(users.count == 1 ? "" : "s") use this machine and will stop working: \(names).")
            }
            if saved { parts.append("Its saved password or passphrase is removed from Keychain.") }
            return parts.isEmpty ? "This can't be undone." : parts.joined(separator: " ")
        case .project(let id):
            return tunnels.isActive(id) ? "Its tunnels are closed first. This can't be undone." : "This can't be undone."
        default:
            return ""
        }
    }

    // MARK: Live port data

    func startRefreshing() {
        guard refresh == nil else { return }
        refresh = Task { [weak self] in
            while !Task.isCancelled {
                let found = await Task.detached { PortScanner.listeners() }.value
                self?.listeners = found
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    func stopRefreshing() {
        refresh?.cancel()
        refresh = nil
    }

    /// Who else listens on a tunnel's local port right now (not Burrow).
    func otherOwners(of tunnel: Tunnel) -> [PortListener] {
        PortScanner.owners(of: CollisionEngine.endpoint(of: tunnel), in: listeners, excluding: tunnels.masterPIDs)
    }
}
