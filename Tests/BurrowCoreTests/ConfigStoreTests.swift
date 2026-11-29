import Foundation
import Testing
@testable import BurrowCore

@MainActor
@Suite struct ConfigStoreTests {
    let directory: URL
    let fileURL: URL

    init() throws {
        directory = FileManager.default.temporaryDirectory
            .appending(path: "burrow-tests-\(UUID().uuidString)", directoryHint: .isDirectory)
        fileURL = directory.appending(path: "burrow/config.yaml")
    }

    func contents() throws -> String {
        try String(contentsOf: fileURL, encoding: .utf8)
    }

    func write(_ text: String) throws {
        try Data(text.utf8).write(to: fileURL)
    }

    static let validYAML = """
        machines:
          - id: box
            name: Box
            hostname: box.example
        projects: []
        """

    @Test func defaultPathHonoursXDGConfigHome() {
        #expect(ConfigStore.defaultFileURL(environment: ["XDG_CONFIG_HOME": "/tmp/xdg"]).path
            == "/tmp/xdg/burrow/config.yaml")
        #expect(ConfigStore.defaultFileURL(environment: [:]).path.hasSuffix("/.config/burrow/config.yaml"))
        // Relative values are ignored, as the XDG spec requires.
        #expect(ConfigStore.defaultFileURL(environment: ["XDG_CONFIG_HOME": "relative"]).path
            .hasSuffix("/.config/burrow/config.yaml"))
    }

    @Test func createsStarterFileWhenMissing() throws {
        let store = ConfigStore(fileURL: fileURL)
        store.load()
        #expect(try contents() == ConfigCodec.starterTemplate)
        #expect(store.config == BurrowConfig())
        #expect(store.loadError == nil)
        #expect(store.revision == 1)
    }

    @Test func saveWritesAndReloadReadsBack() throws {
        let store = ConfigStore(fileURL: fileURL)
        store.load()
        var config = store.config
        config.machines.append(Machine(id: "m", name: "M", source: .sshConfigAlias("m")))
        try store.save(config)

        let other = ConfigStore(fileURL: fileURL)
        other.load()
        #expect(other.config == config)
        #expect(try !contents().contains(".tmp"))
    }

    @Test func invalidSaveIsRejectedAndFileUntouched() throws {
        let store = ConfigStore(fileURL: fileURL)
        store.load()
        let before = try contents()
        var config = store.config
        config.preferences.sshPath = "relative/ssh"

        #expect(throws: ConfigError.self) { try store.save(config) }
        #expect(try contents() == before)
        #expect(store.config == BurrowConfig())
    }

    @Test func brokenFileKeepsLastGoodConfig() throws {
        let store = ConfigStore(fileURL: fileURL)
        store.load()
        try write(Self.validYAML)
        store.reloadFromDisk()
        #expect(store.config.machines.map(\.id) == ["box"])

        try write("machines: [oops\n")
        store.reloadFromDisk()
        #expect(store.config.machines.map(\.id) == ["box"])
        guard case .syntax = store.loadError else {
            Issue.record("expected syntax error, got \(String(describing: store.loadError))")
            return
        }

        // Fixing the file clears the error.
        try write(Self.validYAML + "\n")
        store.reloadFromDisk()
        #expect(store.loadError == nil)
    }

    @Test func validationErrorsKeepLastGoodConfig() throws {
        let store = ConfigStore(fileURL: fileURL)
        store.load()
        try write("preferences:\n  sshPath: ssh\n")
        store.reloadFromDisk()
        #expect(store.config == BurrowConfig())
        guard case .invalid(let issues) = store.loadError else {
            Issue.record("expected validation error")
            return
        }
        #expect(issues.map(\.path) == ["preferences.sshPath"])
    }

    @Test func warningsAreExposedButDontBlock() throws {
        let store = ConfigStore(fileURL: fileURL)
        store.load()
        try write("""
            projects:
              - id: p
                name: P
                tunnels:
                  - id: t
                    name: T
                    machine: missing
                    dynamic: { port: 1080 }
            """)
        store.reloadFromDisk()
        #expect(store.loadError == nil)
        #expect(store.config.projects.count == 1)
        #expect(store.warnings.map(\.path) == ["projects[0].tunnels[0].machine"])
    }

    @Test func generatedIDsAreWrittenBack() throws {
        let store = ConfigStore(fileURL: fileURL)
        store.load()
        try write("machines:\n  - name: Box\n    hostname: h\n")
        store.reloadFromDisk()
        let id = try #require(store.config.machines.first?.id)
        #expect(try contents().contains("id: \(id)"))

        // Reloading keeps the same id.
        let other = ConfigStore(fileURL: fileURL)
        other.load()
        #expect(other.config.machines.first?.id == id)
    }

    @Test func unchangedBytesAreNotReloaded() throws {
        let store = ConfigStore(fileURL: fileURL)
        store.load()
        let revision = store.revision
        store.reloadFromDisk()
        #expect(store.revision == revision)
    }

    @Test func writesThroughSymlinks() throws {
        let store0 = ConfigStore(fileURL: fileURL)
        store0.load()
        let target = directory.appending(path: "dotfiles/burrow.yaml")
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: fileURL, to: target)
        try FileManager.default.createSymbolicLink(at: fileURL, withDestinationURL: target)

        let store = ConfigStore(fileURL: fileURL)
        store.load()
        try store.save(BurrowConfig(machines: [Machine(id: "m", name: "M", source: .sshConfigAlias("m"))]))

        let attributes = try FileManager.default.attributesOfItem(atPath: fileURL.path)
        #expect(attributes[.type] as? FileAttributeType == .typeSymbolicLink)
        #expect(try String(contentsOf: target, encoding: .utf8).contains("id: m"))
    }

    @Test func reloadsWhenTheFileChangesOnDisk() async throws {
        let store = ConfigStore(fileURL: fileURL)
        store.load()
        store.startWatching()
        defer { store.stopWatching() }

        try write(Self.validYAML)
        // FSEvents delivers within its latency (0.2s); allow generous headroom on CI.
        let deadline = Date().addingTimeInterval(10)
        while store.config.machines.isEmpty, Date() < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(store.config.machines.map(\.id) == ["box"])
    }
}
