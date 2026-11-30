import Foundation
import NIOCore
import Testing
@testable import BurrowCore

@Suite struct DNSMessageTests {
    /// A query for `name` as dig sends it (with RD set).
    static func query(_ name: String, type: UInt16, id: UInt16 = 0xBEEF) -> [UInt8] {
        var bytes: [UInt8] = DNSQuery.bytes(id) + [0x01, 0x00] + DNSQuery.bytes(1) + [0, 0, 0, 0, 0, 0]
        for label in name.split(separator: ".") {
            bytes.append(UInt8(label.utf8.count))
            bytes += Array(label.utf8)
        }
        return bytes + [0] + DNSQuery.bytes(type) + DNSQuery.bytes(1)
    }

    @Test func parsesQueries() throws {
        let query = try #require(DNSQuery.parse(Self.query("Shop.Test", type: 28)))
        #expect(query.id == 0xBEEF)
        #expect(query.name == "shop.test")
        #expect(query.type == 28)
        #expect(query.qclass == 1)
        #expect(DNSQuery.parse([1, 2, 3]) == nil)
        var response = Self.query("shop.test", type: 1)
        response[2] |= 0x80 // QR: a response, not a query.
        #expect(DNSQuery.parse(response) == nil)
    }

    @Test func writesAnswers() throws {
        let query = try #require(DNSQuery.parse(Self.query("shop.test", type: 1)))
        let answer = query.answer([DNSQuery.loopbackV4], ttl: 5)
        #expect(Array(answer[0..<2]) == [0xBE, 0xEF])
        #expect(answer[2] & 0x80 != 0, "QR")
        #expect(answer[2] & 0x04 != 0, "AA")
        #expect(answer[2] & 0x01 != 0, "RD copied")
        #expect(answer[3] & 0x0F == 0, "NOERROR")
        #expect(Array(answer[6..<8]) == [0, 1], "one answer")
        #expect(Array(answer.suffix(4)) == [127, 0, 0, 1])

        #expect(query.error(.serverFailure)[3] & 0x0F == 2)
        #expect(Array(query.answer([])[6..<8]) == [0, 0])
    }
}

/// The DNS server queried with dig, over UDP and TCP.
@Suite struct LocalDNSTests {
    func serving(_ domains: [String]) -> ProxyState {
        let state = ProxyState()
        let sites = domains.enumerated().map { index, domain in
            LocalSite(id: EntityID(rawValue: "s\(index)"), port: 4000 + index, route: HTTPSRoute(domain: domain))
        }
        state.update(table: RouteTable(config: BurrowConfig(projects: [Project(id: "p", name: "P", sites: sites)]),
                                       activeProjects: ["p"]), availability: [:])
        return state
    }

    func dig(_ port: Int, _ arguments: [String]) throws -> String {
        try ProcessRunnerSync.run("/usr/bin/dig", ["@127.0.0.1", "-p", String(port), "+time=3", "+tries=1"] + arguments)
    }

    @Test func answersForServedNamesAndForwardsTheRest() async throws {
        // A second server stands in for the network's DNS.
        let upstreamPort = try freePort()
        let upstream = LocalDNS(state: serving(["www.dev.prisgruvan.se"]), upstreams: { [] })
        try await upstream.start(port: upstreamPort)
        let port = try freePort()
        let dns = LocalDNS(state: serving(["dev.prisgruvan.se", "*.shop.test"]),
                           upstreams: { [try! SocketAddress(ipAddress: "127.0.0.1", port: upstreamPort)] })
        try await dns.start(port: port)

        #expect(try dig(port, ["+short", "dev.prisgruvan.se", "A"]).trimmingCharacters(in: .whitespacesAndNewlines) == "127.0.0.1")
        #expect(try dig(port, ["+short", "DEV.prisgruvan.se.", "AAAA"]).trimmingCharacters(in: .whitespacesAndNewlines) == "::1")
        #expect(try dig(port, ["+short", "acme.shop.test", "A"]).contains("127.0.0.1"))
        #expect(try dig(port, ["+short", "+tcp", "acme.shop.test", "A"]).contains("127.0.0.1"))

        // Other record types: the name exists, with no such record.
        let https = try dig(port, ["dev.prisgruvan.se", "TYPE65"])
        #expect(https.contains("status: NOERROR"))
        #expect(https.contains("ANSWER: 0"))

        // Names that aren't served go to the usual DNS.
        #expect(try dig(port, ["+short", "www.dev.prisgruvan.se", "A"]).contains("127.0.0.1"))
        // A wildcard covers names under it, not its base: shop.test is forwarded too.
        #expect(!(try dig(port, ["+short", "shop.test", "A"])).contains("127.0.0.1"))

        await upstream.stop()
        await dns.stop()
    }

    @Test func failsCleanlyWhenTheUsualDNSIsDown() async throws {
        let port = try freePort()
        let nobody = try freePort()
        let dns = LocalDNS(state: serving(["shop.test"]),
                           upstreams: { [try! SocketAddress(ipAddress: "127.0.0.1", port: nobody)] })
        try await dns.start(port: port)
        #expect(try dig(port, ["elsewhere.test", "A"]).contains("status: SERVFAIL"))
        // Served names don't depend on it.
        #expect(try dig(port, ["+short", "shop.test", "A"]).contains("127.0.0.1"))
        await dns.stop()
    }

    @Test func readsTheSystemResolvers() {
        // Present on every Mac with a network; may be empty offline.
        for address in LocalDNS.systemResolvers() {
            #expect(address.port == 53)
        }
    }
}

@Suite struct ResolverFilesTests {
    let directory = FileManager.default.temporaryDirectory.appending(path: "burrow-resolver-\(UUID().uuidString)")

    var files: ResolverFiles { ResolverFiles(directory: directory, dnsPort: 53053) }

    func read(_ name: String) -> String? {
        try? String(contentsOf: directory.appending(path: name), encoding: .utf8)
    }

    @Test func writesUpdatesAndRemovesOnlyItsOwnFiles() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // Another tool's resolver (dnsmasq's, say).
        try "nameserver 127.0.0.1\n".write(to: directory.appending(path: "test"), atomically: true, encoding: .utf8)

        let first = files.plan(for: ["dev.prisgruvan.se", "*.shop.test", "test"])
        #expect(first.write == ["dev.prisgruvan.se", "shop.test"])
        #expect(first.conflicts == ["test"])
        #expect(first.remove.isEmpty)
        try files.apply(first, with: .currentUser)
        #expect(read("shop.test") == "\(ResolverFiles.marker)\nnameserver 127.0.0.1\nport 53053\n")
        #expect(files.plan(for: ["dev.prisgruvan.se", "*.shop.test"]) == ResolverFiles.Plan())

        // A new DNS port rewrites them; a dropped domain's file goes.
        let moved = ResolverFiles(directory: directory, dnsPort: 53054)
        let second = moved.plan(for: ["dev.prisgruvan.se"])
        #expect(second.write == ["dev.prisgruvan.se"])
        #expect(second.remove == ["shop.test"])
        try moved.apply(second, with: .currentUser)
        #expect(read("dev.prisgruvan.se")?.contains("port 53054") == true)
        #expect(read("shop.test") == nil)

        try moved.apply(moved.removeAllPlan(), with: .currentUser)
        #expect(read("dev.prisgruvan.se") == nil)
        #expect(read("test") == "nameserver 127.0.0.1\n", "never touches other tools' files")
    }

    @Test func quotesPathsInTheScript() {
        let odd = ResolverFiles(directory: URL(fileURLWithPath: "/tmp/it's here"), dnsPort: 1)
        let script = odd.script(for: .init(write: ["a.test"]), staging: URL(fileURLWithPath: "/tmp/stage"))
        #expect(script == #"/bin/mkdir -p '/tmp/it'\''s here' && /usr/bin/install -m 0644 '/tmp/stage/a.test' '/tmp/it'\''s here/a.test'"#)
    }

    @Test func reportsAFailedScript() {
        #expect(throws: PrivilegedRunner.RunError.self) {
            try PrivilegedRunner.currentUser.run("exit 3", reason: "test")
        }
    }
}
