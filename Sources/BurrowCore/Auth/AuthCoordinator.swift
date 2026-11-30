import AskpassShared
import Foundation

/// A question for the user, raised by ssh through the askpass helper.
public struct PromptRequest: Identifiable, Sendable {
    public let id = UUID()
    public var machine: Machine
    public var prompt: SSHPrompt
    /// True when ssh asks again, i.e. the previous answer was wrong.
    public var isRetry: Bool
    /// Offer "Save in Keychain" (passwords and passphrases only).
    public var canSave: Bool
}

/// The user's answer. `answer == nil` means cancel (or "don't trust").
public struct PromptReply: Sendable {
    public var answer: String?
    public var save: Bool

    public init(answer: String?, save: Bool = false) {
        self.answer = answer
        self.save = save
    }

    public static let cancel = PromptReply(answer: nil)
}

/// Shows prompts to the user. The app provides a window-based one; tests
/// provide scripted answers.
@MainActor
public protocol PromptPresenter: AnyObject {
    func present(_ request: PromptRequest) async -> PromptReply
}

/// Answers ssh's questions for each connection: from Keychain when a saved
/// secret exists, otherwise by asking the user. Secrets the user chose to
/// save are stored only once the connection has actually succeeded.
@MainActor
public final class AuthCoordinator {
    /// How one connection attempt's prompts went, for explaining a failure.
    public struct Outcome: Sendable {
        public var cancelled = false
        public var hostKeyRejected = false
        public var savedSecretRejected = false
    }

    public weak var presenter: PromptPresenter?
    public let keychain: KeychainStore
    let helperPath: String
    private let logs: LogStore
    private var server: AskpassServer?
    private var sessions: [String: Session] = [:]

    private struct Session {
        var machine: Machine
        var asked: [KeychainStore.Kind: Int] = [:]
        var answeredFromKeychain: Set<KeychainStore.Kind> = []
        var pendingSaves: [KeychainStore.Kind: String] = [:]
        var outcome = Outcome()
    }

    /// - Parameters:
    ///   - helperPath: the `burrow-askpass` executable.
    ///   - socketPath: where the helper reaches us; must be short (< 104 bytes).
    public init(helperPath: String, socketPath: String, keychain: KeychainStore = KeychainStore(),
                logs: LogStore) throws {
        self.helperPath = helperPath
        self.keychain = keychain
        self.logs = logs
        server = try AskpassServer(socketPath: socketPath) { [weak self] request in
            guard let self else { return .init(answer: nil) }
            return await self.handle(request)
        }
    }

    deinit {
        server?.stop()
    }

    /// The askpass helper next to the running executable: `Contents/MacOS` in
    /// the app bundle, or the build directory when run from SwiftPM.
    public static func bundledHelperPath() -> String? {
        let candidates = [
            Bundle.main.url(forAuxiliaryExecutable: "burrow-askpass"),
            Bundle.main.executableURL?.deletingLastPathComponent().appending(path: "burrow-askpass"),
        ]
        return candidates.compactMap { $0?.path }.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// Environment for an ssh process connecting `machine`; pass the returned
    /// token to ``finish(token:succeeded:)`` when the attempt is over.
    func begin(_ machine: Machine) -> (token: String, environment: [String: String]) {
        let token = UUID().uuidString
        sessions[token] = Session(machine: machine)
        return (token, [
            "SSH_ASKPASS": helperPath,
            "SSH_ASKPASS_REQUIRE": "force",
            AskpassMessage.socketEnvironmentKey: server?.socketPath ?? "",
            AskpassMessage.tokenEnvironmentKey: token,
        ])
    }

    /// Ends a connection attempt: commits secrets the user chose to save if
    /// it worked, and reports what happened with the prompts.
    @discardableResult
    func finish(token: String, succeeded: Bool) -> Outcome {
        guard let session = sessions.removeValue(forKey: token) else { return Outcome() }
        if succeeded {
            for (kind, secret) in session.pendingSaves {
                do {
                    try keychain.save(secret, for: session.machine.id, kind,
                                      label: "Burrow: \(session.machine.name) \(kind.rawValue)")
                    logs.add(.info, "Saved \(kind.rawValue) in Keychain", machine: session.machine.id)
                } catch {
                    logs.add(.error, "Couldn't save \(kind.rawValue) in Keychain: \(error)", machine: session.machine.id)
                }
            }
        }
        return session.outcome
    }

    func handle(_ request: AskpassMessage.Request) async -> AskpassMessage.Response {
        guard var session = sessions[request.token] else {
            // Stale or forged token: never answer.
            return .init(answer: nil)
        }
        let machine = session.machine
        let prompt = SSHPrompt.classify(request.prompt, promptType: request.promptType)

        if case .message(let text) = prompt {
            logs.add(.info, "ssh: \(text)", machine: machine.id)
            return .init(answer: "")
        }

        var isRetry = false
        if let kind = prompt.secretKind {
            let attempt = session.asked[kind, default: 0] + 1
            session.asked[kind] = attempt
            isRetry = attempt > 1
            logs.add(.info, "ssh asks for the \(kind.rawValue)\(isRetry ? " again" : "")", machine: machine.id)
            if attempt == 1, let saved = keychain.read(machine.id, kind) {
                session.answeredFromKeychain.insert(kind)
                sessions[request.token] = session
                logs.add(.info, "Using saved \(kind.rawValue) from Keychain", machine: machine.id)
                return .init(answer: saved)
            }
            if isRetry, session.answeredFromKeychain.remove(kind) != nil {
                // ssh asked again, so the saved one is wrong. Forget it.
                keychain.delete(machine.id, kind)
                session.outcome.savedSecretRejected = true
                logs.add(.warning, "Saved \(kind.rawValue) was rejected and removed from Keychain", machine: machine.id)
            }
        }
        sessions[request.token] = session

        guard let presenter else {
            logs.add(.error, "No way to ask for: \(request.prompt)", machine: machine.id)
            sessions[request.token]?.outcome.cancelled = true
            return .init(answer: nil)
        }
        let reply = await presenter.present(PromptRequest(
            machine: machine, prompt: prompt, isRetry: isRetry, canSave: prompt.secretKind != nil))

        // The session may have ended (e.g. the connection timed out) while the user was typing.
        guard sessions[request.token] != nil else { return .init(answer: nil) }
        guard let answer = reply.answer else {
            if case .hostKey = prompt {
                sessions[request.token]?.outcome.hostKeyRejected = true
            } else {
                sessions[request.token]?.outcome.cancelled = true
            }
            return .init(answer: nil)
        }
        if let kind = prompt.secretKind {
            if reply.save {
                sessions[request.token]?.pendingSaves[kind] = answer
            } else {
                sessions[request.token]?.pendingSaves[kind] = nil
            }
        }
        if case .hostKey = prompt {
            logs.add(.info, "Trusted host key for \(machine.name)", machine: machine.id)
        }
        return .init(answer: answer)
    }
}
