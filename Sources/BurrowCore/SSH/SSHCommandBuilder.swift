/// Builds ssh argument lists. Pure, so the exact argv is unit-tested.
///
/// Burrow keeps one ControlMaster connection per machine and adds or removes
/// forwards on it with `ssh -S <socket> -O forward|cancel`.
public struct SSHCommandBuilder: Sendable {
    public var machine: Machine
    public var controlPath: String

    public init(machine: Machine, controlPath: String) {
        self.machine = machine
        self.controlPath = controlPath
    }

    /// Local and SOCKS forwards bind here when no `bind` is configured.
    ///
    /// Explicit on purpose: given no address, ssh binds "localhost", meaning
    /// both 127.0.0.1 and ::1, and reports success if either works. A local
    /// service already on 127.0.0.1 would then silently keep receiving the
    /// traffic meant for the tunnel.
    public static let defaultLocalBind = "127.0.0.1"

    public enum ControlCommand: Hashable, Sendable {
        case check
        case exit
        case forward(Tunnel.Kind)
        case cancel(Tunnel.Kind)
    }

    /// The host argument: the ssh config alias, or the manual hostname.
    public var destination: String {
        switch machine.source {
        case .sshConfigAlias(let alias): alias
        case .manual(let host): host.hostname
        }
    }

    /// Arguments for the long-running master connection (no forwards yet).
    public func masterArguments() -> [String] {
        let keepalive = machine.keepalive ?? .default
        var args = [
            "-M", "-N",
            "-S", controlPath,
            "-o", "ControlPersist=no",
            "-o", "ExitOnForwardFailure=yes",
            "-o", "ServerAliveInterval=\(keepalive.interval)",
            "-o", "ServerAliveCountMax=\(keepalive.countMax)",
            "-o", "ConnectTimeout=15",
            // No prompts yet: agent and unencrypted keys only. The askpass
            // helper (milestone 6) replaces this for passwords, passphrases,
            // 2FA and host key confirmation.
            "-o", "BatchMode=yes",
        ]
        if case .manual(let host) = machine.source {
            if host.port != 22 { args += ["-p", String(host.port)] }
            if let user = host.user { args += ["-l", user] }
            if let identity = host.identityFile { args += ["-i", identity] }
            if let jump = host.proxyJump { args += ["-J", jump] }
        }
        for key in machine.options.keys.sorted() {
            args += ["-o", "\(key)=\(machine.options[key]!)"]
        }
        args.append(destination)
        return args
    }

    /// Arguments for a short-lived mux client talking to the running master.
    public func controlArguments(_ command: ControlCommand) -> [String] {
        var args = ["-S", controlPath, "-O"]
        switch command {
        case .check:
            args.append("check")
        case .exit:
            args.append("exit")
        case .forward(let kind):
            args += ["forward"] + Self.forwardArguments(kind)
        case .cancel(let kind):
            args += ["cancel"] + Self.forwardArguments(kind)
        }
        args.append(destination)
        return args
    }

    /// `-L spec`, `-R spec` or `-D spec` for one tunnel.
    public static func forwardArguments(_ kind: Tunnel.Kind) -> [String] {
        switch kind {
        case let .local(bind, port, target):
            ["-L", "\(address(bind ?? defaultLocalBind)):\(port):\(target)"]
        case let .remote(bind, port, target):
            // Without GatewayPorts=clientspecified the server picks the bind
            // address itself, so only pass one when it was configured.
            ["-R", (bind.map { "\(address($0)):" } ?? "") + "\(port):\(target)"]
        case let .dynamic(bind, port):
            ["-D", "\(address(bind ?? defaultLocalBind)):\(port)"]
        }
    }

    /// IPv6 addresses need brackets inside forward specs.
    static func address(_ host: String) -> String {
        host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
    }
}
