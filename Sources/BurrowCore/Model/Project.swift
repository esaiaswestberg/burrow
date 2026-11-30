/// A named set of tunnels that are toggled on and off together.
public struct Project: Identifiable, Hashable, Sendable {
    public var id: EntityID
    public var name: String
    public var tunnels: [Tunnel]
    /// Ports on this Mac (no tunnel) served over HTTPS while the project is active.
    public var sites: [LocalSite]
    public var hooks: Hooks
    /// Global hotkey that toggles this project, e.g. `ctrl+opt+1`.
    public var hotkey: String?

    public init(id: EntityID = .generate(), name: String, tunnels: [Tunnel] = [], sites: [LocalSite] = [],
                hooks: Hooks = Hooks(), hotkey: String? = nil) {
        self.id = id
        self.name = name
        self.tunnels = tunnels
        self.sites = sites
        self.hooks = hooks
        self.hotkey = hotkey
    }

    /// Shell commands run after the project comes up or goes down.
    public struct Hooks: Hashable, Sendable, Codable {
        public var onUp: String?
        public var onDown: String?

        public init(onUp: String? = nil, onDown: String? = nil) {
            self.onUp = onUp
            self.onDown = onDown
        }

        var isEmpty: Bool { onUp == nil && onDown == nil }
    }
}

extension Project: Codable {
    private enum CodingKeys: String, CodingKey {
        case id, name, hotkey, hooks, tunnels, sites
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeEntityID(forKey: .id, decoder: decoder)
        name = try c.decode(String.self, forKey: .name)
        hotkey = try c.decodeIfPresent(String.self, forKey: .hotkey)
        hooks = try c.decodeIfPresent(Hooks.self, forKey: .hooks) ?? Hooks()
        tunnels = try c.decodeIfPresent([Tunnel].self, forKey: .tunnels) ?? []
        sites = try c.decodeIfPresent([LocalSite].self, forKey: .sites) ?? []
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encodeIfPresent(hotkey, forKey: .hotkey)
        if !hooks.isEmpty { try c.encode(hooks, forKey: .hooks) }
        try c.encode(tunnels, forKey: .tunnels)
        if !sites.isEmpty { try c.encode(sites, forKey: .sites) }
    }
}
