import Testing
@testable import BurrowCore

@Suite struct ConfigEditingTests {
    let box = Machine(id: "box", name: "Box", source: .sshConfigAlias("box"))

    @Test func upsertReplacesOrAppends() {
        var config = BurrowConfig(machines: [box])
        var renamed = box
        renamed.name = "Renamed"
        config.upsert(renamed)
        config.upsert(Machine(id: "new", name: "New", source: .sshConfigAlias("n")))
        #expect(config.machines.map(\.name) == ["Renamed", "New"])

        config.upsert(Project(id: "p", name: "P"))
        config.upsert(Project(id: "p", name: "P2"))
        #expect(config.projects.map(\.name) == ["P2"])
    }

    @Test func removalAndUsageLookup() {
        let tunnel = Tunnel(id: "t", name: "T", machineID: "box", kind: .dynamic(bind: nil, port: 1080))
        var config = BurrowConfig(machines: [box], projects: [Project(id: "p", name: "P", tunnels: [tunnel])])
        #expect(config.tunnels(using: "box").map(\.tunnel.id) == ["t"])
        config.removeMachine("box")
        config.removeProject("p")
        #expect(config.machines.isEmpty && config.projects.isEmpty)
    }

    @Test(arguments: [
        ("Prod Bastion", "prod-bastion"),
        ("db.internal", "db.internal"),
        ("  !!  ", "item"),
        ("box", "box-2"),          // taken by the machine
        ("t", "t-2"),              // taken by a tunnel
    ])
    func unusedIDs(preferred: String, expected: String) {
        let config = BurrowConfig(machines: [box], projects: [Project(id: "p", name: "P", tunnels: [
            Tunnel(id: "t", name: "T", machineID: "box", kind: .dynamic(bind: nil, port: 1)),
        ])])
        #expect(config.unusedID(preferring: preferred).rawValue == expected)
    }

    @Test func machineIssuesAreScopedToTheEditedMachine() {
        let broken = Machine(id: "x", name: "", source: .manual(.init(hostname: "h", port: 0)))
        let config = BurrowConfig(machines: [Machine(id: "other", name: "", source: .sshConfigAlias("o"))])
        let issues = EntityIssues.of(machine: broken, in: config)
        #expect(Set(issues.fields.keys) == ["name", "port"])
        #expect(issues.hasErrors)
    }

    @Test func projectIssuesAreKeyedByTunnel() {
        let a = Tunnel(id: "a", name: "A", machineID: "box",
                       kind: .local(bind: nil, port: 5432, target: .init(host: "db", port: 1)))
        let b = Tunnel(id: "b", name: "B", machineID: "missing",
                       kind: .local(bind: nil, port: 5432, target: .init(host: "db", port: 2)))
        let project = Project(id: "p", name: "", tunnels: [a, b])
        let issues = EntityIssues.of(project: project, in: BurrowConfig(machines: [box]))
        #expect(issues.fields.keys.sorted() == ["name"])
        #expect(issues.tunnels["a"] == nil)
        #expect(Set(issues.tunnels["b"]?.keys ?? [:].keys) == ["", "machine"])
    }
}
