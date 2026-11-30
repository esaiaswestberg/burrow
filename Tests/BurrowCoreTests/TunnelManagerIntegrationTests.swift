import Darwin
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
        box.config = BurrowConfig(preferences: box.config.preferences,
                                  machines: machines ?? [server.machine()], projects: projects)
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

        // Detected before ssh is even asked, and the owner is named.
        guard case .conflict(let reason) = manager.tunnelStates["a-busy"] else {
            Issue.record("expected conflict, got \(String(describing: manager.tunnelStates["a-busy"]))")
            return
        }
        #expect(reason.hasPrefix("127.0.0.1:\(busy) is in use by "))
        #expect(reason.hasSuffix("(pid \(getpid()))"))
        #expect(manager.tunnelStates["b-free"] == .up)
        #expect(manager.status(of: box.config.projects[0]) == .degraded(failed: 0, conflicts: 1, of: 2))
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

    @Test func lostConnectionMarksTunnelsFailedWhenReconnectIsOff() async throws {
        let port = try freePort()
        var machine = server.machine()
        machine.keepalive = nil
        box.config.preferences.reconnect.enabled = false
        let prefs = box.config.preferences
        await activate([project([local("pg", port: port)])])
        box.config.preferences = prefs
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

        // A refused connection is network trouble, so it's retried with backoff.
        guard case .reconnecting(let attempt, let reason) = manager.machineStates["test"] else {
            Issue.record("expected reconnecting, got \(String(describing: manager.machineStates["test"]))")
            return
        }
        #expect(attempt == 1)
        #expect(reason.contains("Connection refused"), "\(reason)")
        #expect(manager.tunnelStates["pg"] == .starting)
        #expect(manager.nextAttempt(for: "test") != nil)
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

    // MARK: Several projects and machines

    @Test func identicalTunnelsInTwoProjectsShareOneForward() async throws {
        let port = try freePort()
        let p1 = project([local("pg-1", port: port)], id: "p1")
        let p2 = project([local("pg-2", port: port)], id: "p2")
        await activate([p1, p2])
        #expect(manager.tunnelStates["pg-1"] == .up)
        #expect(manager.tunnelStates["pg-2"] == .up)

        // Turning one project off must not take the forward from the other.
        manager.setActive("p1", false)
        await manager.waitUntilIdle()
        #expect(manager.tunnelStates["pg-1"] == nil)
        #expect(manager.tunnelStates["pg-2"] == .up)
        #expect(try readBanner(port: port).hasPrefix("SSH-2.0-"))

        manager.setActive("p2", false)
        await manager.waitUntilIdle()
        #expect(throws: (any Error).self) { try readBanner(port: port) }
    }

    @Test func samePortWithDifferentTargetsConflicts() async throws {
        let port = try freePort()
        let other = Tunnel(id: "other", name: "other", machineID: "test",
                           kind: .local(bind: nil, port: port, target: .init(host: "127.0.0.1", port: 1)))
        await activate([project([local("a", port: port)], id: "p1"), project([other], id: "p2")])

        // The earlier-activated project keeps the port.
        #expect(manager.tunnelStates["a"] == .up)
        #expect(manager.tunnelStates["other"] == .conflict("127.0.0.1:\(port) is already used by a in P"))
    }

    @Test func projectSpansTwoMachines() async throws {
        let second = try TestSSHServer()
        let portA = try freePort()
        let portB = try freePort()
        let onB = Tunnel(id: "b", name: "b", machineID: "second",
                         kind: .local(bind: nil, port: portB, target: .init(host: "127.0.0.1", port: second.port)))
        await activate([project([local("a", port: portA), onB])],
                       machines: [server.machine(), second.machine(id: "second")])

        #expect(manager.machineStates["test"] == .connected)
        #expect(manager.machineStates["second"] == .connected)
        #expect(try readBanner(port: portA).hasPrefix("SSH-2.0-"))
        #expect(try readBanner(port: portB).hasPrefix("SSH-2.0-"))

        // Losing one machine leaves the other's tunnels alone while it retries.
        second.stop()
        for _ in 0..<100 where manager.machineStates["second"] == .connected {
            try await Task.sleep(for: .milliseconds(50))
        }
        guard case .reconnecting = manager.machineStates["second"] else {
            Issue.record("lost machine should be reconnecting, is \(String(describing: manager.machineStates["second"]))")
            return
        }
        #expect(manager.tunnelStates["b"] == .starting)
        #expect(manager.tunnelStates["a"] == .up)
        #expect(manager.status(of: box.config.projects[0]) == .starting)
        #expect(try readBanner(port: portA).hasPrefix("SSH-2.0-"))
    }

    @Test func slowMachineDoesNotHoldUpOthers() async throws {
        // Accepts TCP connections but never sends an SSH banner.
        let silentPort = try freePort()
        let silent = try PortHolder(port: silentPort)
        let slow = Machine(id: "slow", name: "Slow",
                           source: .manual(.init(hostname: "127.0.0.1", port: silentPort)),
                           options: ["ConnectTimeout": "4", "IdentityAgent": "none"])
        let fastPort = try freePort()
        let onSlow = Tunnel(id: "s", name: "s", machineID: "slow", kind: .dynamic(bind: nil, port: try freePort()))

        box.config = BurrowConfig(machines: [server.machine(), slow],
                                  projects: [project([onSlow, local("fast", port: fastPort)])])
        let started = ContinuousClock.now
        manager.setActive("p", true)

        while manager.tunnelStates["fast"] != .up, ContinuousClock.now - started < .seconds(3) {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(manager.tunnelStates["fast"] == .up, "fast tunnel waited for the slow machine")
        #expect(manager.machineStates["slow"] == .connecting)

        await manager.waitUntilIdle()
        guard case .reconnecting = manager.machineStates["slow"] else {
            Issue.record("slow machine should time out and retry, is \(String(describing: manager.machineStates["slow"]))")
            return
        }
        withExtendedLifetime(silent) {}
    }

    // MARK: Collisions

    @Test func conflictedTunnelStartsOnceThePortFrees() async throws {
        let port = try freePort()
        let other = Tunnel(id: "other", name: "other", machineID: "test",
                           kind: .local(bind: nil, port: port, target: .init(host: "127.0.0.1", port: server.port)))
        let first = Tunnel(id: "first", name: "first", machineID: "test",
                           kind: .local(bind: nil, port: port, target: .init(host: "127.0.0.1", port: 1)))
        await activate([project([first], id: "p1"), project([other], id: "p2")])
        guard case .conflict = manager.tunnelStates["other"] else {
            Issue.record("expected conflict")
            return
        }

        manager.setActive("p1", false)
        await manager.waitUntilIdle()
        #expect(manager.tunnelStates["other"] == .up)
        #expect(try readBanner(port: port).hasPrefix("SSH-2.0-"))
    }

    @Test func conflictsWithinOneProjectKeepTheFirstTunnel() async throws {
        let port = try freePort()
        let second = Tunnel(id: "b", name: "second", machineID: "test",
                            kind: .local(bind: "localhost", port: port, target: .init(host: "127.0.0.1", port: 1)))
        await activate([project([local("a", port: port), second])])
        #expect(manager.tunnelStates["a"] == .up)
        #expect(manager.tunnelStates["b"] == .conflict("localhost:\(port) is already used by a in P"))
    }

    @Test func busyRemotePortIsAConflict() async throws {
        // The "machine" is this Mac, so holding the port here makes it busy there.
        let port = try freePort()
        let v4 = try PortHolder(port: port)
        let v6 = try PortHolder(port: port, address: "::1")
        await activate([project([
            Tunnel(id: "r", name: "r", machineID: "test",
                   kind: .remote(bind: nil, port: port, target: .init(host: "127.0.0.1", port: 1))),
        ])])
        #expect(manager.tunnelStates["r"] == .conflict(
            "Port \(port) on Test sshd is already in use, or remote forwarding isn't allowed there"))
        withExtendedLifetime((v4, v6)) {}
    }
}
