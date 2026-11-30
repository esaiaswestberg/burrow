import Foundation

/// Burrow's files in `/etc/resolver`, one per served domain, telling macOS to
/// ask Burrow's DNS server about that domain and everything under it.
///
/// Only files that start with ``marker`` are Burrow's; anything else there
/// (dnsmasq's `test`, a VPN's) is never touched. Writing needs admin rights,
/// so changes are collected and applied in one go through a ``PrivilegedRunner``.
public struct ResolverFiles: Sendable {
    public static let marker = "# Managed by Burrow (Local HTTPS). Removed by Burrow; don't edit."
    public static let systemDirectory = URL(fileURLWithPath: "/etc/resolver", isDirectory: true)

    public var directory: URL
    public var dnsPort: Int

    public init(directory: URL = ResolverFiles.systemDirectory, dnsPort: Int = LocalDNS.defaultPort) {
        self.directory = directory
        self.dnsPort = dnsPort
    }

    /// What needs doing to make the files match `domains`.
    public struct Plan: Equatable, Sendable {
        /// Files to create or rewrite (a port change rewrites them).
        public var write: [String] = []
        /// Burrow's files no domain needs any more.
        public var remove: [String] = []
        /// Domains whose file name is taken by someone else's resolver file.
        public var conflicts: [String] = []

        public var isEmpty: Bool { write.isEmpty && remove.isEmpty }
    }

    /// One file per domain; a wildcard's file is its base (`*.shop.test` →
    /// `shop.test`), which covers every name under it.
    public static func fileNames(for domains: [String]) -> [String] {
        Array(Set(domains.map(DomainName.base))).sorted()
    }

    var contents: String {
        "\(Self.marker)\nnameserver 127.0.0.1\nport \(dnsPort)\n"
    }

    /// Burrow's files currently in the directory, by name, with their contents.
    func current() -> [String: String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        var result: [String: String] = [:]
        for name in names {
            guard let text = try? String(contentsOf: directory.appending(path: name), encoding: .utf8),
                  text.hasPrefix(Self.marker)
            else { continue }
            result[name] = text
        }
        return result
    }

    public func plan(for domains: [String]) -> Plan {
        let wanted = Self.fileNames(for: domains)
        let ours = current()
        var plan = Plan()
        for name in wanted {
            if let text = ours[name] {
                if text != contents { plan.write.append(name) }
            } else if FileManager.default.fileExists(atPath: directory.appending(path: name).path) {
                plan.conflicts.append(name)
            } else {
                plan.write.append(name)
            }
        }
        plan.remove = ours.keys.filter { !wanted.contains($0) }.sorted()
        return plan
    }

    /// A plan that removes every file of Burrow's.
    public func removeAllPlan() -> Plan {
        Plan(remove: current().keys.sorted())
    }

    /// Carries out `plan` with one privileged script (one password prompt).
    public func apply(_ plan: Plan, with runner: PrivilegedRunner) throws {
        guard !plan.isEmpty else { return }
        let staging = FileManager.default.temporaryDirectory.appending(path: "burrow-resolver-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: staging) }
        for name in plan.write {
            try Data(contents.utf8).write(to: staging.appending(path: name))
        }
        try runner.run(script(for: plan, staging: staging),
                       reason: "Burrow needs to update /etc/resolver so your HTTPS domains point to this Mac.")
        let after = current()
        let missing = plan.write.filter { after[$0] != contents }
        let leftover = plan.remove.filter { after[$0] != nil }
        if !missing.isEmpty || !leftover.isEmpty {
            throw PrivilegedRunner.RunError.failed("resolver files weren't updated: \((missing + leftover).joined(separator: ", "))")
        }
    }

    /// The shell commands, with every path single-quoted. Domain names are
    /// already limited to letters, digits, hyphens and dots.
    func script(for plan: Plan, staging: URL) -> String {
        let dir = Self.quote(directory.path)
        var commands = ["/bin/mkdir -p \(dir)"]
        for name in plan.write {
            commands.append("/usr/bin/install -m 0644 \(Self.quote(staging.appending(path: name).path)) \(Self.quote(directory.appending(path: name).path))")
        }
        for name in plan.remove {
            commands.append("/bin/rm -f \(Self.quote(directory.appending(path: name).path))")
        }
        return commands.joined(separator: " && ")
    }

    static func quote(_ path: String) -> String {
        "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}

/// Runs a shell script with admin rights: macOS shows its standard password
/// prompt (osascript's `with administrator privileges`). Tests run scripts
/// as the current user instead.
public struct PrivilegedRunner: Sendable {
    public enum RunError: Error, Equatable, CustomStringConvertible {
        case cancelled
        case failed(String)

        public var description: String {
            switch self {
            case .cancelled: "You cancelled the administrator prompt."
            case .failed(let message): "Couldn't make the change: \(message)"
            }
        }
    }

    public var asAdministrator: Bool

    public init(asAdministrator: Bool = true) {
        self.asAdministrator = asAdministrator
    }

    public static let currentUser = PrivilegedRunner(asAdministrator: false)

    public func run(_ script: String, reason: String) throws {
        let process = Process()
        if asAdministrator {
            process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            let escaped = script.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
            let prompt = reason.replacingOccurrences(of: "\"", with: "'")
            process.arguments = ["-e", "do shell script \"\(escaped)\" with prompt \"\(prompt)\" with administrator privileges"]
        } else {
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = ["-c", script]
        }
        let errors = Pipe()
        process.standardError = errors
        process.standardOutput = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            throw RunError.failed(error.localizedDescription)
        }
        let output = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            // osascript reports a cancelled prompt as error -128.
            if output.contains("-128") { throw RunError.cancelled }
            throw RunError.failed(output.trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }
}
