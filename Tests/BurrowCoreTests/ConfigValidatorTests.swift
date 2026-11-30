import Testing
@testable import BurrowCore

@Suite struct ConfigValidatorTests {
    let box = Machine(id: "box", name: "Box", source: .sshConfigAlias("box"))

    func config(tunnels: [Tunnel], machines: [Machine]? = nil) -> BurrowConfig {
        BurrowConfig(machines: machines ?? [box], projects: [Project(id: "p", name: "P", tunnels: tunnels)])
    }

    func local(_ id: EntityID = .generate(), port: Int = 5432, targetPort: Int = 5432,
               bind: String? = nil, machine: EntityID = "box") -> Tunnel {
        Tunnel(id: id, name: "T", machineID: machine,
               kind: .local(bind: bind, port: port, target: .init(host: "db", port: targetPort)))
    }

    @Test func validConfigHasNoIssues() {
        #expect(ConfigValidator.validate(config(tunnels: [local()])).isEmpty)
    }

    @Test func duplicateIDsAreErrors() {
        let issues = ConfigValidator.validate(BurrowConfig(
            machines: [box, box],
            projects: [
                Project(id: "p", name: "A", tunnels: [local("t"), local("t", port: 1)]),
                Project(id: "p", name: "B"),
            ]
        ))
        #expect(issues.errors.map(\.path) == ["machines[1].id", "projects[0].tunnels[1].id", "projects[1].id"])
        #expect(issues.errors[0].message.contains("machines[0]"))
    }

    @Test(arguments: [0, -1, 65536])
    func outOfRangePortsAreErrors(port: Int) {
        let issues = ConfigValidator.validate(config(tunnels: [local(port: port, targetPort: port)]))
        #expect(issues.errors.map(\.path) == ["projects[0].tunnels[0].local.port", "projects[0].tunnels[0].local.to"])
    }

    @Test func lowLoopbackPortsWarn() {
        // macOS refuses ports below 1024 on 127.0.0.1 for ordinary apps.
        let issues = ConfigValidator.validate(config(tunnels: [local(port: 80)]))
        #expect(issues.errors.isEmpty)
        #expect(issues.warnings.map(\.path) == ["projects[0].tunnels[0].local.port"])
        #expect(issues.warnings.first?.message.contains("below 1024") == true)
        // On all addresses it works (with the exposure warning instead), and 1024 is fine.
        let wildcard = ConfigValidator.validate(config(tunnels: [local(port: 80, bind: "0.0.0.0")]))
        #expect(wildcard.warnings.map(\.path) == ["projects[0].tunnels[0].local.bind"])
        #expect(ConfigValidator.validate(config(tunnels: [local(port: 1024)])).isEmpty)
    }

    @Test func unknownMachineIsOnlyAWarning() {
        let issues = ConfigValidator.validate(config(tunnels: [local(machine: "gone")]))
        #expect(issues.errors.isEmpty)
        #expect(issues.warnings.map(\.path) == ["projects[0].tunnels[0].machine"])
    }

    @Test(arguments: ["0.0.0.0", "*", "::"])
    func wildcardBindsWarn(bind: String) {
        let issues = ConfigValidator.validate(config(tunnels: [local(bind: bind)]))
        #expect(issues.errors.isEmpty)
        #expect(issues.warnings.map(\.path) == ["projects[0].tunnels[0].local.bind"])
    }

    @Test func emptyNamesAndBadPreferencesAreErrors() {
        var c = BurrowConfig(machines: [Machine(id: "m", name: "  ", source: .manual(.init(hostname: "", port: 0)))])
        c.preferences.sshPath = "ssh"
        c.preferences.reconnect.maxBackoffSeconds = 0
        let paths = ConfigValidator.validate(c).errors.map(\.path)
        #expect(paths == [
            "preferences.sshPath", "preferences.reconnect.maxBackoffSeconds",
            "machines[0].name", "machines[0].hostname", "machines[0].port",
        ])
    }
}

extension ConfigValidatorTests {
    @Test func managedSSHOptionsWarn() {
        var machine = box
        machine.options = ["batchmode": "no", "ControlPath": "/tmp/x", "Compression": "yes"]
        let issues = ConfigValidator.validate(config(tunnels: [], machines: [machine]))
        #expect(issues.errors.isEmpty)
        #expect(issues.warnings.map(\.path) == ["machines[0].options.ControlPath"])
    }

    @Test func localhostBindWarnsForLocalAndDynamicOnly() {
        let issues = ConfigValidator.validate(config(tunnels: [
            local("a", bind: "localhost"),
            Tunnel(id: "b", name: "T", machineID: "box", kind: .dynamic(bind: "LOCALHOST", port: 1080)),
            Tunnel(id: "c", name: "T", machineID: "box",
                   kind: .remote(bind: "localhost", port: 9000, target: .init(host: "x", port: 1))),
        ]))
        #expect(issues.warnings.map(\.path) == ["projects[0].tunnels[0].local.bind", "projects[0].tunnels[1].dynamic.bind"])
    }
}

extension ConfigValidatorTests {
    @Test func collidingTunnelsInOneProjectWarn() {
        let issues = ConfigValidator.validate(config(tunnels: [
            local("a", port: 5432, targetPort: 1),
            local("b", port: 6000),
            local("c", port: 5432, targetPort: 2),
            local("d", port: 5432, targetPort: 1),  // identical to "a": shares, no warning
        ]))
        #expect(issues.errors.isEmpty)
        #expect(issues.warnings.map(\.path) == ["projects[0].tunnels[2]"])
        #expect(issues.warnings[0].message == "127.0.0.1:5432 is also used by T (tunnels[0]); only the first will start")
    }
}
