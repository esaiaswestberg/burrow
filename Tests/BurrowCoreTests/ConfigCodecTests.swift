import Foundation
import Testing
@testable import BurrowCore

@Suite struct ConfigCodecTests {
    static let sampleURL = URL(filePath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appending(path: "docs/config.sample.yaml")

    @Test func decodesTheDocumentedSample() throws {
        let yaml = try String(contentsOf: Self.sampleURL, encoding: .utf8)
        let decoded = try ConfigCodec.decode(yaml)
        let config = decoded.config

        #expect(decoded.generatedIDCount == 0)
        #expect(ConfigValidator.validate(config).isEmpty)
        #expect(config.preferences.menuHotkey == "ctrl+opt+b")

        #expect(config.machines.count == 2)
        #expect(config.machines[0].source == .sshConfigAlias("prod-bastion"))
        let staging = config.machines[1]
        #expect(staging.source == .manual(.init(
            hostname: "10.0.4.12", user: "deploy", port: 22,
            identityFile: "~/.ssh/id_ed25519", proxyJump: "bastion-host")))
        #expect(staging.auth == .keyWithPassphrase)
        #expect(staging.options == ["Compression": "yes"])
        #expect(staging.keepalive == .init(interval: 30, countMax: 4))

        let shop = try #require(config.projects.first)
        #expect(shop.hooks.onUp == "open http://localhost:8080")
        #expect(shop.tunnels.map(\.kind) == [
            .local(bind: "127.0.0.1", port: 5432, target: .init(host: "db.internal", port: 5432)),
            .local(bind: nil, port: 6379, target: .init(host: "localhost", port: 6379)),
            .remote(bind: nil, port: 9000, target: .init(host: "localhost", port: 3000)),
            .dynamic(bind: nil, port: 1080),
            .local(bind: nil, port: 5173, target: .init(host: "localhost", port: 5173)),
            .local(bind: nil, port: 3000, target: .init(host: "localhost", port: 3000)),
        ])
        #expect(shop.tunnels.map(\.enabled) == [true, false, true, true, true, true])
        #expect(shop.tunnels[4].https == HTTPSRoute(domain: "shop.test", hostHeader: .localhost))
        #expect(shop.tunnels[5].https == HTTPSRoute(domain: "shop.test", path: "/api", stripPath: true))
        #expect(shop.sites == [LocalSite(id: "shop-tenants", name: "Tenant previews", port: 4000,
                                         route: HTTPSRoute(domain: "*.shop.test"))])
        #expect(config.preferences.localHTTPS == .init())
        #expect(shop.tunnels[2].machineID == "bastion")
    }

    @Test func roundTripsThroughEncoding() throws {
        let yaml = try String(contentsOf: Self.sampleURL, encoding: .utf8)
        let original = try ConfigCodec.decode(yaml).config
        let reencoded = try ConfigCodec.encode(original)
        #expect(try ConfigCodec.decode(reencoded).config == original)
    }

    @Test func encodingIsDeterministicAndCompact() throws {
        let machine = Machine(id: "m", name: "Box", source: .manual(.init(hostname: "h")),
                              options: ["Zeta": "1", "Alpha": "yes", "Mid": "2"])
        let tunnel = Tunnel(id: "t", name: "PG", machineID: "m",
                            kind: .local(bind: nil, port: 5432, target: .init(host: "db", port: 5432)))
        let config = BurrowConfig(machines: [machine], projects: [Project(id: "p", name: "P", tunnels: [tunnel])])

        let first = try ConfigCodec.encode(config)
        #expect(first == (try ConfigCodec.encode(config)))
        #expect(first.hasPrefix("# Burrow configuration"))

        // Options sorted; YAML-ambiguous "yes" stays text.
        let alpha = try #require(first.range(of: "Alpha"))
        let mid = try #require(first.range(of: "Mid"))
        let zeta = try #require(first.range(of: "Zeta"))
        #expect(alpha.lowerBound < mid.lowerBound && mid.lowerBound < zeta.lowerBound)
        #expect(try ConfigCodec.decode(first).config.machines[0].options["Alpha"] == "yes")

        // Defaults are left out.
        for omitted in ["enabled:", "bind:", "port: 22", "auth:", "hooks:", "keepalive:"] {
            #expect(!first.contains(omitted), "\(omitted) should be omitted")
        }
    }

    @Test func emptyAndCommentOnlyFilesAreEmptyConfigs() throws {
        #expect(try ConfigCodec.decode("").config == BurrowConfig())
        #expect(try ConfigCodec.decode("# nothing yet\n").config == BurrowConfig())
        #expect(try ConfigCodec.decode(ConfigCodec.starterTemplate).config == BurrowConfig())
    }

    @Test func missingPreferencesUseDefaults() throws {
        let config = try ConfigCodec.decode("preferences:\n  sshPath: /opt/homebrew/bin/ssh\n").config
        #expect(config.preferences.sshPath == "/opt/homebrew/bin/ssh")
        #expect(config.preferences.reconnect == .init())
        #expect(config.preferences.notifications == .init())
        #expect(config.preferences.launchAtLogin == false)
    }

    @Test func generatesMissingIDsAndCountsThem() throws {
        let yaml = """
            machines:
              - name: Box
                hostname: example.com
            projects:
              - name: P
                tunnels:
                  - name: T
                    machine: whatever
                    dynamic: { port: 1080 }
            """
        let decoded = try ConfigCodec.decode(yaml)
        #expect(decoded.generatedIDCount == 3)
        #expect(UUID(uuidString: decoded.config.machines[0].id.rawValue) != nil)
    }

    @Test(arguments: [
        // (yaml, expected path, message fragment)
        ("machines:\n  - id: a\n    name: A\n", "machines[0].hostname", "sshConfigAlias or hostname"),
        ("machines:\n  - id: a\n    name: A\n    sshConfigAlias: x\n    hostname: y\n", "machines[0].hostname", "not both"),
        ("machines:\n  - id: a\n    name: A\n    sshConfigAlias: x\n    user: bob\n", "machines[0].user", "~/.ssh/config"),
        ("machines:\n  - id: a\n    name: A\n    hostname: h\n    port: twenty\n", "machines[0].port", "number"),
        ("machines:\n  - id: a\n    name: A\n    hostname: h\n    auth: magic\n", "machines[0].auth", "magic"),
        ("projects:\n  - id: p\n    name: P\n    tunnels:\n      - name: T\n        machine: m\n", "projects[0].tunnels[0].local", "exactly one"),
        ("projects:\n  - id: p\n    name: P\n    tunnels:\n      - name: T\n        machine: m\n        local: {port: 1, to: 'a:1'}\n        dynamic: {port: 2}\n", "projects[0].tunnels[0].local", "only have one"),
        ("projects:\n  - id: p\n    name: P\n    tunnels:\n      - name: T\n        machine: m\n        local: {port: 1}\n", "projects[0].tunnels[0].local.to", "target"),
        ("projects:\n  - id: p\n    name: P\n    tunnels:\n      - name: T\n        machine: m\n        local: {port: 1, to: nohost}\n", "projects[0].tunnels[0].local.to", "host:port"),
        ("projects:\n  - id: p\n    name: P\n    tunnels:\n      - name: T\n        machine: m\n        dynamic: {port: 1, to: 'a:1'}\n", "projects[0].tunnels[0].dynamic", "no `to`"),
        ("machines:\n  - id: ''\n    name: A\n    hostname: h\n", "machines[0].id", "empty"),
    ])
    func reportsSchemaErrorsWithPaths(yaml: String, path: String, fragment: String) {
        do {
            _ = try ConfigCodec.decode(yaml)
            Issue.record("expected a schema error")
        } catch {
            guard case .schema(let actualPath, let message) = error else {
                Issue.record("expected .schema, got \(error)")
                return
            }
            #expect(actualPath == path)
            #expect(message.contains(fragment), "message: \(message)")
        }
    }

    @Test func rejectsSyntaxErrors() {
        #expect {
            try ConfigCodec.decode("machines: [unclosed\n")
        } throws: { error in
            guard case .syntax = error as? ConfigError else { return false }
            return true
        }
    }

    @Test func rejectsNonMappingTopLevel() {
        #expect(throws: ConfigError.schema(
            path: "", message: "the top level must be a mapping (version, preferences, machines, projects)"
        )) {
            try ConfigCodec.decode("- just\n- a list\n")
        }
    }

    @Test func rejectsNewerSchemaVersions() {
        #expect(throws: ConfigError.unsupportedVersion(2)) {
            try ConfigCodec.decode("version: 2\n")
        }
    }
}
