import Foundation

/// "Test connection" for the machine editor: logs in once with the machine's
/// current (possibly unsaved) settings, answering prompts like a real
/// connection would, and reports what happened.
public enum ConnectionTest {
    public enum Outcome: Equatable, Sendable {
        /// Logged in. `detail` says how, e.g. "using publickey".
        case success(detail: String)
        case failure(String)
    }

    @MainActor
    public static func run(_ machine: Machine, sshPath: String, auth: AuthCoordinator?,
                           timeout: Duration = .seconds(180)) async -> Outcome {
        let builder = SSHCommandBuilder(machine: machine, controlPath: "none", interactive: auth != nil)
        let session = auth?.begin(machine)
        var environment = ProcessInfo.processInfo.environment
        if let session { environment.merge(session.environment) { _, new in new } }

        let result: ProcessResult?
        do {
            result = try await ProcessRunner.run(sshPath, builder.testArguments(), environment: environment, timeout: timeout)
        } catch {
            if let session { auth?.finish(token: session.token, succeeded: false) }
            return .failure("Couldn't run ssh: \(error.localizedDescription)")
        }
        guard let result else {
            if let session { auth?.finish(token: session.token, succeeded: false) }
            return .failure("Timed out")
        }
        let outcome = interpret(result)
        let succeeded = if case .success = outcome { true } else { false }
        let prompts = session.map { auth?.finish(token: $0.token, succeeded: succeeded) } ?? nil
        if !succeeded, let prompts {
            if prompts.cancelled { return .failure("Login cancelled") }
            if prompts.hostKeyRejected { return .failure("Host key not trusted") }
        }
        return outcome
    }

    static func interpret(_ result: ProcessResult) -> Outcome {
        let lines = result.stderrLines
        if let line = lines.first(where: { $0.hasPrefix("Authenticated to ") }) {
            // 'Authenticated to db ([10.0.0.5]:22) using "publickey".'
            let method = line.range(of: "using ").map { String(line[$0.upperBound...]) }?
                .trimmingCharacters(in: CharacterSet(charactersIn: "\".")) ?? ""
            let detail = method.isEmpty ? "Logged in" : "Logged in using \(method)"
            return .success(detail: result.status == 0 ? detail : "\(detail); this account can't run commands, which is fine for tunnels")
        }
        // Prefer ssh's actual complaint over its verbose chatter.
        let meaningful = lines.last { line in
            !line.hasPrefix("Warning: Permanently added") && !line.hasPrefix("Authenticated")
                && (line.contains(":") || line.contains("denied") || line.contains("failed"))
        }
        return .failure(ControlMaster.humanize(meaningful ?? "ssh exited with status \(result.status)"))
    }
}
