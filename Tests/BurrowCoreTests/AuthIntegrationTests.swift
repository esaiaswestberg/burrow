import Foundation
import Testing
@testable import BurrowCore

/// Answers prompts from a script and records what was asked.
@MainActor
final class ScriptedPresenter: PromptPresenter {
    var replies: [PromptReply]
    private(set) var requests: [PromptRequest] = []

    init(_ replies: [PromptReply]) {
        self.replies = replies
    }

    func present(_ request: PromptRequest) async -> PromptReply {
        requests.append(request)
        return replies.isEmpty ? .cancel : replies.removeFirst()
    }

    var kinds: [String] {
        requests.map {
            switch $0.prompt {
            case .hostKey: "hostKey"
            case .passphrase: $0.isRetry ? "passphrase(retry)" : "passphrase"
            case .password: "password"
            default: "other"
            }
        }
    }
}

/// The full login path: real ssh, the real burrow-askpass helper, the socket
/// server and Keychain, against a throwaway sshd with a passphrase-protected key.
@MainActor
@Suite(.serialized, .enabled(if: TestSSHServer.isAvailable, "needs /usr/sbin/sshd"))
final class AuthIntegrationTests {
    let server: TestSSHServer
    let directory: ControlDirectory
    let keychain = KeychainStore(service: "io.github.esaiaswestberg.burrow.tests.\(UUID().uuidString)")
    let knownHosts: URL
    let auth: AuthCoordinator
    /// Shared by the coordinator and the manager, so a failure shows the whole story.
    let logs = LogStore()
    var config = BurrowConfig()

    /// burrow-askpass is built next to the test bundle.
    static var helperPath: String {
        let products = Bundle(for: ScriptedPresenter.self).bundleURL.deletingLastPathComponent()
        return products.appending(path: "burrow-askpass").path
    }

    init() throws {
        server = try TestSSHServer()
        directory = ControlDirectory(path: "/tmp/bwa-\(UUID().uuidString.prefix(6))")
        try directory.prepare()
        knownHosts = server.directory.appending(path: "fresh_known_hosts")
        auth = try AuthCoordinator(helperPath: Self.helperPath, socketPath: "\(directory.path)/askpass",
                                   keychain: keychain, logs: logs)
    }

    deinit {
        keychain.deleteAll(for: "test")
        try? FileManager.default.removeItem(atPath: directory.path)
    }

    /// Everything Burrow and ssh logged, for failure messages.
    var transcript: Comment {
        Comment(rawValue: "log:\n" + logs.entries.map { "  \($0.message)" }.joined(separator: "\n"))
    }

    /// Activates one project with one tunnel through the passphrase machine.
    /// A stuck login fails after 30 s rather than the app's 3 minutes; with
    /// `verbose`, ssh's own debug output lands in the log.
    func connect(_ presenter: ScriptedPresenter, timing: TunnelManager.Timing = .init(connectTimeout: .seconds(30)),
                 verbose: Bool = false) async throws -> (TunnelManager, Int) {
        auth.presenter = presenter
        let port = try freePort()
        var machine = server.encryptedMachine(knownHosts: knownHosts)
        if verbose { machine.options["LogLevel"] = "DEBUG1" }
        config = BurrowConfig(
            machines: [machine],
            projects: [Project(id: "p", name: "P", tunnels: [
                Tunnel(id: "t", name: "t", machineID: "test",
                       kind: .local(bind: nil, port: port, target: .init(host: "127.0.0.1", port: server.port))),
            ])]
        )
        let manager = TunnelManager(logs: logs, directory: directory, auth: auth, timing: timing) { [unowned self] in self.config }
        manager.setActive("p", true)
        await manager.waitUntilIdle()
        return (manager, port)
    }

    @Test func helperIsBuilt() {
        #expect(FileManager.default.isExecutableFile(atPath: Self.helperPath), "\(Self.helperPath)")
    }

    @Test func asksAboutHostKeyAndPassphraseThenRemembers() async throws {
        let presenter = ScriptedPresenter([.init(answer: "yes"), .init(answer: TestSSHServer.passphrase, save: true)])
        let (manager, port) = try await connect(presenter)

        #expect(manager.machineStates["test"] == .connected)
        #expect(manager.tunnelStates["t"] == .up)
        #expect(presenter.kinds == ["hostKey", "passphrase"])
        guard case .hostKey(let question) = presenter.requests.first?.prompt else { return }
        #expect(question.host == "[127.0.0.1]:\(server.port)")
        #expect(question.fingerprint.hasPrefix("SHA256:"))
        #expect(presenter.requests[1].canSave)
        #expect(try readBanner(port: port).hasPrefix("SSH-2.0-"))
        // Saved only after the connection worked.
        #expect(keychain.read("test", .passphrase) == TestSSHServer.passphrase)

        // Reconnecting asks nothing: the host is known and the passphrase is saved.
        await manager.shutdown()
        let again = ScriptedPresenter([])
        let (second, _) = try await connect(again)
        #expect(second.tunnelStates["t"] == .up)
        #expect(again.requests.isEmpty)
        await second.shutdown()
    }

    @Test func wrongPassphraseIsAskedAgain() async throws {
        let presenter = ScriptedPresenter([
            .init(answer: "yes"), .init(answer: "wrong", save: true), .init(answer: TestSSHServer.passphrase, save: true),
        ])
        let (manager, _) = try await connect(presenter, verbose: true)
        #expect(manager.tunnelStates["t"] == .up, transcript)
        #expect(presenter.kinds == ["hostKey", "passphrase", "passphrase(retry)"])
        // The answer that worked is the one saved.
        #expect(keychain.read("test", .passphrase) == TestSSHServer.passphrase)
        await manager.shutdown()
    }

    @Test func staleSavedPassphraseIsReplaced() async throws {
        try keychain.save("outdated", for: "test", .passphrase, label: "test")
        let presenter = ScriptedPresenter([.init(answer: "yes"), .init(answer: TestSSHServer.passphrase, save: true)])
        let (manager, _) = try await connect(presenter, verbose: true)

        #expect(manager.tunnelStates["t"] == .up, transcript)
        // The saved one was tried silently first; ssh asking again is the retry.
        #expect(presenter.kinds == ["hostKey", "passphrase(retry)"])
        #expect(keychain.read("test", .passphrase) == TestSSHServer.passphrase)
        await manager.shutdown()
    }

    @Test func notSavingLeavesKeychainEmpty() async throws {
        let presenter = ScriptedPresenter([.init(answer: "yes"), .init(answer: TestSSHServer.passphrase, save: false)])
        let (manager, _) = try await connect(presenter)
        #expect(manager.tunnelStates["t"] == .up)
        #expect(keychain.read("test", .passphrase) == nil)
        await manager.shutdown()
    }

    @Test func cancellingTheLoginFailsCleanly() async throws {
        let presenter = ScriptedPresenter([.init(answer: "yes"), .cancel])
        let (manager, _) = try await connect(presenter)
        #expect(manager.machineStates["test"] == .failed("Login cancelled"))
        #expect(manager.tunnelStates["t"] == .failed("Couldn't connect: Login cancelled"))
        #expect(keychain.read("test", .passphrase) == nil)
    }

    @Test func rejectingTheHostKeyFailsCleanly() async throws {
        let presenter = ScriptedPresenter([.cancel])
        let (manager, _) = try await connect(presenter)
        #expect(manager.machineStates["test"] == .failed("Host key not trusted"))
        #expect(presenter.kinds == ["hostKey"])
        // Nothing was added to known_hosts.
        let known = (try? String(contentsOf: knownHosts, encoding: .utf8)) ?? ""
        #expect(!known.contains("\(server.port)"))
    }

    @Test func cancelledLoginIsNotRetriedOnItsOwn() async throws {
        let presenter = ScriptedPresenter([.init(answer: "yes"), .cancel])
        let (manager, _) = try await connect(presenter, timing: .init(healthInterval: .milliseconds(200), jitter: false, connectTimeout: .seconds(30)),
                                             verbose: true)
        #expect(manager.machineStates["test"] == .failed("Login cancelled"))
        #expect(manager.nextAttempt(for: "test") == nil)

        // Health passes keep running, but nobody gets asked again.
        try await Task.sleep(for: .seconds(1.5))
        #expect(presenter.requests.count == 2)
        #expect(manager.machineStates["test"] == .failed("Login cancelled"))

        // Turning the project off and on is the user asking to try again.
        presenter.replies = [.init(answer: TestSSHServer.passphrase)]
        manager.setActive("p", false)
        await manager.waitUntilIdle()
        manager.setActive("p", true)
        await manager.waitUntilIdle()
        #expect(manager.tunnelStates["t"] == .up, transcript)
        #expect(presenter.kinds.last == "passphrase", "\(presenter.kinds)")
        await manager.shutdown()
    }

    // MARK: Test connection

    @Test func connectionTestLogsInWithoutTouchingTunnels() async throws {
        let presenter = ScriptedPresenter([.init(answer: "yes"), .init(answer: TestSSHServer.passphrase, save: true)])
        auth.presenter = presenter
        let outcome = await ConnectionTest.run(server.encryptedMachine(knownHosts: knownHosts), sshPath: "/usr/bin/ssh", auth: auth)
        #expect(outcome == .success(detail: "Logged in using publickey"), "prompts: \(presenter.requests.map(\.prompt))")
        // A successful test saves the passphrase like a real connection.
        #expect(keychain.read("test", .passphrase) == TestSSHServer.passphrase)
    }

    @Test func connectionTestReportsCancelAndBadHosts() async throws {
        // `presenter` is weak, so keep a reference for the test's duration.
        let presenter = ScriptedPresenter([.init(answer: "yes"), .cancel])
        auth.presenter = presenter
        let cancelled = await ConnectionTest.run(server.encryptedMachine(knownHosts: knownHosts), sshPath: "/usr/bin/ssh", auth: auth)
        #expect(cancelled == .failure("Login cancelled"))
        #expect(presenter.kinds == ["hostKey", "passphrase"], "the cancel came from the user, not a missing presenter")

        var unreachable = server.machine()
        unreachable.source = .manual(.init(hostname: "127.0.0.1", port: try freePort(), identityFile: server.clientKey.path))
        let refused = await ConnectionTest.run(unreachable, sshPath: "/usr/bin/ssh", auth: auth)
        guard case .failure(let reason) = refused else {
            Issue.record("expected failure")
            return
        }
        #expect(reason.contains("Connection refused"), "\(reason)")
    }

    @Test func forgedTokenGetsNoAnswer() async {
        let response = await auth.handle(.init(token: "not-a-real-token", prompt: "x's password: ", promptType: nil))
        #expect(response.answer == nil)
    }
}
