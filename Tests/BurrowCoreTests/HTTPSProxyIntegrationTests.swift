import Foundation
import NIOCore
import NIOEmbedded
import NIOHTTP1
import NIOPosix
import NIOSSL
import NIOWebSocket
import Testing
import X509
@testable import BurrowCore

/// The proxy end to end: real TLS with certificates from a throwaway root,
/// curl as the client for HTTP/2, HTTP/1.1, streaming and redirects, a small
/// NIO client for WebSockets, and a test server as the dev server.
///
/// Clients never need DNS: curl resolves `*.localhost` itself (macOS 15's
/// resolver doesn't), and the WebSocket client connects to 127.0.0.1 while
/// sending the name for TLS. Nothing touches system trust or /etc/resolver.
@Suite(.serialized)
final class HTTPSProxyIntegrationTests: Sendable {
    let directory = FileManager.default.temporaryDirectory.appending(path: "burrow-proxy-\(UUID().uuidString)")
    let ca: LocalCA
    let root: Certificate
    let state = ProxyState()
    let proxy: HTTPSProxy
    let server: TestWebServer
    let httpsPort: Int
    let httpPort: Int

    init() async throws {
        ca = LocalCA(keys: MemoryRootKeyStore(), directory: directory)
        root = try ca.ensureRoot().certificate
        let ca = self.ca
        proxy = HTTPSProxy(state: state, certificates: { try ca.certificate(for: $0) })
        server = try await TestWebServer()
        httpsPort = try freePort()
        httpPort = try freePort()
        serve(active: true)
        try await proxy.start(httpsPort: httpsPort, httpPort: httpPort)
    }

    deinit {
        try? FileManager.default.removeItem(at: directory)
    }

    /// shop.localhost → the test server; shop.localhost/api → it too, with the
    /// prefix stripped and Host rewritten; ws.localhost for WebSockets;
    /// dead.localhost → a port nobody listens on; off.localhost in an inactive project.
    func serve(active: Bool, availability: [RouteTable.Route.Owner: ProxyState.Availability] = [:]) {
        let port = server.port
        let shop = Project(id: "shop", name: "Shop", sites: [
            LocalSite(id: "web", name: "Storefront", port: port, route: HTTPSRoute(domain: "shop.localhost")),
            LocalSite(id: "api", name: "API", port: port,
                      route: HTTPSRoute(domain: "shop.localhost", path: "/api", stripPath: true, hostHeader: .localhost)),
            LocalSite(id: "ws", port: port, route: HTTPSRoute(domain: "ws.localhost")),
            LocalSite(id: "dead", name: "Dead", port: (try? freePort()) ?? 1, route: HTTPSRoute(domain: "dead.localhost")),
            LocalSite(id: "only-api", port: port, route: HTTPSRoute(domain: "partial.localhost", path: "/api")),
        ])
        let off = Project(id: "off", name: "Sleepy", sites: [
            LocalSite(id: "off", port: port, route: HTTPSRoute(domain: "off.localhost")),
        ])
        let table = RouteTable(config: BurrowConfig(projects: [shop, off]), activeProjects: active ? ["shop"] : [])
        state.update(table: table, availability: availability)
    }

    func url(_ host: String, _ path: String) -> String {
        "https://\(host):\(httpsPort)\(path)"
    }

    func stop() async {
        await proxy.stop()
        await server.stop()
    }

    // MARK: curl

    struct Response {
        var status: Int
        var version: String
        var headers: [String: String]
        var body: String

        var fields: [String: String] {
            Dictionary(body.split(separator: "\n").compactMap { line in
                line.firstIndex(of: "=").map { (String(line[..<$0]), String(line[line.index(after: $0)...])) }
            }, uniquingKeysWith: { a, _ in a })
        }
    }

    func curl(_ arguments: [String]) throws -> String {
        try ProcessRunnerSync.run("/usr/bin/curl", ["-s", "--max-time", "10", "--cacert", ca.rootURL.path] + arguments)
    }

    /// One request; curl negotiates HTTP/2 unless told otherwise.
    func request(_ host: String, _ path: String, _ extra: [String] = []) throws -> Response {
        let marker = "\n#burrow-meta#"
        let output = try curl(["-i"] + extra + ["-w", marker + "%{http_code} %{http_version}", url(host, path)])
        guard let split = output.range(of: marker, options: .backwards) else { throw TestError("no response: \(output)") }
        let meta = output[split.upperBound...].split(separator: " ")
        let response = String(output[..<split.lowerBound])
        let parts = response.components(separatedBy: "\r\n\r\n")
        var headers: [String: String] = [:]
        for line in parts[0].components(separatedBy: "\r\n").dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        return Response(status: Int(meta.first ?? "") ?? 0, version: meta.count > 1 ? String(meta[1]) : "",
                        headers: headers, body: parts.dropFirst().joined(separator: "\r\n\r\n"))
    }

    // MARK: Proxying

    @Test func proxiesOverHTTP2WithForwardedHeaders() async throws {
        let response = try request("shop.localhost", "/hello?x=1", ["-H", "X-Custom: yes"])
        #expect(response.status == 200)
        #expect(response.version == "2")
        let echoed = response.fields
        #expect(echoed["uri"] == "/hello?x=1")
        #expect(echoed["host"] == "shop.localhost:\(httpsPort)")
        #expect(echoed["proto"] == "https")
        #expect(echoed["forwardedHost"] == "shop.localhost:\(httpsPort)")
        #expect(echoed["forwardedFor"] == "127.0.0.1" || echoed["forwardedFor"] == "::1")
        #expect(echoed["custom"] == "yes")
        #expect(echoed["connection"] == "close")
        // Hop-by-hop headers from the server don't reach the browser.
        #expect(response.headers["keep-alive"] == nil)
        #expect(response.headers["x-upstream"] == "test")
        await stop()
    }

    @Test func stripsPathsAndRewritesHost() async throws {
        let response = try request("shop.localhost", "/api/orders?page=2")
        #expect(response.status == 200)
        #expect(response.fields["uri"] == "/orders?page=2")
        #expect(response.fields["host"] == "localhost:\(server.port)")
        #expect(response.fields["forwardedHost"] == "shop.localhost:\(httpsPort)")
        await stop()
    }

    @Test func forwardsRequestBodiesAndStatuses() async throws {
        let upload = directory.appending(path: "upload.bin")
        try Data(repeating: 7, count: 200_000).write(to: upload)
        for version in ["--http2", "--http1.1"] {
            let posted = try request("shop.localhost", "/upload", [version, "--data-binary", "@\(upload.path)"])
            #expect(posted.fields["method"] == "POST", "\(version)")
            #expect(posted.fields["body"] == "200000", "\(version)")
        }
        #expect(try request("shop.localhost", "/status/404").status == 404)
        #expect(try request("shop.localhost", "/status/201").status == 201)
        await stop()
    }

    @Test func streamsWithoutBuffering() async throws {
        // Times when each line arrives, as curl prints it.
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
        process.arguments = ["-s", "-N", "--max-time", "10", "--cacert", ca.rootURL.path, url("shop.localhost", "/stream")]
        let pipe = Pipe()
        process.standardOutput = pipe
        let start = ContinuousClock.now
        try process.run()
        var arrivals: [(String, Duration)] = []
        var pending = ""
        while case let data = pipe.fileHandleForReading.availableData, !data.isEmpty {
            pending += String(decoding: data, as: UTF8.self)
            while let newline = pending.firstIndex(of: "\n") {
                let line = String(pending[..<newline])
                pending.removeSubrange(...newline)
                if !line.isEmpty { arrivals.append((line, ContinuousClock.now - start)) }
            }
        }
        process.waitUntilExit()
        #expect(arrivals.map(\.0) == ["data: 1", "data: 2", "data: 3"])
        // The first event arrives long before the last one is sent (600 ms in).
        #expect(try #require(arrivals.first?.1) < .milliseconds(450), "\(arrivals)")
        await stop()
    }

    @Test func passesWebSocketsThrough() async throws {
        let client = try await TestWebSocketClient.connect(port: httpsPort, serverName: "ws.localhost", root: root)
        #expect(try await client.send("hello") == "echo:hello")
        #expect(try await client.send("again") == "echo:again")
        await client.close()
        await stop()
    }

    @Test func stoppingClosesOpenConnections() async throws {
        // A browser keeps its connection open; stopping must not leave it served.
        let client = try await TestWebSocketClient.connect(port: httpsPort, serverName: "ws.localhost", root: root)
        #expect(try await client.send("before") == "echo:before")
        await proxy.stop()
        for _ in 0..<40 where client.isActive { try await Task.sleep(for: .milliseconds(25)) }
        #expect(!client.isActive)
        await server.stop()
    }

    // MARK: Status pages

    @Test func answersWithStatusPages() async throws {
        let unknownPath = try request("partial.localhost", "/")
        #expect(unknownPath.status == 404)
        #expect(unknownPath.body.contains("Nothing is served here"))
        #expect(unknownPath.body.contains("https://shop.localhost/"))

        let off = try request("off.localhost", "/")
        #expect(off.status == 503)
        #expect(off.body.contains("Sleepy is off"))
        #expect(off.headers["refresh"] == "2")

        let dead = try request("dead.localhost", "/")
        #expect(dead.status == 502)
        #expect(dead.body.contains("Nothing answered on 127.0.0.1:"))
        #expect(dead.body.contains("connection refused"))

        serve(active: true, availability: [.site("web"): .starting, .site("ws"): .failed("Port 80 is used by nginx")])
        let starting = try request("shop.localhost", "/")
        #expect(starting.status == 503)
        #expect(starting.body.contains("Connecting"))
        #expect(try request("ws.localhost", "/").body.contains("Port 80 is used by nginx"))
        await stop()
    }

    // MARK: HTTP/1.1, redirects and ports

    @Test func servesHTTP1AndKeepsConnectionsAlive() async throws {
        // The test server closes its connection after each response, like
        // many dev servers; the browser's connection must stay open anyway.
        let output = try curl(["--http1.1", "-v",
                               url("shop.localhost", "/one"), url("shop.localhost", "/two"),
                               url("shop.localhost", "/stream")])
        #expect(output.contains("uri=/one"))
        #expect(output.contains("uri=/two"))
        #expect(output.contains("data: 3"))
        #expect(output.contains("< HTTP/1.1 200"))
        #expect(!output.contains("seems to be dead"), "\(output)")
        #expect(output.components(separatedBy: "Re-using existing").count - 1
                    + output.components(separatedBy: "Reusing existing").count - 1 == 2, "\(output)")
        await stop()
    }

    @Test func redirectsPlainHTTP() async throws {
        let output = try curl(["-i", "http://shop.localhost:\(httpPort)/cart?item=3"])
        #expect(output.contains("308"))
        #expect(output.lowercased().contains("location: https://shop.localhost:\(httpsPort)/cart?item=3"))
        await stop()
    }

    @Test func listensOnLowPortsWithoutAdminRights() async throws {
        // macOS refuses ports below 1024 on 127.0.0.1 for ordinary apps; the
        // proxy binds the wildcard tied to lo0 instead. Find a free low port.
        let busy = Set(PortScanner.listeners().map(\.port))
        let low = try #require((700..<1000).first { !busy.contains($0) && PortScanner.canBind(Endpoint(side: .local, addresses: ["0.0.0.0"], port: $0)) })
        let lowProxy = HTTPSProxy(state: state, certificates: { [ca] in try ca.certificate(for: $0) })
        try await lowProxy.start(httpsPort: low, httpPort: nil)
        let echoed = try curl(["https://shop.localhost:\(low)/low"])
        #expect(echoed.contains("uri=/low"), "\(echoed)")
        // Listening on every address, but tied to loopback.
        let listening = PortScanner.listeners().filter { $0.port == low && $0.pid == getpid() }.map(\.address)
        #expect(Set(listening) == ["0.0.0.0", "::"], "\(listening)")
        await lowProxy.stop()
        await stop()
    }

    @Test func refusesConnectionsFromOtherMachines() throws {
        func channel(remote: String, local: String) throws -> EmbeddedChannel {
            let channel = EmbeddedChannel()
            channel.remoteAddress = try SocketAddress(ipAddress: remote, port: 50000)
            channel.localAddress = try SocketAddress(ipAddress: local, port: 443)
            return channel
        }
        #expect(HTTPSProxy.isFromThisMac(try channel(remote: "127.0.0.1", local: "127.0.0.1")))
        #expect(HTTPSProxy.isFromThisMac(try channel(remote: "::1", local: "::1")))
        // This Mac connecting to its own Wi-Fi address (macOS routes it over lo0).
        #expect(HTTPSProxy.isFromThisMac(try channel(remote: "192.168.1.20", local: "192.168.1.20")))
        #expect(!HTTPSProxy.isFromThisMac(try channel(remote: "192.168.1.30", local: "192.168.1.20")))
        #expect(!HTTPSProxy.isFromThisMac(try channel(remote: "fe80::1", local: "::1")))
    }

    @Test func namesTheProgramHoldingAPort() async throws {
        // Another program (nc) listening on the port, as another dev tool would.
        let taken = try freePort()
        let holder = Process()
        holder.executableURL = URL(fileURLWithPath: "/usr/bin/nc")
        holder.arguments = ["-l", "127.0.0.1", String(taken)]
        holder.standardOutput = FileHandle.nullDevice
        holder.standardError = FileHandle.nullDevice
        try holder.run()
        defer { holder.terminate() }
        for _ in 0..<50 where !PortScanner.listeners().contains(where: { $0.port == taken }) {
            try await Task.sleep(for: .milliseconds(50))
        }

        let other = HTTPSProxy(state: state, certificates: { [ca] in try ca.certificate(for: $0) })
        do {
            try await other.start(httpsPort: taken, httpPort: nil)
            Issue.record("started on a taken port")
        } catch {
            #expect(error == .portInUse(port: taken, owner: "nc (pid \(holder.processIdentifier))"))
            #expect(error.description == "Port \(taken) is already used by nc (pid \(holder.processIdentifier))")
        }
        #expect(!other.isRunning)
        await stop()
    }
}

/// Runs a short command and returns stdout and stderr together.
enum ProcessRunnerSync {
    static func run(_ executable: String, _ arguments: [String]) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }
}

/// A WebSocket client over TLS that connects to 127.0.0.1 and sends
/// `serverName` for SNI and Host, like a browser would after DNS.
final class TestWebSocketClient: @unchecked Sendable {
    private let channel: Channel
    private let replies: AsyncStream<String>
    private var iterator: AsyncStream<String>.Iterator

    private init(channel: Channel, replies: AsyncStream<String>) {
        self.channel = channel
        self.replies = replies
        iterator = replies.makeAsyncIterator()
    }

    static func connect(port: Int, serverName: String, root: Certificate) async throws -> TestWebSocketClient {
        var tls = TLSConfiguration.makeClientConfiguration()
        tls.trustRoots = .certificates([try NIOSSLCertificate(bytes: Array(root.serializeAsPEM().pemString.utf8), format: .pem)])
        tls.applicationProtocols = ["http/1.1"]
        let context = try NIOSSLContext(configuration: tls)
        let (stream, continuation) = AsyncStream<String>.makeStream()
        let upgraded = MultiThreadedEventLoopGroup.singleton.next().makePromise(of: Void.self)

        let channel = try await ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .channelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.addHandler(
                        try NIOSSLClientHandler(context: context, serverHostname: serverName))
                }.flatMap {
                    let upgrader = NIOWebSocketClientUpgrader(upgradePipelineHandler: { channel, _ in
                        channel.eventLoop.makeCompletedFuture {
                            try channel.pipeline.syncOperations.addHandler(TextCollector(continuation: continuation))
                            upgraded.succeed()
                        }
                    })
                    return channel.pipeline.addHTTPClientHandlers(withClientUpgrade: (upgraders: [upgrader], completionHandler: { _ in }))
                }
            }
            .connect(host: "127.0.0.1", port: port).get()

        let head = HTTPRequestHead(version: .http1_1, method: .GET, uri: "/socket",
                                   headers: ["Host": "\(serverName):\(port)", "Content-Length": "0"])
        channel.write(HTTPClientRequestPart.head(head), promise: nil)
        try await channel.writeAndFlush(HTTPClientRequestPart.end(nil)).get()
        try await upgraded.futureResult.get()
        return TestWebSocketClient(channel: channel, replies: stream)
    }

    /// Sends a text message and returns the next text reply.
    func send(_ text: String) async throws -> String? {
        // Clients must mask their frames.
        let frame = WebSocketFrame(fin: true, opcode: .text, maskKey: .random(),
                                   data: channel.allocator.buffer(string: text))
        try await channel.writeAndFlush(frame).get()
        return await iterator.next()
    }

    var isActive: Bool { channel.isActive }

    func close() async {
        try? await channel.close()
    }

    private final class TextCollector: ChannelInboundHandler {
        typealias InboundIn = WebSocketFrame
        let continuation: AsyncStream<String>.Continuation

        init(continuation: AsyncStream<String>.Continuation) {
            self.continuation = continuation
        }

        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            let frame = unwrapInboundIn(data)
            guard frame.opcode == .text else { return }
            var data = frame.unmaskedData
            continuation.yield(data.readString(length: data.readableBytes) ?? "")
        }

        func channelInactive(context: ChannelHandlerContext) {
            continuation.finish()
        }
    }
}
