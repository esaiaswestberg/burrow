import Foundation
import Security
import Testing
import X509
@testable import BurrowCore

/// Trusts only the test root, like a browser that trusts Burrow's root, and
/// doesn't follow redirects (so tests can see them).
final class TestTrustDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    let anchor: SecCertificate

    init(root: Certificate) {
        anchor = RootTrust.secCertificate(root)!
    }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge)
        async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        evaluate(challenge)
    }

    // Streaming tasks ask the task-level method instead.
    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge)
        async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        evaluate(challenge)
    }

    private func evaluate(_ challenge: URLAuthenticationChallenge) -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust
        else { return (.performDefaultHandling, nil) }
        SecTrustSetAnchorCertificates(trust, [anchor] as CFArray)
        SecTrustSetAnchorCertificatesOnly(trust, true)
        return SecTrustEvaluateWithError(trust, nil) ? (.useCredential, URLCredential(trust: trust)) : (.cancelAuthenticationChallenge, nil)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? {
        nil
    }
}

/// The proxy end to end: real TLS with certificates from a throwaway root,
/// URLSession (HTTP/2, WebSockets) and curl (HTTP/1.1) as clients, and a test
/// server as the dev server. `*.localhost` names resolve to this Mac without
/// any DNS setup. Nothing touches system trust or /etc/resolver.
@Suite(.serialized)
final class HTTPSProxyIntegrationTests {
    let directory = FileManager.default.temporaryDirectory.appending(path: "burrow-proxy-\(UUID().uuidString)")
    let ca: LocalCA
    let root: Certificate
    let state = ProxyState()
    let proxy: HTTPSProxy
    let server: TestWebServer
    let httpsPort: Int
    let httpPort: Int
    let session: URLSession

    init() async throws {
        ca = LocalCA(keys: MemoryRootKeyStore(), directory: directory)
        root = try ca.ensureRoot().certificate
        let ca = self.ca
        proxy = HTTPSProxy(state: state, certificates: { try ca.certificate(for: $0) })
        server = try await TestWebServer()
        httpsPort = try freePort()
        httpPort = try freePort()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 10
        session = URLSession(configuration: configuration, delegate: TestTrustDelegate(root: root), delegateQueue: nil)
        serve(active: true)
        try await proxy.start(httpsPort: httpsPort, httpPort: httpPort)
    }

    deinit {
        session.invalidateAndCancel()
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

    func url(_ host: String, _ path: String) -> URL {
        URL(string: "https://\(host):\(httpsPort)\(path)")!
    }

    func get(_ host: String, _ path: String) async throws -> (String, HTTPURLResponse) {
        let (data, response) = try await session.data(from: url(host, path))
        return (String(decoding: data, as: UTF8.self), response as! HTTPURLResponse)
    }

    func fields(_ body: String) -> [String: String] {
        Dictionary(body.split(separator: "\n").compactMap { line in
            line.firstIndex(of: "=").map { (String(line[..<$0]), String(line[line.index(after: $0)...])) }
        }, uniquingKeysWith: { a, _ in a })
    }

    func stop() async {
        await proxy.stop()
        await server.stop()
    }

    // MARK: Proxying

    @Test func proxiesOverHTTP2WithForwardedHeaders() async throws {
        let delegate = MetricsDelegate()
        var request = URLRequest(url: url("shop.localhost", "/hello?x=1"))
        request.setValue("yes", forHTTPHeaderField: "X-Custom")
        let (data, response) = try await session.data(for: request, delegate: delegate)
        let echoed = fields(String(decoding: data, as: UTF8.self))
        #expect((response as! HTTPURLResponse).statusCode == 200)
        #expect(echoed["uri"] == "/hello?x=1")
        #expect(echoed["host"] == "shop.localhost:\(httpsPort)")
        #expect(echoed["proto"] == "https")
        #expect(echoed["forwardedHost"] == "shop.localhost:\(httpsPort)")
        #expect(echoed["forwardedFor"] == "127.0.0.1" || echoed["forwardedFor"] == "::1")
        #expect(echoed["custom"] == "yes")
        #expect(echoed["connection"] == "close")
        // Hop-by-hop headers from the server don't reach the browser.
        #expect((response as! HTTPURLResponse).value(forHTTPHeaderField: "keep-alive") == nil)
        #expect((response as! HTTPURLResponse).value(forHTTPHeaderField: "x-upstream") == "test")
        #expect(delegate.protocols == ["h2"])
        await stop()
    }

    @Test func stripsPathsAndRewritesHost() async throws {
        let (body, response) = try await get("shop.localhost", "/api/orders?page=2")
        #expect(response.statusCode == 200)
        let echoed = fields(body)
        #expect(echoed["uri"] == "/orders?page=2")
        #expect(echoed["host"] == "localhost:\(server.port)")
        #expect(echoed["forwardedHost"] == "shop.localhost:\(httpsPort)")
        await stop()
    }

    @Test func forwardsRequestBodiesAndStatuses() async throws {
        var request = URLRequest(url: url("shop.localhost", "/upload"))
        request.httpMethod = "POST"
        request.httpBody = Data(repeating: 7, count: 200_000)
        let (data, _) = try await session.data(for: request)
        let echoed = fields(String(decoding: data, as: UTF8.self))
        #expect(echoed["method"] == "POST")
        #expect(echoed["body"] == "200000")

        let (_, missing) = try await get("shop.localhost", "/status/404")
        #expect(missing.statusCode == 404)
        let (_, created) = try await get("shop.localhost", "/status/201")
        #expect(created.statusCode == 201)
        await stop()
    }

    @Test func streamsWithoutBuffering() async throws {
        let start = ContinuousClock.now
        let (bytes, _) = try await session.bytes(from: url("shop.localhost", "/stream"))
        var firstAt: Duration?
        var lines: [String] = []
        for try await line in bytes.lines {
            if firstAt == nil { firstAt = ContinuousClock.now - start }
            lines.append(line)
        }
        #expect(lines == ["data: 1", "data: 2", "data: 3"])
        // The first event arrives long before the last one is sent (600 ms in).
        #expect(try #require(firstAt) < .milliseconds(450), "first event after \(firstAt!)")
        await stop()
    }

    @Test func passesWebSocketsThrough() async throws {
        let task = session.webSocketTask(with: URL(string: "wss://ws.localhost:\(httpsPort)/socket")!)
        task.resume()
        try await task.send(.string("hello"))
        guard case .string(let reply) = try await task.receive() else {
            Issue.record("expected text")
            return
        }
        #expect(reply == "echo:hello")
        try await task.send(.string("again"))
        if case .string(let second) = try await task.receive() { #expect(second == "echo:again") }
        task.cancel(with: .normalClosure, reason: nil)
        await stop()
    }

    // MARK: Status pages

    @Test func answersWithStatusPages() async throws {
        let (unknownPath, notFound) = try await get("partial.localhost", "/")
        #expect(notFound.statusCode == 404)
        #expect(unknownPath.contains("Nothing is served here"))
        #expect(unknownPath.contains("https://shop.localhost/"))

        let (off, offResponse) = try await get("off.localhost", "/")
        #expect(offResponse.statusCode == 503)
        #expect(off.contains("Sleepy is off"))
        #expect(offResponse.value(forHTTPHeaderField: "refresh") == "2")

        let (dead, deadResponse) = try await get("dead.localhost", "/")
        #expect(deadResponse.statusCode == 502)
        #expect(dead.contains("Nothing answered on 127.0.0.1:"))
        #expect(dead.contains("connection refused"))

        serve(active: true, availability: [.site("web"): .starting, .site("ws"): .failed("Port 80 is used by nginx")])
        let (starting, startingResponse) = try await get("shop.localhost", "/")
        #expect(startingResponse.statusCode == 503)
        #expect(starting.contains("Connecting"))
        let (failed, _) = try await get("ws.localhost", "/")
        #expect(failed.contains("Port 80 is used by nginx"))
        await stop()
    }

    // MARK: HTTP/1.1, redirects and ports

    func curl(_ arguments: [String]) throws -> String {
        let pem = directory.appending(path: "root-ca.pem").path
        let result = try ProcessRunnerSync.run("/usr/bin/curl", ["-s", "--max-time", "10", "--cacert", pem] + arguments)
        return result
    }

    @Test func servesHTTP1AndKeepsConnectionsAlive() async throws {
        // The test server closes its connection after each response, like
        // many dev servers; the browser's connection must stay open anyway.
        let output = try curl(["--http1.1", "-v",
                               url("shop.localhost", "/one").absoluteString, url("shop.localhost", "/two").absoluteString,
                               url("shop.localhost", "/stream").absoluteString])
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

/// Collects the negotiated protocol of each request.
final class MetricsDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var collected: [String] = []
    var protocols: [String] { lock.withLock { collected } }

    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        lock.withLock { collected += metrics.transactionMetrics.compactMap(\.networkProtocolName) }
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
