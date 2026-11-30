/// Builds ssh argument lists. Pure, so the exact argv is unit-tested.
///
/// Burrow keeps one ControlMaster connection per machine and adds or removes
/// forwards on it with `ssh -S <socket> -O forward|cancel`.
public struct SSHCommandBuilder: Sendable {
    public var machine: Machine
    public var controlPath: String
    /// Whether ssh may ask questions (through Burrow's askpass helper). When
    /// false, BatchMode makes ssh fail instead of prompting.
    public var interactive: Bool

    public init(machine: Machine, controlPath: String, interactive: Bool = true) {
        self.machine = machine
        self.controlPath = controlPath
        self.interactive = interactive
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
    /// Options Burrow relies on to manage the connection; `options:` can't change them.
    /// (ssh keeps the first value it sees for an option, so these go first.)
    static let fixedOptions: [(String, String)] = [
        ("ControlPersist", "no"),
        ("ExitOnForwardFailure", "yes"),
    ]

    /// Burrow's defaults; a machine's `options:` (and `keepalive:`) override them.
    static let defaultOptions: [(String, String)] = [
        ("ServerAliveInterval", String(Machine.Keepalive.default.interval)),
        ("ServerAliveCountMax", String(Machine.Keepalive.default.countMax)),
        ("ConnectTimeout", "15"),
    ]

    /// Arguments for the long-running master connection (no forwards yet).
    ///
    /// Precedence, highest first: Burrow's fixed options, the machine's
    /// `keepalive`, its `options`, Burrow's defaults, then ~/.ssh/config.
    public func masterArguments() -> [String] {
        ["-M", "-N", "-S", controlPath] + hostArguments()
    }

    /// Options, connection flags and the destination: everything that says
    /// how to reach the machine. Also used for `ssh -G` and connection tests.
    public func hostArguments(leading: [(String, String)] = []) -> [String] {
        var args: [String] = []
        var seen: Set<String> = []
        func option(_ key: String, _ value: String) {
            // Compare case-insensitively, like ssh does.
            guard seen.insert(key.lowercased()).inserted else { return }
            args += ["-o", "\(key)=\(value)"]
        }

        for (key, value) in leading { option(key, value) }
        for (key, value) in Self.fixedOptions { option(key, value) }
        if !interactive { option("BatchMode", "yes") }
        if let keepalive = machine.keepalive {
            option("ServerAliveInterval", String(keepalive.interval))
            option("ServerAliveCountMax", String(keepalive.countMax))
        }
        for key in machine.options.keys.sorted() {
            option(key, machine.options[key]!)
        }
        for (key, value) in Self.defaultOptions { option(key, value) }

        if case .manual(let host) = machine.source {
            if host.port != 22 { args += ["-p", String(host.port)] }
            if let user = host.user { args += ["-l", user] }
            if let identity = host.identityFile { args += ["-i", identity] }
            if let jump = host.proxyJump { args += ["-J", jump] }
        }
        args.append(destination)
        return args
    }

    /// A one-off login that runs `true` and exits, without touching any
    /// running master. VERBOSE logging includes "Authenticated to …", which
    /// tells a successful login apart from a refused command.
    public func testArguments() -> [String] {
        ["-T"] + hostArguments(leading: [
            ("ControlMaster", "no"),
            ("ControlPath", "none"),
            ("LogLevel", "VERBOSE"),
        ]) + ["true"]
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
