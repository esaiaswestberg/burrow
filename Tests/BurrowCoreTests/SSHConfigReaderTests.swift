import Foundation
import Testing
@testable import BurrowCore

@Suite struct SSHConfigReaderTests {
    let directory: URL

    init() throws {
        directory = FileManager.default.temporaryDirectory.appending(path: "burrow-sshcfg-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory.appending(path: "conf.d"), withIntermediateDirectories: true)
    }

    func write(_ name: String, _ text: String) throws -> URL {
        let url = directory.appending(path: name)
        try text.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    @Test func listsConcreteAliasesThroughIncludes() throws {
        _ = try write("conf.d/10-work", """
            Host work-bastion work-db
              HostName 10.0.0.1
            Host *.internal
              User deploy
            """)
        _ = try write("conf.d/20-home", "Host = nas\n")
        let main = try write("config", """
            # Personal
            Include conf.d/*
            Host prod-bastion  # the jump box
                HostName bastion.example.com
            Host !skip prod-* "quoted alias"
            host lowercase
            Match host foo
            Host work-db
            Host *
              ServerAliveInterval 30
            """)
        #expect(SSHConfigReader.hostAliases(in: main) == [
            "work-bastion", "work-db", "nas", "prod-bastion", "quoted alias", "lowercase",
        ])
    }

    @Test func missingFileAndIncludeLoopsAreSafe() throws {
        #expect(SSHConfigReader.hostAliases(in: directory.appending(path: "nope")).isEmpty)
        let loop = try write("loop", "Include \(directory.path)/loop\nHost a\n")
        #expect(SSHConfigReader.hostAliases(in: loop) == ["a"])
    }

    @Test func parsesSSHGOutput() {
        let resolved = SSHConfigReader.parseResolved("""
            user deploy
            hostname 10.0.4.12
            port 2222
            identityfile ~/.ssh/id_ed25519
            identityfile ~/.ssh/id_rsa
            proxyjump none
            """)
        #expect(resolved.user == "deploy")
        #expect(resolved.hostname == "10.0.4.12")
        #expect(resolved.port == "2222")
        #expect(resolved.identityFiles == ["~/.ssh/id_ed25519", "~/.ssh/id_rsa"])
        #expect(resolved.proxyJump == nil)
    }

    @Test func resolvesAMachineWithSSHG() async throws {
        let machine = Machine(id: "m", name: "M", source: .manual(.init(hostname: "10.9.8.7", user: "alice", port: 2200)))
        let resolved = try #require(await SSHConfigReader.resolve(machine, sshPath: "/usr/bin/ssh"))
        #expect(resolved.hostname == "10.9.8.7")
        #expect(resolved.user == "alice")
        #expect(resolved.port == "2200")
    }
}
