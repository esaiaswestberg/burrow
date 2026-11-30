import Testing
@testable import BurrowCore

@Suite struct RouteTableTests {
    func tunnel(_ id: EntityID, port: Int, bind: String? = nil, _ https: HTTPSRoute?) -> Tunnel {
        Tunnel(id: id, name: id.rawValue, machineID: "box",
               kind: .local(bind: bind, port: port, target: .init(host: "localhost", port: port)), https: https)
    }

    /// Prisgruvan: Vite at the root, Bun under /api, tenant previews on a wildcard.
    var prisgruvan: Project {
        Project(id: "pg", name: "Prisgruvan", tunnels: [
            tunnel("vite", port: 5174, HTTPSRoute(domain: "dev.prisgruvan.se")),
            tunnel("bun", port: 3000, HTTPSRoute(domain: "dev.prisgruvan.se", path: "/api", stripPath: true,
                                                 hostHeader: .localhost)),
            tunnel("db", port: 5432, nil),
        ], sites: [
            LocalSite(id: "tenants", port: 4000, route: HTTPSRoute(domain: "*.dev.prisgruvan.se")),
            LocalSite(id: "admin", port: 4100, route: HTTPSRoute(domain: "admin.dev.prisgruvan.se")),
        ])
    }

    func table(_ projects: [Project], active: [EntityID]) -> RouteTable {
        RouteTable(config: BurrowConfig(projects: projects), activeProjects: active)
    }

    @Test func longestPathPrefixWinsOnWholeSegments() throws {
        let routes = table([prisgruvan], active: ["pg"])
        func owner(_ target: String, host: String = "dev.prisgruvan.se") -> RouteTable.Route.Owner? {
            routes.match(host: host, target: target)?.route.owner
        }
        #expect(owner("/") == .tunnel("vite"))
        #expect(owner("/src/main.ts?t=1") == .tunnel("vite"))
        #expect(owner("/api") == .tunnel("bun"))
        #expect(owner("/api/orders?page=2") == .tunnel("bun"))
        #expect(owner("/apiary") == .tunnel("vite"))
        #expect(owner("/", host: "DEV.Prisgruvan.SE.:443") == .tunnel("vite"))
    }

    @Test func strippingKeepsTheQuery() throws {
        let routes = table([prisgruvan], active: ["pg"])
        #expect(routes.match(host: "dev.prisgruvan.se", target: "/api/orders?page=2")?.target == "/orders?page=2")
        #expect(routes.match(host: "dev.prisgruvan.se", target: "/api?x=1")?.target == "/?x=1")
        #expect(routes.match(host: "dev.prisgruvan.se", target: "/api")?.target == "/")
        // Routes that don't strip forward the target unchanged (fragments never reach servers).
        #expect(routes.match(host: "dev.prisgruvan.se", target: "/a/b?c#d")?.target == "/a/b?c")
    }

    @Test func exactDomainsBeatWildcards() {
        let routes = table([prisgruvan], active: ["pg"])
        #expect(routes.match(host: "acme.dev.prisgruvan.se", target: "/")?.route.owner == .site("tenants"))
        #expect(routes.match(host: "admin.dev.prisgruvan.se", target: "/")?.route.owner == .site("admin"))
        // One label only, like a certificate.
        #expect(routes.match(host: "a.b.dev.prisgruvan.se", target: "/") == nil)
        #expect(routes.match(host: "prisgruvan.se", target: "/") == nil)
    }

    @Test func upstreamsAndHostHeaders() throws {
        let project = Project(id: "p", name: "P", tunnels: [
            tunnel("any", port: 1, bind: "0.0.0.0", HTTPSRoute(domain: "a.test")),
            tunnel("v6", port: 2, bind: "[::1]", HTTPSRoute(domain: "b.test")),
            tunnel("lan", port: 3, bind: "192.168.1.5", HTTPSRoute(domain: "c.test")),
            tunnel("name", port: 4, bind: "localhost", HTTPSRoute(domain: "d.test", hostHeader: .localhost)),
        ])
        let routes = table([project], active: ["p"])
        let upstreams = ["a.test", "b.test", "c.test", "d.test"].map { routes.match(host: $0, target: "/")?.route.upstream }
        #expect(upstreams == [
            HostPort(host: "127.0.0.1", port: 1), HostPort(host: "::1", port: 2),
            HostPort(host: "192.168.1.5", port: 3), HostPort(host: "127.0.0.1", port: 4),
        ])
        #expect(routes.match(host: "a.test", target: "/")?.hostHeader(original: "a.test") == "a.test")
        #expect(routes.match(host: "d.test", target: "/")?.hostHeader(original: "d.test") == "localhost:4")
    }

    @Test func firstActivatedProjectWinsAConflict() {
        let a = Project(id: "a", name: "A", tunnels: [tunnel("ta", port: 1, HTTPSRoute(domain: "shop.test"))])
        let b = Project(id: "b", name: "B", tunnels: [tunnel("tb", port: 2, HTTPSRoute(domain: "Shop.test/".replacingOccurrences(of: "/", with: "")))])

        let bFirst = table([a, b], active: ["b", "a"])
        #expect(bFirst.match(host: "shop.test", target: "/")?.route.owner == .tunnel("tb"))
        #expect(bFirst.conflicts.map(\.route.owner) == [.tunnel("ta")])
        #expect(bFirst.conflicts.first?.winner.owner == .tunnel("tb"))

        // Inactive projects keep their routes (for the status page) but never conflict.
        let onlyA = table([a, b], active: ["a"])
        #expect(onlyA.match(host: "shop.test", target: "/")?.route.isActive == true)
        #expect(onlyA.conflicts.isEmpty)

        let none = table([a, b], active: [])
        #expect(none.match(host: "shop.test", target: "/")?.route.owner == .tunnel("ta"))
        #expect(none.match(host: "shop.test", target: "/")?.route.isActive == false)
    }

    @Test func skipsDisabledInvalidAndNonLocalRoutes() {
        var off = tunnel("off", port: 1, HTTPSRoute(domain: "off.test"))
        off.enabled = false
        let remote = Tunnel(id: "remote", name: "R", machineID: "box",
                            kind: .remote(bind: nil, port: 9, target: .init(host: "localhost", port: 9)),
                            https: HTTPSRoute(domain: "remote.test"))
        let project = Project(id: "p", name: "P", tunnels: [
            off, remote,
            tunnel("bad", port: 2, HTTPSRoute(domain: "nodot")),
            tunnel("ok", port: 3, HTTPSRoute(domain: "ok.test")),
        ], sites: [LocalSite(id: "zero", port: 0, route: HTTPSRoute(domain: "zero.test"))])
        let routes = table([project], active: ["p"])
        #expect(routes.routes.map(\.owner) == [.tunnel("ok")])
        #expect(routes.domains == ["ok.test"])
    }

    @Test func domainsAreUniqueAndSorted() {
        #expect(table([prisgruvan], active: []).domains
            == ["*.dev.prisgruvan.se", "admin.dev.prisgruvan.se", "dev.prisgruvan.se"])
    }

    @Test func hostNamesAndTargets() {
        #expect(RouteTable.hostName("Shop.Test:8443") == "shop.test")
        #expect(RouteTable.hostName("[::1]:443") == "::1")
        #expect(RouteTable.hostName("shop.test.") == "shop.test")
        #expect(RouteTable.split("") == ("/", ""))
        #expect(RouteTable.split("?a=1") == ("/", "?a=1"))
        #expect(RouteTable.split("/x?a=1#f") == ("/x", "?a=1"))
    }
}

import NIOHTTP1

@Suite struct ProxyHeaderTests {
    let match = RouteTable(
        config: BurrowConfig(projects: [Project(id: "p", name: "P", sites: [
            LocalSite(id: "s", port: 3000, route: HTTPSRoute(domain: "shop.test", path: "/api", stripPath: true)),
        ])]),
        activeProjects: ["p"]
    ).match(host: "shop.test", target: "/api/x?y=1")!

    @Test func dropsHopByHopAndRewritesForwardedHeaders() {
        let head = HTTPRequestHead(version: .http1_1, method: .POST, uri: "/api/x?y=1", headers: [
            "Host": "shop.test", "Connection": "keep-alive, X-Secret", "X-Secret": "drop me", "Keep-Alive": "5",
            "Transfer-Encoding": "chunked", "X-Forwarded-For": "10.0.0.1", "X-Forwarded-Proto": "http",
            "Cookie": "a=1", "Content-Type": "application/json",
        ])
        let out = ProxyHandler.upstreamHead(head, match: match, originalHost: "shop.test",
                                            clientAddress: "127.0.0.1", localPort: 443, upgrade: false)
        #expect(out.uri == "/x?y=1")
        #expect(out.method == .POST)
        #expect(out.headers["host"] == ["shop.test"])
        #expect(out.headers["x-secret"].isEmpty, "named in Connection, so hop-by-hop")
        #expect(out.headers["keep-alive"].isEmpty && out.headers["transfer-encoding"].isEmpty)
        #expect(out.headers["x-forwarded-for"] == ["10.0.0.1, 127.0.0.1"])
        #expect(out.headers["x-forwarded-proto"] == ["https"])
        #expect(out.headers["x-forwarded-host"] == ["shop.test"])
        #expect(out.headers["x-forwarded-port"] == ["443"])
        #expect(out.headers["connection"] == ["close"])
        #expect(out.headers["cookie"] == ["a=1"])
        #expect(out.headers["content-type"] == ["application/json"])
    }

    @Test func keepsUpgradeHeadersForWebSockets() {
        let head = HTTPRequestHead(version: .http1_1, method: .GET, uri: "/api/ws", headers: [
            "Host": "shop.test", "Connection": "Upgrade", "Upgrade": "websocket", "Sec-WebSocket-Key": "abc",
        ])
        let out = ProxyHandler.upstreamHead(head, match: match, originalHost: "shop.test",
                                            clientAddress: nil, localPort: 443, upgrade: true)
        #expect(out.headers["connection"] == ["Upgrade"])
        #expect(out.headers["upgrade"] == ["websocket"])
        #expect(out.headers["sec-websocket-key"] == ["abc"])
        #expect(out.headers["x-forwarded-for"].isEmpty)
    }
}
