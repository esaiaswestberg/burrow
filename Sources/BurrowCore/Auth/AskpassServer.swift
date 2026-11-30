import AskpassShared
import Darwin
import Foundation

/// Listens on a Unix socket for `burrow-askpass` requests and answers them
/// through a handler. Only processes running as the same user may connect;
/// each request carries a token identifying the ssh connection it came from.
final class AskpassServer: @unchecked Sendable {
    typealias Handler = @MainActor (AskpassMessage.Request) async -> AskpassMessage.Response

    let socketPath: String
    private let handler: Handler
    private let listener: Int32
    private let lock = NSLock()
    private var closed = false

    init(socketPath: String, handler: @escaping Handler) throws {
        self.socketPath = socketPath
        self.handler = handler

        unlink(socketPath)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw SSHError.launchFailed("askpass socket() failed") }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(socketPath.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else {
            close(fd)
            throw SSHError.launchFailed("askpass socket path too long: \(socketPath)")
        }
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            buffer.copyBytes(from: bytes)
            buffer[bytes.count] = 0
        }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0, chmod(socketPath, 0o600) == 0, listen(fd, 8) == 0 else {
            close(fd)
            throw SSHError.launchFailed("can't listen on \(socketPath): \(String(cString: strerror(errno)))")
        }
        listener = fd

        let thread = Thread { [weak self] in self?.acceptLoop() }
        thread.name = "Burrow askpass"
        thread.start()
    }

    deinit {
        stop()
    }

    func stop() {
        lock.lock()
        defer { lock.unlock() }
        guard !closed else { return }
        closed = true
        shutdown(listener, SHUT_RDWR)
        close(listener)
        unlink(socketPath)
    }

    private func acceptLoop() {
        while true {
            let client = accept(listener, nil, nil)
            if client < 0 {
                if errno == EINTR { continue }
                return // Listener closed.
            }
            // Refuse other users, even though the socket is mode 0600 in a 0700 directory.
            var uid: uid_t = 0
            var gid: gid_t = 0
            guard getpeereid(client, &uid, &gid) == 0, uid == getuid() else {
                close(client)
                continue
            }
            Thread.detachNewThread { [weak self] in self?.serve(client) }
        }
    }

    /// Reads one request line, waits for the handler, writes one response line.
    private func serve(_ client: Int32) {
        defer { close(client) }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while !data.contains(UInt8(ascii: "\n")) {
            let count = read(client, &buffer, buffer.count)
            guard count > 0 else { return }
            data.append(contentsOf: buffer[..<count])
            if data.count > 64 * 1024 { return }
        }
        guard let line = data.split(separator: UInt8(ascii: "\n")).first,
              let request = try? JSONDecoder().decode(AskpassMessage.Request.self, from: Data(line))
        else { return }

        // Bridge this blocking thread to the async, main-actor handler.
        let semaphore = DispatchSemaphore(value: 0)
        let box = ResponseBox()
        let handler = self.handler
        Task { @MainActor in
            box.response = await handler(request)
            semaphore.signal()
        }
        semaphore.wait()

        var payload = (try? JSONEncoder().encode(box.response ?? .init(answer: nil))) ?? Data()
        payload.append(UInt8(ascii: "\n"))
        _ = payload.withUnsafeBytes { write(client, $0.baseAddress, $0.count) }
    }

    private final class ResponseBox: @unchecked Sendable {
        var response: AskpassMessage.Response?
    }
}
