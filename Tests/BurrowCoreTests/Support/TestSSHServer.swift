import Darwin
import Foundation
@testable import BurrowCore

/// A throwaway sshd running as the current user on a free loopback port,
/// with its own host key and an authorized client key. Needs no root and
/// no Remote Login, so it works on dev machines and CI runners alike.
final class TestSSHServer {
    static let sshdPath = "/usr/sbin/sshd"
    static var isAvailable: Bool { FileManager.default.isExecutableFile(atPath: sshdPath) }

    let directory: URL
    private(set) var port: Int
    let clientKey: URL
    /// A second authorized key, protected by ``passphrase``.
    let encryptedKey: URL
    static let passphrase = "sekret"
    private var process = Process()
    private let configURL: URL

    /// - Parameter fixedPort: a port to use instead of a free one; only for
    ///   testing what happens when it's taken.
    init(port fixedPort: Int? = nil) throws {
        directory = FileManager.default.temporaryDirectory
            .appending(path: "burrow-sshd-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        clientKey = directory.appending(path: "client_key")
        encryptedKey = directory.appending(path: "encrypted_key")
        configURL = directory.appending(path: "sshd_config")

        let hostKey = directory.appending(path: "host_key")
        try Self.keygen(hostKey)
        try Self.keygen(clientKey)
        try Self.keygen(encryptedKey, passphrase: Self.passphrase)
        let authorized = try [clientKey, encryptedKey]
            .map { try String(contentsOf: $0.appendingPathExtension("pub"), encoding: .utf8) }
            .joined()
        try authorized.write(to: directory.appending(path: "authorized_keys"), atomically: true, encoding: .utf8)

        // freePort() releases the port before sshd binds it, so a test running
        // in parallel can grab it in between. Then try another one.
        var attempt = 0
        while true {
            attempt += 1
            port = try fixedPort ?? freePort()
            let config = """
                Port \(port)
                ListenAddress 127.0.0.1
                HostKey \(hostKey.path)
                PidFile none
                AuthorizedKeysFile \(directory.appending(path: "authorized_keys").path)
                UsePAM no
                StrictModes no
                PasswordAuthentication no
                KbdInteractiveAuthentication no
                AllowTcpForwarding yes
                """
            try config.write(to: configURL, atomically: true, encoding: .utf8)
            do {
                try start()
                return
            } catch where fixedPort == nil && attempt < 5 {
                continue
            }
        }
    }

    /// Starts (or restarts, after ``stop()``) sshd on the same port and keys.
    ///
    /// Waits until this sshd itself is listening. Answering on the port isn't
    /// enough: if another test's sshd got the port first, ours exits and the
    /// other one answers instead.
    func start() throws {
        process = Process()
        process.executableURL = URL(fileURLWithPath: Self.sshdPath)
        process.arguments = ["-D", "-f", configURL.path, "-E", directory.appending(path: "sshd.log").path]
        try process.run()

        let pid = process.processIdentifier
        for _ in 0..<100 {
            guard process.isRunning else { break }
            if PortScanner.listeners().contains(where: { $0.pid == pid && $0.port == port }) { return }
            usleep(50_000)
        }
        let log = (try? String(contentsOf: directory.appending(path: "sshd.log"), encoding: .utf8)) ?? ""
        if process.isRunning {
            process.terminate()
            process.waitUntilExit()
        }
        throw TestError("sshd didn't start on port \(port): \(log.trimmingCharacters(in: .whitespacesAndNewlines))")
    }

    deinit {
        stop()
        try? FileManager.default.removeItem(at: directory)
    }

    func stop() {
        if process.isRunning {
            killSessions()
            process.terminate()
            process.waitUntilExit()
        }
    }

    /// Ends every open session (sshd forks one child per connection), which
    /// drops the client side like a network failure would.
    func killSessions() {
        signalSessions("CONT") // Stopped processes only act on TERM once continued.
        signalSessions("TERM")
    }

    /// Freezes every open session: the TCP connection stays up but nothing
    /// answers, like a connection that died while the Mac slept.
    func pauseSessions() {
        signalSessions("STOP")
    }

    private func signalSessions(_ signal: String) {
        guard process.isRunning else { return }
        let pkill = Process()
        pkill.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
        pkill.arguments = ["-\(signal)", "-P", String(process.processIdentifier)]
        try? pkill.run()
        pkill.waitUntilExit()
    }

    /// A machine that connects to this server with the test key only,
    /// ignoring the user's agent and known_hosts.
    func machine(id: EntityID = "test") -> Machine {
        Machine(
            id: id, name: "Test sshd",
            source: .manual(.init(hostname: "127.0.0.1", port: port, identityFile: clientKey.path)),
            options: [
                "UserKnownHostsFile": directory.appending(path: "known_hosts").path,
                "StrictHostKeyChecking": "accept-new",
                "IdentitiesOnly": "yes",
                "IdentityAgent": "none",
            ]
        )
    }

    /// A machine that logs in with the passphrase-protected key and, unless
    /// `knownHosts` already lists the server, has to ask about its host key.
    func encryptedMachine(id: EntityID = "test", knownHosts: URL) -> Machine {
        Machine(
            id: id, name: "Test sshd",
            source: .manual(.init(hostname: "127.0.0.1", port: port, identityFile: encryptedKey.path)),
            auth: .keyWithPassphrase,
            options: [
                "UserKnownHostsFile": knownHosts.path,
                "StrictHostKeyChecking": "ask",
                "IdentitiesOnly": "yes",
                "IdentityAgent": "none",
            ]
        )
    }

    private static func keygen(_ url: URL, passphrase: String = "") throws {
        let keygen = Process()
        keygen.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-keygen")
        keygen.arguments = ["-q", "-t", "ed25519", "-N", passphrase, "-f", url.path]
        try keygen.run()
        keygen.waitUntilExit()
        guard keygen.terminationStatus == 0 else { throw TestError("ssh-keygen failed") }
    }
}

struct TestError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

/// A port on 127.0.0.1 that's free right now.
func freePort() throws -> Int {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    defer { close(fd) }
    var addr = loopback(port: 0)
    guard withUnsafePointer(to: &addr, {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
    }) == 0 else { throw TestError("bind failed") }
    var length = socklen_t(MemoryLayout<sockaddr_in>.size)
    _ = withUnsafeMutablePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
    }
    return Int(UInt16(bigEndian: addr.sin_port))
}

/// Holds a port until released, like another app would. Defaults to 127.0.0.1.
final class PortHolder {
    let fd: Int32

    init(port: Int, address: String = "127.0.0.1") throws {
        let isIPv6 = address.contains(":")
        fd = socket(isIPv6 ? AF_INET6 : AF_INET, SOCK_STREAM, 0)
        let bound: Int32
        if isIPv6 {
            var on: Int32 = 1
            setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &on, socklen_t(MemoryLayout<Int32>.size))
            var addr = sockaddr_in6()
            addr.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            addr.sin6_family = sa_family_t(AF_INET6)
            addr.sin6_port = in_port_t(UInt16(port).bigEndian)
            inet_pton(AF_INET6, address, &addr.sin6_addr)
            bound = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size)) }
            }
        } else {
            var addr = loopback(port: port)
            addr.sin_addr = in_addr(s_addr: inet_addr(address))
            bound = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
            }
        }
        guard bound == 0, listen(fd, 1) == 0 else {
            close(fd)
            throw TestError("couldn't hold \(address) port \(port)")
        }
    }

    deinit { close(fd) }
}

/// Connects to 127.0.0.1:port, optionally sends bytes, and returns what the
/// other side sends back (up to 256 bytes, 3 second timeout).
func exchange(port: Int, send: [UInt8] = []) throws -> [UInt8] {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    defer { close(fd) }
    var timeout = timeval(tv_sec: 3, tv_usec: 0)
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
    var addr = loopback(port: port)
    let connected = withUnsafePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
    }
    guard connected == 0 else { throw TestError("connect to \(port) failed: errno \(errno)") }
    if !send.isEmpty {
        _ = send.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
    }
    var buffer = [UInt8](repeating: 0, count: 256)
    let count = read(fd, &buffer, buffer.count)
    guard count > 0 else { throw TestError("nothing received from \(port)") }
    return Array(buffer.prefix(count))
}

/// The SSH version banner from whatever listens on the port.
func readBanner(port: Int) throws -> String {
    String(decoding: try exchange(port: port), as: UTF8.self)
}

private func loopback(port: Int) -> sockaddr_in {
    var addr = sockaddr_in()
    addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = in_port_t(UInt16(port).bigEndian)
    addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
    return addr
}
