/// Serving a local port over HTTPS on a domain, e.g. `https://dev.prisgruvan.se`
/// or `https://dev.prisgruvan.se/api`. Attached to a local tunnel, or to a
/// ``LocalSite`` for a port that isn't tunneled.
public struct HTTPSRoute: Hashable, Sendable {
    /// `dev.prisgruvan.se`, or a wildcard for one label: `*.dev.prisgruvan.se`.
    public var domain: String
    /// A path prefix like `/api`; `nil` serves the whole domain.
    public var path: String?
    /// Forward `/api/users` as `/users` instead of as-is.
    public var stripPath: Bool
    public var hostHeader: HostHeader

    /// The Host header the dev server sees.
    public enum HostHeader: String, Hashable, Sendable, Codable, CaseIterable {
        /// The real domain, plus `X-Forwarded-*` headers. Cookies, OAuth
        /// redirects and absolute URLs then use the domain.
        case keep
        /// `localhost:<port>`, for servers that reject unknown hosts (Vite
        /// without `server.allowedHosts`, for example).
        case localhost
    }

    public init(domain: String, path: String? = nil, stripPath: Bool = false, hostHeader: HostHeader = .keep) {
        self.domain = domain
        self.path = path
        self.stripPath = stripPath
        self.hostHeader = hostHeader
    }

    /// The domain as matched: lowercase, without a trailing dot.
    public var normalizedDomain: String { DomainName.normalize(domain) }

    /// The path as matched: `/` for none, otherwise without a trailing slash.
    public var normalizedPath: String { Self.normalizePath(path) }

    /// Why `path` can't be used as a route prefix, or nil if it's fine.
    public static func pathProblem(_ path: String?) -> String? {
        guard let path else { return nil }
        let value = path.trimmingCharacters(in: .whitespaces)
        if value.isEmpty { return nil }
        if !value.hasPrefix("/") { return "must start with /, like /api" }
        if value.contains(where: { $0 == "?" || $0 == "#" || $0 == "*" || $0.isWhitespace }) {
            return "must be a plain path prefix (no ?, #, * or spaces)"
        }
        if value.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }) {
            return "must not contain . or .. segments"
        }
        return nil
    }

    static func normalizePath(_ path: String?) -> String {
        guard var path = path?.trimmingCharacters(in: .whitespaces), !path.isEmpty, path != "/" else { return "/" }
        if !path.hasPrefix("/") { path = "/" + path }
        while path.count > 1, path.hasSuffix("/") { path.removeLast() }
        return path
    }

    /// e.g. `dev.prisgruvan.se/api`.
    public var displayName: String {
        normalizedPath == "/" ? normalizedDomain : normalizedDomain + normalizedPath
    }
}

extension HTTPSRoute: Codable {
    enum CodingKeys: String, CodingKey {
        case domain, path, stripPath, hostHeader
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        domain = try c.decode(String.self, forKey: .domain)
        path = try c.decodeIfPresent(String.self, forKey: .path)
        stripPath = try c.decodeIfPresent(Bool.self, forKey: .stripPath) ?? false
        hostHeader = try c.decodeIfPresent(HostHeader.self, forKey: .hostHeader) ?? .keep
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try encode(into: &c)
    }

    /// Writes the fields into an existing container, so ``LocalSite`` can
    /// keep them at its own level in the file.
    func encode<Key: CodingKey>(into c: inout KeyedEncodingContainer<Key>) throws {
        func key(_ k: CodingKeys) -> Key { Key(stringValue: k.stringValue)! }
        try c.encode(domain, forKey: key(.domain))
        try c.encodeIfPresent(path, forKey: key(.path))
        if stripPath { try c.encode(true, forKey: key(.stripPath)) }
        if hostHeader != .keep { try c.encode(hostHeader, forKey: key(.hostHeader)) }
    }
}

/// A port on this Mac (no tunnel) served over HTTPS, e.g. a dev server
/// running locally. Belongs to a project and is served while it's active.
public struct LocalSite: Identifiable, Hashable, Sendable {
    public var id: EntityID
    /// Shown in the UI; defaults to the route's domain.
    public var name: String?
    public var port: Int
    public var enabled: Bool
    public var route: HTTPSRoute

    public init(id: EntityID = .generate(), name: String? = nil, port: Int, enabled: Bool = true, route: HTTPSRoute) {
        self.id = id
        self.name = name
        self.port = port
        self.enabled = enabled
        self.route = route
    }

    public var displayName: String { name ?? route.displayName }
}

extension LocalSite: Codable {
    private enum CodingKeys: String, CodingKey {
        case id, name, port, enabled, domain, path, stripPath, hostHeader
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeEntityID(forKey: .id, decoder: decoder)
        name = try c.decodeIfPresent(String.self, forKey: .name)
        port = try c.decode(Int.self, forKey: .port)
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        // The route's fields sit next to the site's own in the file.
        route = try HTTPSRoute(from: decoder)
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encodeIfPresent(name, forKey: .name)
        try c.encode(port, forKey: .port)
        if !enabled { try c.encode(false, forKey: .enabled) }
        try route.encode(into: &c)
    }
}

extension Preferences {
    /// The local HTTPS proxy, DNS and certificates (Burrow 1.1).
    public struct LocalHTTPS: Hashable, Sendable {
        public var enabled: Bool
        public var httpsPort: Int
        /// Listen on ``httpPort`` and redirect plain HTTP to HTTPS.
        public var httpRedirect: Bool
        public var httpPort: Int

        public init(enabled: Bool = true, httpsPort: Int = 443, httpRedirect: Bool = true, httpPort: Int = 80) {
            self.enabled = enabled
            self.httpsPort = httpsPort
            self.httpRedirect = httpRedirect
            self.httpPort = httpPort
        }
    }
}

extension Preferences.LocalHTTPS: Codable {
    private enum CodingKeys: String, CodingKey { case enabled, httpsPort, httpRedirect, httpPort }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = Self()
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? defaults.enabled
        httpsPort = try c.decodeIfPresent(Int.self, forKey: .httpsPort) ?? defaults.httpsPort
        httpRedirect = try c.decodeIfPresent(Bool.self, forKey: .httpRedirect) ?? defaults.httpRedirect
        httpPort = try c.decodeIfPresent(Int.self, forKey: .httpPort) ?? defaults.httpPort
    }
}
