import Testing
@testable import BurrowCore

@Suite struct HotkeyTests {
    @Test(arguments: [
        ("ctrl+opt+1", "ctrl+opt+1", "⌃⌥1"),
        ("Control+Option+B", "ctrl+opt+b", "⌃⌥B"),
        ("cmd+shift+b", "shift+cmd+b", "⇧⌘B"),
        ("alt+command+space", "opt+cmd+space", "⌥⌘Space"),
        ("⌃⌥P", "ctrl+opt+p", "⌃⌥P"),
        ("F5", "f5", "F5"),
        ("shift+f12", "shift+f12", "⇧F12"),
        ("ctrl+enter", "ctrl+return", "⌃↩"),
    ])
    func parsesAndFormats(input: String, config: String, symbols: String) throws {
        let hotkey = try Hotkey(parsing: input)
        #expect(hotkey.description == config)
        #expect(hotkey.symbolString == symbols)
        #expect(try Hotkey(parsing: hotkey.description) == hotkey)
    }

    @Test(arguments: [
        ("", Hotkey.ParseError.empty),
        ("ctrl+", .empty),
        ("ctrl+opt+banana", .unknownKey("banana")),
        ("hyper+b", .unknownModifier("hyper")),
        ("b", .needsModifier("b")),
        ("shift+b", .needsModifier("shift+b")),
        ("f", .needsModifier("f")),
    ])
    func rejects(input: String, error: Hotkey.ParseError) {
        #expect(throws: error) { try Hotkey(parsing: input) }
    }

    @Test func keyCodesRoundTrip() throws {
        let hotkey = try Hotkey(parsing: "ctrl+opt+1")
        #expect(hotkey.keyCode == 18)
        #expect(Hotkey.key(forCode: 18) == "1")
        #expect(Hotkey.key(forCode: 49) == "space")
    }

    @Test func validatorWarnsAboutBadAndDuplicateHotkeys() {
        var config = BurrowConfig(projects: [
            Project(id: "a", name: "A", hotkey: "ctrl+opt+1"),
            Project(id: "b", name: "B", hotkey: "⌃⌥1"),
            Project(id: "c", name: "C", hotkey: "b"),
        ])
        config.preferences.menuHotkey = "ctrl+opt+b"
        let issues = ConfigValidator.validate(config)
        #expect(issues.errors.isEmpty)
        #expect(issues.warnings.map(\.path) == ["projects[1].hotkey", "projects[2].hotkey"])
        #expect(issues.warnings[0].message.contains("already used by projects[0].hotkey"))
    }
}

@Suite struct ProjectBundleTests {
    let bastion = Machine(id: "bastion", name: "Bastion", source: .sshConfigAlias("prod-bastion"))
    let db = Machine(id: "db", name: "DB box", source: .manual(.init(hostname: "10.0.0.5", user: "deploy")))
    let unrelated = Machine(id: "other", name: "Other", source: .sshConfigAlias("other"))

    var shop: Project {
        Project(id: "shop", name: "Shop", tunnels: [
            Tunnel(id: "pg", name: "Postgres", machineID: "db",
                   kind: .local(bind: nil, port: 5432, target: .init(host: "db.internal", port: 5432))),
            Tunnel(id: "socks", name: "SOCKS", machineID: "bastion", kind: .dynamic(bind: nil, port: 1080)),
        ], hotkey: "ctrl+opt+1")
    }

    @Test func exportContainsOnlyUsedMachines() throws {
        let config = BurrowConfig(machines: [bastion, db, unrelated], projects: [shop])
        let yaml = try ProjectBundle.export("shop", from: config)
        #expect(yaml.hasPrefix("# Burrow project \"Shop\""))
        #expect(yaml.contains("kind: burrow-project"))
        #expect(!yaml.contains("other"))
    }

    @Test func importIntoEmptyConfigAddsEverything() throws {
        let yaml = try ProjectBundle.export("shop", from: BurrowConfig(machines: [bastion, db], projects: [shop]))
        let (config, report) = try ProjectBundle.importing(yaml, into: BurrowConfig())
        #expect(report == .init(projectName: "Shop", addedMachines: ["Bastion", "DB box"], reusedMachines: []))
        #expect(config.machines.map(\.id) == ["bastion", "db"])
        #expect(config.projects.first?.tunnels.map(\.machineID) == ["db", "bastion"])
        #expect(config.projects.first?.hotkey == nil, "imported hotkeys could clash with yours")
        #expect(ConfigValidator.validate(config).isEmpty)
    }

    @Test func importReusesMachinesAndRenamesClashes() throws {
        let yaml = try ProjectBundle.export("shop", from: BurrowConfig(machines: [bastion, db], projects: [shop]))
        // Here the same bastion exists under another id, "db" is a different machine,
        // and the project and a tunnel id are taken.
        let mine = BurrowConfig(
            machines: [Machine(id: "my-bastion", name: "My bastion", source: .sshConfigAlias("prod-bastion")),
                       Machine(id: "db", name: "Different", source: .sshConfigAlias("elsewhere"))],
            projects: [Project(id: "shop", name: "Mine", tunnels: [
                Tunnel(id: "pg", name: "Mine", machineID: "db", kind: .dynamic(bind: nil, port: 9999)),
            ])]
        )
        let (config, report) = try ProjectBundle.importing(yaml, into: mine)
        #expect(report.reusedMachines == ["My bastion"])
        #expect(report.addedMachines == ["DB box"])
        #expect(config.machines.map(\.id) == ["my-bastion", "db", "db-2"])

        let imported = try #require(config.projects.last)
        #expect(imported.id != "shop")
        #expect(imported.name == "Shop")
        #expect(imported.tunnels.map(\.machineID) == ["db-2", "my-bastion"])
        #expect(imported.tunnels[0].id != "pg")
        #expect(config.projects.first?.name == "Mine", "existing project untouched")
        #expect(ConfigValidator.validate(config).errors.isEmpty)
    }

    @Test func rejectsOtherFiles() {
        #expect(throws: ProjectBundle.ImportError.notABundle) {
            try ProjectBundle.importing("machines: []\n", into: BurrowConfig())
        }
        #expect(throws: ProjectBundle.ImportError.unsupportedVersion(9)) {
            try ProjectBundle.importing("kind: burrow-project\nversion: 9\n", into: BurrowConfig())
        }
        #expect(throws: ProjectBundle.ImportError.self) {
            try ProjectBundle.importing("kind: burrow-project\nproject: {name: x}\n", into: BurrowConfig())
        }
    }
}
