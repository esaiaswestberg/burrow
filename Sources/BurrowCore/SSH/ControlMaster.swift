import CryptoKit
import Foundation

/// Errors from the ssh layer, with ssh's own explanation where there is one.
public enum SSHError: Error, Equatable, Sendable, CustomStringConvertible {
    case launchFailed(String)
    case connectFailed(String)
    case forwardFailed(String)

    public var description: String {
        switch self {
        case .launchFailed(let message): "Couldn't run ssh: \(message)"
        case .connectFailed(let message): message
        case .forwardFailed(let message): message
        }
    }
}

/// Where control sockets live. Unix socket paths are limited to 104 bytes,
/// so this is a short /tmp directory rather than Application Support.
public struct ControlDirectory: Sendable {
    public var path: String

    public init(path: String) {
        self.path = path
    }

    public static var `default`: ControlDirectory {
        ControlDirectory(path: "/tmp/burrow-\(getuid())")
    }

    /// Short and stable per machine id; ssh adds a temporary suffix while
    /// creating the socket, so this leaves plenty of headroom.
    public func socketPath(for machineID: EntityID) -> String {
        let digest = SHA256.hash(data: Data(machineID.rawValue.utf8))
        let name = digest.prefix(8).map { String(format: "%02x", $0) }.joined()
        return "\(path)/\(name)"
    }

    /// Creates the directory with owner-only permissions.
    public func prepare() throws {
        let fm = FileManager.default
        var isDirectory: ObjCBool = false
        if fm.fileExists(atPath: path, isDirectory: &isDirectory) {
            let attributes = try fm.attributesOfItem(atPath: path)
            guard isDirectory.boolValue,
                  (attributes[.ownerAccountID] as? NSNumber)?.uint32Value == getuid()
            else { throw SSHError.launchFailed("\(path) exists but isn't a directory owned by you") }
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: path)
        } else {
            try fm.createDirectory(atPath: path, withIntermediateDirectories: true,
                                   attributes: [.posixPermissions: 0o700])
        }
    }
}

/// One ssh ControlMaster connection to a machine. Forwards are added and
/// removed on it without reconnecting.
@MainActor
final class ControlMaster {
    let machine: Machine
    let sshPath: String
    let builder: SSHCommandBuilder

    /// Called once when the ssh process exits on its own (not via `stop()`),
    /// with ssh's last error lines as the reason.
    var onUnexpectedExit: ((String) -> Void)?

    private let logs: LogStore
    private let auth: AuthCoordinator?
    private var process: Process?
    private var stopping = false
    /// Set once `start()` succeeded. Exits before that are reported by
    /// `start()` throwing, not as an unexpected exit.
    private var established = false
    private var stderrBuffer = ""
    /// Recent stderr lines, used to explain failures.
    private(set) var recentErrors: [String] = []

    /// - Parameter auth: answers ssh's prompts. Without it ssh runs in
    ///   BatchMode and fails instead of asking.
    init(machine: Machine, sshPath: String, directory: ControlDirectory, logs: LogStore, auth: AuthCoordinator?) {
        self.machine = machine
        self.sshPath = sshPath
        self.builder = SSHCommandBuilder(machine: machine, controlPath: directory.socketPath(for: machine.id),
                                         interactive: auth != nil)
        self.logs = logs
        self.auth = auth
    }

    var isRunning: Bool { process?.isRunning == true }

    /// The master's pid, so its own listening sockets aren't mistaken for collisions.
    var pid: Int32? { isRunning ? process?.processIdentifier : nil }

    /// Starts the master and returns once it accepts control commands.
    ///
    /// The timeout leaves room for typing a password or a 2FA code; sshd's
    /// own LoginGraceTime (2 minutes by default) usually ends it sooner.
    func start(directory: ControlDirectory, timeout: Duration = .seconds(180)) async throws(SSHError) {
        do {
            try directory.prepare()
        } catch {
            throw .launchFailed(String(describing: error))
        }
        // A socket left by a crashed run would make the new master fail.
        await Self.exitStaleMaster(at: builder.controlPath, sshPath: sshPath)

        let process = Process()
        process.executableURL = URL(fileURLWithPath: sshPath)
        process.arguments = builder.masterArguments()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        let session = auth?.begin(machine)
        if let session {
            process.environment = ProcessInfo.processInfo.environment.merging(session.environment) { _, new in new }
        }
        let stderr = Pipe()
        process.standardError = stderr
        stderr.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else {
                handle.readabilityHandler = nil
                return
            }
            Task { @MainActor in self?.ingest(data) }
        }
        process.terminationHandler = { [weak self] process in
            let status = process.terminationStatus
            Task { @MainActor in self?.didExit(status: status) }
        }

        logs.add(.info, "Connecting: \(sshPath) \(builder.masterArguments().joined(separator: " "))", machine: machine.id)
        do {
            try process.run()
        } catch {
            if let session { auth?.finish(token: session.token, succeeded: false) }
            throw .launchFailed(error.localizedDescription)
        }
        self.process = process

        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if !process.isRunning {
                // Give the stderr handler a moment to deliver the final lines.
                try? await Task.sleep(for: .milliseconds(100))
                let outcome = session.map { auth?.finish(token: $0.token, succeeded: false) } ?? nil
                throw .connectFailed(explain(outcome, fallback: "ssh exited with status \(process.terminationStatus)"))
            }
            if await control(.check).status == 0 {
                if let session { auth?.finish(token: session.token, succeeded: true) }
                established = true
                logs.add(.info, "Connected", machine: machine.id)
                return
            }
            try? await Task.sleep(for: .milliseconds(200))
        }
        if let session { auth?.finish(token: session.token, succeeded: false) }
        await stop()
        throw .connectFailed("Timed out connecting to \(builder.destination)")
    }

    /// Adds a forward. Throws with ssh's reason (e.g. the port is in use).
    func forward(_ kind: Tunnel.Kind) async throws(SSHError) {
        let before = recentErrors.count
        let result = await control(.forward(kind))
        guard result.status == 0 else {
            // The master logs the actual cause ("bind ...: Address already in use").
            try? await Task.sleep(for: .milliseconds(100))
            let masterLines = recentErrors.dropFirst(before)
            let clientLines = result.stderrLines.filter { !$0.hasPrefix("muxclient:") }
            let reason = (masterLines.first { $0.hasPrefix("bind ") || $0.contains("forwarding failed") }
                ?? clientLines.last ?? "ssh exited with status \(result.status)")
            throw .forwardFailed(Self.humanize(reason))
        }
    }

    /// Whether the connection to the server still works, not just the local
    /// ssh process. `-O check` only asks the master; after sleep or a network
    /// change the master can be alive with a dead TCP connection. Running
    /// `true` through the connection needs a real round trip. Any reply counts
    /// as alive, even a refusal from a forwarding-only account.
    func isResponsive(timeout: Duration) async -> Bool {
        guard isRunning else { return false }
        let args = ["-S", builder.controlPath, "-T", "-o", "BatchMode=yes", builder.destination, "true"]
        guard let result = try? await ProcessRunner.run(sshPath, args, timeout: timeout) else { return false }
        return !result.stderr.contains("Control socket connect")
    }

    /// Removes a forward. Failures are logged, not thrown: the forward is
    /// gone either way once the master stops.
    func cancel(_ kind: Tunnel.Kind) async {
        let result = await control(.cancel(kind))
        if result.status != 0 {
            logs.add(.warning, "Cancel failed: \(result.stderrLines.joined(separator: " "))", machine: machine.id)
        }
    }

    /// Asks the master to exit, then makes sure it did.
    func stop() async {
        guard let process else { return }
        stopping = true
        if process.isRunning {
            _ = await control(.exit)
            for _ in 0..<20 where process.isRunning {
                try? await Task.sleep(for: .milliseconds(100))
            }
            if process.isRunning { process.terminate() }
        }
        try? FileManager.default.removeItem(atPath: builder.controlPath)
        self.process = nil
        logs.add(.info, "Disconnected", machine: machine.id)
    }

    /// Last-resort synchronous stop, for app termination.
    func terminateNow() {
        stopping = true
        process?.terminate()
        try? FileManager.default.removeItem(atPath: builder.controlPath)
    }

    private func control(_ command: SSHCommandBuilder.ControlCommand) async -> ProcessResult {
        do {
            return try await ProcessRunner.run(sshPath, builder.controlArguments(command))
        } catch {
            return ProcessResult(status: -1, stdout: "", stderr: error.localizedDescription)
        }
    }

    private func ingest(_ data: Data) {
        stderrBuffer += String(decoding: data, as: UTF8.self)
        while let newline = stderrBuffer.firstIndex(where: \.isNewline) {
            let line = stderrBuffer[..<newline].trimmingCharacters(in: .whitespaces)
            stderrBuffer.removeSubrange(...newline)
            guard !line.isEmpty else { continue }
            recentErrors.append(line)
            if recentErrors.count > 50 { recentErrors.removeFirst() }
            logs.add(.warning, line, machine: machine.id)
        }
    }

    private func didExit(status: Int32) {
        guard !stopping, established else { return }
        process = nil
        try? FileManager.default.removeItem(atPath: builder.controlPath)
        let reason = failureReason(fallback: "ssh exited with status \(status)")
        logs.add(.error, "Connection closed: \(reason)", machine: machine.id)
        onUnexpectedExit?(reason)
    }

    /// Why a connection attempt failed, preferring what happened in the prompts.
    private func explain(_ outcome: AuthCoordinator.Outcome?, fallback: String) -> String {
        if let outcome {
            if outcome.cancelled { return "Login cancelled" }
            if outcome.hostKeyRejected { return "Host key not trusted" }
        }
        let reason = failureReason(fallback: fallback)
        if outcome?.savedSecretRejected == true {
            return "\(reason) (the saved password or passphrase was wrong and has been removed from Keychain)"
        }
        return reason
    }

    private func failureReason(fallback: String) -> String {
        let meaningful = recentErrors.last { !$0.hasPrefix("Warning: Permanently added") }
        return meaningful.map(Self.humanize) ?? fallback
    }

    /// Rewrites ssh's terser messages into something actionable.
    nonisolated static func humanize(_ line: String) -> String {
        if line.hasPrefix("bind "), line.hasSuffix("Address already in use") {
            // "bind [127.0.0.1]:5432: Address already in use"
            var address = line.dropFirst(5).split(separator: ":", omittingEmptySubsequences: false)
                .dropLast().joined(separator: ":")
            if let close = address.firstIndex(of: "]"), address.hasPrefix("["),
               !address[address.index(after: address.startIndex)..<close].contains(":") {
                address.remove(at: close)
                address.removeFirst()
            }
            return "\(address) is already in use"
        }
        if line.contains("Permission denied (") {
            return "Authentication failed (\(line))"
        }
        if line.contains("REMOTE HOST IDENTIFICATION HAS CHANGED") || line.contains("Host key for") && line.contains("has changed") {
            return "The host key changed since the last connection. This can mean an attack; if the server was reinstalled, remove the old key with ssh-keygen -R <host>"
        }
        if line.contains("Host key verification failed") {
            return "Host key verification failed. If the server's key changed on purpose, remove the old key with ssh-keygen -R <host>"
        }
        return line
    }

    /// Exits a master left behind by a previous run that crashed, and removes its socket.
    nonisolated static func exitStaleMaster(at socketPath: String, sshPath: String) async {
        guard FileManager.default.fileExists(atPath: socketPath) else { return }
        _ = try? await ProcessRunner.run(sshPath, ["-S", socketPath, "-O", "exit", "burrow-stale"])
        try? FileManager.default.removeItem(atPath: socketPath)
    }
}
