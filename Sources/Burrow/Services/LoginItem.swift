import ServiceManagement

/// "Launch at login" through the system's login items.
@MainActor
enum LoginItem {
    static var isEnabled: Bool {
        SMAppService.mainApp.status == .enabled
    }

    /// What System Settings shows, for the preferences window.
    static var statusText: String {
        switch SMAppService.mainApp.status {
        case .enabled: "Burrow opens when you log in."
        case .requiresApproval: "Waiting for approval in System Settings → General → Login Items."
        case .notRegistered: "Burrow doesn't open at login."
        case .notFound: "macOS can't find this copy of Burrow; move it to Applications first."
        @unknown default: ""
        }
    }

    /// Makes the login item match the preference. Returns a problem to show, if any.
    @discardableResult
    static func apply(_ enabled: Bool) -> String? {
        guard enabled != isEnabled else { return nil }
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            return nil
        } catch {
            return "Couldn't change the login item: \(error.localizedDescription)"
        }
    }
}
