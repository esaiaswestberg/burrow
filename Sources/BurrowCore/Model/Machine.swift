/// An SSH host that tunnels connect through.
public struct Machine: Identifiable, Hashable, Sendable {
    public var id: EntityID
    public var name: String
    public var source: Source
    public var auth: AuthMethod
    /// Extra `-o Key=Value` options passed to ssh.
    public var options: [String: String]
    /// Overrides the default ServerAlive settings when set.
    public var keepalive: Keepalive?

    public init(
        id: EntityID = .generate(),
        name: String,
        source: Source,
        auth: AuthMethod = .agent,
        options: [String: String] = [:],
        keepalive: Keepalive? = nil
    ) {
        self.id = id
        self.name = name
        self.source = source
        self.auth = auth
        self.options = options
        self.keepalive = keepalive
    }

    public enum Source: Hashable, Sendable {
        /// A `Host` entry in ~/.ssh/config; ssh resolves everything else.
        case sshConfigAlias(String)
        /// Connection details stored in Burrow.
        case manual(ManualHost)
    }

    public struct ManualHost: Hashable, Sendable {
        public var hostname: String
        public var user: String?
        public var port: Int
        public var identityFile: String?
        public var proxyJump: String?

        public init(hostname: String, user: String? = nil, port: Int = 22,
                    identityFile: String? = nil, proxyJump: String? = nil) {
            self.hostname = hostname
            self.user = user
            self.port = port
            self.identityFile = identityFile
            self.proxyJump = proxyJump
        }
    }

    /// How Burrow answers ssh's authentication prompts. Keyboard-interactive
    /// (2FA) prompts are always shown, whatever the method.
    public enum AuthMethod: String, Hashable, Sendable, Codable, CaseIterable {
        /// ssh-agent or unencrypted keys; no prompts expected.
        case agent
        /// Prompt for the key passphrase, optionally saved in Keychain.
        case keyWithPassphrase
        /// Prompt for a password, optionally saved in Keychain.
        case password
    }

    public struct Keepalive: Hashable, Sendable, Codable {
        public static let `default` = Keepalive(interval: 15, countMax: 3)

        public var interval: Int
        public var countMax: Int

        public init(interval: Int, countMax: Int) {
            self.interval = interval
            self.countMax = countMax
        }
    }
}

extension Machine: Codable {
    // Flat layout: either `sshConfigAlias`, or `hostname` plus optional manual fields.
    private enum CodingKeys: String, CodingKey {
        case id, name, sshConfigAlias, hostname, user, port, identityFile, proxyJump, auth, options, keepalive
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeEntityID(forKey: .id, decoder: decoder)
        name = try c.decode(String.self, forKey: .name)

        let alias = try c.decodeIfPresent(String.self, forKey: .sshConfigAlias)
        let hostname = try c.decodeIfPresent(String.self, forKey: .hostname)
        switch (alias, hostname) {
        case let (alias?, nil):
            for key in [CodingKeys.user, .port, .identityFile, .proxyJump] where c.contains(key) {
                throw DecodingError.dataCorruptedError(
                    forKey: key, in: c,
                    debugDescription: "\(key.stringValue) can't be combined with sshConfigAlias; set it in ~/.ssh/config")
            }
            source = .sshConfigAlias(alias)
        case let (nil, hostname?):
            source = .manual(ManualHost(
                hostname: hostname,
                user: try c.decodeIfPresent(String.self, forKey: .user),
                port: try c.decodeIfPresent(Int.self, forKey: .port) ?? 22,
                identityFile: try c.decodeIfPresent(String.self, forKey: .identityFile),
                proxyJump: try c.decodeIfPresent(String.self, forKey: .proxyJump)
            ))
        case (_?, _?):
            throw DecodingError.dataCorruptedError(
                forKey: .hostname, in: c, debugDescription: "set either sshConfigAlias or hostname, not both")
        case (nil, nil):
            throw DecodingError.keyNotFound(CodingKeys.hostname, .init(
                codingPath: c.codingPath, debugDescription: "a machine needs sshConfigAlias or hostname"))
        }

        auth = try c.decodeIfPresent(AuthMethod.self, forKey: .auth) ?? .agent
        options = try c.decodeIfPresent([String: String].self, forKey: .options) ?? [:]
        keepalive = try c.decodeIfPresent(Keepalive.self, forKey: .keepalive)
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        switch source {
        case .sshConfigAlias(let alias):
            try c.encode(alias, forKey: .sshConfigAlias)
        case .manual(let host):
            try c.encode(host.hostname, forKey: .hostname)
            try c.encodeIfPresent(host.user, forKey: .user)
            if host.port != 22 { try c.encode(host.port, forKey: .port) }
            try c.encodeIfPresent(host.identityFile, forKey: .identityFile)
            try c.encodeIfPresent(host.proxyJump, forKey: .proxyJump)
        }
        if auth != .agent { try c.encode(auth, forKey: .auth) }
        if !options.isEmpty {
            // Sorted so saving the same config always produces the same file.
            var nested = c.nestedContainer(keyedBy: AnyCodingKey.self, forKey: .options)
            for key in options.keys.sorted() {
                try nested.encode(options[key], forKey: AnyCodingKey(key))
            }
        }
        try c.encodeIfPresent(keepalive, forKey: .keepalive)
    }
}
