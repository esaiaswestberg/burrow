import AppKit
import BurrowCore

/// Tracks Burrow's visible windows (main window, prompts) and shows the Dock
/// icon while any is open, as menu bar agents should.
@MainActor
final class WindowPresence {
    static let shared = WindowPresence()

    private var visible: Set<ObjectIdentifier> = []

    func opened(_ window: NSWindow) {
        visible.insert(ObjectIdentifier(window))
        apply()
    }

    func closed(_ window: NSWindow) {
        visible.remove(ObjectIdentifier(window))
        apply()
    }

    private func apply() {
        let policy = DockPolicy.policy(visibleWindowCount: visible.count)
        let target: NSApplication.ActivationPolicy = policy == .regular ? .regular : .accessory
        if NSApp.activationPolicy() != target {
            NSApp.setActivationPolicy(target)
        }
    }
}
