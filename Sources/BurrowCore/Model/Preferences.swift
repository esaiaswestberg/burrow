/// App-wide settings. Every field is optional in the file and falls back to its default.
public struct Preferences: Hashable, Sendable {
    public var launchAtLogin: Bool
    public var sshPath: String
    public var notifications: Notifications
    public var reconnect: Reconnect
    /// Global hotkey that opens the menu bar menu, e.g. `ctrl+opt+b`.
    public var menuHotkey: String?
    public var localHTTPS: LocalHTTPS

    public init(launchAtLogin: Bool = false, sshPath: String = "/usr/bin/ssh",
                notifications: Notifications = Notifications(), reconnect: Reconnect = Reconnect(),
                menuHotkey: String? = nil, localHTTPS: LocalHTTPS = LocalHTTPS()) {
        self.launchAtLogin = launchAtLogin
        self.sshPath = sshPath
        self.notifications = notifications
        self.reconnect = reconnect
        self.menuHotkey = menuHotkey
        self.localHTTPS = localHTTPS
    }

    public struct Notifications: Hashable, Sendable {
        public var connection: Bool
        public var collisions: Bool
        public var auth: Bool

        public init(connection: Bool = true, collisions: Bool = true, auth: Bool = true) {
            self.connection = connection
            self.collisions = collisions
            self.auth = auth
        }
    }

    public struct Reconnect: Hashable, Sendable {
        public var enabled: Bool
        public var maxBackoffSeconds: Int

        public init(enabled: Bool = true, maxBackoffSeconds: Int = 60) {
            self.enabled = enabled
            self.maxBackoffSeconds = maxBackoffSeconds
        }
    }
}

extension Preferences: Codable {
    private enum CodingKeys: String, CodingKey {
        case launchAtLogin, sshPath, notifications, reconnect, menuHotkey, localHTTPS
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = Preferences()
        launchAtLogin = try c.decodeIfPresent(Bool.self, forKey: .launchAtLogin) ?? defaults.launchAtLogin
        sshPath = try c.decodeIfPresent(String.self, forKey: .sshPath) ?? defaults.sshPath
        notifications = try c.decodeIfPresent(Notifications.self, forKey: .notifications) ?? defaults.notifications
        reconnect = try c.decodeIfPresent(Reconnect.self, forKey: .reconnect) ?? defaults.reconnect
        menuHotkey = try c.decodeIfPresent(String.self, forKey: .menuHotkey)
        localHTTPS = try c.decodeIfPresent(LocalHTTPS.self, forKey: .localHTTPS) ?? defaults.localHTTPS
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(launchAtLogin, forKey: .launchAtLogin)
        try c.encode(sshPath, forKey: .sshPath)
        try c.encode(notifications, forKey: .notifications)
        try c.encode(reconnect, forKey: .reconnect)
        try c.encodeIfPresent(menuHotkey, forKey: .menuHotkey)
        // Only written once changed, so existing files don't grow a new section.
        if localHTTPS != LocalHTTPS() { try c.encode(localHTTPS, forKey: .localHTTPS) }
    }
}

extension Preferences.Notifications: Codable {
    private enum CodingKeys: String, CodingKey { case connection, collisions, auth }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        connection = try c.decodeIfPresent(Bool.self, forKey: .connection) ?? true
        collisions = try c.decodeIfPresent(Bool.self, forKey: .collisions) ?? true
        auth = try c.decodeIfPresent(Bool.self, forKey: .auth) ?? true
    }
}

extension Preferences.Reconnect: Codable {
    private enum CodingKeys: String, CodingKey { case enabled, maxBackoffSeconds }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        maxBackoffSeconds = try c.decodeIfPresent(Int.self, forKey: .maxBackoffSeconds) ?? 60
    }
}
