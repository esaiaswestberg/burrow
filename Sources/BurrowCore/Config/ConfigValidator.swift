import Foundation

/// A problem found in a config that decoded successfully.
public struct ConfigIssue: Hashable, Sendable, CustomStringConvertible {
    public enum Severity: Hashable, Sendable {
        /// The config is rejected; the last good config stays active.
        case error
        /// The config loads; the affected entry may not work or may be risky.
        case warning
    }

    public var severity: Severity
    /// Where the problem is, e.g. `projects[0].tunnels[1].machine`.
    public var path: String
    public var message: String

    public init(_ severity: Severity, _ path: String, _ message: String) {
        self.severity = severity
        self.path = path
        self.message = message
    }

    public var description: String { "\(path): \(message)" }
}

/// Structural checks that decoding alone can't express. Port collisions are
/// handled separately by the collision engine.
public enum ConfigValidator {
    static let validPorts = 1...65535
    static let wildcardBinds: Set<String> = ["0.0.0.0", "*", "::", "[::]", ""]
    /// ssh options Burrow sets itself; values in `options:` are ignored.
    /// (BatchMode is allowed: setting it to yes turns off Burrow's prompts.)
    static let managedOptions: Set<String> = Set(
        (SSHCommandBuilder.fixedOptions.map(\.0) + ["ControlMaster", "ControlPath"]).map { $0.lowercased() })

    public static func validate(_ config: BurrowConfig) -> [ConfigIssue] {
        var issues: [ConfigIssue] = []
        func error(_ path: String, _ message: String) { issues.append(.init(.error, path, message)) }
        func warning(_ path: String, _ message: String) { issues.append(.init(.warning, path, message)) }

        func checkRoute(_ route: HTTPSRoute, _ path: String) {
            if let problem = DomainName.problem(route.domain) {
                error("\(path).domain", problem)
            } else if DomainName.base(route.domain).hasSuffix(".local") {
                warning("\(path).domain", ".local names belong to Bonjour on the local network; use .test instead")
            } else if DomainName.mayBeReal(route.domain) {
                warning("\(path).domain",
                        "\(DomainName.normalize(route.domain)) may be a real site; this Mac can't reach the real one while Burrow serves it. A .test name avoids that.")
            }
            if let problem = HTTPSRoute.pathProblem(route.path) {
                error("\(path).path", problem)
            }
        }

        let prefs = config.preferences
        if !prefs.sshPath.hasPrefix("/") {
            error("preferences.sshPath", "must be an absolute path, e.g. /usr/bin/ssh")
        }
        if prefs.reconnect.maxBackoffSeconds < 1 {
            error("preferences.reconnect.maxBackoffSeconds", "must be at least 1")
        }
        let https = prefs.localHTTPS
        if !validPorts.contains(https.httpsPort) {
            error("preferences.localHTTPS.httpsPort", "\(https.httpsPort) is not a valid port (1–65535)")
        }
        if !validPorts.contains(https.httpPort) {
            error("preferences.localHTTPS.httpPort", "\(https.httpPort) is not a valid port (1–65535)")
        }
        if https.httpRedirect, https.httpPort == https.httpsPort {
            error("preferences.localHTTPS.httpPort", "must differ from httpsPort (\(https.httpsPort))")
        }
        // The proxy's own ports, while any domain is configured.
        let hasRoutes = config.projects.contains { project in
            project.tunnels.contains { $0.https != nil } || !project.sites.isEmpty
        }
        var proxyPorts: [Int: String] = [:]
        if https.enabled, hasRoutes {
            proxyPorts[https.httpsPort] = "Burrow's HTTPS port"
            if https.httpRedirect { proxyPorts[https.httpPort] = "Burrow's HTTP redirect port" }
        }

        // Hotkeys: a bad one is ignored (warning), and two can't share a combination.
        var hotkeys: [Hotkey: String] = [:]
        func checkHotkey(_ text: String?, _ path: String) {
            guard let text else { return }
            do {
                let hotkey = try Hotkey(parsing: text)
                if let first = hotkeys[hotkey] {
                    warning(path, "\(hotkey.symbolString) is already used by \(first); only that one works")
                } else {
                    hotkeys[hotkey] = path
                }
            } catch {
                warning(path, "hotkey \(error.description); it's ignored")
            }
        }
        checkHotkey(prefs.menuHotkey, "preferences.menuHotkey")
        for (p, project) in config.projects.enumerated() {
            checkHotkey(project.hotkey, "projects[\(p)].hotkey")
        }

        var machineIDs: [EntityID: String] = [:]
        for (i, machine) in config.machines.enumerated() {
            let path = "machines[\(i)]"
            if let first = machineIDs[machine.id] {
                error("\(path).id", "\"\(machine.id)\" is already used by \(first)")
            } else {
                machineIDs[machine.id] = path
            }
            if machine.name.trimmingCharacters(in: .whitespaces).isEmpty {
                error("\(path).name", "must not be empty")
            }
            switch machine.source {
            case .sshConfigAlias(let alias):
                if alias.trimmingCharacters(in: .whitespaces).isEmpty {
                    error("\(path).sshConfigAlias", "must not be empty")
                }
            case .manual(let host):
                if host.hostname.trimmingCharacters(in: .whitespaces).isEmpty {
                    error("\(path).hostname", "must not be empty")
                }
                if !validPorts.contains(host.port) {
                    error("\(path).port", "\(host.port) is not a valid port (1–65535)")
                }
            }
            if let keepalive = machine.keepalive {
                if keepalive.interval < 1 { error("\(path).keepalive.interval", "must be at least 1") }
                if keepalive.countMax < 1 { error("\(path).keepalive.countMax", "must be at least 1") }
            }
            for key in machine.options.keys.sorted() where managedOptions.contains(key.lowercased()) {
                warning("\(path).options.\(key)", "Burrow manages \(key) itself, so this value is ignored")
            }
        }

        var projectIDs: [EntityID: String] = [:]
        var tunnelIDs: [EntityID: String] = [:]
        for (p, project) in config.projects.enumerated() {
            let projectPath = "projects[\(p)]"
            if let first = projectIDs[project.id] {
                error("\(projectPath).id", "\"\(project.id)\" is already used by \(first)")
            } else {
                projectIDs[project.id] = projectPath
            }
            if project.name.trimmingCharacters(in: .whitespaces).isEmpty {
                error("\(projectPath).name", "must not be empty")
            }

            // Only one of two colliding tunnels can be up; activation keeps the first.
            for (i, j) in CollisionEngine.collisions(within: project) {
                let first = project.tunnels[i]
                let endpoint = CollisionEngine.endpoint(of: project.tunnels[j])
                warning("\(projectPath).tunnels[\(j)]",
                        "\(endpoint) is also used by \(first.name) (tunnels[\(i)]); only the first will start")
            }

            for (t, tunnel) in project.tunnels.enumerated() {
                let path = "\(projectPath).tunnels[\(t)]"
                if let first = tunnelIDs[tunnel.id] {
                    error("\(path).id", "\"\(tunnel.id)\" is already used by \(first)")
                } else {
                    tunnelIDs[tunnel.id] = path
                }
                if tunnel.name.trimmingCharacters(in: .whitespaces).isEmpty {
                    error("\(path).name", "must not be empty")
                }
                // A dangling reference only breaks this tunnel, so don't reject the whole file.
                if machineIDs[tunnel.machineID] == nil {
                    warning("\(path).machine", "no machine has id \"\(tunnel.machineID)\"; this tunnel can't start")
                }

                let kindKey: String
                var target: HostPort?
                switch tunnel.kind {
                case .local(_, _, let t): kindKey = "local"; target = t
                case .remote(_, _, let t): kindKey = "remote"; target = t
                case .dynamic: kindKey = "dynamic"
                }
                let port = tunnel.kind.listenPort
                if !validPorts.contains(port) {
                    error("\(path).\(kindKey).port", "\(port) is not a valid port (1–65535)")
                }
                if let target, !validPorts.contains(target.port) {
                    error("\(path).\(kindKey).to", "\(target.port) is not a valid port (1–65535)")
                }
                if let bind = tunnel.kind.bindAddress, wildcardBinds.contains(bind) {
                    let side = kindKey == "remote" ? "the machine's network" : "your local network"
                    warning("\(path).\(kindKey).bind", "binding to all interfaces exposes this port to \(side)")
                } else if kindKey != "remote", tunnel.kind.bindAddress?.lowercased() == "localhost" {
                    // ssh binds both 127.0.0.1 and ::1 and succeeds if either works,
                    // so a busy 127.0.0.1 would go unnoticed.
                    warning("\(path).\(kindKey).bind",
                            "localhost binds 127.0.0.1 and ::1, which can hide a busy port; use 127.0.0.1")
                }
                // macOS lets ordinary apps listen below 1024 only on all
                // addresses; ssh binding 127.0.0.1 gets "permission denied".
                let loopbackBind = tunnel.kind.bindAddress.map { !wildcardBinds.contains($0) } ?? true
                if kindKey != "remote", validPorts.contains(port), port < 1024, loopbackBind {
                    warning("\(path).\(kindKey).port",
                            "macOS only lets apps use ports below 1024 on all network addresses, so this tunnel can't start on \(port). Use a port above 1023, or serve it at https://<domain> with Local HTTPS.")
                }
                if kindKey != "remote", let owner = proxyPorts[port] {
                    warning("\(path).\(kindKey).port", "\(port) is \(owner); only one of them can listen on it")
                }

                if let route = tunnel.https {
                    if kindKey != "local" {
                        error("\(path).https", "only local tunnels can be served over HTTPS")
                    }
                    checkRoute(route, "\(path).https")
                }
            }

            for (s, site) in project.sites.enumerated() {
                let path = "\(projectPath).sites[\(s)]"
                if let first = tunnelIDs[site.id] {
                    error("\(path).id", "\"\(site.id)\" is already used by \(first)")
                } else {
                    tunnelIDs[site.id] = path
                }
                if !validPorts.contains(site.port) {
                    error("\(path).port", "\(site.port) is not a valid port (1–65535)")
                } else if let owner = proxyPorts[site.port] {
                    error("\(path).port", "\(site.port) is \(owner), so the site would point at Burrow itself")
                }
                checkRoute(site.route, path)
            }

            // Two routes for the same domain and path: only the first is served.
            var routes: [String: String] = [:]
            for (owner, route, path, enabled) in Self.routes(of: project, projectPath: projectPath) where enabled {
                let key = route.displayName
                if let first = routes[key] {
                    warning(path, "\(key) is also served by \(first); only the first is used")
                } else {
                    routes[key] = owner
                }
            }
        }

        return issues
    }

    /// A project's HTTPS routes in file order, with a readable owner name and
    /// the issue path of each.
    static func routes(of project: Project, projectPath: String)
        -> [(owner: String, route: HTTPSRoute, path: String, enabled: Bool)] {
        let fromTunnels = project.tunnels.enumerated().compactMap { t, tunnel in
            tunnel.https.map { ("\(tunnel.name) (tunnels[\(t)])", $0, "\(projectPath).tunnels[\(t)].https", tunnel.enabled) }
        }
        let fromSites = project.sites.enumerated().map { s, site in
            ("\(site.displayName) (sites[\(s)])", site.route, "\(projectPath).sites[\(s)]", site.enabled)
        }
        return fromTunnels + fromSites
    }
}

extension Array where Element == ConfigIssue {
    public var errors: [ConfigIssue] { filter { $0.severity == .error } }
    public var warnings: [ConfigIssue] { filter { $0.severity == .warning } }
}
