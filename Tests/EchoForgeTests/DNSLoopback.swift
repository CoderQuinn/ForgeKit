import ForgeBase
import Foundation
import NIO
import XCTest

@testable import EchoForge

func dnsQuery(_ name: String, type: UInt16 = 1, id: UInt16 = 0x1234) throws -> Data {
    var writer = FBPacketBufferWriter()
    writer.writeUInt16(id)
    writer.raw(Data([1, 0, 0, 1, 0, 0, 0, 0, 0, 0]))
    try writer.writeDNSName(name)
    writer.writeUInt16(type)
    writer.writeUInt16(1)
    return writer.data
}

// Keep the port bound even when the test deliberately withholds a reply.
final class DNSLoopback: Sendable {
    struct Request {
        let bytes: Data
        let sender: SocketAddress

        var noAnswers: Data {
            var reply = bytes
            reply[2] = 0x81
            reply[3] = 0x80
            return reply
        }
    }

    private final class Inbox: ChannelInboundHandler, @unchecked Sendable {
        typealias InboundIn = AddressedEnvelope<ByteBuffer>
        private let condition = NSCondition()
        private var requests: [Request] = []

        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            let envelope = unwrapInboundIn(data)
            let request = Request(bytes: Data(envelope.data.readableBytesView), sender: envelope.remoteAddress)
            condition.lock()
            requests.append(request)
            condition.signal()
            condition.unlock()
        }

        func next() -> Request? {
            let deadline = Date().addingTimeInterval(2)
            condition.lock()
            defer { condition.unlock() }
            while requests.isEmpty {
                if !condition.wait(until: deadline) { return nil }
            }
            return requests.removeFirst()
        }
    }

    let port: Int
    private let channel: Channel
    private let inbox: Inbox

    init(on loop: EventLoop) throws {
        let inbox = Inbox()
        self.inbox = inbox
        channel = try DatagramBootstrap(group: loop)
            .channelInitializer { $0.pipeline.addHandler(inbox) }
            .bind(to: SocketAddress(ipAddress: "127.0.0.1", port: 0)).wait()
        port = try XCTUnwrap(channel.localAddress?.port)
    }

    func receive(file: StaticString = #filePath, line: UInt = #line) throws -> Request {
        let packet = try XCTUnwrap(inbox.next(), "No loopback DNS request", file: file, line: line)
        guard packet.bytes.count >= 12 else { throw DNSUpstreamError.invalidPayload }
        return packet
    }

    func send(_ bytes: Data, to request: Request) throws {
        let reply = AddressedEnvelope(remoteAddress: request.sender, data: ByteBuffer(bytes: bytes))
        try channel.writeAndFlush(reply).wait()
    }

    func close() async throws {
        try await channel.close()
    }
}

class DNSLoopbackTestCase: XCTestCase {
    private(set) var loop: EventLoop!
    private(set) var peer: DNSLoopback!

    override func setUpWithError() throws {
        try super.setUpWithError()
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        // XCTest runs teardown blocks in reverse order. Keep the loop alive until all peers close.
        addTeardownBlock { try await group.shutdownGracefully() }
        loop = group.next()
        let peer = try DNSLoopback(on: loop)
        self.peer = peer
        addTeardownBlock { try await peer.close() }
    }
}
