import AppKit
import BurrowCore
import Observation
import SwiftUI

/// State for the preferences window. Changes are saved right away, like
/// macOS settings; the config file is the single source of truth.
@MainActor @Observable
final class PreferencesModel {
    let store: ConfigStore
    let logs: LogStore
    var problem: String?
    /// Bumped to re-read the login item status after changing it.
    var loginItemRevision = 0
    /// Mirrors Sparkle's own setting (kept in UserDefaults, not the config file).
    var checksForUpdates = Updater.shared.automaticallyChecks {
        didSet { Updater.shared.automaticallyChecks = checksForUpdates }
    }

    init(store: ConfigStore, logs: LogStore) {
        self.store = store
        self.logs = logs
    }

    var preferences: Preferences { store.config.preferences }

    func update(_ change: (inout Preferences) -> Void) {
        var config = store.config
        change(&config.preferences)
        guard config.preferences != store.config.preferences else { return }
        do {
            try store.save(config)
            problem = nil
        } catch {
            problem = error.description
        }
    }

    func setLaunchAtLogin(_ on: Bool) {
        update { $0.launchAtLogin = on }
        if let message = LoginItem.apply(on) {
            problem = message
            logs.add(.warning, message)
        }
        loginItemRevision += 1
    }
}

struct PreferencesView: View {
    @Bindable var model: PreferencesModel

    var body: some View {
        let prefs = model.preferences
        Form {
            Section("General") {
                Toggle("Open Burrow when you log in", isOn: Binding(
                    get: { prefs.launchAtLogin }, set: { model.setLaunchAtLogin($0) }))
                Text(loginStatus).font(.caption).foregroundStyle(.secondary)
                LabeledContent("Open the menu") {
                    HotkeyField(id: "menu", value: prefs.menuHotkey,
                                onChange: { value in model.update { $0.menuHotkey = value } },
                                failure: HotkeyCenter.shared.failures["the Burrow menu"])
                }
                if Updater.shared.isAvailable {
                    HStack {
                        Toggle("Check for updates automatically", isOn: $model.checksForUpdates)
                        Spacer()
                        Button("Check Now") { Updater.shared.checkForUpdates(nil) }
                    }
                }
            }

            Section("Notify me when") {
                Toggle("A connection drops or comes back", isOn: Binding(
                    get: { prefs.notifications.connection }, set: { on in model.update { $0.notifications.connection = on } }))
                Toggle("Tunnels are skipped because their port is taken", isOn: Binding(
                    get: { prefs.notifications.collisions }, set: { on in model.update { $0.notifications.collisions = on } }))
                Toggle("Logging in fails", isOn: Binding(
                    get: { prefs.notifications.auth }, set: { on in model.update { $0.notifications.auth = on } }))
            }

            Section("Reconnecting") {
                Toggle("Reconnect automatically", isOn: Binding(
                    get: { prefs.reconnect.enabled }, set: { on in model.update { $0.reconnect.enabled = on } }))
                Stepper(value: Binding(get: { prefs.reconnect.maxBackoffSeconds },
                                       set: { seconds in model.update { $0.reconnect.maxBackoffSeconds = seconds } }),
                        in: 1...600, step: 5) {
                    LabeledContent("Wait at most between tries", value: "\(prefs.reconnect.maxBackoffSeconds) s")
                }
                .disabled(!prefs.reconnect.enabled)
                Text("Burrow retries right away, then waits 1, 2, 4, 8… seconds up to this limit. After sleep or a network change it checks every connection at once.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section("Advanced") {
                LabeledContent("ssh program") {
                    TextField("ssh", text: Binding(get: { prefs.sshPath }, set: { path in model.update { $0.sshPath = path } }))
                        .labelsHidden()
                        .multilineTextAlignment(.leading)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 220)
                }
                if !FileManager.default.isExecutableFile(atPath: prefs.sshPath) {
                    Label("No program at \(prefs.sshPath)", systemImage: "exclamationmark.triangle.fill")
                        .font(.caption).foregroundStyle(.orange)
                }
                LabeledContent("Config file") {
                    Text((model.store.fileURL.path as NSString).abbreviatingWithTildeInPath).textSelection(.enabled)
                }
                HStack {
                    Spacer()
                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([model.store.fileURL]) }
                    Button("Open in Editor") { NSWorkspace.shared.open(model.store.fileURL) }
                }
            }

            if let problem = model.problem {
                Label(problem, systemImage: "xmark.octagon.fill").foregroundStyle(.red)
            }
        }
        .formStyle(.grouped)
        // Scrolls rather than growing past small screens.
        .frame(width: 520, height: 560)
    }

    private var loginStatus: String {
        _ = model.loginItemRevision
        return LoginItem.statusText
    }
}

/// The Settings window (⌘,).
@MainActor
final class PreferencesWindowController: NSObject, NSWindowDelegate {
    private var window: NSWindow?
    private let model: PreferencesModel

    init(model: PreferencesModel) {
        self.model = model
    }

    func show() {
        let window = self.window ?? makeWindow()
        self.window = window
        WindowPresence.shared.opened(window)
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    func windowWillClose(_ notification: Notification) {
        HotkeyRecorder.shared.stop()
        if let window { WindowPresence.shared.closed(window) }
    }

    private func makeWindow() -> NSWindow {
        let hosting = NSHostingController(rootView: PreferencesView(model: model))
        hosting.sizingOptions = [.preferredContentSize]
        let window = NSWindow(contentViewController: hosting)
        window.title = "Burrow Settings"
        window.styleMask = [.titled, .closable]
        window.isReleasedWhenClosed = false
        window.center()
        window.delegate = self
        return window
    }
}
