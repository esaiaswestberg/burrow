import NIOCore
import NIOHTTP1
import NIOPosix

/// Handles requests on one HTTP/1.1 connection or one HTTP/2 stream (which
/// the HTTP/2 codec presents as HTTP/1 parts): finds the route, connects to
/// its port, and streams the request and response through, rewriting the
/// headers a reverse proxy should. Answers with a status page when the site
/// can't be reached. On HTTP/1.1, a `101 Switching Protocols` answer (a
/// WebSocket) turns both connections into a plain byte pipe.
///
/// Everything runs on the connection's event loop; the upstream connection is
/// opened on the same loop, so the two handlers can call each other directly.
final class ProxyHandler: ChannelInboundHandler, RemovableChannelHandler {
    typealias InboundIn = HTTPServerRequestPart
    typealias OutboundOut = HTTPServerResponsePart

    /// Handler names in an HTTP/1.1 connection's pipeline, so an upgrade can
    /// remove the HTTP codecs.
    enum Names {
        static let encoder = "burrow.http-encoder"
        static let decoder = "burrow.http-decoder"
    }

    static let hopByHop: Set<String> = [
        "connection", "keep-alive", "proxy-connection", "proxy-authenticate", "proxy-authorization",
        "te", "trailer", "transfer-encoding", "upgrade",
    ]

    private enum Phase {
        case idle
        /// Waiting for the upstream connection; request parts queue up.
        case connecting(pending: [HTTPServerRequestPart])
        case forwarding(upstream: Channel)
        /// Answered locally (or the upstream is done); the rest of the request is dropped.
        case discarding
        /// The server answered 101; the switch happens once its decoder reports the response's end.
        case upgrading(upstream: Channel)
        case upgraded
    }

    private let state: ProxyState
    private let isHTTP2: Bool
    private let localPort: Int
    private var phase = Phase.idle
    private var context: ChannelHandlerContext?
    private var keepAlive = true
    private var requestEnded = false
    private var responseStarted = false
    private var wantsUpgrade = false
    private var route: RouteTable.Route?
    /// How the current response's body ends, to tell a server that closes
    /// after a complete response from one cut off midway.
    private var expectedLength: Int?
    private var chunked = false
    private var forwardedBytes = 0

    init(state: ProxyState, isHTTP2: Bool, localPort: Int) {
        self.state = state
        self.isHTTP2 = isHTTP2
        self.localPort = localPort
    }

    func handlerAdded(context: ChannelHandlerContext) { self.context = context }
    func handlerRemoved(context: ChannelHandlerContext) { self.context = nil }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let part = unwrapInboundIn(data)
        switch part {
        case .head(let head):
            guard case .idle = phase else { return } // A pipelined request; browsers don't send them.
            start(head, context: context)
        case .body, .end:
            if case .end = part { requestEnded = true }
            switch phase {
            case .connecting(var pending):
                pending.append(part)
                phase = .connecting(pending: pending)
            case .forwarding(let upstream):
                send(part, to: upstream)
            case .discarding:
                if case .end = part { finishExchange(context: context) }
            case .idle, .upgrading, .upgraded:
                break
            }
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
        switch phase {
        case .forwarding(let upstream), .upgrading(let upstream): upstream.close(promise: nil)
        default: break
        }
        phase = .discarding
        context.fireChannelInactive()
    }

    func channelWritabilityChanged(context: ChannelHandlerContext) {
        // Backpressure: stop reading from the server while the browser can't keep up.
        if case .forwarding(let upstream) = phase {
            upstream.setOption(ChannelOptions.autoRead, value: context.channel.isWritable).whenFailure { _ in }
        }
        context.fireChannelWritabilityChanged()
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        if error is HTTPParserError, !responseStarted, case .idle = phase {
            respond(.badRequest("Burrow couldn't read the request."), context: context)
            keepAlive = false
            return
        }
        if case .forwarding(let upstream) = phase { upstream.close(promise: nil) }
        context.close(promise: nil)
    }

    // MARK: Requests

    private func start(_ head: HTTPRequestHead, context: ChannelHandlerContext) {
        requestEnded = false
        responseStarted = false
        keepAlive = head.isKeepAlive
        let host = head.headers["host"].first ?? ""
        let routes = state.routes

        guard let match = routes.match(host: host, target: head.uri) else {
            let path = RouteTable.split(head.uri).path
            respond(.noRoute(host: RouteTable.hostName(host), path: path, known: routes.domains), context: context)
            return
        }
        route = match.route
        guard match.route.isActive else {
            respond(.projectOff(match.route), context: context)
            return
        }
        switch state.availability(of: match.route) {
        case .starting:
            respond(.starting(match.route), context: context)
            return
        case .failed(let reason):
            respond(.failed(match.route, reason: reason), context: context)
            return
        case .ready:
            break
        }

        wantsUpgrade = !isHTTP2 && head.headers["upgrade"].first != nil
            && head.headers[canonicalForm: "connection"].contains { $0.lowercased() == "upgrade" }
        let upstreamHead = Self.upstreamHead(head, match: match, originalHost: host,
                                             clientAddress: context.channel.remoteAddress?.ipAddress ?? context.channel.parent?.remoteAddress?.ipAddress,
                                             localPort: localPort, upgrade: wantsUpgrade)
        phase = .connecting(pending: [.head(upstreamHead)])
        connect(to: match.route, context: context)
    }

    private func connect(to route: RouteTable.Route, context: ChannelHandlerContext) {
        let loopBound = NIOLoopBound(self, eventLoop: context.eventLoop)
        ClientBootstrap(group: context.eventLoop)
            .channelOption(ChannelOptions.socketOption(.tcp_nodelay), value: 1)
            .connectTimeout(.seconds(5))
            .channelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.addHandler(HTTPRequestEncoder(), name: Names.encoder)
                    try channel.pipeline.syncOperations.addHandler(
                        ByteToMessageHandler(HTTPResponseDecoder(leftOverBytesStrategy: .forwardBytes)),
                        name: Names.decoder)
                    try channel.pipeline.syncOperations.addHandler(UpstreamHandler(downstream: loopBound.value))
                }
            }
            .connect(host: route.upstream.host, port: route.upstream.port)
            .assumeIsolated()
            .whenComplete { [self] result in
                switch result {
                case .success(let upstream):
                    guard case .connecting(let pending) = phase else {
                        upstream.close(promise: nil) // The browser went away meanwhile.
                        return
                    }
                    phase = .forwarding(upstream: upstream)
                    for part in pending { send(part, to: upstream) }
                case .failure(let error):
                    guard case .connecting = phase, let context = self.context else { return }
                    respond(.unreachable(route, reason: Self.describe(error)), context: context)
                }
            }
    }

    private func send(_ part: HTTPServerRequestPart, to upstream: Channel) {
        let outbound: HTTPClientRequestPart
        switch part {
        case .head(let head): outbound = .head(head)
        case .body(let body): outbound = .body(.byteBuffer(body))
        case .end(let trailers): outbound = .end(trailers)
        }
        let flush: Bool
        if case .body = part { flush = true } else { flush = part.isEnd }
        if flush {
            upstream.writeAndFlush(outbound, promise: nil)
        } else {
            upstream.write(outbound, promise: nil)
            if case .head = part, wantsUpgrade { upstream.flush() }
        }
    }

    /// The request as the server should see it: hop-by-hop headers removed,
    /// Host set per the route, `X-Forwarded-*` added, and one request per
    /// connection (unless it's an upgrade).
    static func upstreamHead(_ head: HTTPRequestHead, match: RouteTable.Match, originalHost: String,
                             clientAddress: String?, localPort: Int, upgrade: Bool) -> HTTPRequestHead {
        var headers = HTTPHeaders()
        let connectionTokens = Set(head.headers[canonicalForm: "connection"].map { $0.lowercased() })
        for (name, value) in head.headers {
            let lower = name.lowercased()
            if hopByHop.contains(lower) || lower == "host" || connectionTokens.contains(lower) { continue }
            if lower.hasPrefix("x-forwarded-") { continue }
            headers.add(name: name, value: value)
        }
        let host = originalHost.isEmpty ? match.route.domain : originalHost
        headers.add(name: "Host", value: match.hostHeader(original: host))
        if let previous = head.headers["x-forwarded-for"].first, let clientAddress {
            headers.add(name: "X-Forwarded-For", value: previous + ", " + clientAddress)
        } else if let clientAddress {
            headers.add(name: "X-Forwarded-For", value: clientAddress)
        }
        headers.add(name: "X-Forwarded-Proto", value: "https")
        headers.add(name: "X-Forwarded-Host", value: host)
        headers.add(name: "X-Forwarded-Port", value: String(localPort))
        if upgrade {
            headers.add(name: "Connection", value: "Upgrade")
            for value in head.headers["upgrade"] { headers.add(name: "Upgrade", value: value) }
        } else {
            headers.add(name: "Connection", value: "close")
        }
        return HTTPRequestHead(version: .http1_1, method: head.method, uri: match.target, headers: headers)
    }

    // MARK: Responses from upstream

    /// Whether `channel` is the server connection of the current exchange.
    /// Events from an earlier request's connection (it may close late) are ignored.
    private func isCurrent(_ channel: Channel) -> Bool {
        switch phase {
        case .forwarding(let upstream), .upgrading(let upstream): upstream === channel
        default: false
        }
    }

    func upstreamRead(_ part: HTTPClientResponsePart, upstream: Channel) {
        guard let context, isCurrent(upstream) else { return }
        if case .upgrading = phase {
            // The 101 response is complete: from here on the connections carry bytes.
            if case .end = part { switchToBytes(upstream: upstream, context: context) }
            return
        }
        switch part {
        case .head(let head):
            if head.status == .switchingProtocols, wantsUpgrade {
                phase = .upgrading(upstream: upstream)
                context.writeAndFlush(wrapOutboundOut(.head(head)), promise: nil)
                return
            }
            responseStarted = true
            expectedLength = head.headers["content-length"].first.flatMap { Int($0) }
            chunked = head.headers[canonicalForm: "transfer-encoding"].contains { $0.lowercased() == "chunked" }
            forwardedBytes = 0
            context.write(wrapOutboundOut(.head(responseHead(head))), promise: nil)
        case .body(let body):
            forwardedBytes += body.readableBytes
            context.writeAndFlush(wrapOutboundOut(.body(.byteBuffer(body))), promise: nil)
        case .end(let trailers):
            endResponse(trailers: trailers, upstream: upstream, context: context)
        }
    }

    private func endResponse(trailers: HTTPHeaders?, upstream: Channel, context: ChannelHandlerContext) {
        context.writeAndFlush(wrapOutboundOut(.end(trailers)), promise: nil)
        upstream.close(promise: nil)
        phase = .discarding
        if requestEnded { finishExchange(context: context) }
    }

    func upstreamReadComplete() {
        context?.flush()
    }

    func upstreamClosed(_ upstream: Channel) {
        guard let context, isCurrent(upstream) else { return }
        if responseStarted {
            // Servers often close right after a response, sometimes before the
            // decoder reports its end. Complete if the body is: all of its
            // Content-Length, or (without length or chunks) up to the close.
            let complete = expectedLength.map { forwardedBytes >= $0 } ?? !chunked
            if complete {
                endResponse(trailers: nil, upstream: upstream, context: context)
            } else {
                // Cut off midway: the browser must not take it as complete.
                phase = .discarding
                context.close(promise: nil)
            }
            return
        }
        phase = .discarding
        if let route {
            respond(.unreachable(route, reason: "the connection closed without an answer"), context: context)
        }
    }

    private func responseHead(_ head: HTTPResponseHead) -> HTTPResponseHead {
        var headers = HTTPHeaders()
        let connectionTokens = Set(head.headers[canonicalForm: "connection"].map { $0.lowercased() })
        for (name, value) in head.headers {
            let lower = name.lowercased()
            if Self.hopByHop.contains(lower) || connectionTokens.contains(lower) { continue }
            headers.add(name: name, value: value)
        }
        if !isHTTP2, !keepAlive { headers.add(name: "Connection", value: "close") }
        return HTTPResponseHead(version: .http1_1, status: head.status, headers: headers)
    }

    /// The server switched protocols (the 101 has gone to the browser): take
    /// the HTTP codecs off both connections and let bytes flow directly.
    /// Runs once the server's decoder has reported the 101's end, so the only
    /// thing left in it is raw bytes, which it hands on to the glue as it's removed.
    private func switchToBytes(upstream: Channel, context: ChannelHandlerContext) {
        phase = .upgraded

        let clientGlue = GlueHandler()
        let upstreamGlue = GlueHandler()
        GlueHandler.pair(clientGlue, upstreamGlue)
        do {
            let client = context.pipeline.syncOperations
            let server = upstream.pipeline.syncOperations
            try client.addHandler(clientGlue)
            try server.addHandler(upstreamGlue)
            // Decoders last: they pass bytes they already read on to the glue.
            server.removeHandler(name: Names.encoder, promise: nil)
            if let handler = try? server.handler(type: UpstreamHandler.self) {
                server.removeHandler(handler, promise: nil)
            }
            server.removeHandler(name: Names.decoder, promise: nil)
            client.removeHandler(name: Names.encoder, promise: nil)
            client.removeHandler(self, promise: nil)
            client.removeHandler(name: Names.decoder, promise: nil)
        } catch {
            upstream.close(promise: nil)
            context.close(promise: nil)
        }
    }

    // MARK: Local answers

    private func respond(_ page: StatusPage, context: ChannelHandlerContext) {
        phase = .discarding
        responseStarted = true
        let body = context.channel.allocator.buffer(string: page.html)
        var headers = page.headers
        headers.add(name: "content-length", value: String(body.readableBytes))
        if !isHTTP2, !keepAlive { headers.add(name: "Connection", value: "close") }
        context.write(wrapOutboundOut(.head(HTTPResponseHead(version: .http1_1, status: page.status, headers: headers))),
                      promise: nil)
        context.write(wrapOutboundOut(.body(.byteBuffer(body))), promise: nil)
        context.writeAndFlush(wrapOutboundOut(.end(nil)), promise: nil)
        if requestEnded { finishExchange(context: context) }
    }

    /// The request and its response are both complete.
    private func finishExchange(context: ChannelHandlerContext) {
        phase = .idle
        route = nil
        if !isHTTP2, !keepAlive { context.close(promise: nil) }
    }

    static func describe(_ error: Error) -> String {
        if let error = error as? NIOConnectionError, let first = error.connectionErrors.first {
            return describe(first.error)
        }
        if let error = error as? IOError {
            switch error.errnoCode {
            case ECONNREFUSED: return "connection refused"
            case ETIMEDOUT: return "timed out"
            default: return error.description
            }
        }
        if error is ChannelError { return "timed out" }
        return String(describing: error)
    }
}

extension HTTPServerRequestPart {
    var isEnd: Bool {
        if case .end = self { true } else { false }
    }
}

/// Passes the server's response to the ``ProxyHandler`` it belongs to.
final class UpstreamHandler: ChannelInboundHandler, RemovableChannelHandler {
    typealias InboundIn = HTTPClientResponsePart

    private let downstream: ProxyHandler

    init(downstream: ProxyHandler) {
        self.downstream = downstream
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        downstream.upstreamRead(unwrapInboundIn(data), upstream: context.channel)
    }

    func channelReadComplete(context: ChannelHandlerContext) {
        downstream.upstreamReadComplete()
    }

    func channelInactive(context: ChannelHandlerContext) {
        downstream.upstreamClosed(context.channel)
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        context.close(promise: nil)
    }
}

/// One end of a byte pipe between two channels, used after a WebSocket
/// upgrade. Closing either side closes the other; a side that can't keep up
/// pauses reading on the other.
final class GlueHandler: ChannelDuplexHandler, RemovableChannelHandler {
    typealias InboundIn = NIOAny
    typealias OutboundIn = NIOAny
    typealias OutboundOut = NIOAny

    private var partner: GlueHandler?
    private var context: ChannelHandlerContext?
    private var pendingRead = false

    static func pair(_ a: GlueHandler, _ b: GlueHandler) {
        a.partner = b
        b.partner = a
    }

    func handlerAdded(context: ChannelHandlerContext) { self.context = context }

    func handlerRemoved(context: ChannelHandlerContext) {
        self.context = nil
        partner = nil
    }

    private func partnerWrite(_ data: NIOAny) { context?.write(data, promise: nil) }
    private func partnerFlush() { context?.flush() }
    private func partnerWriteEOF() { context?.close(mode: .output, promise: nil) }
    private func partnerCloseFull() { context?.close(promise: nil) }
    private var partnerWritable: Bool { context?.channel.isWritable ?? false }

    private func partnerBecameWritable() {
        if pendingRead {
            pendingRead = false
            context?.read()
        }
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        partner?.partnerWrite(data)
    }

    func channelReadComplete(context: ChannelHandlerContext) {
        partner?.partnerFlush()
    }

    func channelInactive(context: ChannelHandlerContext) {
        partner?.partnerCloseFull()
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if let event = event as? ChannelEvent, case .inputClosed = event {
            partner?.partnerWriteEOF()
        }
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        partner?.partnerCloseFull()
        context.close(promise: nil)
    }

    func channelWritabilityChanged(context: ChannelHandlerContext) {
        if context.channel.isWritable { partner?.partnerBecameWritable() }
    }

    func read(context: ChannelHandlerContext) {
        if partner?.partnerWritable ?? false {
            context.read()
        } else {
            pendingRead = true
        }
    }
}
