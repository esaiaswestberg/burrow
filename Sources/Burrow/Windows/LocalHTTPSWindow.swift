import AppKit
import BurrowCore
import SwiftUI

/// Setting up Local HTTPS: what's served, which one-time steps are missing
/// (each one password prompt at most), and removing it all again.
struct LocalHTTPSView: View {
    @Bindable var service: LocalHTTPS
    var onClose: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                Image(systemName: "lock.shield.fill").font(.system(size: 34)).foregroundStyle(.tint)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Local HTTPS").font(.title2.bold())
                    Text(statusLine).foregroundStyle(.secondary)
                }
            }

            if !service.domains.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Domains").font(.headline)
                    ForEach(service.domains, id: \.self) { domain in
                        Text(domain.hasPrefix("*.") ? domain : "https://\(domain)")
                            .monospaced().textSelection(.enabled)
                    }
                }
            }

            if case .needsSetup(let steps) = service.status {
                VStack(alignment: .leading, spacing: 8) {
                    Text("To finish setting up").font(.headline)
                    ForEach(steps, id: \.self) { step in
                        Label(text(for: step), systemImage: icon(for: step))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }

            if !service.conflicts.isEmpty {
                Label("Another tool already has /etc/resolver files for \(service.conflicts.joined(separator: ", ")); Burrow leaves them alone, so those names resolve the way that tool says.",
                      systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange).font(.callout).fixedSize(horizontal: false, vertical: true)
            }
            if case .problem(let message) = service.status {
                Label(message, systemImage: "xmark.octagon.fill").foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let notice = service.notice {
                Label(notice, systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let error = service.lastError {
                Label(error, systemImage: "xmark.octagon.fill").foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                Button("Remove Everything…", role: .destructive) { confirmRemoval() }
                    .disabled(service.isWorking || !service.hasAnythingToRemove)
                    .help(service.hasAnythingToRemove
                          ? "Stop serving, untrust and delete Burrow's certificates, and remove its /etc/resolver files."
                          : "Nothing to remove: Burrow has no certificates or resolver files.")
                Spacer()
                if service.isWorking { ProgressView().controlSize(.small) }
                if case .needsSetup = service.status {
                    Button("Not Now") { onClose() }
                    Button("Set Up") { Task { await service.runSetup() } }
                        .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                        .disabled(service.isWorking)
                } else {
                    Button("Done") { onClose() }.keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(22)
        .frame(width: 480)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var statusLine: String {
        switch service.status {
        case .off: service.domains.isEmpty ? "No tunnel or site has a domain yet." : "Turned off in Settings."
        case .needsSetup: "Almost ready: a one-time setup is left."
        case .running: "Serving your domains over HTTPS."
        case .problem: "Not running."
        }
    }

    private func text(for step: LocalHTTPS.Step) -> String {
        switch step {
        case .trustRoot:
            "Create Burrow's certificate authority and trust it, so browsers accept your domains' certificates. macOS asks for your password."
        case .pointDomains(let names):
            "Point \(names.joined(separator: ", ")) to this Mac by adding files to /etc/resolver. macOS asks for an administrator password."
        }
    }

    private func icon(for step: LocalHTTPS.Step) -> String {
        switch step {
        case .trustRoot: "checkmark.seal"
        case .pointDomains: "network"
        }
    }

    private func confirmRemoval() {
        let alert = NSAlert()
        alert.messageText = "Remove Local HTTPS?"
        alert.informativeText = "Burrow stops serving your domains, deletes its certificate authority and certificates, and removes its /etc/resolver files. Your domains stay in the config; setting up again creates a new certificate authority."
        alert.addButton(withTitle: "Remove")
        alert.addButton(withTitle: "Cancel")
        alert.buttons.first?.hasDestructiveAction = true
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        Task { await service.removeEverything() }
    }
}

/// The Local HTTPS window. Opens by itself when a new setup step appears
/// (a first domain, or a new domain that needs pointing to this Mac).
@MainActor
final class LocalHTTPSWindowController: NSObject, NSWindowDelegate {
    private var window: NSWindow?
    private let service: LocalHTTPS
    /// Steps the user already saw (and maybe postponed), so the window only
    /// opens by itself for something new.
    private var shownSteps: Set<LocalHTTPS.Step> = []

    init(service: LocalHTTPS) {
        self.service = service
        super.init()
        trackChanges { [weak self] in
            guard let self, case .needsSetup(let steps) = self.service.status else { return }
            let new = Set(steps).subtracting(self.shownSteps)
            guard !new.isEmpty else { return }
            self.shownSteps.formUnion(new)
            self.show()
        }
    }

    func show() {
        let window = self.window ?? makeWindow()
        self.window = window
        WindowPresence.shared.opened(window)
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    func close() {
        window?.close()
    }

    func windowWillClose(_ notification: Notification) {
        if let window { WindowPresence.shared.closed(window) }
    }

    private func makeWindow() -> NSWindow {
        let hosting = NSHostingController(rootView: LocalHTTPSView(service: service) { [weak self] in self?.close() })
        hosting.sizingOptions = [.preferredContentSize]
        let window = NSWindow(contentViewController: hosting)
        window.title = "Local HTTPS"
        window.styleMask = [.titled, .closable]
        window.isReleasedWhenClosed = false
        window.center()
        window.delegate = self
        return window
    }
}
