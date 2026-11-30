import Foundation

/// Something worth telling the user about (the app turns these into
/// notifications, filtered by preferences).
public enum TunnelEvent: Hashable, Sendable {
    /// A working connection dropped. Burrow is reconnecting unless it can't.
    case connectionLost(machine: EntityID, name: String, reason: String)
    /// A machine that had dropped is connected again.
    case reconnected(machine: EntityID, name: String)
    /// Logging in failed in a way the user has to fix (wrong password, key refused…).
    case loginFailed(machine: EntityID, name: String, reason: String)
    /// Tunnels in a project weren't started because their ports are taken.
    case tunnelsSkipped(project: EntityID, name: String, reasons: [String])
}

/// Runs a project's `onUp` / `onDown` shell commands.
public enum HookRunner {
    public enum Event: String, Sendable {
        case up, down
    }

    /// Runs `command` with `zsh -lc` (so PATH from your shell profile works),
    /// with `BURROW_PROJECT`, `BURROW_PROJECT_ID`, `BURROW_EVENT` and
    /// `BURROW_PORTS` set. Returns the exit status and output, or nil on timeout.
    public static func run(_ command: String, event: Event, project: Project,
                           shell: String = "/bin/zsh", timeout: Duration = .seconds(30)) async -> ProcessResult? {
        let ports = project.tunnels.filter(\.enabled).map { String($0.kind.listenPort) }.joined(separator: ",")
        var environment = ProcessInfo.processInfo.environment
        environment["BURROW_PROJECT"] = project.name
        environment["BURROW_PROJECT_ID"] = project.id.rawValue
        environment["BURROW_EVENT"] = event.rawValue
        environment["BURROW_PORTS"] = ports
        do {
            return try await ProcessRunner.run(shell, ["-lc", command], environment: environment, timeout: timeout)
        } catch {
            return ProcessResult(status: -1, stdout: "", stderr: error.localizedDescription)
        }
    }
}
