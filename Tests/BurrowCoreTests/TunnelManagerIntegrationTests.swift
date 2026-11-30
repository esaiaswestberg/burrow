import Foundation
import Testing
@testable import BurrowCore

/// End-to-end tests against a real sshd: real ssh processes, real sockets.
/// Every forward targets the test sshd itself, so traffic through a tunnel
/// is verified by reading its "SSH-2.0-…" banner.
@MainActor
@Suite(.serialized, .enabled(if: TestSSHServer.isAvailable, "needs /usr/sbin/sshd"))
final class TunnelManagerIntegrationTests {
    final class ConfigBox {
        var config = BurrowConfig()
    }

    let server: TestSSHServer
    let box = ConfigBox()
    let directory: ControlDirectory
    let manager: TunnelManager

    init() throws {
        server = try TestSSHServer()
        // Short path: control sockets must fit in 104 bytes.
        directory = ControlDirectory(path: "/tmp/bwt-\(UUID().uuidString.prefix(6))")
        let box = self.box
        manager = TunnelManager(directory: directory) { box.config }
    }

    deinit {
        try? FileManager.default.removeItem(atPath: directory.path)
    }

    func project(_ tunnels: [Tunnel], id: EntityID = "p") -> Project {
        Project(id: id, name: "P", tunnels: tunnels)
    }

    func local(_ id: EntityID, port: Int) -> Tunnel {
        Tunnel(id: id, name: String(describing: id), machineID: "test",
               kind: .local(bind: nil, port: port, target: .init(host: "127.0.0.1", port: server.port)))
    }

    func activate(_ projects: [Project], machines: [Machine]? = nil) async {
        box.config = BurrowConfig(machines: machines ?? [server.machine()], projects: projects)
        for project in projects { manager.setActive(project.id, true) }
        await manager.waitUntilIdle()
    }

    @Test func localForwardCarriesTraffic() async throws {
        let port = try freePort()
        await activate([project([local("pg", port: port)])])

        #expect(manager.machineStates["test"] == .connected)
        #expect(manager.tunnelStates["pg"] == .up)
        #expect(manager.status(of: box.config.projects[0]) == .up)
        #expect(try readBanner(port: port).hasPrefix("SSH-2.0-"))
    }

    @Test func deactivatingClosesForwardAndConnection() async throws {
        let port = try freePort()
        await activate([project([local("pg", port: port)])])
        #expect(try readBanner(port: port).hasPrefix("SSH-2.0-"))

        manager.setActive("p", false)
        await manager.waitUntilIdle()

        #expect(manager.tunnelStates.isEmpty)
        #expect(manager.machineStates.isEmpty)
        #expect(throws: (any Error).self) { try readBanner(port: port) }
        let sockets = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        #expect(sockets.isEmpty)
    }

    @Test func busyPortFailsOnlyThatTunnel() async throws {
        let busy = try freePort()
        let holder = try PortHolder(port: busy)
        let free = try freePort()
        await activate([project([local("a-busy", port: busy), local("b-free", port: free)])])

        guard case .failed(let reason) = manager.tunnelStates["a-busy"] else {
            Issue.record("expected failure, got \(String(describing: manager.tunnelStates["a-busy"]))")
            return
        }
        #expect(reason == "127.0.0.1:\(busy) is already in use")
        #expect(manager.tunnelStates["b-free"] == .up)
        #expect(manager.status(of: box.config.projects[0]) == .degraded(failed: 1, of: 2))
        #expect(try readBanner(port: free).hasPrefix("SSH-2.0-"))
        withExtendedLifetime(holder) {}
    }

    @Test func remoteAndDynamicForwards() async throws {
        let remotePort = try freePort()
        let socksPort = try freePort()
        await activate([project([
            Tunnel(id: "r", name: "r", machineID: "test",
                   kind: .remote(bind: nil, port: remotePort, target: .init(host: "127.0.0.1", port: server.port))),
            Tunnel(id: "d", name: "d", machineID: "test", kind: .dynamic(bind: nil, port: socksPort)),
        ])])

        #expect(manager.tunnelStates["r"] == .up)
        #expect(manager.tunnelStates["d"] == .up)
        // The "remote" machine is this Mac, so the remote port is reachable here.
        #expect(try readBanner(port: remotePort).hasPrefix("SSH-2.0-"))
        // SOCKS5 greeting with "no authentication" should be accepted.
        #expect(try exchange(port: socksPort, send: [0x05, 0x01, 0x00]) == [0x05, 0x00])
    }

    @Test func projectsShareOneConnection() async throws {
        let a = try freePort()
        let b = try freePort()
        await activate([project([local("a", port: a)], id: "p1"), project([local("b", port: b)], id: "p2")])
        #expect(manager.tunnelStates["a"] == .up && manager.tunnelStates["b"] == .up)

        // Turning one project off keeps the shared connection for the other.
        manager.setActive("p1", false)
        await manager.waitUntilIdle()
        #expect(manager.machineStates["test"] == .connected)
        #expect(throws: (any Error).self) { try readBanner(port: a) }
        #expect(try readBanner(port: b).hasPrefix("SSH-2.0-"))
    }

    @Test func configEditMovesTheForward() async throws {
        let oldPort = try freePort()
        let newPort = try freePort()
        await activate([project([local("pg", port: oldPort)])])

        box.config.projects[0].tunnels[0] = local("pg", port: newPort)
        manager.configDidChange()
        await manager.waitUntilIdle()

        #expect(manager.tunnelStates["pg"] == .up)
        #expect(throws: (any Error).self) { try readBanner(port: oldPort) }
        #expect(try readBanner(port: newPort).hasPrefix("SSH-2.0-"))
    }

    @Test func disablingATunnelClosesIt() async throws {
        let port = try freePort()
        await activate([project([local("pg", port: port)])])

        box.config.projects[0].tunnels[0].enabled = false
        manager.configDidChange()
        await manager.waitUntilIdle()

        #expect(manager.tunnelStates["pg"] == nil)
        #expect(manager.machineStates["test"] == nil)
        #expect(throws: (any Error).self) { try readBanner(port: port) }
    }

    @Test func lostConnectionMarksTunnelsFailed() async throws {
        let port = try freePort()
        await activate([project([local("pg", port: port)])])
        #expect(manager.tunnelStates["pg"] == .up)

        server.killSessions()
        for _ in 0..<100 where manager.machineStates["test"] == .connected {
            try await Task.sleep(for: .milliseconds(50))
        }

        guard case .failed = manager.machineStates["test"] else {
            Issue.record("machine should have failed, is \(String(describing: manager.machineStates["test"]))")
            return
        }
        guard case .failed(let reason) = manager.tunnelStates["pg"] else {
            Issue.record("tunnel should have failed")
            return
        }
        #expect(reason.hasPrefix("Connection lost"))
        #expect(manager.isActive("p"))
    }

    @Test func unreachableHostFailsTheMachine() async throws {
        var machine = server.machine()
        machine.source = .manual(.init(hostname: "127.0.0.1", port: try freePort(),
                                       identityFile: server.clientKey.path))
        await activate([project([local("pg", port: try freePort())])], machines: [machine])

        guard case .failed(let reason) = manager.machineStates["test"] else {
            Issue.record("expected machine failure")
            return
        }
        #expect(reason.contains("Connection refused"), "\(reason)")
        guard case .failed(let tunnelReason) = manager.tunnelStates["pg"] else {
            Issue.record("expected tunnel failure")
            return
        }
        #expect(tunnelReason.hasPrefix("Couldn't connect"))
    }

    @Test func unknownMachineFailsTheTunnel() async throws {
        let tunnel = Tunnel(id: "pg", name: "pg", machineID: "nope", kind: .dynamic(bind: nil, port: try freePort()))
        await activate([project([tunnel])])
        #expect(manager.tunnelStates["pg"] == .failed("No machine with id \"nope\""))
        #expect(manager.machineStates.isEmpty)
    }

    @Test func shutdownClosesEverything() async throws {
        let port = try freePort()
        await activate([project([local("pg", port: port)])])
        await manager.shutdown()
        #expect(manager.activeProjectIDs.isEmpty)
        #expect(manager.machineStates.isEmpty)
        #expect(throws: (any Error).self) { try readBanner(port: port) }
    }
}
