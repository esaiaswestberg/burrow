import Foundation
import NIOCore
import Observation
import X509

/// Trusting Burrow's root, swappable so tests never change system trust.
public struct TrustHandling: Sendable {
    public var isTrusted: @Sendable (Certificate) -> Bool
    public var trust: @Sendable (Certificate) throws -> Void
    public var untrust: @Sendable (Certificate) throws -> Void

    public init(isTrusted: @escaping @Sendable (Certificate) -> Bool,
                trust: @escaping @Sendable (Certificate) throws -> Void,
                untrust: @escaping @Sendable (Certificate) throws -> Void) {
        self.isTrusted = isTrusted
        self.trust = trust
        self.untrust = untrust
    }

    public static let system = TrustHandling(
        isTrusted: { RootTrust.isTrusted($0) },
        trust: { try RootTrust.trust($0) },
        untrust: { try RootTrust.untrust($0) })
}

/// Local HTTPS as a whole: keeps the proxy's routes in step with the config
/// and tunnels, runs the proxy and DNS server while any domain is configured,
/// and knows which one-time setup steps are still missing. Steps that need a
/// password only run when the user asks (``runSetup()``), never on their own.
@MainActor @Observable
public final class LocalHTTPS {
    public enum Step: Hashable, Sendable {
        /// Create Burrow's root (if needed) and have macOS trust it.
        case trustRoot
        /// Write `/etc/resolver` files for these domains (one admin prompt).
        case pointDomains([String])
    }

    public enum Status: Equatable, Sendable {
        /// Turned off, or no domain is configured.
        case off
        /// Serving what it can; these steps make the rest work.
        case needsSetup([Step])
        case running
        /// The proxy or DNS server couldn't start.
        case problem(String)
    }

    public private(set) var status = Status.off
    public private(set) var routes = RouteTable()
    /// Domains whose `/etc/resolver` file belongs to another tool.
    public private(set) var conflicts: [String] = []
    /// A setup or removal is in progress.
    public private(set) var isWorking = false
    /// What went wrong in the last setup or removal, for the setup window.
    public private(set) var lastError: String?
    /// What the last removal did, so the window can say it worked.
    public private(set) var notice: String?
    /// Whether "Remove everything" has anything to do: a root, resolver
    /// files of Burrow's, or servers running.
    public private(set) var hasAnythingToRemove = false
    /// Burrow's certificate authority exists (so other tools can be pointed at it).
    public private(set) var hasRoot = false

    public let ca: LocalCA
    public let state = ProxyState()
    private let proxy: HTTPSProxy
    private let dns: LocalDNS
    private let resolver: ResolverFiles
    private let runner: PrivilegedRunner
    private let trust: TrustHandling
    private let logs: LogStore
    /// Firefox-based browsers to mention after setup and removal; replaceable in tests.
    @ObservationIgnored var firefoxBrowsers: () -> [FirefoxTrust.Browser] = { FirefoxTrust.installedBrowsers() }
    private var preferences = Preferences.LocalHTTPS()
    @ObservationIgnored private var listening: (https: Int, http: Int?, dns: Int)?
    @ObservationIgnored private var reconcileTask: Task<Void, Never>?
    @ObservationIgnored private var needsAnotherPass = false

    public init(ca: LocalCA, resolver: ResolverFiles = ResolverFiles(), runner: PrivilegedRunner = PrivilegedRunner(),
                trust: TrustHandling = .system, logs: LogStore,
                upstreams: @escaping @Sendable () -> [SocketAddress] = LocalDNS.systemResolvers) {
        self.ca = ca
        self.resolver = resolver
        self.runner = runner
        self.trust = trust
        self.logs = logs
        proxy = HTTPSProxy(state: state, certificates: { [ca] domain in try ca.certificate(for: domain) })
        dns = LocalDNS(state: state, upstreams: upstreams)
    }

    public var domains: [String] { routes.domains }

    /// Call whenever the config, the active projects or tunnel states change.
    public func update(config: BurrowConfig, activeProjects: [EntityID], tunnelStates: [EntityID: TunnelState]) {
        let table = RouteTable(config: config, activeProjects: activeProjects)
        state.update(table: table, availability: Self.availability(of: table, tunnelStates: tunnelStates))
        if table != routes { routes = table }
        if config.preferences.localHTTPS != preferences { preferences = config.preferences.localHTTPS }
        reconcile()
    }

    /// Tunnel states as the proxy sees them; sites (no tunnel) are ready.
    static func availability(of table: RouteTable, tunnelStates: [EntityID: TunnelState])
        -> [RouteTable.Route.Owner: ProxyState.Availability] {
        var result: [RouteTable.Route.Owner: ProxyState.Availability] = [:]
        for route in table.routes {
            guard case .tunnel(let id) = route.owner else { continue }
            switch tunnelStates[id] {
            case .up: result[route.owner] = .ready
            case .starting, nil: result[route.owner] = .starting
            case .conflict(let reason): result[route.owner] = .failed("Its port is taken: \(reason)")
            case .failed(let reason): result[route.owner] = .failed(reason)
            }
        }
        return result
    }

    // MARK: Setup

    /// Missing steps, for the current domains.
    public func pendingSteps() -> [Step] {
        guard preferences.enabled, !domains.isEmpty else { return [] }
        var steps: [Step] = []
        if let root = ca.existingRoot(), trust.isTrusted(root) {} else { steps.append(.trustRoot) }
        let plan = resolver.plan(for: domains)
        if !plan.write.isEmpty { steps.append(.pointDomains(plan.write)) }
        return steps
    }

    /// Carries out the missing steps: up to one password prompt to trust the
    /// root and one admin prompt for `/etc/resolver`.
    public func runSetup() async {
        guard !isWorking else { return }
        isWorking = true
        lastError = nil
        notice = nil
        defer {
            isWorking = false
            reconcile()
        }
        let ca = self.ca, trust = self.trust, resolver = self.resolver, runner = self.runner, domains = self.domains
        do {
            try await Task.detached {
                let (root, _) = try ca.ensureRoot()
                if !trust.isTrusted(root) { try trust.trust(root) }
                try ca.writeBundle()
                // Old files of Burrow's that are no longer needed go in the same prompt.
                let plan = resolver.plan(for: domains)
                if !plan.write.isEmpty { try resolver.apply(plan, with: runner) }
            }.value
            // Firefox-based browsers only read macOS's certificates when they start.
            let browsers = firefoxBrowsers()
            if !browsers.isEmpty {
                notice = "Set up. Quit and reopen \(FirefoxTrust.names(browsers)) so \(browsers.count == 1 ? "it trusts" : "they trust") the new certificate; Safari and Chrome already do."
            }
            logs.add(.info, "Local HTTPS is set up for \(domains.joined(separator: ", "))")
        } catch {
            lastError = Self.describe(error)
            logs.add(.warning, "Local HTTPS setup: \(lastError!)")
        }
    }

    /// Stops serving, untrusts and deletes the root and its certificates, and
    /// removes Burrow's `/etc/resolver` files (one admin prompt). Domains stay
    /// in the config; setup runs again when they're served next.
    public func removeEverything() async {
        guard !isWorking else { return }
        isWorking = true
        lastError = nil
        notice = nil
        defer {
            isWorking = false
            reconcile()
        }
        await stopServers()
        let ca = self.ca, trust = self.trust, resolver = self.resolver, runner = self.runner
        do {
            try await Task.detached {
                let plan = resolver.removeAllPlan()
                if !plan.isEmpty { try resolver.apply(plan, with: runner) }
                if let root = ca.existingRoot() { try trust.untrust(root) }
                try ca.removeAll()
            }.value
            let browsers = firefoxBrowsers()
            let restart = browsers.isEmpty ? "" : " \(FirefoxTrust.names(browsers)) \(browsers.count == 1 ? "trusts" : "trust") the old certificate until restarted."
            notice = "Removed. Burrow no longer serves your domains, its certificates are deleted and untrusted, and its /etc/resolver files are gone.\(restart) Your domains stay in the config; Set Up starts over with a new certificate authority."
            logs.add(.info, "Removed Local HTTPS: certificates, trust and resolver files")
        } catch {
            lastError = Self.describe(error)
            logs.add(.warning, "Removing Local HTTPS: \(lastError!)")
        }
    }

    /// Burrow's own errors explain themselves; anything else (bridged
    /// NSErrors) gets its localized description.
    static func describe(_ error: Error) -> String {
        switch error {
        case let error as HTTPSProxy.ProxyError: error.description
        case let error as LocalDNS.DNSError: error.description
        case let error as PrivilegedRunner.RunError: error.description
        case let error as RootTrust.TrustError: error.description
        case let error as RootKeyError: error.description
        default: error.localizedDescription
        }
    }

    // MARK: Servers

    /// Brings the servers and ``status`` in line with the config. Passes are
    /// serialized; a request during a pass queues one more.
    public func reconcile() {
        if reconcileTask != nil {
            needsAnotherPass = true
            return
        }
        reconcileTask = Task {
            repeat {
                needsAnotherPass = false
                await reconcilePass()
            } while needsAnotherPass
            reconcileTask = nil
        }
    }

    /// Waits for running passes. Mostly for tests.
    public func waitUntilIdle() async {
        while let task = reconcileTask { await task.value }
    }

    private func reconcilePass() async {
        conflicts = resolver.plan(for: domains).conflicts
        defer {
            let root = ca.existingRoot() != nil
            if root != hasRoot { hasRoot = root }
            let removable = root || !resolver.removeAllPlan().isEmpty || listening != nil
            if removable != hasAnythingToRemove { hasAnythingToRemove = removable }
        }
        guard preferences.enabled, !domains.isEmpty else {
            await stopServers()
            setStatus(.off)
            return
        }
        // Serve as soon as a root exists, even if some steps are pending:
        // domains that are already set up keep working.
        if ca.existingRoot() != nil, !isWorking {
            let wanted = (https: preferences.httpsPort, http: preferences.httpRedirect ? preferences.httpPort : nil,
                          dns: resolver.dnsPort)
            if listening.map({ $0 != wanted }) ?? true {
                do {
                    try await startServers(wanted)
                } catch {
                    setStatus(.problem(Self.describe(error)))
                    return
                }
            }
        }
        let steps = pendingSteps()
        setStatus(steps.isEmpty ? .running : .needsSetup(steps))
    }

    /// Starts what isn't running on the wanted ports; each server is only
    /// restarted when its own ports change.
    private func startServers(_ ports: (https: Int, http: Int?, dns: Int)) async throws {
        let current = listening
        listening = nil
        if current?.dns != ports.dns || !dns.isRunning {
            try await dns.start(port: ports.dns)
        }
        if current.map({ $0.https != ports.https || $0.http != ports.http }) ?? true || !proxy.isRunning {
            do {
                try await proxy.start(httpsPort: ports.https, httpPort: ports.http)
            } catch {
                await dns.stop()
                logs.add(.error, "Local HTTPS: \(error)")
                throw error
            }
        }
        listening = ports
        logs.add(.info, "Local HTTPS listening on port \(ports.https)" + (ports.http.map { ", redirecting \($0)" } ?? ""))
    }

    private func stopServers() async {
        listening = nil
        if proxy.isRunning { await proxy.stop() }
        if dns.isRunning { await dns.stop() }
    }

    /// Stops listening, e.g. when the app quits.
    public func shutdown() async {
        await stopServers()
    }

    private func setStatus(_ new: Status) {
        if status != new { status = new }
    }
}
