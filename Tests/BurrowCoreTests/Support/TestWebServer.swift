import Foundation
import NIOCore
import NIOHTTP1
import NIOPosix
import NIOWebSocket

/// A plain-HTTP dev server stand-in on 127.0.0.1, for testing the HTTPS proxy.
///
/// - `/stream`: three chunks, 300 ms apart (like server-sent events)
/// - `/status/<code>`: an empty response with that status
/// - WebSocket upgrades on any path: echoes text messages as `echo:<text>`
/// - anything else: describes the request as `key=value` lines
final class TestWebServer: @unchecked Sendable {
    let channel: Channel
    var port: Int { channel.localAddress?.port ?? 0 }

    init() async throws {
        let upgrader = NIOWebSocketServerUpgrader(
            shouldUpgrade: { channel, _ in channel.eventLoop.makeSucceededFuture(HTTPHeaders()) },
            upgradePipelineHandler: { channel, _ in
                channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.addHandler(EchoWebSocketHandler())
                }
            })
        channel = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { channel in
                channel.pipeline.configureHTTPServerPipeline(
                    withServerUpgrade: (upgraders: [upgrader], completionHandler: { context in
                        // After a WebSocket upgrade the HTTP handler must go; frames aren't HTTP.
                        let sync = context.pipeline.syncOperations
                        if let handler = try? sync.handler(type: TestHTTPHandler.self) {
                            sync.removeHandler(handler, promise: nil)
                        }
                    })
                ).flatMap {
                    channel.eventLoop.makeCompletedFuture {
                        try channel.pipeline.syncOperations.addHandler(TestHTTPHandler())
                    }
                }
            }
            .bind(host: "127.0.0.1", port: 0).get()
    }

    func stop() async {
        try? await channel.close()
    }
}

private final class TestHTTPHandler: ChannelInboundHandler, RemovableChannelHandler {
    typealias InboundIn = HTTPServerRequestPart
    typealias OutboundOut = HTTPServerResponsePart

    private var head: HTTPRequestHead?
    private var bodyBytes = 0

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        switch unwrapInboundIn(data) {
        case .head(let head):
            self.head = head
            bodyBytes = 0
        case .body(let body):
            bodyBytes += body.readableBytes
        case .end:
            guard let head else { return }
            respond(to: head, context: context)
        }
    }

    private func respond(to head: HTTPRequestHead, context: ChannelHandlerContext) {
        if head.uri == "/stream" {
            context.write(wrapOutboundOut(.head(HTTPResponseHead(
                version: head.version, status: .ok,
                headers: ["content-type": "text/event-stream", "cache-control": "no-store"]))), promise: nil)
            let loopBound = NIOLoopBound((self, context), eventLoop: context.eventLoop)
            for index in 1...3 {
                context.eventLoop.assumeIsolated().scheduleTask(in: .milliseconds(Int64(300 * (index - 1)))) {
                    let (handler, context) = loopBound.value
                    let chunk = context.channel.allocator.buffer(string: "data: \(index)\n\n")
                    context.writeAndFlush(handler.wrapOutboundOut(.body(.byteBuffer(chunk))), promise: nil)
                    if index == 3 {
                        context.writeAndFlush(handler.wrapOutboundOut(.end(nil))).assumeIsolated().whenComplete { _ in
                            context.close(promise: nil)
                        }
                    }
                }
            }
            return
        }
        if head.uri.hasPrefix("/status/"), let code = Int(head.uri.dropFirst("/status/".count)) {
            send(status: HTTPResponseStatus(statusCode: code), body: "", context: context)
            return
        }
        let lines = [
            "method=\(head.method.rawValue)",
            "uri=\(head.uri)",
            "host=\(head.headers["host"].joined(separator: ","))",
            "proto=\(head.headers["x-forwarded-proto"].joined(separator: ","))",
            "forwardedHost=\(head.headers["x-forwarded-host"].joined(separator: ","))",
            "forwardedFor=\(head.headers["x-forwarded-for"].joined(separator: ","))",
            "connection=\(head.headers["connection"].joined(separator: ","))",
            "custom=\(head.headers["x-custom"].joined(separator: ","))",
            "body=\(bodyBytes)",
        ]
        send(status: .ok, body: lines.joined(separator: "\n") + "\n", context: context)
    }

    private func send(status: HTTPResponseStatus, body: String, context: ChannelHandlerContext) {
        let buffer = context.channel.allocator.buffer(string: body)
        context.write(wrapOutboundOut(.head(HTTPResponseHead(
            version: .http1_1, status: status,
            headers: ["content-type": "text/plain", "content-length": String(buffer.readableBytes),
                      "x-upstream": "test", "keep-alive": "timeout=5"]))), promise: nil)
        context.write(wrapOutboundOut(.body(.byteBuffer(buffer))), promise: nil)
        context.writeAndFlush(wrapOutboundOut(.end(nil))).assumeIsolated().whenComplete { _ in
            context.close(promise: nil)
        }
    }
}

private final class EchoWebSocketHandler: ChannelInboundHandler {
    typealias InboundIn = WebSocketFrame
    typealias OutboundOut = WebSocketFrame

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let frame = unwrapInboundIn(data)
        switch frame.opcode {
        case .text:
            var data = frame.unmaskedData
            let text = data.readString(length: data.readableBytes) ?? ""
            let reply = context.channel.allocator.buffer(string: "echo:" + text)
            context.writeAndFlush(wrapOutboundOut(WebSocketFrame(fin: true, opcode: .text, data: reply)), promise: nil)
        case .connectionClose:
            context.writeAndFlush(wrapOutboundOut(WebSocketFrame(fin: true, opcode: .connectionClose,
                                                                 data: context.channel.allocator.buffer(capacity: 0))))
                .assumeIsolated().whenComplete { _ in context.close(promise: nil) }
        case .ping:
            context.writeAndFlush(wrapOutboundOut(WebSocketFrame(fin: true, opcode: .pong, data: frame.unmaskedData)),
                                  promise: nil)
        default:
            break
        }
    }
}
