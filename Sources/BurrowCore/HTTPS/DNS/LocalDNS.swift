import Darwin
import Foundation
import NIOCore
import NIOPosix

/// The DNS server `/etc/resolver/<domain>` files point at. Answers for the
/// served domains (A 127.0.0.1, AAAA ::1, nothing for other record types) and
/// passes every other question under those domains to the Mac's usual DNS
/// servers, so a real `www.dev.prisgruvan.se` next to a served
/// `dev.prisgruvan.se` keeps working. Listens on loopback only, unprivileged.
public final class LocalDNS: @unchecked Sendable {
    public static let defaultPort = 53053

    public enum DNSError: Error, Equatable, CustomStringConvertible {
        case portInUse(port: Int, owner: String?)
        case cannotListen(port: Int, reason: String)

        public var description: String {
            switch self {
            case .portInUse(let port, let owner?): "DNS port \(port) is already used by \(owner)"
            case .portInUse(let port, nil): "DNS port \(port) is already in use"
            case .cannotListen(let port, let reason): "Can't listen for DNS on port \(port): \(reason)"
            }
        }
    }

    private let responder: DNSResponder
    private let group: EventLoopGroup
    private let lock = NSLock()
    private var channels: [Channel] = []

    /// - Parameter upstreams: where unknown names go; the system's resolvers by default.
    public init(state: ProxyState, upstreams: @escaping @Sendable () -> [SocketAddress] = LocalDNS.systemResolvers,
                group: EventLoopGroup = MultiThreadedEventLoopGroup.singleton) {
        responder = DNSResponder(state: state, upstreams: upstreams)
        self.group = group
    }

    public var isRunning: Bool { lock.withLock { !channels.isEmpty } }

    public func start(port: Int = LocalDNS.defaultPort) async throws(DNSError) {
        await stop()
        if let owner = PortScanner.otherPrograms(PortScanner.listeners()).first(where: { $0.port == port }) {
            throw .portInUse(port: port, owner: owner.description)
        }
        let responder = self.responder
        var opened: [Channel] = []
        do {
            for address in ["127.0.0.1", "::1"] {
                do {
                    opened.append(try await DatagramBootstrap(group: group)
                        .channelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
                        .channelInitializer { channel in
                            channel.eventLoop.makeCompletedFuture {
                                try channel.pipeline.syncOperations.addHandler(DNSDatagramHandler(responder: responder))
                            }
                        }
                        .bind(host: address, port: port).get())
                    opened.append(try await ServerBootstrap(group: group)
                        .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
                        .childChannelInitializer { channel in
                            channel.eventLoop.makeCompletedFuture {
                                try channel.pipeline.syncOperations.addHandler(DNSStreamHandler(responder: responder))
                            }
                        }
                        .bind(host: address, port: port).get())
                } catch let error as IOError where error.errnoCode == EADDRNOTAVAIL && address == "::1" {
                    continue
                }
            }
        } catch {
            for channel in opened { try? await channel.close() }
            if let error = error as? IOError, error.errnoCode == EADDRINUSE {
                throw .portInUse(port: port, owner: nil)
            }
            throw .cannotListen(port: port, reason: String(describing: error))
        }
        lock.withLock { channels = opened }
    }

    public func stop() async {
        let open = lock.withLock {
            defer { channels = [] }
            return channels
        }
        for channel in open { try? await channel.close() }
    }

    /// The `nameserver` entries of /etc/resolv.conf, which macOS keeps in
    /// step with the current network's DNS servers.
    public static let systemResolvers: @Sendable () -> [SocketAddress] = {
        guard let text = try? String(contentsOfFile: "/etc/resolv.conf", encoding: .utf8) else { return [] }
        return text.split(separator: "\n").compactMap { line in
            let parts = line.split(whereSeparator: \.isWhitespace)
            guard parts.count >= 2, parts[0] == "nameserver" else { return nil }
            return try? SocketAddress(ipAddress: String(parts[1]), port: 53)
        }
    }
}

/// Decides each answer: from the route table for served names, from the
/// upstream resolvers for the rest.
final class DNSResponder: Sendable {
    private let state: ProxyState
    private let upstreams: @Sendable () -> [SocketAddress]

    init(state: ProxyState, upstreams: @escaping @Sendable () -> [SocketAddress]) {
        self.state = state
        self.upstreams = upstreams
    }

    func respond(to bytes: [UInt8], on loop: EventLoop) -> EventLoopFuture<[UInt8]?> {
        guard let query = DNSQuery.parse(bytes) else {
            return loop.makeSucceededFuture(nil) // Not a query we can answer; let the client time out.
        }
        guard query.qclass == 1 else { return loop.makeSucceededFuture(query.error(.notImplemented)) }
        if state.certificateDomain(forHost: query.name) != nil {
            switch query.type {
            case DNSQuery.RecordType.a: return loop.makeSucceededFuture(query.answer([DNSQuery.loopbackV4]))
            case DNSQuery.RecordType.aaaa: return loop.makeSucceededFuture(query.answer([DNSQuery.loopbackV6]))
            default: return loop.makeSucceededFuture(query.answer([]))
            }
        }
        guard let upstream = upstreams().first else {
            return loop.makeSucceededFuture(query.error(.serverFailure))
        }
        return Self.forward(bytes, to: upstream, on: loop)
            .map { Optional($0) }
            .recover { _ in query.error(.serverFailure) }
    }

    /// Sends the query to `upstream` over UDP and returns its answer, or fails after two seconds.
    static func forward(_ bytes: [UInt8], to upstream: SocketAddress, on loop: EventLoop) -> EventLoopFuture<[UInt8]> {
        let promise = loop.makePromise(of: [UInt8].self)
        let wildcard = upstream.protocol == .inet6 ? "::" : "0.0.0.0"
        DatagramBootstrap(group: loop)
            .channelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.addHandler(DNSForwardHandler(promise: promise))
                }
            }
            .bind(host: wildcard, port: 0)
            .whenComplete { result in
                switch result {
                case .failure(let error):
                    promise.fail(error)
                case .success(let channel):
                    let timeout = loop.scheduleTask(in: .seconds(2)) { promise.fail(ChannelError.connectTimeout(.seconds(2))) }
                    promise.futureResult.whenComplete { _ in
                        timeout.cancel()
                        channel.close(promise: nil)
                    }
                    let envelope = AddressedEnvelope(remoteAddress: upstream, data: channel.allocator.buffer(bytes: bytes))
                    channel.writeAndFlush(envelope).whenFailure { promise.fail($0) }
                }
            }
        return promise.futureResult
    }
}

private final class DNSDatagramHandler: ChannelInboundHandler {
    typealias InboundIn = AddressedEnvelope<ByteBuffer>
    typealias OutboundOut = AddressedEnvelope<ByteBuffer>

    private let responder: DNSResponder

    init(responder: DNSResponder) {
        self.responder = responder
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let envelope = unwrapInboundIn(data)
        let bytes = Array(envelope.data.readableBytesView)
        let loopBound = NIOLoopBound((self, context), eventLoop: context.eventLoop)
        responder.respond(to: bytes, on: context.eventLoop).whenSuccess { reply in
            guard let reply else { return }
            let (handler, context) = loopBound.value
            let buffer = context.channel.allocator.buffer(bytes: reply)
            context.writeAndFlush(handler.wrapOutboundOut(AddressedEnvelope(remoteAddress: envelope.remoteAddress,
                                                                            data: buffer)), promise: nil)
        }
    }
}

/// DNS over TCP: each message has a two-byte length in front.
private final class DNSStreamHandler: ChannelInboundHandler {
    typealias InboundIn = ByteBuffer
    typealias OutboundOut = ByteBuffer

    private let responder: DNSResponder
    private var buffer = ByteBuffer()

    init(responder: DNSResponder) {
        self.responder = responder
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        var incoming = unwrapInboundIn(data)
        buffer.writeBuffer(&incoming)
        while let length = buffer.getInteger(at: buffer.readerIndex, as: UInt16.self),
              buffer.readableBytes >= 2 + Int(length) {
            buffer.moveReaderIndex(forwardBy: 2)
            let message = buffer.readBytes(length: Int(length)) ?? []
            let loopBound = NIOLoopBound(context, eventLoop: context.eventLoop)
            responder.respond(to: message, on: context.eventLoop).whenSuccess { reply in
                guard let reply else { return }
                let context = loopBound.value
                var out = context.channel.allocator.buffer(capacity: reply.count + 2)
                out.writeInteger(UInt16(reply.count))
                out.writeBytes(reply)
                context.writeAndFlush(NIOAny(out), promise: nil)
            }
        }
        buffer.discardReadBytes()
    }
}

private final class DNSForwardHandler: ChannelInboundHandler {
    typealias InboundIn = AddressedEnvelope<ByteBuffer>

    private let promise: EventLoopPromise<[UInt8]>

    init(promise: EventLoopPromise<[UInt8]>) {
        self.promise = promise
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        promise.succeed(Array(unwrapInboundIn(data).data.readableBytesView))
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        promise.fail(error)
    }
}
