import Darwin

/// Where a tunnel listens: on this Mac, or on a machine (for `-R`).
public struct Endpoint: Hashable, Sendable, CustomStringConvertible {
    public enum Side: Hashable, Sendable {
        case local
        case remote(machineID: EntityID)
    }

    public var side: Side
    /// Concrete addresses this endpoint occupies, normalized (see ``CollisionEngine/addresses(for:side:)``).
    public var addresses: [String]
    public var port: Int

    public var description: String {
        let address = addresses.count == 1 ? addresses[0] : (addresses.contains("127.0.0.1") ? "localhost" : addresses.joined(separator: "/"))
        return "\(SSHCommandBuilder.address(address)):\(port)"
    }
}

/// Decides when two listeners would fight over the same port. Pure logic,
/// used at activation time and for edit-time warnings.
public enum CollisionEngine {
    /// Matches every address (IPv6 any; dual-stack on macOS by default).
    static let anyAddress = "::"
    /// Matches every IPv4 address.
    static let anyIPv4 = "0.0.0.0"

    public static func endpoint(of tunnel: Tunnel) -> Endpoint {
        switch tunnel.kind {
        case let .local(bind, port, _), let .dynamic(bind, port):
            Endpoint(side: .local, addresses: addresses(for: bind, side: .local), port: port)
        case let .remote(bind, port, _):
            Endpoint(side: .remote(machineID: tunnel.machineID),
                     addresses: addresses(for: bind, side: .remote(machineID: tunnel.machineID)), port: port)
        }
    }

    /// The addresses a bind setting really occupies.
    /// - nil: 127.0.0.1 locally (Burrow's default); loopback on both families
    ///   remotely (sshd's default without GatewayPorts).
    /// - localhost: 127.0.0.1 and ::1, which is what ssh binds.
    /// - `0.0.0.0`/`*`/empty: all IPv4. `::`: everything.
    public static func addresses(for bind: String?, side: Endpoint.Side) -> [String] {
        guard var value = bind?.trimmingCharacters(in: .whitespaces).lowercased() else {
            return side == .local ? [SSHCommandBuilder.defaultLocalBind] : ["127.0.0.1", "::1"]
        }
        if value.hasPrefix("["), value.hasSuffix("]") { value = String(value.dropFirst().dropLast()) }
        switch value {
        case "localhost": return ["127.0.0.1", "::1"]
        case "", "*", "0.0.0.0": return [anyIPv4]
        case "::", "0:0:0:0:0:0:0:0": return [anyAddress]
        default: return [value]
        }
    }

    /// Whether two endpoints can't both listen at once.
    public static func overlaps(_ a: Endpoint, _ b: Endpoint) -> Bool {
        a.side == b.side && a.port == b.port && addressesOverlap(a.addresses, b.addresses)
    }

    static func addressesOverlap(_ a: [String], _ b: [String]) -> Bool {
        for x in a {
            for y in b where addressOverlaps(x, y) {
                return true
            }
        }
        return false
    }

    static func addressOverlaps(_ x: String, _ y: String) -> Bool {
        if x == y || x == anyAddress || y == anyAddress { return true }
        // 0.0.0.0 covers every IPv4 address, and hostnames we can't resolve.
        if x == anyIPv4 { return !isIPv6(y) }
        if y == anyIPv4 { return !isIPv6(x) }
        return false
    }

    static func isIPv6(_ address: String) -> Bool {
        var storage = in6_addr()
        return inet_pton(AF_INET6, address, &storage) == 1
    }

    /// A tunnel that two tunnels would both need: same machine and spec. Those
    /// share one forward instead of colliding.
    static func sameForward(_ a: Tunnel, _ b: Tunnel) -> Bool {
        a.machineID == b.machineID && a.kind == b.kind
    }

    /// Whether two tunnels can't be up at the same time.
    public static func collide(_ a: Tunnel, _ b: Tunnel) -> Bool {
        !sameForward(a, b) && overlaps(endpoint(of: a), endpoint(of: b))
    }

    /// Enabled tunnels in a project that won't start because an earlier one
    /// holds their port, as `(winner, loser)` index pairs. Mirrors activation:
    /// tunnels claim ports in order, and one identical to a running tunnel
    /// shares its forward rather than losing.
    public static func collisions(within project: Project) -> [(Int, Int)] {
        let tunnels = project.tunnels
        var claimed: [Int] = []
        var result: [(Int, Int)] = []
        for j in tunnels.indices where tunnels[j].enabled {
            if let winner = claimed.first(where: { collide(tunnels[$0], tunnels[j]) }) {
                result.append((winner, j))
            } else {
                claimed.append(j)
            }
        }
        return result
    }
}
