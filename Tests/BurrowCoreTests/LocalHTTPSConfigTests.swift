import Testing
@testable import BurrowCore

@Suite struct DomainNameTests {
    @Test(arguments: ["shop.test", "dev.prisgruvan.se", "*.dev.prisgruvan.se", "a-b.c1.test", "Shop.Test.", "x.localhost"])
    func acceptsValidNames(_ domain: String) {
        #expect(DomainName.problem(domain) == nil)
    }

    @Test(arguments: [
        ("", "empty"),
        ("localhost", "two labels"),
        ("myapp", "two labels"),
        ("*.se", "two labels"),
        ("a..test", "empty label"),
        ("dev.*.test", "wildcard"),
        ("*shop.test", "wildcard"),
        ("**.shop.test", "wildcard"),
        ("127.0.0.1", "IP address"),
        ("shop_api.test", "letters, digits and hyphens"),
        ("-shop.test", "hyphen"),
        ("prisgruva.se".replacingOccurrences(of: "a.se", with: "å.se"), "punycode"),
    ])
    func rejectsInvalidNames(_ domain: String, _ fragment: String) {
        let problem = DomainName.problem(domain)
        #expect(problem?.contains(fragment) == true, "\(domain): \(problem ?? "nil")")
    }

    @Test func realAndReservedNames() {
        #expect(DomainName.mayBeReal("dev.prisgruvan.se"))
        #expect(DomainName.mayBeReal("*.prisgruvan.se"))
        for name in ["shop.test", "*.shop.test", "app.localhost", "x.example", "a.internal", "nas.home.arpa"] {
            #expect(!DomainName.mayBeReal(name), "\(name)")
        }
    }

    @Test func wildcardsCoverExactlyOneLabel() {
        #expect(DomainName.matches("*.shop.test", host: "acme.shop.test"))
        #expect(!DomainName.matches("*.shop.test", host: "shop.test"))
        #expect(!DomainName.matches("*.shop.test", host: "a.b.shop.test"))
        #expect(!DomainName.matches("*.shop.test", host: "acmeshop.test"))
        #expect(DomainName.matches("Shop.Test.", host: "shop.test"))
    }
}

@Suite struct LocalHTTPSConfigTests {
    let box = Machine(id: "box", name: "Box", source: .sshConfigAlias("box"))

    func web(_ id: EntityID, port: Int = 5173, kind: Tunnel.Kind? = nil, https: HTTPSRoute?) -> Tunnel {
        Tunnel(id: id, name: id.rawValue, machineID: "box",
               kind: kind ?? .local(bind: nil, port: port, target: .init(host: "localhost", port: port)), https: https)
    }

    func config(_ tunnels: [Tunnel], sites: [LocalSite] = [], preferences: Preferences = Preferences()) -> BurrowConfig {
        BurrowConfig(preferences: preferences, machines: [box],
                     projects: [Project(id: "p", name: "P", tunnels: tunnels, sites: sites)])
    }

    // MARK: Coding

    @Test func roundTripsRoutesSitesAndPreferences() throws {
        var prefs = Preferences()
        prefs.localHTTPS = .init(enabled: true, httpsPort: 8443, httpRedirect: false, httpPort: 8080)
        let original = config(
            [web("vite", https: HTTPSRoute(domain: "shop.test", hostHeader: .localhost)),
             web("api", port: 3000, https: HTTPSRoute(domain: "shop.test", path: "/api", stripPath: true))],
            sites: [LocalSite(id: "docs", port: 4000, enabled: false, route: HTTPSRoute(domain: "*.docs.test"))],
            preferences: prefs)
        let yaml = try ConfigCodec.encode(original)
        #expect(try ConfigCodec.decode(yaml).config == original)

        // Sites keep the route's fields at their own level; defaults are left out.
        #expect(yaml.contains("""
              - id: docs
                port: 4000
                enabled: false
                domain: '*.docs.test'
            """))
        #expect(!yaml.contains("hostHeader: keep"))
        #expect(yaml.contains("httpsPort: 8443"))
    }

    @Test func defaultsStayOutOfTheFile() throws {
        let yaml = try ConfigCodec.encode(config([web("vite", https: nil)]))
        #expect(!yaml.contains("https:\n"))
        #expect(!yaml.contains("sites:"))
        #expect(!yaml.contains("localHTTPS"))
    }

    @Test func partialPreferencesUseDefaults() throws {
        let decoded = try ConfigCodec.decode("preferences:\n  localHTTPS:\n    httpRedirect: false\n").config
        #expect(decoded.preferences.localHTTPS == .init(enabled: true, httpsPort: 443, httpRedirect: false, httpPort: 80))
    }

    @Test func badHostHeaderIsASchemaError() {
        let yaml = """
            projects:
              - id: p
                name: P
                tunnels:
                  - id: t
                    name: T
                    machine: box
                    local: { port: 1, to: "a:1" }
                    https: { domain: shop.test, hostHeader: original }
            """
        #expect(throws: ConfigError.self) { try ConfigCodec.decode(yaml) }
    }

    // MARK: Validation

    @Test func validRoutesHaveNoIssues() {
        let issues = ConfigValidator.validate(config(
            [web("vite", https: HTTPSRoute(domain: "shop.test")),
             web("api", port: 3000, https: HTTPSRoute(domain: "shop.test", path: "/api"))],
            sites: [LocalSite(id: "s", port: 4000, route: HTTPSRoute(domain: "*.shop.test"))]))
        #expect(issues.isEmpty, "\(issues)")
    }

    @Test func realDomainsAndBonjourNamesWarn() {
        let issues = ConfigValidator.validate(config(
            [web("a", https: HTTPSRoute(domain: "dev.prisgruvan.se")),
             web("b", port: 5001, https: HTTPSRoute(domain: "printer.local"))]))
        #expect(issues.errors.isEmpty)
        #expect(issues.warnings.map(\.path) == ["projects[0].tunnels[0].https.domain", "projects[0].tunnels[1].https.domain"])
        #expect(issues.warnings[0].message.contains("real site"))
        #expect(issues.warnings[1].message.contains("Bonjour"))
    }

    @Test func badDomainsPathsAndKindsAreErrors() {
        let issues = ConfigValidator.validate(config(
            [web("a", https: HTTPSRoute(domain: "nodot")),
             web("b", port: 5001, https: HTTPSRoute(domain: "b.test", path: "api")),
             web("c", kind: .remote(bind: nil, port: 9000, target: .init(host: "localhost", port: 3000)),
                 https: HTTPSRoute(domain: "c.test")),
             web("d", kind: .dynamic(bind: nil, port: 1080), https: HTTPSRoute(domain: "d.test", path: "/x/../y"))]))
        #expect(issues.errors.map(\.path) == [
            "projects[0].tunnels[0].https.domain",
            "projects[0].tunnels[1].https.path",
            "projects[0].tunnels[2].https",
            "projects[0].tunnels[3].https",
            "projects[0].tunnels[3].https.path",
        ])
    }

    @Test func duplicateRoutesInAProjectWarn() {
        let issues = ConfigValidator.validate(config(
            [web("a", https: HTTPSRoute(domain: "shop.test", path: "/api/")),
             web("b", port: 5001, https: HTTPSRoute(domain: "Shop.Test", path: "/api")),
             web("off", port: 5002, https: HTTPSRoute(domain: "shop.test")).disabled()],
            sites: [LocalSite(id: "s", port: 4000, route: HTTPSRoute(domain: "shop.test"))]))
        #expect(issues.warnings.map(\.path) == ["projects[0].tunnels[1].https"])
        #expect(issues.warnings[0].message.contains("shop.test/api is also served by a (tunnels[0])"))
    }

    @Test func proxyPortsAndSitesAreChecked() {
        var prefs = Preferences()
        prefs.localHTTPS.httpPort = 443
        let issues = ConfigValidator.validate(config(
            [web("on443", port: 443, https: nil)],
            sites: [LocalSite(id: "loop", port: 443, route: HTTPSRoute(domain: "loop.test")),
                    LocalSite(id: "on443", port: 0, route: HTTPSRoute(domain: "zero.test"))],
            preferences: prefs))
        #expect(issues.errors.map(\.path) == [
            "preferences.localHTTPS.httpPort",
            "projects[0].sites[0].port",
            "projects[0].sites[1].id",
            "projects[0].sites[1].port",
        ])
        // The proxy's port, and (443 < 1024) the low-port warning.
        #expect(issues.warnings.map(\.path) == ["projects[0].tunnels[0].local.port", "projects[0].tunnels[0].local.port"])
    }

    @Test func proxyPortsDontMatterWithoutRoutesOrWhenOff() {
        var prefs = Preferences()
        prefs.localHTTPS.httpsPort = 8443
        #expect(ConfigValidator.validate(config([web("on8443", port: 8443, https: nil)], preferences: prefs)).isEmpty)
        prefs.localHTTPS.enabled = false
        let issues = ConfigValidator.validate(config(
            [web("on8443", port: 8443, https: nil), web("w", port: 5001, https: HTTPSRoute(domain: "w.test"))],
            preferences: prefs))
        #expect(issues.isEmpty)
    }

    @Test func siteIssuesAreScopedToTheirSite() {
        let project = Project(id: "p", name: "P", sites: [
            LocalSite(id: "good", port: 3000, route: HTTPSRoute(domain: "good.test")),
            LocalSite(id: "bad", port: 0, route: HTTPSRoute(domain: "nodot")),
        ])
        let issues = EntityIssues.of(project: project, in: BurrowConfig())
        #expect(issues.sites["good"] == nil)
        #expect(Set(issues.sites["bad"]?.keys.map { $0 } ?? []) == ["port", "domain"])
        #expect(issues.fields.isEmpty)
        #expect(issues.hasErrors)
    }

    // MARK: Import

    @Test func importedSitesGetFreshIDsOnClash() throws {
        let existing = config([web("vite", https: nil)],
                              sites: [LocalSite(id: "docs", port: 4000, route: HTTPSRoute(domain: "docs.test"))])
        var other = existing
        other.projects[0].id = "q"
        other.projects[0].name = "Q"
        let yaml = try ProjectBundle.export("q", from: other)
        let (merged, _) = try ProjectBundle.importing(yaml, into: existing)
        let ids = merged.projects.flatMap { $0.tunnels.map(\.id) + $0.sites.map(\.id) }
        #expect(Set(ids).count == ids.count, "\(ids)")
        #expect(merged.projects[1].sites[0].route.domain == "docs.test")
    }
}

extension Tunnel {
    func disabled() -> Tunnel {
        var copy = self
        copy.enabled = false
        return copy
    }
}
