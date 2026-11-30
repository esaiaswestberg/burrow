import Foundation
import Testing
@testable import BurrowCore

/// Reconnecting, wake/network handling and health checks against a real sshd.
/// Timing is shortened and jitter turned off so the tests run in seconds.
@MainActor
@Suite(.serialized, .enabled(if: TestSSHServer.isAvailable, "needs /usr/sbin/sshd"))
final class ResilienceIntegrationTests {
    final class ConfigBox {
        var config = BurrowConfig()
    }

    let server: TestSSHServer
    let box = ConfigBox()
    let directory: ControlDirectory
    let manager: TunnelManager
    let port: Int

    init() throws {
        server = try TestSSHServer()
        directory = ControlDirectory(path: "/tmp/bwr-\(UUID().uuidString.prefix(6))")
        let box = self.box
        manager = TunnelManager(
            directory: directory,
            timing: .init(healthInterval: .milliseconds(500), probeTimeout: .seconds(1), jitter: false)
        ) { box.config }
        port = try freePort()
        box.config = BurrowConfig(
            machines: [server.machine()],
            projects: [Project(id: "p", name: "P", tunnels: [
                Tunnel(id: "t", name: "t", machineID: "test",
                       kind: .local(bind: nil, port: port, target: .init(host: "127.0.0.1", port: server.port))),
            ])]
        )
    }

    deinit {
        try? FileManager.default.removeItem(atPath: directory.path)
    }

    func activate() async {
        manager.setActive("p", true)
        await manager.waitUntilIdle()
    }

    /// Polls until `condition` holds or `seconds` pass.
    func eventually(_ seconds: Double = 10, _ condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .milliseconds(Int(seconds * 1000))
        while !condition() {
            if ContinuousClock.now > deadline { return false }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return true
    }

    var isUp: Bool {
        manager.machineStates["test"] == .connected && manager.tunnelStates["t"] == .up
    }

    @Test func reconnectsAfterTheConnectionDrops() async throws {
        await activate()
        #expect(isUp)

        server.killSessions()
        #expect(await eventually { self.manager.machineStates["test"] != .connected })
        #expect(await eventually { self.isUp }, "state: \(String(describing: manager.machineStates["test"]))")
        #expect(try readBanner(port: port).hasPrefix("SSH-2.0-"))
    }

    @Test func keepsTryingUntilTheServerIsBack() async throws {
        await activate()
        server.stop()

        // Retries back off: attempt 1 right away, then 1s, 2s…
        #expect(await eventually {
            if case .reconnecting(let attempt, _) = self.manager.machineStates["test"] { attempt >= 2 } else { false }
        })
        #expect(manager.tunnelStates["t"] == .starting)
        #expect(manager.nextAttempt(for: "test") != nil)

        try server.start()
        #expect(await eventually(15) { self.isUp })
        #expect(manager.nextAttempt(for: "test") == nil)
        #expect(try readBanner(port: port).hasPrefix("SSH-2.0-"))
    }

    @Test func wakeRestartsAConnectionThatStoppedAnswering() async throws {
        await activate()
        // The ssh process and TCP connection look fine, but nothing answers.
        server.pauseSessions()
        defer { server.killSessions() }

        manager.systemDidWake()
        await manager.waitUntilIdle()
        // The probe timed out and a fresh connection replaced the frozen one.
        #expect(await eventually { self.isUp })
        #expect(try readBanner(port: port).hasPrefix("SSH-2.0-"))
    }

    @Test func wakeLeavesHealthyConnectionsAlone() async throws {
        await activate()
        let logCount = manager.logs.entries.count
        manager.systemDidWake()
        await manager.waitUntilIdle()
        #expect(isUp)
        #expect(!manager.logs.entries.dropFirst(logCount).contains { $0.message.contains("stopped responding") })
    }

    @Test func waitsWhileOfflineAndReconnectsWhenBack() async throws {
        await activate()
        manager.networkDidChange(available: false)
        server.killSessions()

        #expect(await eventually { self.manager.machineStates["test"] == .waitingForNetwork })
        try await Task.sleep(for: .seconds(1.5))
        #expect(manager.machineStates["test"] == .waitingForNetwork, "no attempts while offline")

        manager.networkDidChange(available: true)
        #expect(await eventually { self.isUp })
    }

    @Test func disabledReconnectLeavesTheMachineFailed() async throws {
        box.config.preferences.reconnect.enabled = false
        await activate()
        server.killSessions()

        #expect(await eventually {
            if case .failed = self.manager.machineStates["test"] { true } else { false }
        })
        try await Task.sleep(for: .seconds(1.5))
        guard case .failed = manager.machineStates["test"] else {
            Issue.record("should stay failed, is \(String(describing: manager.machineStates["test"]))")
            return
        }

        // Toggling the project is the user asking to try again.
        manager.setActive("p", false)
        await manager.waitUntilIdle()
        await activate()
        #expect(isUp)
    }

    @Test func skippedTunnelStartsWhenThePortFrees() async throws {
        var holder: PortHolder? = try PortHolder(port: port)
        await activate()
        guard case .conflict = manager.tunnelStates["t"] else {
            Issue.record("expected a conflict")
            return
        }

        holder = nil
        // No user action: the periodic health pass picks it up.
        #expect(await eventually(5) { self.manager.tunnelStates["t"] == .up })
        withExtendedLifetime(holder) {}
    }

    @Test func restoresProjectsFromTheLastRun() async throws {
        var reported: [[EntityID]] = []
        manager.onActiveProjectsChanged = { reported.append($0) }

        manager.restore(["gone", "p"])
        await manager.waitUntilIdle()
        #expect(manager.activeProjectIDs == ["p"])
        #expect(isUp)
        #expect(reported.isEmpty, "restoring isn't a user change")

        manager.setActive("p", false)
        #expect(reported.last == [])
        await manager.waitUntilIdle()

        // Quitting doesn't overwrite what to restore.
        manager.setActive("p", true)
        await manager.waitUntilIdle()
        await manager.shutdown()
        #expect(reported.last == ["p"])
    }

    // MARK: Hooks and events

    @Test func hooksRunOnceWhenUpAndAfterTurningOff() async throws {
        let marker = server.directory.appending(path: "hooks.log")
        box.config.projects[0].hooks = .init(
            onUp: "echo \"$BURROW_EVENT|$BURROW_PROJECT|$BURROW_PROJECT_ID|$BURROW_PORTS\" >> '\(marker.path)'",
            onDown: "echo \"$BURROW_EVENT\" >> '\(marker.path)'"
        )
        func lines() -> [String] {
            ((try? String(contentsOf: marker, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
        }

        await activate()
        #expect(await eventually(5) { lines().count == 1 })
        #expect(lines() == ["up|P|p|\(port)"])

        // A reconnect isn't a new activation: onUp doesn't run again.
        server.killSessions()
        #expect(await eventually { self.manager.machineStates["test"] != .connected })
        #expect(await eventually { self.isUp })
        try await Task.sleep(for: .seconds(1))
        #expect(lines().count == 1)

        manager.setActive("p", false)
        await manager.waitUntilIdle()
        #expect(await eventually(5) { lines().count == 2 })
        #expect(lines().last == "down")
    }

    @Test func eventsForLostReconnectedAndSkipped() async throws {
        var events: [TunnelEvent] = []
        manager.onEvent = { events.append($0) }

        await activate()
        server.killSessions()
        #expect(await eventually { self.isUp && events.count >= 2 })
        #expect(events.first == .connectionLost(machine: "test", name: "Test sshd",
                                                reason: "Connection to 127.0.0.1 closed by remote host."))
        #expect(events.dropFirst().first == .reconnected(machine: "test", name: "Test sshd"))

        // A conflict is reported once, not on every health pass.
        events.removeAll()
        let busy = try freePort()
        let holder = try PortHolder(port: busy)
        box.config.projects[0].tunnels.append(Tunnel(
            id: "busy", name: "Busy", machineID: "test",
            kind: .local(bind: nil, port: busy, target: .init(host: "127.0.0.1", port: server.port))))
        manager.configDidChange()
        await manager.waitUntilIdle()
        try await Task.sleep(for: .seconds(1.5)) // Several health passes.
        let skipped = events.filter { if case .tunnelsSkipped = $0 { true } else { false } }
        #expect(skipped.count == 1)
        guard case .tunnelsSkipped(let project, let name, let reasons) = skipped.first else { return }
        #expect(project == "p" && name == "P")
        #expect(reasons.count == 1 && reasons[0].hasPrefix("Busy: 127.0.0.1:\(busy) is in use by "))
        withExtendedLifetime(holder) {}
    }
}
