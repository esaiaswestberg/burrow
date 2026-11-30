import Foundation

/// What the HTTPS proxy serves: the route table and whether each route's
/// port is ready. Updated by the app (from the main thread) whenever config or
/// tunnel states change; read by the proxy's threads on every request.
public final class ProxyState: @unchecked Sendable {
    /// Whether a route's port should answer right now.
    public enum Availability: Hashable, Sendable {
        case ready
        /// The tunnel is connecting or reconnecting.
        case starting
        /// The tunnel failed or was skipped; the reason is shown on the status page.
        case failed(String)
    }

    private let lock = NSLock()
    private var table = RouteTable()
    private var availability: [RouteTable.Route.Owner: Availability] = [:]

    public init() {}

    public func update(table: RouteTable, availability: [RouteTable.Route.Owner: Availability]) {
        lock.withLock {
            self.table = table
            self.availability = availability
        }
    }

    public var routes: RouteTable { lock.withLock { table } }

    /// A route's availability; sites (ports on this Mac) default to ready,
    /// since only connecting tells whether something listens there.
    public func availability(of route: RouteTable.Route) -> Availability {
        lock.withLock { availability[route.owner] } ?? .ready
    }

    /// The configured domain whose certificate fits `host`: the host itself,
    /// or a wildcard covering it.
    public func certificateDomain(forHost host: String) -> String? {
        let name = RouteTable.hostName(host)
        let domains = routes.domains
        if domains.contains(name) { return name }
        return domains.first { DomainName.isWildcard($0) && DomainName.matches($0, host: name) }
    }
}
