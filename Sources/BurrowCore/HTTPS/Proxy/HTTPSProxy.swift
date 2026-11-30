import Darwin
import Dispatch
import Foundation
import NIOCore
import NIOHTTP1
import NIOHTTP2
import NIOPosix
import NIOSSL

/// The local HTTPS reverse proxy: listens on 127.0.0.1 and ::1, terminates
/// TLS with a certificate for the requested domain, speaks HTTP/2 or
/// HTTP/1.1, and forwards to each route's port. A second, optional listener
/// redirects plain HTTP to HTTPS. Never listens beyond this Mac.
public final class HTTPSProxy: @unchecked Sendable {
    /// Issues (or returns a cached) certificate for a domain; ``LocalCA`` in the app.
    public typealias CertificateProvider = @Sendable (String) throws -> IssuedCertificate

    /// The name the fallback certificate is issued for, used when a browser
    /// asks for a name Burrow doesn't serve (so the page shows a name error).
    static let fallbackDomain = "unknown.burrow.invalid"
    /// Where the listeners bind. macOS lets an ordinary app listen on ports
    /// below 1024 only on the wildcard address, never on 127.0.0.1 or ::1, so
    /// Burrow binds the wildcard and ties the socket to the loopback interface
    /// (`IP_BOUND_IF`/`IPV6_BOUND_IF` = lo0): only traffic from this Mac
    /// reaches it, on any port, without admin rights.
    static let listeners: [(host: String, ipv6: Bool)] = [("0.0.0.0", false), ("::", true)]

    public enum ProxyError: Error, Equatable, CustomStringConvertible {
        /// Another program listens on the port.
        case portInUse(port: Int, owner: String?)
        case cannotListen(port: Int, reason: String)
        case certificate(String)

        public var description: String {
            switch self {
            case .portInUse(let port, let owner?): "Port \(port) is already used by \(owner)"
            case .portInUse(let port, nil): "Port \(port) is already in use"
            case .cannotListen(let port, let reason): "Can't listen on port \(port): \(reason)"
            case .certificate(let reason): "Can't set up HTTPS certificates: \(reason)"
            }
        }
    }

    public let state: ProxyState
    private let certificates: CertificateProvider
    private let group: EventLoopGroup
    private let lock = NSLock()
    private var channels: [Channel] = []
    /// Accepted browser connections, so stopping can close them too.
    private let connections = ConnectionTracker()
    private var ports: (https: Int, http: Int?)?

    public init(state: ProxyState, certificates: @escaping CertificateProvider,
                group: EventLoopGroup = MultiThreadedEventLoopGroup.singleton) {
        self.state = state
        self.certificates = certificates
        self.group = group
    }

    public var isRunning: Bool { lock.withLock { !channels.isEmpty } }

    /// The ports in use while running.
    public var listeningPorts: (https: Int, http: Int?)? { lock.withLock { ports } }

    /// Starts listening, replacing earlier listeners. `httpPort` nil means no
    /// HTTP-to-HTTPS redirect.
    public func start(httpsPort: Int, httpPort: Int?) async throws(ProxyError) {
        await stop()
        let context: NIOSSLContext
        do {
            context = try makeTLSContext()
        } catch let error as ProxyError {
            throw error
        } catch {
            throw .certificate(String(describing: error))
        }

        var opened: [Channel] = []
        do {
            for port in [httpsPort] + (httpPort.map { [$0] } ?? []) {
                try Self.checkFree(port)
                let isHTTPS = port == httpsPort
                for listener in Self.listeners {
                    do {
                        let bootstrap = isHTTPS
                            ? httpsBootstrap(context: context, port: port)
                            : redirectBootstrap(httpsPort: httpsPort)
                        let channel = try await Self.loopbackOnly(bootstrap, ipv6: listener.ipv6)
                            .bind(host: listener.host, port: port).get()
                        opened.append(channel)
                    } catch let error as IOError
                        where listener.ipv6 && [EADDRNOTAVAIL, EAFNOSUPPORT].contains(error.errnoCode) {
                        continue // IPv6 is turned off; IPv4 is enough.
                    } catch let error as IOError where error.errnoCode == EADDRINUSE {
                        throw ProxyError.portInUse(port: port, owner: Self.owner(of: port))
                    } catch let error as IOError where error.errnoCode == EACCES {
                        throw ProxyError.cannotListen(port: port, reason: "permission denied")
                    }
                }
            }
        } catch {
            for channel in opened { try? await channel.close() }
            if let error = error as? ProxyError { throw error }
            throw .cannotListen(port: httpsPort, reason: String(describing: error))
        }
        lock.withLock {
            channels = opened
            ports = (httpsPort, httpPort)
        }
    }

    /// Stops listening and closes every open connection, so a browser's
    /// kept-alive connection doesn't go on being served.
    public func stop() async {
        let open = lock.withLock {
            defer {
                channels = []
                ports = nil
            }
            return channels
        }
        for channel in open { try? await channel.close() }
        await connections.closeAll()
    }

    // MARK: Listeners

    /// Ties a wildcard listener to lo0, and for IPv6 keeps it IPv6-only so it
    /// doesn't collide with the IPv4 one.
    static func loopbackOnly(_ bootstrap: ServerBootstrap, ipv6: Bool) -> ServerBootstrap {
        let lo0 = SocketOptionValue(if_nametoindex("lo0"))
        if ipv6 {
            return bootstrap
                .serverChannelOption(ChannelOptions.Types.SocketOption(level: IPPROTO_IPV6, name: IPV6_V6ONLY), value: 1)
                .serverChannelOption(ChannelOptions.Types.SocketOption(level: IPPROTO_IPV6, name: IPV6_BOUND_IF), value: lo0)
        }
        return bootstrap
            .serverChannelOption(ChannelOptions.Types.SocketOption(level: IPPROTO_IP, name: IP_BOUND_IF), value: lo0)
    }

    /// A second guard behind the interface binding: the peer must be this Mac
    /// (loopback, or one of its own addresses, which macOS routes over lo0).
    static func isFromThisMac(_ channel: Channel) -> Bool {
        guard let remote = channel.remoteAddress?.ipAddress else { return false }
        if remote == "::1" || remote.hasPrefix("127.") || remote.hasPrefix("::ffff:127.") { return true }
        return remote == channel.localAddress?.ipAddress
    }

    /// Closes connections that don't come from this Mac before anything else happens.
    private static func refuseRemote(_ channel: Channel) -> EventLoopFuture<Void>? {
        guard !isFromThisMac(channel) else { return nil }
        return channel.close()
    }

    private func httpsBootstrap(context: NIOSSLContext, port: Int) -> ServerBootstrap {
        let state = self.state
        let connections = self.connections
        return ServerBootstrap(group: group)
            .serverChannelOption(ChannelOptions.backlog, value: 256)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelOption(ChannelOptions.socketOption(.tcp_nodelay), value: 1)
            .childChannelInitializer { channel in
                if let refused = Self.refuseRemote(channel) { return refused }
                connections.add(channel)
                return channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.addHandler(NIOSSLServerHandler(context: context))
                }.flatMap {
                    channel.configureHTTP2SecureUpgrade(
                        h2ChannelConfigurator: { channel in
                            channel.configureHTTP2Pipeline(
                                mode: .server,
                                connectionConfiguration: .init(),
                                streamConfiguration: .init()
                            ) { stream in
                                stream.eventLoop.makeCompletedFuture {
                                    try stream.pipeline.syncOperations.addHandlers([
                                        HTTP2FramePayloadToHTTP1ServerCodec(),
                                        ProxyHandler(state: state, isHTTP2: true, localPort: port),
                                    ])
                                }
                            }.map { _ in }
                        },
                        http1ChannelConfigurator: { channel in
                            channel.eventLoop.makeCompletedFuture {
                                let sync = channel.pipeline.syncOperations
                                try sync.addHandler(HTTPResponseEncoder(), name: ProxyHandler.Names.encoder)
                                try sync.addHandler(
                                    ByteToMessageHandler(HTTPRequestDecoder(leftOverBytesStrategy: .forwardBytes)),
                                    name: ProxyHandler.Names.decoder)
                                try sync.addHandler(ProxyHandler(state: state, isHTTP2: false, localPort: port))
                            }
                        })
                }
            }
    }

    private func redirectBootstrap(httpsPort: Int) -> ServerBootstrap {
        let connections = self.connections
        return ServerBootstrap(group: group)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { channel in
                if let refused = Self.refuseRemote(channel) { return refused }
                connections.add(channel)
                return channel.pipeline.configureHTTPServerPipeline().flatMap {
                    channel.eventLoop.makeCompletedFuture {
                        try channel.pipeline.syncOperations.addHandler(RedirectHandler(httpsPort: httpsPort))
                    }
                }
            }
    }

    // MARK: TLS

    /// TLS 1.2+, ALPN for h2 and HTTP/1.1, and a certificate chosen per
    /// connection from the name the browser asks for (SNI).
    private func makeTLSContext() throws -> NIOSSLContext {
        let fallback = try sources(for: try certificates(Self.fallbackDomain))
        var configuration = TLSConfiguration.makeServerConfiguration(
            certificateChain: fallback.chain, privateKey: fallback.key)
        configuration.minimumTLSVersion = .tlsv12
        configuration.applicationProtocols = ["h2", "http/1.1"]
        let state = self.state
        let certificates = self.certificates
        configuration.sslContextCallback = { values, promise in
            let host = values.serverHostname ?? ""
            guard let domain = state.certificateDomain(forHost: host) else {
                promise.succeed(.noChanges)
                return
            }
            // Issuing may sign with the Keychain key; keep it off the event loop.
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    let issued = try sources(for: try certificates(domain))
                    var override = NIOSSLContextConfigurationOverride()
                    override.certificateChain = issued.chain
                    override.privateKey = issued.key
                    promise.succeed(override)
                } catch {
                    promise.succeed(.noChanges)
                }
            }
        }
        return try NIOSSLContext(configuration: configuration)
    }

    // MARK: Ports

    /// Fails early, naming the program, when another process listens on the
    /// port. (SO_REUSEADDR would otherwise let 127.0.0.1 coexist with
    /// another program's wildcard listener and quietly take its traffic.)
    static func checkFree(_ port: Int) throws(ProxyError) {
        let others = PortScanner.otherPrograms(PortScanner.listeners()).filter { $0.port == port }
        let relevant = others.filter { ["127.0.0.1", "::1", "0.0.0.0", "::", "*"].contains($0.address) }
        if let other = relevant.first {
            throw .portInUse(port: port, owner: other.description)
        }
    }

    static func owner(of port: Int) -> String? {
        PortScanner.otherPrograms(PortScanner.listeners()).first { $0.port == port }?.description
    }
}

/// Turns an issued certificate into what NIOSSL needs.
private func sources(for issued: IssuedCertificate) throws -> (chain: [NIOSSLCertificateSource], key: NIOSSLPrivateKeySource) {
    let chain = try NIOSSLCertificate.fromPEMBytes(Array(issued.chainPEM.utf8)).map(NIOSSLCertificateSource.certificate)
    let key = try NIOSSLPrivateKey(bytes: Array(issued.privateKeyPEM.utf8), format: .pem)
    return (chain, .privateKey(key))
}

/// Answers every plain-HTTP request with a redirect to the same URL over HTTPS.
final class RedirectHandler: ChannelInboundHandler {
    typealias InboundIn = HTTPServerRequestPart
    typealias OutboundOut = HTTPServerResponsePart

    private let httpsPort: Int
    private var pending: HTTPRequestHead?

    init(httpsPort: Int) {
        self.httpsPort = httpsPort
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        switch unwrapInboundIn(data) {
        case .head(let head):
            pending = head
        case .body:
            break
        case .end:
            guard let head = pending else { return }
            pending = nil
            let host = RouteTable.hostName(head.headers["host"].first ?? "")
            var headers = HTTPHeaders([("content-length", "0"), ("cache-control", "no-store")])
            let status: HTTPResponseStatus
            if host.isEmpty {
                status = .badRequest
            } else {
                let authority = httpsPort == 443 ? host : "\(host):\(httpsPort)"
                headers.add(name: "location", value: "https://\(authority)\(head.uri.hasPrefix("/") ? head.uri : "/")")
                // 308 keeps the method and body, unlike 301.
                status = .permanentRedirect
            }
            if !head.isKeepAlive { headers.add(name: "connection", value: "close") }
            context.write(wrapOutboundOut(.head(HTTPResponseHead(version: head.version, status: status, headers: headers))),
                          promise: nil)
            let keepAlive = head.isKeepAlive
            context.writeAndFlush(wrapOutboundOut(.end(nil))).assumeIsolated().whenComplete { _ in
                if !keepAlive { context.close(promise: nil) }
            }
        }
    }
}


/// The open connections of a server, forgotten as they close.
final class ConnectionTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var open: [ObjectIdentifier: Channel] = [:]

    var count: Int { lock.withLock { open.count } }

    func add(_ channel: Channel) {
        let id = ObjectIdentifier(channel)
        lock.withLock { open[id] = channel }
        channel.closeFuture.whenComplete { [weak self] _ in
            _ = self?.lock.withLock { self?.open.removeValue(forKey: id) }
        }
    }

    func closeAll() async {
        let channels = lock.withLock { Array(open.values) }
        for channel in channels { try? await channel.close() }
    }
}
