import BurrowCore
import SwiftUI

/// The configuration window: projects and machines in the sidebar, an
/// editor for the selected one, plus the port overview and logs.
struct MainView: View {
    @Bindable var model: MainViewModel

    var body: some View {
        NavigationSplitView {
            sidebar
                .navigationSplitViewColumnWidth(min: 200, ideal: 230)
        } detail: {
            detail
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .onAppear {
            model.startRefreshing()
            model.reloadSSHAliases()
        }
        .onDisappear { model.stopRefreshing() }
        .sheet(isPresented: $model.showingImport) {
            ImportSheet(model: model)
        }
        .sheet(isPresented: Binding(get: { model.onboarding != nil },
                                    set: { if !$0 { model.finishOnboarding() } })) {
            OnboardingView(model: model)
        }
        .alert("Save your changes?", isPresented: Binding(
            get: { model.pendingSelection != nil },
            set: { if !$0 { model.resolvePending(save: nil) } }
        )) {
            Button("Save") { model.resolvePending(save: true) }
            Button("Discard Changes", role: .destructive) { model.resolvePending(save: false) }
            Button("Cancel", role: .cancel) { model.resolvePending(save: nil) }
        } message: {
            Text("The item you're editing has changes that haven't been saved.")
        }
        .alert("Burrow", isPresented: Binding(get: { model.alert != nil }, set: { if !$0 { model.alert = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(model.alert ?? "")
        }
        .alert(deleteTitle, isPresented: Binding(get: { model.pendingDelete != nil },
                                                 set: { if !$0 { model.pendingDelete = nil } })) {
            Button("Delete", role: .destructive) { model.confirmDelete() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(model.pendingDelete.map(model.deleteMessage) ?? "")
        }
    }

    private var deleteTitle: String {
        switch model.pendingDelete {
        case .machine(let id): "Delete \(model.config.machine(id)?.name ?? "machine")?"
        case .project(let id): "Delete \(model.config.project(id)?.name ?? "project")?"
        default: "Delete?"
        }
    }

    // MARK: Sidebar

    private var sidebar: some View {
        List(selection: Binding(get: { model.selection }, set: { model.select($0) })) {
            Section("Projects") {
                ForEach(model.config.projects) { project in
                    SidebarRow(title: project.name, systemImage: "folder",
                               dot: projectDot(project), detail: "\(project.tunnels.filter(\.enabled).count) tunnels")
                        .tag(SidebarItem.project(project.id))
                        .contextMenu {
                            Button(model.tunnels.isActive(project.id) ? "Turn Off" : "Turn On") {
                                model.tunnels.toggle(project.id)
                            }
                            Button("Export…") { model.exportProject(project.id) }
                            Divider()
                            Button("Delete…", role: .destructive) { model.pendingDelete = .project(project.id) }
                        }
                }
                if model.config.projects.isEmpty {
                    Text("No projects yet").foregroundStyle(.secondary)
                }
            }
            Section("Machines") {
                ForEach(model.config.machines) { machine in
                    SidebarRow(title: machine.name, systemImage: "server.rack",
                               dot: machineDot(machine), detail: machineDetail(machine))
                        .tag(SidebarItem.machine(machine.id))
                        .contextMenu {
                            Button("Delete…", role: .destructive) { model.pendingDelete = .machine(machine.id) }
                        }
                }
                if model.config.machines.isEmpty {
                    Text("No machines yet").foregroundStyle(.secondary)
                }
            }
            Section("Overview") {
                Label("Port Overview", systemImage: "tablecells").tag(SidebarItem.ports)
                Label("Logs", systemImage: "text.alignleft").tag(SidebarItem.logs)
            }
        }
        .toolbar {
            ToolbarItem {
                Menu {
                    Button("New Project") { model.newProject() }
                    Button("New Machine") { model.newMachine() }
                    Divider()
                    Button("Import Machines from SSH Config…") { model.showingImport = true }
                    Button("Import Project…") { model.importProject() }
                } label: {
                    Label("Add", systemImage: "plus")
                }
                .help("Add a project or machine")
            }
        }
    }

    private func projectDot(_ project: Project) -> Color? {
        switch model.tunnels.status(of: project) {
        case .inactive: nil
        case .starting: .yellow
        case .up: .green
        case .degraded(let failed, _, _): failed > 0 ? .red : .orange
        }
    }

    private func machineDot(_ machine: Machine) -> Color? {
        switch model.tunnels.machineStates[machine.id] {
        case nil: nil
        case .connecting: .yellow
        case .connected: .green
        case .reconnecting, .waitingForNetwork: .orange
        case .failed: .red
        }
    }

    private func machineDetail(_ machine: Machine) -> String {
        switch machine.source {
        case .sshConfigAlias(let alias): alias
        case .manual(let host): host.hostname.isEmpty ? "no host" : host.hostname
        }
    }

    // MARK: Detail

    @ViewBuilder
    private var detail: some View {
        if let draft = model.machineDraft {
            MachineEditor(model: model, draft: draft)
                .id(draft.machine.id)
                .navigationTitle(draft.machine.name.isEmpty ? "Machine" : draft.machine.name)
        } else if let draft = model.projectDraft {
            ProjectEditor(model: model, draft: draft)
                .id(draft.project.id)
                .navigationTitle(draft.project.name.isEmpty ? "Project" : draft.project.name)
        } else if model.selection == .ports {
            PortOverview(model: model)
        } else if model.selection == .logs {
            LogsView(model: model)
        } else {
            ContentUnavailableView("Nothing selected", systemImage: "sidebar.left",
                                   description: Text("Pick a project or machine, or add one with +."))
                .navigationTitle("Burrow")
        }
    }
}

struct SidebarRow: View {
    let title: String
    let systemImage: String
    let dot: Color?
    let detail: String

    var body: some View {
        HStack {
            Label {
                VStack(alignment: .leading, spacing: 1) {
                    Text(title.isEmpty ? "Untitled" : title).lineLimit(1)
                    Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            } icon: {
                Image(systemName: systemImage)
            }
            Spacer(minLength: 4)
            if let dot {
                Circle().fill(dot).frame(width: 8, height: 8)
            }
        }
    }
}

/// Inline warning or error text under a field.
struct IssueText: View {
    let issues: [ConfigIssue]
    var extra: [String] = []

    var body: some View {
        let lines = issues.map { ($0.severity == .error, $0.message) } + extra.map { (false, $0) }
        if !lines.isEmpty {
            VStack(alignment: .leading, spacing: 2) {
                ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                    Label(line.1, systemImage: line.0 ? "xmark.octagon.fill" : "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(line.0 ? Color.red : Color.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }
}

/// Save and Revert buttons for an editor's toolbar area.
struct SaveBar: View {
    let isDirty: Bool
    let hasErrors: Bool
    let isNew: Bool
    let save: () -> Void
    let revert: () -> Void
    let delete: (() -> Void)?

    var body: some View {
        HStack {
            if let delete, !isNew {
                Button("Delete…", role: .destructive, action: delete)
            }
            Spacer()
            if hasErrors {
                Label("Fix the errors to save", systemImage: "xmark.octagon.fill")
                    .font(.callout).foregroundStyle(.red)
            } else if isDirty {
                Text(isNew ? "Not saved yet" : "Unsaved changes").font(.callout).foregroundStyle(.secondary)
            }
            Button(isNew ? "Cancel" : "Revert", action: revert)
                .disabled(!isDirty)
            Button(isNew ? "Create" : "Save", action: save)
                .keyboardShortcut("s", modifiers: .command)
                .buttonStyle(.borderedProminent)
                .disabled(!isDirty || hasErrors)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .background(.bar)
    }
}
