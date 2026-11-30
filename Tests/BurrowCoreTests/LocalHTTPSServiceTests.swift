import Foundation
import Testing
import X509
@testable import BurrowCore

/// Trust as a flag, so tests never change the system's trust settings.
final class FakeTrust: @unchecked Sendable {
    private let lock = NSLock()
    private var trusted: Set<Certificate> = []
    var trustCalls = 0

    var handling: TrustHandling {
        TrustHandling(
            isTrusted: { root in self.lock.withLock { self.trusted.contains(root) } },
            trust: { root in self.lock.withLock {
                self.trustCalls += 1
                self.trusted.insert(root)
            } },
            untrust: { root in _ = self.lock.withLock { self.trusted.remove(root) } })
    }
}

/// The whole Local HTTPS service: setup steps, serving a request, and
/// removing everything, with a temporary resolver folder and fake trust.
@MainActor
@Suite(.serialized)
final class LocalHTTPSServiceTests {
    let directory = FileManager.default.temporaryDirectory.appending(path: "burrow-https-\(UUID().uuidString)")
    let trust = FakeTrust()
    let service: LocalHTTPS
    let server: TestWebServer
    var config: BurrowConfig

    init() async throws {
        let resolver = ResolverFiles(directory: directory.appending(path: "resolver"), dnsPort: try freePort())
        service = LocalHTTPS(ca: LocalCA(keys: MemoryRootKeyStore(), directory: directory.appending(path: "ca")),
                             resolver: resolver, runner: .currentUser, trust: trust.handling, logs: LogStore(),
                             upstreams: { [] })
        server = try await TestWebServer()
        var preferences = Preferences()
        preferences.localHTTPS = .init(enabled: true, httpsPort: try freePort(), httpRedirect: false, httpPort: 80)
        config = BurrowConfig(preferences: preferences, projects: [
            Project(id: "p", name: "Shop", sites: [
                LocalSite(id: "web", port: server.port, route: HTTPSRoute(domain: "shop.localhost")),
            ]),
        ])
    }

    deinit {
        try? FileManager.default.removeItem(at: directory)
    }

    func update(active: [EntityID] = ["p"]) async {
        service.firefoxBrowsers = { [FirefoxTrust.Browser(name: "Zen", profiles: [])] }
        service.update(config: config, activeProjects: active, tunnelStates: [:])
        await service.waitUntilIdle()
    }

    func get(_ path: String) throws -> String {
        let pem = service.ca.rootURL.path
        return try ProcessRunnerSync.run("/usr/bin/curl", [
            "-s", "--max-time", "5", "--cacert", pem,
            "https://shop.localhost:\(config.preferences.localHTTPS.httpsPort)\(path)",
        ])
    }

    @Test func setsUpServesAndRemovesEverything() async throws {
        await update()
        #expect(service.status == .needsSetup([.trustRoot, .pointDomains(["shop.localhost"])]))
        #expect(service.ca.existingRoot() == nil, "nothing is created before the user asks")

        await service.runSetup()
        await service.waitUntilIdle()
        #expect(service.lastError == nil)
        #expect(service.status == .running)
        #expect(service.notice?.contains("Quit and reopen Zen so it trusts the new certificate") == true)
        #expect(trust.trustCalls == 1)
        #expect(FileManager.default.fileExists(atPath: directory.appending(path: "resolver/shop.localhost").path))
        #expect(FileManager.default.fileExists(atPath: service.ca.bundleURL.path))
        #expect(try get("/hello").contains("uri=/hello"))

        // Turning the project off keeps serving, with a status page.
        await update(active: [])
        #expect(try get("/").contains("Shop is off"))

        // A new domain needs pointing; the rest keeps working meanwhile.
        config.projects[0].sites.append(LocalSite(id: "api", port: server.port, route: HTTPSRoute(domain: "api.localhost")))
        await update()
        #expect(service.status == .needsSetup([.pointDomains(["api.localhost"])]))
        #expect(try get("/still").contains("uri=/still"))

        #expect(service.hasAnythingToRemove)
        await service.removeEverything()
        await service.waitUntilIdle()
        #expect(service.lastError == nil)
        #expect(service.notice?.hasPrefix("Removed.") == true)
        #expect(service.notice?.contains("Zen trusts the old certificate until restarted") == true)
        #expect(!service.hasAnythingToRemove)
        #expect(service.ca.existingRoot() == nil)
        let left = try FileManager.default.contentsOfDirectory(atPath: directory.appending(path: "resolver").path)
        #expect(left.isEmpty)
        #expect(service.status == .needsSetup([.trustRoot, .pointDomains(["api.localhost", "shop.localhost"])]))
        #expect(try get("/").isEmpty, "not listening any more")
        await server.stop()
    }

    @Test func offWithoutDomainsOrWhenDisabled() async throws {
        config.projects[0].sites = []
        await update()
        #expect(service.status == .off)

        config.projects[0].sites = [LocalSite(id: "web", port: server.port, route: HTTPSRoute(domain: "shop.localhost"))]
        config.preferences.localHTTPS.enabled = false
        await update()
        #expect(service.status == .off)
        #expect(service.pendingSteps().isEmpty)
        await server.stop()
    }

    @Test func reportsATakenPort() async throws {
        await update()
        await service.runSetup()
        await service.waitUntilIdle()
        #expect(service.status == .running)

        // Move HTTPS to a port another program holds.
        let taken = try freePort()
        let holder = Process()
        holder.executableURL = URL(fileURLWithPath: "/usr/bin/nc")
        holder.arguments = ["-l", "127.0.0.1", String(taken)]
        try holder.run()
        defer { holder.terminate() }
        for _ in 0..<50 where !PortScanner.listeners().contains(where: { $0.port == taken }) {
            try await Task.sleep(for: .milliseconds(50))
        }
        config.preferences.localHTTPS.httpsPort = taken
        await update()
        guard case .problem(let message) = service.status else {
            Issue.record("expected a problem, got \(service.status)")
            return
        }
        #expect(message.contains("Port \(taken) is already used by nc"))
        await service.shutdown()
        await server.stop()
    }

    @Test func tunnelStatesBecomeAvailability() {
        let table = RouteTable(config: BurrowConfig(projects: [Project(id: "p", name: "P", tunnels: [
            Tunnel(id: "up", name: "Up", machineID: "m", kind: .local(bind: nil, port: 1, target: .init(host: "a", port: 1)),
                   https: HTTPSRoute(domain: "up.test")),
            Tunnel(id: "busy", name: "Busy", machineID: "m", kind: .local(bind: nil, port: 2, target: .init(host: "a", port: 1)),
                   https: HTTPSRoute(domain: "busy.test")),
            Tunnel(id: "new", name: "New", machineID: "m", kind: .local(bind: nil, port: 3, target: .init(host: "a", port: 1)),
                   https: HTTPSRoute(domain: "new.test")),
        ], sites: [LocalSite(id: "site", port: 4, route: HTTPSRoute(domain: "site.test"))])]), activeProjects: ["p"])
        let availability = LocalHTTPS.availability(of: table, tunnelStates: [
            "up": .up, "busy": .conflict("5432 is used by postgres (pid 1)"),
        ])
        #expect(availability[.tunnel("up")] == .ready)
        #expect(availability[.tunnel("busy")] == .failed("Its port is taken: 5432 is used by postgres (pid 1)"))
        #expect(availability[.tunnel("new")] == .starting)
        #expect(availability[.site("site")] == nil, "sites are always ready")
    }
}
