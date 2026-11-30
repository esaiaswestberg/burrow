import Testing
@testable import BurrowCore

@Suite struct SSHCommandBuilderTests {
    let ctl = "/tmp/burrow-501/abc"

    @Test func masterForSSHConfigAlias() {
        let machine = Machine(id: "m", name: "M", source: .sshConfigAlias("prod-bastion"))
        #expect(SSHCommandBuilder(machine: machine, controlPath: ctl).masterArguments() == [
            "-M", "-N", "-S", ctl,
            "-o", "ControlPersist=no",
            "-o", "ExitOnForwardFailure=yes",
            "-o", "ServerAliveInterval=15",
            "-o", "ServerAliveCountMax=3",
            "-o", "ConnectTimeout=15",
            "prod-bastion",
        ])
    }

    @Test func masterForManualHostWithEverything() {
        let machine = Machine(
            id: "m", name: "M",
            source: .manual(.init(hostname: "10.0.4.12", user: "deploy", port: 2222,
                                  identityFile: "~/.ssh/id_ed25519", proxyJump: "bastion")),
            options: ["Compression": "yes", "AddressFamily": "inet"],
            keepalive: .init(interval: 30, countMax: 4)
        )
        #expect(SSHCommandBuilder(machine: machine, controlPath: ctl).masterArguments() == [
            "-M", "-N", "-S", ctl,
            "-o", "ControlPersist=no",
            "-o", "ExitOnForwardFailure=yes",
            "-o", "ServerAliveInterval=30",
            "-o", "ServerAliveCountMax=4",
            "-o", "AddressFamily=inet",
            "-o", "Compression=yes",
            "-o", "ConnectTimeout=15",
            "-p", "2222", "-l", "deploy", "-i", "~/.ssh/id_ed25519", "-J", "bastion",
            "10.0.4.12",
        ])
    }

    /// ssh keeps the first value it sees, so order decides precedence.
    @Test func optionsOverrideDefaultsButNotFixedSettings() {
        let machine = Machine(
            id: "m", name: "M", source: .sshConfigAlias("box"),
            options: ["connecttimeout": "5", "ServerAliveInterval": "60", "BatchMode": "no", "ControlPersist": "10m"]
        )
        let options = optionValues(SSHCommandBuilder(machine: machine, controlPath: ctl).masterArguments())
        #expect(options["connecttimeout"] == ["5"])
        #expect(options["serveraliveinterval"] == ["60"])
        #expect(options["serveralivecountmax"] == ["3"])
        // BatchMode is the user's choice now that Burrow can answer prompts.
        #expect(options["batchmode"] == ["no"])
        #expect(options["controlpersist"] == ["no"])
    }

    @Test func nonInteractiveForcesBatchMode() {
        let machine = Machine(id: "m", name: "M", source: .sshConfigAlias("box"), options: ["BatchMode": "no"])
        let args = SSHCommandBuilder(machine: machine, controlPath: ctl, interactive: false).masterArguments()
        #expect(optionValues(args)["batchmode"] == ["yes"])
    }

    @Test func keepaliveFieldBeatsOptions() {
        let machine = Machine(id: "m", name: "M", source: .sshConfigAlias("box"),
                              options: ["ServerAliveInterval": "60"], keepalive: .init(interval: 5, countMax: 2))
        let options = optionValues(SSHCommandBuilder(machine: machine, controlPath: ctl).masterArguments())
        #expect(options["serveraliveinterval"] == ["5"])
        #expect(options["serveralivecountmax"] == ["2"])
    }

    /// Every `-o Key=Value`, keyed by lowercased name, in order.
    func optionValues(_ args: [String]) -> [String: [String]] {
        var result: [String: [String]] = [:]
        for (flag, value) in zip(args, args.dropFirst()) where flag == "-o" {
            let parts = value.split(separator: "=", maxSplits: 1).map(String.init)
            result[parts[0].lowercased(), default: []].append(parts[1])
        }
        return result
    }

    @Test func defaultPortIsNotPassed() {
        let machine = Machine(id: "m", name: "M", source: .manual(.init(hostname: "h")))
        #expect(!SSHCommandBuilder(machine: machine, controlPath: ctl).masterArguments().contains("-p"))
    }

    @Test(arguments: [
        (Tunnel.Kind.local(bind: nil, port: 5432, target: .init(host: "db.internal", port: 5432)),
         ["-L", "127.0.0.1:5432:db.internal:5432"]),
        (.local(bind: "0.0.0.0", port: 8080, target: .init(host: "web", port: 80)),
         ["-L", "0.0.0.0:8080:web:80"]),
        (.local(bind: "::1", port: 5432, target: .init(host: "fd00::5", port: 5432)),
         ["-L", "[::1]:5432:[fd00::5]:5432"]),
        (.remote(bind: nil, port: 9000, target: .init(host: "localhost", port: 3000)),
         ["-R", "9000:localhost:3000"]),
        (.remote(bind: "0.0.0.0", port: 9000, target: .init(host: "localhost", port: 3000)),
         ["-R", "0.0.0.0:9000:localhost:3000"]),
        (.dynamic(bind: nil, port: 1080), ["-D", "127.0.0.1:1080"]),
        (.dynamic(bind: "::1", port: 1080), ["-D", "[::1]:1080"]),
    ])
    func forwardSpecs(kind: Tunnel.Kind, expected: [String]) {
        #expect(SSHCommandBuilder.forwardArguments(kind) == expected)
    }

    @Test func controlCommands() {
        let builder = SSHCommandBuilder(machine: Machine(id: "m", name: "M", source: .sshConfigAlias("box")),
                                        controlPath: ctl)
        let kind = Tunnel.Kind.dynamic(bind: nil, port: 1080)
        #expect(builder.controlArguments(.check) == ["-S", ctl, "-O", "check", "box"])
        #expect(builder.controlArguments(.exit) == ["-S", ctl, "-O", "exit", "box"])
        #expect(builder.controlArguments(.forward(kind)) == ["-S", ctl, "-O", "forward", "-D", "127.0.0.1:1080", "box"])
        #expect(builder.controlArguments(.cancel(kind)) == ["-S", ctl, "-O", "cancel", "-D", "127.0.0.1:1080", "box"])
    }

    @Test func socketPathsAreShortAndStable() {
        let dir = ControlDirectory(path: "/tmp/burrow-501")
        let path = dir.socketPath(for: "a-very-long-machine-id-that-would-not-fit-in-a-socket-path-otherwise")
        #expect(path == dir.socketPath(for: "a-very-long-machine-id-that-would-not-fit-in-a-socket-path-otherwise"))
        #expect(path != dir.socketPath(for: "other"))
        #expect(path.utf8.count == "/tmp/burrow-501/".utf8.count + 16)
    }

    @Test(arguments: [
        ("bind [127.0.0.1]:5432: Address already in use", "127.0.0.1:5432 is already in use"),
        ("bind [::1]:5432: Address already in use", "[::1]:5432 is already in use"),
        ("something else", "something else"),
    ])
    func humanizesSSHErrors(line: String, expected: String) {
        #expect(ControlMaster.humanize(line) == expected)
    }
}
