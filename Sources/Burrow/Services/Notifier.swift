import AppKit
import BurrowCore
import UserNotifications

/// Turns tunnel events into macOS notifications, respecting the preferences.
/// A dropped connection is only reported if it's still down a few seconds
/// later, so quick blips (and the reconnect that follows) stay quiet.
@MainActor
final class Notifier: NSObject, UNUserNotificationCenterDelegate {
    private let store: ConfigStore
    private let tunnels: TunnelManager
    private var pendingLoss: [EntityID: Task<Void, Never>] = [:]
    /// Machines whose loss was announced, so their return is too.
    private var announcedLoss: Set<EntityID> = []
    private var authorized: Bool?

    /// Notifications need a real app bundle (not `swift run`).
    private var center: UNUserNotificationCenter? {
        Bundle.main.bundleIdentifier == nil ? nil : UNUserNotificationCenter.current()
    }

    init(store: ConfigStore, tunnels: TunnelManager) {
        self.store = store
        self.tunnels = tunnels
        super.init()
        center?.delegate = self
    }

    func handle(_ event: TunnelEvent) {
        let prefs = store.config.preferences.notifications
        switch event {
        case let .connectionLost(machine, name, reason):
            guard prefs.connection else { return }
            pendingLoss[machine]?.cancel()
            pendingLoss[machine] = Task { [weak self] in
                try? await Task.sleep(for: .seconds(5))
                guard !Task.isCancelled, let self else { return }
                self.pendingLoss[machine] = nil
                let state = self.tunnels.machineStates[machine]
                guard state != .connected, state != nil else { return }
                self.announcedLoss.insert(machine)
                let retrying = if case .failed = state { false } else { true }
                self.post(id: "lost-\(machine)", title: "Lost connection to \(name)",
                          body: reason + (retrying ? " Burrow is reconnecting." : ""))
            }
        case let .reconnected(machine, name):
            pendingLoss.removeValue(forKey: machine)?.cancel()
            guard announcedLoss.remove(machine) != nil, prefs.connection else { return }
            post(id: "lost-\(machine)", title: "\(name) is connected again", body: "Its tunnels are back up.")
        case let .loginFailed(machine, name, reason):
            guard prefs.auth else { return }
            post(id: "login-\(machine)", title: "Couldn't log in to \(name)", body: reason)
        case let .tunnelsSkipped(project, name, reasons):
            guard prefs.collisions else { return }
            let count = reasons.count
            post(id: "skipped-\(project)", title: "\(name): \(count) tunnel\(count == 1 ? "" : "s") skipped",
                 body: reasons.joined(separator: "\n"))
        }
    }

    private func post(id: String, title: String, body: String) {
        guard let center else { return }
        Task {
            if authorized == nil {
                authorized = (try? await center.requestAuthorization(options: [.alert, .sound])) ?? false
            }
            guard authorized == true else { return }
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            try? await center.add(UNNotificationRequest(identifier: id, content: content, trigger: nil))
        }
    }

    /// Show banners even while Burrow's window is in front.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification)
        async -> UNNotificationPresentationOptions {
        [.banner, .list]
    }
}
