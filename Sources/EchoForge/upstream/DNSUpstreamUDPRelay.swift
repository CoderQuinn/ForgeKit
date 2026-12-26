//  EchoForge
//
//  Created by MagicianQuinn on 2026/1/3.
//
//  SwiftNIO UDP relay to an upstream DNS server (classic UDP/53).
//  Key feature:
//  - Rewrites transaction ID (txid) to avoid collisions across clients/flows.
//  - Restores original txid in returned response.
//

import ForgeBase
import Foundation
import NIO
import NIOCore

public struct Upstream: Sendable {
    public let host: String
    public let port: UInt16

    public init(host: String, port: UInt16 = 53) {
        self.host = host
        self.port = port
    }
}

private struct PendingQuery: Sendable {
    let originalID: UInt16
    let promise: EventLoopPromise<Data>
    let timeoutTask: Scheduled<Void>
}

/// UDP/53 DNS upstream relay with TXID rewrite.
public final class DNSUpstreamUDPRelay: DNSUpstream, @unchecked Sendable {
    typealias ChannelInitializer = @Sendable (Channel) -> EventLoopFuture<Void>
    typealias Bind = @Sendable (@escaping ChannelInitializer) -> EventLoopFuture<Channel>

    // One start future identifies a single bind, including across synchronous callback reentry.
    private enum State: Sendable {
        case idle
        case binding(EventLoopPromise<Void>, Scheduled<Void>)
        case ready(Channel, SocketAddress, EventLoopFuture<Void>)
    }

    private let eventLoop: EventLoop
    private let upstream: Upstream
    private let bind: Bind
    private var state: State = .idle

    private var nextID: UInt16 = 1
    private var pendingMap: [UInt16: PendingQuery] = [:]
    private let maxPending: Int = 4096

    public convenience init(eventLoop: EventLoop, upstream: Upstream) {
        self.init(eventLoop: eventLoop, upstream: upstream) { initialize in
            DatagramBootstrap(group: eventLoop)
                .channelInitializer(initialize)
                .bind(host: "0.0.0.0", port: 0)
        }
    }

    init(eventLoop: EventLoop, upstream: Upstream, bind: @escaping Bind) {
        self.eventLoop = eventLoop
        self.upstream = upstream
        self.bind = bind
    }

    deinit {
        // The last reference may be dropped off-loop. Only transfer the detached resources.
        if case .idle = state { return }
        let previous = state
        let queries = pendingMap
        if eventLoop.inEventLoop {
            Self.close(previous, queries: queries)
        } else {
            eventLoop.execute { Self.close(previous, queries: queries) }
        }
    }

    public func start() -> EventLoopFuture<Void> {
        eventLoop.assertInEventLoop()

        switch state {
        case .ready(_, _, let started):
            return started
        case .binding(let pending, _):
            return pending.futureResult
        case .idle:
            break
        }
        let remoteAddress: SocketAddress
        do {
            remoteAddress = try SocketAddress.makeAddressResolvingHost(
                upstream.host,
                port: Int(upstream.port)
            )
        } catch {
            EFLog.error("upstream relay resolve failed host=\(upstream.host) port=\(upstream.port)")
            return eventLoop.makeFailedFuture(error)
        }

        let start = eventLoop.makePromise(of: Void.self)
        let timeout = eventLoop.scheduleTask(in: .seconds(3)) { [weak self] in
            guard let self, case .binding(let active, _) = self.state,
                active.futureResult === start.futureResult
            else { return }
            self.state = .idle
            start.fail(DNSUpstreamError.timeout)
        }
        state = .binding(start, timeout)
        bind(makeChannelInitializer()).whenComplete { [weak self] result in
            guard let self, case .binding(let active, let timeout) = self.state,
                active.futureResult === start.futureResult
            else {
                if case .success(let stale) = result { stale.close(promise: nil) }
                return
            }
            timeout.cancel()
            switch result {
            case .success(let channel):
                self.state = .ready(channel, remoteAddress, start.futureResult)
                EFLog.info("upstream relay started -> \(self.upstream.host):\(self.upstream.port)")
                start.succeed(())
            case .failure(let error):
                self.state = .idle
                start.fail(error)
            }
        }
        return start.futureResult
    }

    func makeChannelInitializer() -> ChannelInitializer {
        // Neither the bootstrap nor the installed handler should keep the relay alive.
        let receive: UDPRelayInbound.Receive = { [weak self] channel, envelope in
            self?.onRead(envelope, from: channel)
        }
        return { channel in
            channel.eventLoop.makeCompletedFuture {
                try channel.pipeline.syncOperations.addHandler(UDPRelayInbound(receive))
            }
        }
    }

    public func stop() {
        eventLoop.assertInEventLoop()

        // Completing a promise can synchronously start a new bind or query.
        let previous = state
        let queries = pendingMap
        state = .idle
        pendingMap = [:]
        Self.close(previous, queries: queries)
    }

    private static func close(_ previous: State, queries: [UInt16: PendingQuery]) {
        switch previous {
        case .idle:
            break
        case .binding(let start, let timeout):
            timeout.cancel()
            start.fail(DNSUpstreamError.stopped)
        case .ready(let channel, _, _):
            channel.close(promise: nil)
        }
        for pending in queries.values {
            pending.timeoutTask.cancel()
            pending.promise.fail(DNSUpstreamError.stopped)
        }
    }

    public func query(_ originalPayload: Data, timeout: TimeAmount = .seconds(3))
        -> EventLoopFuture<Data>
    {
        eventLoop.assertInEventLoop()

        // A Data slice can start at any index. Read and rewrite relative to its readable bytes.
        guard originalPayload.count >= 12,
            let originalID = FBDataPacketBuffer(originalPayload).loadUInt16(at: 0)
        else {
            EFLog.warn("upstream relay query: invalid payload size=\(originalPayload.count)")
            return eventLoop.makeFailedFuture(DNSUpstreamError.invalidPayload)
        }

        let started = start()
        return started.flatMap { [weak self, weak started, eventLoop = self.eventLoop] in
            guard let self, case .ready(let ch, let remoteAddress, let active) = self.state,
                active === started
            else {
                return eventLoop.makeFailedFuture(DNSUpstreamError.stopped)
            }
            if self.pendingMap.count >= self.maxPending {
                EFLog.warn("upstream relay query: pending full count=\(self.pendingMap.count)")
                return self.eventLoop.makeFailedFuture(DNSUpstreamError.notReady)
            }

            let promise = self.eventLoop.makePromise(of: Data.self)
            let rewrittenID = self.allocateID()

            let task = self.eventLoop.scheduleTask(in: timeout) { [weak self] in
                guard let self else { return }
                self.eventLoop.assertInEventLoop()

                if let pending = self.pendingMap.removeValue(forKey: rewrittenID) {
                    EFLog.warn("upstream relay timeout id=\(rewrittenID)")
                    pending.promise.fail(DNSUpstreamError.timeout)
                }
            }
            self.pendingMap[rewrittenID] = PendingQuery(
                originalID: originalID,
                promise: promise,
                timeoutTask: task
            )

            var buf = ch.allocator.buffer(capacity: originalPayload.count)
            buf.writeInteger(rewrittenID)
            buf.writeBytes(originalPayload.dropFirst(2))

            ch.writeAndFlush(
                AddressedEnvelope(remoteAddress: remoteAddress, data: buf),
                promise: nil
            )
            return promise.futureResult
        }
    }

    private func allocateID() -> UInt16 {
        eventLoop.assertInEventLoop()

        // Ensure no collision with currently pending rewritten IDs
        for _ in 0..<UInt16.max {
            let id = nextID
            nextID &+= 1
            if nextID == 0 { nextID = 1 }
            if pendingMap[id] == nil {
                return id
            }
        }
        // Extremely unlikely: pending table full
        return UInt16.random(in: 1...UInt16.max)
    }

    private func onRead(_ envelope: AddressedEnvelope<ByteBuffer>, from source: Channel) {
        eventLoop.assertInEventLoop()

        guard case .ready(let channel, let expectedRemote, _) = state, source === channel else { return }

        // Security: Validate that the datagram is from the configured upstream server
        // to prevent DNS spoofing attacks from unauthorized sources
        guard envelope.remoteAddress == expectedRemote else {
            EFLog.warn("upstream relay dropped packet from unexpected remote")
            return
        }

        var buf = envelope.data
        guard let rewrittenID = buf.getInteger(at: buf.readerIndex, as: UInt16.self) else {
            EFLog.debug("upstream relay dropped empty response")
            return
        }
        guard let pending = pendingMap.removeValue(forKey: rewrittenID) else {
            EFLog.debug("upstream relay response unmatched id=\(rewrittenID)")
            return
        }

        // restore original txid
        buf.setInteger(pending.originalID, at: buf.readerIndex)
        pending.timeoutTask.cancel()

        pending.promise.succeed(Data(buf.readableBytesView))
    }
}

private final class UDPRelayInbound: ChannelInboundHandler {
    typealias InboundIn = AddressedEnvelope<ByteBuffer>
    typealias Receive = @Sendable (Channel, InboundIn) -> Void

    private let onRead: Receive
    init(_ onRead: @escaping Receive) {
        self.onRead = onRead
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        onRead(context.channel, unwrapInboundIn(data))
    }
}
