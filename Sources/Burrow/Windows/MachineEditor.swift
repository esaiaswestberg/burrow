import AppKit
import BurrowCore
import SwiftUI

struct MachineEditor: View {
    let model: MainViewModel
    @Bindable var draft: MachineDraft

    private var issues: EntityIssues { EntityIssues.of(machine: draft.machine, in: model.config) }
    private var aliases: [String] { model.sshAliases }
    private var keychain: KeychainStore? { model.tunnels.auth?.keychain }

    var body: some View {
        let issues = self.issues
        VStack(spacing: 0) {
            Form {
                Section {
                    TextField("Name", text: $draft.machine.name)
                    IssueText(issues: issues.fields["name"] ?? [])
                    LabeledContent("Status") { statusText }
                }

                Section("Connection") {
                    Picker("Defined by", selection: $draft.usesAlias) {
                        Text("A host in ~/.ssh/config").tag(true)
                        Text("Settings here").tag(false)
                    }
                    .pickerStyle(.radioGroup)

                    if draft.usesAlias {
                        HStack {
                            TextField("Host alias", text: $draft.alias, prompt: Text("prod-bastion"))
                            Menu("Choose") {
                                ForEach(aliases, id: \.self) { alias in
                                    Button(alias) { draft.alias = alias }
                                }
                                if aliases.isEmpty { Text("No hosts in ~/.ssh/config") }
                            }
                            .fixedSize()
                        }
                        IssueText(issues: issues.fields["sshConfigAlias"] ?? [],
                                  extra: aliasWarning)
                        Text("User, port, keys and ProxyJump come from your ssh config.")
                            .font(.caption).foregroundStyle(.secondary)
                    } else {
                        TextField("Host", text: $draft.hostname, prompt: Text("db.example.com or 10.0.4.12"))
                        IssueText(issues: issues.fields["hostname"] ?? [])
                        TextField("User", text: $draft.user, prompt: Text("Your ssh default"))
                        TextField("Port", value: $draft.port, format: .number.grouping(.never))
                        IssueText(issues: issues.fields["port"] ?? [])
                        HStack {
                            TextField("Key file", text: $draft.identityFile, prompt: Text("Your ssh default"))
                            Button("Choose…", action: chooseKey)
                        }
                        TextField("Jump host", text: $draft.proxyJump, prompt: Text("None (ssh -J)"))
                    }
                }

                Section("Login") {
                    Picker("Method", selection: $draft.machine.auth) {
                        Text("ssh-agent or key without passphrase").tag(Machine.AuthMethod.agent)
                        Text("Key with passphrase").tag(Machine.AuthMethod.keyWithPassphrase)
                        Text("Password").tag(Machine.AuthMethod.password)
                    }
                    Text("Burrow asks when ssh needs a password, passphrase or 2FA code, and can save them in Keychain.")
                        .font(.caption).foregroundStyle(.secondary)
                    if let keychain, !draft.isNew,
                       keychain.contains(draft.machine.id, .password) || keychain.contains(draft.machine.id, .passphrase) {
                        LabeledContent("Saved in Keychain") {
                            Button("Forget Saved Secrets") {
                                keychain.deleteAll(for: draft.machine.id)
                                draft.test = .idle // Re-render.
                            }
                        }
                    }
                    HStack {
                        Button("Test Connection", action: testConnection)
                            .disabled(draft.test == .running || issues.hasErrors)
                        testResult
                    }
                }

                Section("Advanced") {
                    Toggle("Custom keepalive", isOn: $draft.customKeepalive)
                    if draft.customKeepalive {
                        TextField("Every (seconds)", value: $draft.keepaliveInterval, format: .number)
                        TextField("Give up after (missed)", value: $draft.keepaliveCount, format: .number)
                        IssueText(issues: (issues.fields["keepalive.interval"] ?? []) + (issues.fields["keepalive.countMax"] ?? []))
                    } else {
                        Text("Checks every 15 seconds and reconnects after 3 missed replies.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    LabeledContent("ssh options") {
                        Button("Add Option", action: draft.addOption)
                    }
                    ForEach($draft.optionRows) { $row in
                        HStack {
                            TextField("Option", text: $row.key, prompt: Text("Option, e.g. Compression"))
                            Text("=").foregroundStyle(.secondary)
                            TextField("Value", text: $row.value, prompt: Text("Value"))
                            Button {
                                draft.removeOption(row.id)
                            } label: {
                                Image(systemName: "minus.circle")
                            }
                            .buttonStyle(.borderless)
                            .help("Remove option")
                        }
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                        .multilineTextAlignment(.leading)
                        IssueText(issues: issues.fields["options.\(row.key)"] ?? [])
                    }
                }

                Section("What ssh will use") {
                    resolvedView
                }
            }
            .formStyle(.grouped)
            .task(id: draft.machine) { await resolve() }

            SaveBar(isDirty: draft.isDirty, hasErrors: issues.hasErrors, isNew: draft.isNew,
                    save: { model.save() }, revert: { model.revert() },
                    delete: { model.pendingDelete = .machine(draft.machine.id) })
        }
    }

    // MARK: Pieces

    private var aliasWarning: [String] {
        let alias = draft.alias.trimmingCharacters(in: .whitespaces)
        guard !alias.isEmpty, !aliases.isEmpty, !aliases.contains(alias) else { return [] }
        return ["\"\(alias)\" isn't a Host in ~/.ssh/config, so ssh will treat it as a hostname"]
    }

    @ViewBuilder
    private var statusText: some View {
        switch model.tunnels.machineStates[draft.machine.id] {
        case nil: Text("Idle").foregroundStyle(.secondary)
        case .connecting: Text("Connecting…")
        case .connected: Label("Connected", systemImage: "circle.fill").foregroundStyle(.green)
        case .reconnecting(let attempt, let reason):
            Text("Reconnecting (attempt \(attempt)): \(reason)").foregroundStyle(.orange)
        case .waitingForNetwork: Text("Waiting for network").foregroundStyle(.orange)
        case .failed(let reason): Text(reason).foregroundStyle(.red)
        }
    }

    @ViewBuilder
    private var testResult: some View {
        switch draft.test {
        case .idle:
            EmptyView()
        case .running:
            ProgressView().controlSize(.small)
            Text("Connecting…").foregroundStyle(.secondary)
        case .finished(.success(let detail)):
            Label(detail, systemImage: "checkmark.circle.fill").foregroundStyle(.green)
        case .finished(.failure(let reason)):
            Label(reason, systemImage: "xmark.circle.fill").foregroundStyle(.red)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder
    private var resolvedView: some View {
        if let resolved = draft.resolved {
            LabeledContent("Host", value: resolved.hostname ?? "—")
            LabeledContent("User", value: resolved.user ?? "—")
            LabeledContent("Port", value: resolved.port ?? "—")
            LabeledContent("Keys", value: resolved.identityFiles.isEmpty ? "—" : resolved.identityFiles.joined(separator: "\n"))
            LabeledContent("Jump host", value: resolved.proxyJump ?? "None")
            Text("From ssh -G, combining these settings with ~/.ssh/config.")
                .font(.caption).foregroundStyle(.secondary)
        } else {
            Text("Enter a host to see the resolved settings.").foregroundStyle(.secondary)
        }
    }

    // MARK: Actions

    private func resolve() async {
        // Wait for typing to pause.
        try? await Task.sleep(for: .milliseconds(400))
        guard !Task.isCancelled else { return }
        let hasHost = draft.usesAlias ? !draft.alias.isEmpty : !draft.hostname.isEmpty
        draft.resolved = hasHost
            ? await SSHConfigReader.resolve(draft.machine, sshPath: model.config.preferences.sshPath)
            : nil
    }

    private func testConnection() {
        draft.test = .running
        let machine = draft.machine
        Task {
            let outcome = await ConnectionTest.run(machine, sshPath: model.config.preferences.sshPath,
                                                   auth: model.tunnels.auth)
            draft.test = .finished(outcome)
        }
    }

    private func chooseKey() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.showsHiddenFiles = true
        panel.directoryURL = FileManager.default.homeDirectoryForCurrentUser.appending(path: ".ssh")
        panel.message = "Choose the private key file (not the .pub)"
        if panel.runModal() == .OK, let url = panel.url {
            draft.identityFile = (url.path as NSString).abbreviatingWithTildeInPath
        }
    }
}
