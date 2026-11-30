import Darwin
import Testing
@testable import BurrowCore

@Suite struct CollisionEngineTests {
    func local(_ bind: String?, _ port: Int = 5432, target: Int = 5432, machine: EntityID = "m") -> Tunnel {
        Tunnel(name: "T", machineID: machine, kind: .local(bind: bind, port: port, target: .init(host: "db", port: target)))
    }

    @Test(arguments: [
        (nil as String?, ["127.0.0.1"]),
        ("localhost", ["127.0.0.1", "::1"]),
        ("LOCALHOST", ["127.0.0.1", "::1"]),
        ("0.0.0.0", ["0.0.0.0"]),
        ("*", ["0.0.0.0"]),
        ("", ["0.0.0.0"]),
        ("::", ["::"]),
        ("[::]", ["::"]),
        ("[::1]", ["::1"]),
        ("10.0.0.5", ["10.0.0.5"]),
    ])
    func normalizesLocalBinds(bind: String?, expected: [String]) {
        #expect(CollisionEngine.addresses(for: bind, side: .local) == expected)
    }

    @Test func remoteDefaultIsLoopbackOnBothFamilies() {
        #expect(CollisionEngine.addresses(for: nil, side: .remote(machineID: "m")) == ["127.0.0.1", "::1"])
    }

    @Test(arguments: [
        // (bind a, bind b, collide?)
        (nil as String?, nil as String?, true),
        (nil, "localhost", true),
        ("::1", nil, false),
        ("::1", "localhost", true),
        (nil, "0.0.0.0", true),
        ("10.0.0.5", "0.0.0.0", true),
        ("::1", "0.0.0.0", false),
        ("::1", "::", true),
        (nil, "::", true),
        ("10.0.0.5", nil, false),
        ("10.0.0.5", "10.0.0.6", false),
    ])
    func addressOverlap(a: String?, b: String?, collide: Bool) {
        #expect(CollisionEngine.collide(local(a, target: 1), local(b, target: 2)) == collide)
        #expect(CollisionEngine.collide(local(b, target: 2), local(a, target: 1)) == collide)
    }

    @Test func differentPortsNeverCollide() {
        #expect(!CollisionEngine.collide(local(nil, 5432), local(nil, 5433)))
    }

    @Test func identicalForwardsShareInsteadOfColliding() {
        #expect(!CollisionEngine.collide(local(nil), local(nil)))
        // Same spec through different machines: both want the same local port.
        #expect(CollisionEngine.collide(local(nil, machine: "a"), local(nil, machine: "b")))
    }

    @Test func remoteEndpointsCollideOnlyOnTheSameMachine() {
        func remote(_ machine: EntityID, target: Int) -> Tunnel {
            Tunnel(name: "R", machineID: machine,
                   kind: .remote(bind: nil, port: 9000, target: .init(host: "localhost", port: target)))
        }
        #expect(CollisionEngine.collide(remote("a", target: 1), remote("a", target: 2)))
        #expect(!CollisionEngine.collide(remote("a", target: 1), remote("b", target: 2)))
        // A remote port never clashes with a local one.
        #expect(!CollisionEngine.collide(remote("a", target: 1), local(nil, 9000)))
    }

    @Test func dynamicCollidesWithLocalOnSamePort() {
        let socks = Tunnel(name: "S", machineID: "m", kind: .dynamic(bind: nil, port: 5432))
        #expect(CollisionEngine.collide(socks, local(nil)))
    }

    @Test func collisionsWithinProjectSkipDisabledTunnels() {
        var disabled = local(nil, target: 3)
        disabled.enabled = false
        let project = Project(name: "P", tunnels: [local(nil, target: 1), local(nil, 5433), local(nil, target: 2), disabled])
        #expect(CollisionEngine.collisions(within: project).map { [$0.0, $0.1] } == [[0, 2]])
    }

    @Test func endpointDescriptions() {
        #expect(CollisionEngine.endpoint(of: local(nil)).description == "127.0.0.1:5432")
        #expect(CollisionEngine.endpoint(of: local("localhost")).description == "localhost:5432")
        #expect(CollisionEngine.endpoint(of: local("::1")).description == "[::1]:5432")
    }
}

@Suite struct PortScannerTests {
    @Test func findsThisProcessListening() throws {
        let port = try freePort()
        let holder = try PortHolder(port: port)
        let endpoint = Endpoint(side: .local, addresses: ["127.0.0.1"], port: port)

        let owners = PortScanner.owners(of: endpoint, in: PortScanner.listeners())
        #expect(owners.map(\.pid) == [getpid()])
        #expect(!(owners.first?.processName.isEmpty ?? true))
        #expect(PortScanner.owners(of: endpoint, in: PortScanner.listeners(), excluding: [getpid()]).isEmpty)
        #expect(!PortScanner.canBind(endpoint))
        withExtendedLifetime(holder) {}
    }

    @Test func wildcardListenerOwnsLoopback() throws {
        let port = try freePort()
        let holder = try PortHolder(port: port, address: "0.0.0.0")
        let endpoint = Endpoint(side: .local, addresses: ["127.0.0.1"], port: port)
        #expect(PortScanner.owners(of: endpoint, in: PortScanner.listeners()).map(\.pid) == [getpid()])
        withExtendedLifetime(holder) {}
    }

    @Test func freePortIsBindable() throws {
        let endpoint = Endpoint(side: .local, addresses: ["127.0.0.1", "::1"], port: try freePort())
        #expect(PortScanner.canBind(endpoint))
        #expect(PortScanner.owners(of: endpoint, in: PortScanner.listeners()).isEmpty)
    }

    @Test func remoteEndpointsAreNotScanned() throws {
        let port = try freePort()
        let holder = try PortHolder(port: port)
        let endpoint = Endpoint(side: .remote(machineID: "m"), addresses: ["127.0.0.1"], port: port)
        #expect(PortScanner.owners(of: endpoint, in: PortScanner.listeners()).isEmpty)
        #expect(PortScanner.canBind(endpoint))
        withExtendedLifetime(holder) {}
    }
}
