/// Which local port serves each `https://domain/path`, built from the config
/// and the projects that are on. The HTTPS proxy asks it where a request goes;
/// the DNS server and certificate issuer use its list of domains.
///
/// Routes of inactive projects are included too, so the proxy can say which
/// project a domain belongs to and that it's off. When two routes claim the
/// same domain and path, the one from the project turned on first wins, like
/// port collisions; with neither on, the first in the file is kept.
public struct RouteTable: Hashable, Sendable {
    public struct Route: Hashable, Sendable {
        public enum Owner: Hashable, Sendable {
            case tunnel(EntityID)
            case site(EntityID)
        }

        public var owner: Owner
        public var projectID: EntityID
        public var projectName: String
        /// The tunnel's or site's name.
        public var name: String
        public var https: HTTPSRoute
        /// Where requests go: the tunnel's local port, or the site's port.
        public var upstream: HostPort
        /// Whether its project is on.
        public var isActive: Bool

        public var domain: String { https.normalizedDomain }
        public var path: String { https.normalizedPath }
    }

    /// A route that lost its domain and path to another one.
    public struct Conflict: Hashable, Sendable {
        public var route: Route
        public var winner: Route
    }

    /// A request's destination.
    public struct Match: Hashable, Sendable {
        public var route: Route
        /// The request target to send upstream: the path, with the route's
        /// prefix removed when it strips it, plus the query.
        public var target: String

        /// The Host header for the upstream request.
        public func hostHeader(original: String) -> String {
            switch route.https.hostHeader {
            case .keep: original
            case .localhost: "localhost:\(route.upstream.port)"
            }
        }
    }

    /// One route per domain and path.
    public private(set) var routes: [Route] = []
    /// Routes of active projects that can't be served because another one
    /// already has their domain and path.
    public private(set) var conflicts: [Conflict] = []

    public init() {}

    /// - Parameter activeProjects: the projects that are on, in the order they were turned on.
    public init(config: BurrowConfig, activeProjects: [EntityID]) {
        let active = Set(activeProjects)
        let ordered = activeProjects.compactMap(config.project)
            + config.projects.filter { !active.contains($0.id) }

        var winners: [String: Route] = [:]
        for project in ordered {
            for route in Self.candidates(in: project, isActive: active.contains(project.id)) {
                let key = route.https.displayName
                if let winner = winners[key] {
                    if route.isActive { conflicts.append(Conflict(route: route, winner: winner)) }
                } else {
                    winners[key] = route
                    routes.append(route)
                }
            }
        }
    }

    /// Every domain to answer DNS for and issue certificates for, wildcards
    /// included, sorted.
    public var domains: [String] {
        Array(Set(routes.map(\.domain))).sorted()
    }

    /// The route serving `target` (a request target like `/api/x?y=1`) on
    /// `host` (a Host header or TLS server name, port allowed).
    ///
    /// A domain's own routes are used if it has any; otherwise a matching
    /// wildcard's. Within those, the longest path prefix wins, matched on
    /// whole segments (`/api` matches `/api/x`, not `/apix`).
    public func match(host: String, target: String) -> Match? {
        let name = Self.hostName(host)
        let exact = routes.filter { $0.domain == name }
        let candidates = exact.isEmpty
            ? routes.filter { DomainName.isWildcard($0.domain) && DomainName.matches($0.domain, host: name) }
            : exact

        let (path, query) = Self.split(target)
        guard let route = candidates
            .filter({ Self.prefix($0.path, matches: path) })
            .max(by: { $0.path.count < $1.path.count })
        else { return nil }

        var forwarded = path
        if route.https.stripPath, route.path != "/" {
            forwarded = String(path.dropFirst(route.path.count))
            if !forwarded.hasPrefix("/") { forwarded = "/" + forwarded }
        }
        return Match(route: route, target: forwarded + query)
    }

    /// The routes a project would serve, including ones that lost a conflict.
    public static func candidates(in project: Project, isActive: Bool) -> [Route] {
        let tunnels: [Route] = project.tunnels.compactMap { tunnel in
            guard tunnel.enabled, let https = tunnel.https, isUsable(https),
                  case let .local(bind, port, _) = tunnel.kind
            else { return nil }
            return Route(owner: .tunnel(tunnel.id), projectID: project.id, projectName: project.name,
                         name: tunnel.name, https: https,
                         upstream: HostPort(host: upstreamHost(forBind: bind), port: port), isActive: isActive)
        }
        let sites: [Route] = project.sites.compactMap { site in
            guard site.enabled, isUsable(site.route), ConfigValidator.validPorts.contains(site.port) else { return nil }
            return Route(owner: .site(site.id), projectID: project.id, projectName: project.name,
                         name: site.displayName, https: site.route,
                         upstream: HostPort(host: "127.0.0.1", port: site.port), isActive: isActive)
        }
        return tunnels + sites
    }

    /// Routes the validator rejects are skipped rather than served wrongly.
    private static func isUsable(_ route: HTTPSRoute) -> Bool {
        DomainName.problem(route.domain) == nil && HTTPSRoute.pathProblem(route.path) == nil
    }

    /// Where to reach a local tunnel's listener: its bind address, with
    /// wildcards and `localhost` meaning loopback.
    static func upstreamHost(forBind bind: String?) -> String {
        guard let bind = bind?.trimmingCharacters(in: .whitespaces).lowercased(), !bind.isEmpty,
              !ConfigValidator.wildcardBinds.contains(bind), bind != "localhost"
        else { return "127.0.0.1" }
        return bind.hasPrefix("[") && bind.hasSuffix("]") ? String(bind.dropFirst().dropLast()) : bind
    }

    /// A Host header or server name without its port, normalized.
    static func hostName(_ host: String) -> String {
        var value = host.trimmingCharacters(in: .whitespaces)
        if value.hasPrefix("["), let close = value.firstIndex(of: "]") {
            value = String(value[value.index(after: value.startIndex)..<close])
        } else if let colon = value.lastIndex(of: ":"), value.firstIndex(of: ":") == colon {
            value = String(value[..<colon])
        }
        return DomainName.normalize(value)
    }

    /// Splits a request target into its path and its `?query` (possibly empty).
    /// A fragment never reaches a server, but is dropped if present.
    static func split(_ target: String) -> (path: String, query: String) {
        var value = target
        if let hash = value.firstIndex(of: "#") { value = String(value[..<hash]) }
        guard let question = value.firstIndex(of: "?") else {
            return (value.isEmpty ? "/" : value, "")
        }
        let path = String(value[..<question])
        return (path.isEmpty ? "/" : path, String(value[question...]))
    }

    static func prefix(_ prefix: String, matches path: String) -> Bool {
        if prefix == "/" { return true }
        return path == prefix || path.hasPrefix(prefix + "/")
    }
}
