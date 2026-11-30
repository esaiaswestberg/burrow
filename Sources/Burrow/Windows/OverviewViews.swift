import AppKit
import BurrowCore
import SwiftUI

// MARK: Import

/// Picks Host aliases from ~/.ssh/config to add as machines.
struct ImportSheet: View {
    @Bindable var model: MainViewModel
    @Environment(\.dismiss) private var dismiss

    private var available: [(alias: String, imported: Bool)] {
        let used = Set(model.config.machines.compactMap { machine -> String? in
            if case .sshConfigAlias(let alias) = machine.source { alias } else { nil }
        })
        return model.sshAliases.map { ($0, used.contains($0)) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Import from ~/.ssh/config").font(.headline)
            Text("Each host becomes a machine that uses your ssh config for its user, port, keys and jump host.")
                .font(.callout).foregroundStyle(.secondary)
            let hosts = available
            if hosts.isEmpty {
                ContentUnavailableView("No hosts found", systemImage: "doc.text.magnifyingglass",
                                       description: Text("~/.ssh/config has no Host entries (wildcards don't count)."))
                    .frame(height: 160)
            } else {
                List(hosts, id: \.alias) { host in
                    Toggle(isOn: Binding(
                        get: { host.imported || model.importChoices.contains(host.alias) },
                        set: { on in
                            if on { model.importChoices.insert(host.alias) } else { model.importChoices.remove(host.alias) }
                        }
                    )) {
                        HStack {
                            Text(host.alias)
                            if host.imported { Text("already added").font(.caption).foregroundStyle(.secondary) }
                        }
                    }
                    .disabled(host.imported)
                }
                .frame(minHeight: 200)
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                Button("Import \(model.importChoices.count) Host\(model.importChoices.count == 1 ? "" : "s")") {
                    model.importAliases(hosts.map(\.alias).filter(model.importChoices.contains))
                    model.importChoices = []
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .disabled(model.importChoices.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 440)
        .onAppear { model.reloadSSHAliases() }
    }
}

// MARK: Port overview

/// Every tunnel across all projects, with conflicts and current owners.
struct PortOverview: View {
    @Bindable var model: MainViewModel

    struct PortRow: Identifiable {
        let id: EntityID
        var project: String
        var tunnel: String
        var machine: String
        var kind: String
        var listen: String
        var port: Int
        var target: String
        /// `https://…` for tunnels and sites served over HTTPS.
        var domain: String
        var status: String
        var notes: String
        var noteIsProblem: Bool
    }

    private var rows: [PortRow] {
        let config = model.config
        let all = config.projects.flatMap { project in project.tunnels.map { (project, $0) } }
        let tunnels = all.map { project, tunnel in
            let endpoint = CollisionEngine.endpoint(of: tunnel)
            var notes: [String] = []
            var problem = false
            // Other tunnels anywhere that want the same port (only one can be up at a time).
            let clashes = all.filter { $0.1.id != tunnel.id && $0.1.enabled && CollisionEngine.collide($0.1, tunnel) }
            if tunnel.enabled, !clashes.isEmpty {
                notes.append("Same port as " + clashes.prefix(3).map { "\($0.1.name) (\($0.0.name))" }.joined(separator: ", "))
                problem = clashes.contains { $0.0.id == project.id }
            }
            let state = model.tunnels.isActive(project.id) ? model.tunnels.tunnelStates[tunnel.id] : nil
            if state != .up, let owner = model.otherOwners(of: tunnel).first {
                notes.append("In use by \(owner)")
                problem = true
            }
            let status: String
            switch state {
            case nil: status = tunnel.enabled ? "Off" : "Disabled"
            case .starting: status = "Starting"
            case .up: status = "Up"
            case .conflict(let reason):
                status = "Skipped"
                notes.append(reason)
                problem = true
            case .failed(let reason):
                status = "Failed"
                notes.append(reason)
                problem = true
            }
            return PortRow(
                id: tunnel.id, project: project.name, tunnel: tunnel.name,
                machine: config.machine(tunnel.machineID)?.name ?? "Missing",
                kind: tunnel.kindName.label, listen: endpoint.side == .local ? "This Mac" : "Server",
                port: tunnel.port, target: tunnel.target?.description ?? "SOCKS",
                domain: tunnel.https.map { "https://" + $0.displayName } ?? "",
                status: status, notes: notes.joined(separator: "; "), noteIsProblem: problem
            )
        }
        // Local sites: a port on this Mac, served over HTTPS while the project is on.
        let sites = config.projects.flatMap { project in
            project.sites.map { site in
                PortRow(id: site.id, project: project.name, tunnel: site.displayName, machine: "—",
                        kind: "Site", listen: "This Mac", port: site.port, target: "—",
                        domain: "https://" + site.route.displayName,
                        status: !site.enabled ? "Disabled" : model.tunnels.isActive(project.id) ? "Served" : "Off",
                        notes: "", noteIsProblem: false)
            }
        }
        return (tunnels + sites).sorted(using: model.portSortOrder)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Table(rows, sortOrder: $model.portSortOrder) {
                TableColumn("Port", value: \.port) { Text(String($0.port)).monospacedDigit() }
                    .width(min: 50, ideal: 60)
                TableColumn("Where", value: \.listen).width(min: 55, ideal: 65)
                TableColumn("Tunnel", value: \.tunnel).width(min: 60, ideal: 100)
                TableColumn("Project", value: \.project).width(min: 60, ideal: 100)
                TableColumn("Machine", value: \.machine).width(min: 60, ideal: 100)
                TableColumn("Target", value: \.target).width(min: 60, ideal: 120)
                TableColumn("Domain", value: \.domain) { row in
                    Text(row.domain).help(row.domain)
                }
                .width(min: 60, ideal: 140)
                TableColumn("Status", value: \.status) { row in
                    Text(row.status).foregroundStyle(row.status == "Up" || row.status == "Served" ? .green
                                                     : row.status == "Failed" ? .red : .primary)
                }
                .width(min: 60, ideal: 70)
                TableColumn("Notes", value: \.notes) { row in
                    Text(row.notes).foregroundStyle(row.noteIsProblem ? .orange : .secondary).help(row.notes)
                }
                .width(min: 120, ideal: 260)
            }
            Text("Same-port tunnels in different projects are fine as long as only one is on at a time.")
                .font(.caption).foregroundStyle(.secondary).padding(8)
        }
        .navigationTitle("Port Overview")
    }
}

// MARK: Logs

/// Burrow's events and ssh's messages, filterable.
struct LogsView: View {
    @Bindable var model: MainViewModel

    private var logs: LogStore { model.tunnels.logs }
    private var machines: [Machine] { model.config.machines }

    private var entries: [LogStore.Entry] {
        logs.entries.filter { entry in
            if let wanted = model.logMachine, entry.machineID != wanted { return false }
            if model.logProblemsOnly, entry.level == .info { return false }
            if !model.logSearch.isEmpty, !entry.message.localizedCaseInsensitiveContains(model.logSearch) { return false }
            return true
        }
    }

    private func name(_ id: EntityID?) -> String {
        guard let id else { return "Burrow" }
        return machines.first { $0.id == id }?.name ?? id.rawValue
    }

    var body: some View {
        let shown = entries
        VStack(spacing: 0) {
            HStack {
                Picker("Show", selection: $model.logMachine) {
                    Text("Everything").tag(EntityID??.none)
                    Text("Burrow").tag(EntityID??.some(nil))
                    ForEach(machines) { Text($0.name).tag(EntityID??.some($0.id)) }
                }
                .fixedSize()
                Toggle("Warnings and errors only", isOn: $model.logProblemsOnly)
                Spacer()
                TextField("Search", text: $model.logSearch).textFieldStyle(.roundedBorder).frame(width: 180)
                Button("Copy") { copy(shown) }.help("Copy the shown lines")
            }
            .padding(10)
            Divider()
            ScrollViewReader { proxy in
                List(shown) { entry in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(entry.date.formatted(date: .omitted, time: .standard))
                            .foregroundStyle(.secondary).monospacedDigit()
                        Image(systemName: icon(entry.level)).foregroundStyle(color(entry.level))
                        Text(name(entry.machineID)).foregroundStyle(.secondary).frame(width: 110, alignment: .leading).lineLimit(1)
                        Text(entry.message).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    }
                    .font(.system(.callout, design: .monospaced))
                    .id(entry.id)
                }
                .onChange(of: logs.entries.count) {
                    if let last = shown.last { proxy.scrollTo(last.id, anchor: .bottom) }
                }
                .overlay {
                    if shown.isEmpty {
                        ContentUnavailableView("No log lines", systemImage: "text.alignleft",
                                               description: Text("Connection events and ssh messages show up here."))
                    }
                }
            }
        }
        .navigationTitle("Logs")
    }

    private func icon(_ level: LogStore.Entry.Level) -> String {
        switch level {
        case .info: "info.circle"
        case .warning: "exclamationmark.triangle.fill"
        case .error: "xmark.octagon.fill"
        }
    }

    private func color(_ level: LogStore.Entry.Level) -> Color {
        switch level {
        case .info: .secondary
        case .warning: .orange
        case .error: .red
        }
    }

    private func copy(_ entries: [LogStore.Entry]) {
        let text = entries.map { entry in
            "\(entry.date.formatted(date: .numeric, time: .standard))  \(name(entry.machineID))  \(entry.message)"
        }.joined(separator: "\n")
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}
