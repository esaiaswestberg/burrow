/// One port forward inside a project.
public struct Tunnel: Identifiable, Hashable, Sendable {
    public var id: EntityID
    public var name: String
    /// The machine this tunnel goes through. Each tunnel picks its own, so one
    /// project can span several hosts.
    public var machineID: EntityID
    /// Disabled tunnels stay in the project but aren't started with it.
    public var enabled: Bool
    public var kind: Kind
    /// Serve this tunnel's local port over HTTPS on a domain. Local tunnels only.
    public var https: HTTPSRoute?

    public init(id: EntityID = .generate(), name: String, machineID: EntityID,
                enabled: Bool = true, kind: Kind, https: HTTPSRoute? = nil) {
        self.id = id
        self.name = name
        self.machineID = machineID
        self.enabled = enabled
        self.kind = kind
        self.https = https
    }

    public enum Kind: Hashable, Sendable {
        /// `-L`: listen locally, connect to `target` from the machine.
        case local(bind: String?, port: Int, target: HostPort)
        /// `-R`: listen on the machine, connect to `target` from this Mac.
        case remote(bind: String?, port: Int, target: HostPort)
        /// `-D`: local SOCKS proxy through the machine.
        case dynamic(bind: String?, port: Int)

        /// The port Burrow listens on: local for `-L`/`-D`, remote for `-R`.
        public var listenPort: Int {
            switch self {
            case .local(_, let port, _), .remote(_, let port, _), .dynamic(_, let port): port
            }
        }

        /// The address the listening side binds to. `nil` means ssh's default
        /// (loopback), which is also Burrow's default.
        public var bindAddress: String? {
            switch self {
            case .local(let bind, _, _), .remote(let bind, _, _), .dynamic(let bind, _): bind
            }
        }
    }
}

extension Tunnel: Codable {
    private enum CodingKeys: String, CodingKey {
        case id, name, machine, enabled, local, remote, dynamic, https
    }

    private struct ForwardSpec: Codable {
        var bind: String?
        var port: Int
        var to: HostPort?
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeEntityID(forKey: .id, decoder: decoder)
        name = try c.decode(String.self, forKey: .name)
        machineID = try c.decode(EntityID.self, forKey: .machine)
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        https = try c.decodeIfPresent(HTTPSRoute.self, forKey: .https)

        let present = [CodingKeys.local, .remote, .dynamic].filter(c.contains)
        guard present.count == 1, let key = present.first else {
            let message = present.isEmpty
                ? "a tunnel needs exactly one of local, remote or dynamic"
                : "a tunnel can only have one of local, remote or dynamic, found \(present.map(\.stringValue).joined(separator: ", "))"
            throw DecodingError.dataCorruptedError(forKey: present.first ?? .local, in: c, debugDescription: message)
        }

        let spec = try c.decode(ForwardSpec.self, forKey: key)
        switch key {
        case .local, .remote:
            guard let target = spec.to else {
                throw DecodingError.keyNotFound(AnyCodingKey("to"), .init(
                    codingPath: c.codingPath + [key], debugDescription: "\(key.stringValue) forwards need a `to: host:port` target"))
            }
            kind = key == .local
                ? .local(bind: spec.bind, port: spec.port, target: target)
                : .remote(bind: spec.bind, port: spec.port, target: target)
        default:
            if spec.to != nil {
                throw DecodingError.dataCorruptedError(
                    forKey: key, in: c, debugDescription: "dynamic (SOCKS) forwards have no `to` target")
            }
            kind = .dynamic(bind: spec.bind, port: spec.port)
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encode(machineID, forKey: .machine)
        if !enabled { try c.encode(false, forKey: .enabled) }
        switch kind {
        case let .local(bind, port, target):
            try c.encode(ForwardSpec(bind: bind, port: port, to: target), forKey: .local)
        case let .remote(bind, port, target):
            try c.encode(ForwardSpec(bind: bind, port: port, to: target), forKey: .remote)
        case let .dynamic(bind, port):
            try c.encode(ForwardSpec(bind: bind, port: port, to: nil), forKey: .dynamic)
        }
        try c.encodeIfPresent(https, forKey: .https)
    }
}
