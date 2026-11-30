import BurrowCore
import SwiftUI

struct ProjectEditor: View {
    let model: MainViewModel
    @Bindable var draft: ProjectDraft

    var body: some View {
        let issues = EntityIssues.of(project: draft.effectiveProject, in: model.config)
        VStack(spacing: 0) {
            Form {
                Section {
                    TextField("Name", text: $draft.project.name)
                    IssueText(issues: issues.fields["name"] ?? [])
                    LabeledContent("Hotkey") {
                        HotkeyField(id: "project-\(draft.project.id)", value: draft.project.hotkey,
                                    onChange: { draft.project.hotkey = $0 },
                                    failure: HotkeyCenter.shared.failures[draft.project.name])
                    }
                    IssueText(issues: issues.fields["hotkey"] ?? [])
                    if !draft.isNew {
                        Toggle(isOn: Binding(
                            get: { model.tunnels.isActive(draft.project.id) },
                            set: { model.tunnels.setActive(draft.project.id, $0) }
                        )) {
                            VStack(alignment: .leading) {
                                Text("Active")
                                Text(statusLine).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        .disabled(draft.isDirty && !model.tunnels.isActive(draft.project.id))
                        .help(draft.isDirty ? "Save first; the saved version is what connects." : "")
                    }
                }

                Section {
                    if draft.project.tunnels.isEmpty {
                        Text("No tunnels yet.").foregroundStyle(.secondary)
                    }
                    ForEach(draft.project.tunnels) { tunnel in
                        TunnelCard(model: model, draft: draft, tunnelID: tunnel.id,
                                   issues: issues.tunnels[tunnel.id] ?? [:])
                    }
                } header: {
                    HStack {
                        Text("Tunnels")
                        Spacer()
                        Button("Add Tunnel") {
                            draft.addTunnel(machineID: draft.project.tunnels.last?.machineID ?? model.config.machines.first?.id,
                                            in: model.config)
                        }
                        .disabled(model.config.machines.isEmpty)
                        .help(model.config.machines.isEmpty ? "Add a machine first" : "")
                    }
                }

                Section("Hooks") {
                    TextField("When up, run", text: Binding(
                        get: { draft.project.hooks.onUp ?? "" },
                        set: { draft.project.hooks.onUp = $0.isEmpty ? nil : $0 }
                    ), prompt: Text("open http://localhost:8080"))
                    TextField("When down, run", text: Binding(
                        get: { draft.project.hooks.onDown ?? "" },
                        set: { draft.project.hooks.onDown = $0.isEmpty ? nil : $0 }
                    ), prompt: Text("Shell command"))
                    Text("Commands run with zsh once every enabled tunnel is up, or after the project is turned off.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)

            SaveBar(isDirty: draft.isDirty, hasErrors: issues.hasErrors, isNew: draft.isNew,
                    save: { model.save() }, revert: { model.revert() },
                    delete: { model.pendingDelete = .project(draft.project.id) })
        }
    }

    private var statusLine: String {
        switch model.tunnels.status(of: draft.project) {
        case .inactive: "Off"
        case .starting: "Connecting…"
        case .up: "All tunnels up"
        case .degraded(let failed, let conflicts, let total):
            [failed > 0 ? "\(failed) failed" : nil, conflicts > 0 ? "\(conflicts) skipped" : nil]
                .compactMap { $0 }.joined(separator: ", ") + " of \(total)"
        }
    }
}

/// One tunnel's settings, with warnings right below it.
private struct TunnelCard: View {
    let model: MainViewModel
    @Bindable var draft: ProjectDraft
    let tunnelID: EntityID
    let issues: [String: [ConfigIssue]]

    private var index: Int? { draft.project.tunnels.firstIndex { $0.id == tunnelID } }

    var body: some View {
        if let index {
            let tunnel = draft.project.tunnels[index]
            let binding = $draft.project.tunnels[index]
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Toggle("", isOn: binding.enabled).labelsHidden().help("Start with the project")
                    TextField("Name", text: binding.name).textFieldStyle(.roundedBorder).frame(minWidth: 120)
                    Picker("", selection: Binding(get: { tunnel.kindName }, set: { draft.setKind($0, of: tunnelID) })) {
                        ForEach(Tunnel.KindName.allCases) { Text($0.label).tag($0) }
                    }
                    .labelsHidden().fixedSize()
                    Picker("", selection: binding.machineID) {
                        ForEach(model.config.machines) { Text($0.name).tag($0.id) }
                        if model.config.machine(tunnel.machineID) == nil {
                            Text("Missing machine").tag(tunnel.machineID)
                        }
                    }
                    .labelsHidden().frame(maxWidth: 170)
                    Spacer()
                    Button { draft.moveTunnel(tunnelID, by: -1) } label: { Image(systemName: "chevron.up") }
                        .buttonStyle(.borderless).disabled(index == 0).help("Move up (earlier tunnels win port clashes)")
                    Button { draft.moveTunnel(tunnelID, by: 1) } label: { Image(systemName: "chevron.down") }
                        .buttonStyle(.borderless).disabled(index == draft.project.tunnels.count - 1)
                    Button { draft.removeTunnel(tunnelID) } label: { Image(systemName: "trash") }
                        .buttonStyle(.borderless).help("Remove tunnel")
                }
                HStack(spacing: 6) {
                    Text(listenLabel(tunnel)).foregroundStyle(.secondary).frame(width: 70, alignment: .trailing)
                    TextField("Bind", text: binding.bindText, prompt: Text(tunnel.kindName == .remote ? "server default" : "127.0.0.1"))
                        .textFieldStyle(.roundedBorder).frame(width: 120)
                    Text(":").foregroundStyle(.secondary)
                    TextField("Port", value: binding.port, format: .number.grouping(.never))
                        .textFieldStyle(.roundedBorder).frame(width: 70)
                    if tunnel.target != nil {
                        Image(systemName: "arrow.right").foregroundStyle(.secondary)
                        TextField("Target", text: Binding(
                            get: { draft.targetTexts[tunnelID] ?? "" },
                            set: { draft.targetTexts[tunnelID] = $0 }
                        ), prompt: Text(tunnel.kindName == .remote ? "localhost:3000" : "db.internal:5432"))
                        .textFieldStyle(.roundedBorder)
                        .frame(minWidth: 150)
                    } else {
                        Text("SOCKS proxy through the machine").font(.caption).foregroundStyle(.secondary)
                    }
                }
                Text(explanation(tunnel)).font(.caption).foregroundStyle(.secondary)
                IssueText(issues: issues.values.flatMap { $0 }, extra: liveWarnings(draft.effective(tunnel)))
            }
            // The card lays out its own fields; Form's per-field labels and
            // right alignment would only get in the way here.
            .labelsHidden()
            .multilineTextAlignment(.leading)
            .padding(.vertical, 4)
            .opacity(tunnel.enabled ? 1 : 0.6)
        }
    }

    private func listenLabel(_ tunnel: Tunnel) -> String {
        tunnel.kindName == .remote ? "On server" : "On Mac"
    }

    private func explanation(_ tunnel: Tunnel) -> String {
        let machine = model.config.machine(tunnel.machineID)?.name ?? "the machine"
        switch tunnel.kind {
        case let .local(_, port, target):
            return "Connecting to this Mac's port \(port) reaches \(target) as seen from \(machine)."
        case let .remote(_, port, target):
            return "Connecting to port \(port) on \(machine) reaches \(target) on this Mac."
        case let .dynamic(_, port):
            return "Apps using SOCKS proxy 127.0.0.1:\(port) connect from \(machine)."
        }
    }

    /// Things the validator can't know: an invalid target being typed,
    /// another program holding the port, and how the tunnel is doing now.
    private func liveWarnings(_ tunnel: Tunnel) -> [String] {
        var lines: [String] = []
        if !draft.targetIsValid(tunnel) {
            lines.append("Target must be host:port, e.g. db.internal:5432")
        }
        let state = model.tunnels.isActive(draft.project.id) ? model.tunnels.tunnelStates[tunnel.id] : nil
        if state != .up, tunnel.enabled, let owner = model.otherOwners(of: tunnel).first {
            lines.append("\(CollisionEngine.endpoint(of: tunnel)) is in use by \(owner) right now")
        }
        switch state {
        case .conflict(let reason): lines.append("Skipped: \(reason)")
        case .failed(let reason): lines.append("Failed: \(reason)")
        default: break
        }
        return lines
    }
}
