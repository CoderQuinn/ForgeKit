import NIO
import XCTest

@testable import EchoForge

final class DNSUpstreamUDPRelayLifecycleTests: XCTestCase {
    // Each bind stays pending until the test supplies its channel or error.
    private struct Fixture {
        let loop = EmbeddedEventLoop()
        var relay: DNSUpstreamUDPRelay!
        private let pending: NIOLoopBoundBox<[EventLoopPromise<Channel>]>

        init() {
            let pending = NIOLoopBoundBox<[EventLoopPromise<Channel>]>([], eventLoop: loop)
            self.pending = pending
            relay = DNSUpstreamUDPRelay(eventLoop: loop, upstream: Upstream(host: "127.0.0.1")) { initialize in
                let bind = pending.eventLoop.makePromise(of: Channel.self)
                pending.value.append(bind)
                return bind.futureResult.flatMap { channel in
                    initialize(channel).map { channel }
                }
            }
        }

        var binds: [EventLoopPromise<Channel>] { pending.value }

        func finish() {
            relay?.stop()
            for bind in binds { bind.fail(DNSUpstreamError.stopped) }
            loop.run()
        }
    }

    // EmbeddedEventLoop runs completed callbacks inline. Never block waiting for a missing completion.
    private func completed<T: Sendable>(
        _ future: EventLoopFuture<T>, file: StaticString = #filePath, line: UInt = #line
    ) throws -> T {
        let result = NIOLoopBoundBox<Result<T, Error>?>(nil, eventLoop: future.eventLoop)
        future.whenComplete { result.value = $0 }
        return try XCTUnwrap(result.value, "Future still pending", file: file, line: line).get()
    }

    func testStopDuringBindFailsAllWaitersBeforeLateSuccess() throws {
        let fixture = Fixture()
        let stale = EmbeddedChannel(loop: fixture.loop)
        defer {
            fixture.finish()
            XCTAssertTrue(try stale.finish(acceptAlreadyClosed: true).isClean)
        }
        let first = fixture.relay.start()
        let joined = fixture.relay.start()
        let query = fixture.relay.query(try dnsQuery("waiting.test"))
        XCTAssertEqual(fixture.binds.count, 1)
        fixture.relay.stop()
        for start in [first, joined] {
            XCTAssertThrowsError(try completed(start)) {
                XCTAssertEqual($0 as? DNSUpstreamError, .stopped)
            }
        }
        XCTAssertThrowsError(try completed(query)) {
            XCTAssertEqual($0 as? DNSUpstreamError, .stopped)
        }

        try XCTUnwrap(fixture.binds.first).succeed(stale)
        fixture.loop.run()
        try completed(stale.closeFuture)
        let retry = fixture.relay.start()
        XCTAssertEqual(fixture.binds.count, 2)
        try XCTUnwrap(fixture.binds.last).fail(DNSUpstreamError.notReady)
        XCTAssertThrowsError(try completed(retry)) {
            XCTAssertEqual($0 as? DNSUpstreamError, .notReady)
        }
    }

    func testLateBindCannotReplaceRestartedChannel() throws {
        let fixture = Fixture()
        let stale = EmbeddedChannel(loop: fixture.loop)
        let live = EmbeddedChannel(loop: fixture.loop)
        defer {
            fixture.finish()
            XCTAssertTrue(try stale.finish(acceptAlreadyClosed: true).isClean)
            XCTAssertTrue(try live.finish(acceptAlreadyClosed: true).isClean)
        }
        let old = fixture.relay.start()
        fixture.relay.stop()
        let restarted = fixture.relay.start()
        let joined = fixture.relay.start()
        XCTAssertEqual(fixture.binds.count, 2)
        try XCTUnwrap(fixture.binds.last).succeed(live)
        try completed(restarted)
        try completed(joined)
        try XCTUnwrap(fixture.binds.first).succeed(stale)
        fixture.loop.run()
        try completed(stale.closeFuture)
        XCTAssertThrowsError(try completed(old)) {
            XCTAssertEqual($0 as? DNSUpstreamError, .stopped)
        }

        let bytes = try dnsQuery("restarted.test", type: 16, id: 0xabcd)
        let reply = fixture.relay.query(bytes)
        let packet = try XCTUnwrap(live.readOutbound(as: AddressedEnvelope<ByteBuffer>.self))
        XCTAssertEqual(packet.remoteAddress, try SocketAddress(ipAddress: "127.0.0.1", port: 53))
        var response = ByteBuffer(bytes: [0xff])
        response.writeBytes(packet.data.readableBytesView)
        response.moveReaderIndex(forwardBy: 1)
        try live.writeInbound(AddressedEnvelope(remoteAddress: packet.remoteAddress, data: response))
        XCTAssertEqual(try completed(reply), bytes)
        XCTAssertEqual(fixture.binds.count, 2)
    }

    func testBindCallbacksCanRetryAndRestartWithoutMovingOldQueries() throws {
        let fixture = Fixture()
        let relay = try XCTUnwrap(fixture.relay)
        let old = EmbeddedChannel(loop: fixture.loop)
        let live = EmbeddedChannel(loop: fixture.loop)
        defer {
            fixture.finish()
            XCTAssertTrue(try old.finish(acceptAlreadyClosed: true).isClean)
            XCTAssertTrue(try live.finish(acceptAlreadyClosed: true).isClean)
        }
        let retry = relay.start().flatMapError { error in
            XCTAssertEqual(error as? DNSUpstreamError, .notReady)
            return relay.start()
        }
        try XCTUnwrap(fixture.binds.first).fail(DNSUpstreamError.notReady)
        XCTAssertEqual(fixture.binds.count, 2)
        let restarted = relay.start().flatMap {
            relay.stop()
            return relay.start()
        }
        let waiting = relay.query(try dnsQuery("previous.test"))
        try XCTUnwrap(fixture.binds.last).succeed(old)
        try completed(retry)
        XCTAssertThrowsError(try completed(waiting)) {
            XCTAssertEqual($0 as? DNSUpstreamError, .stopped)
        }
        XCTAssertEqual(fixture.binds.count, 3)
        try XCTUnwrap(fixture.binds.last).succeed(live)
        try completed(restarted)
        fixture.loop.run()
        try completed(old.closeFuture)
    }

    func testReleaseDuringBindFailsStartAndQueryAndClosesLateChannel() throws {
        var fixture = Fixture()
        let channel = EmbeddedChannel(loop: fixture.loop)
        defer {
            fixture.finish()
            XCTAssertTrue(try channel.finish(acceptAlreadyClosed: true).isClean)
        }
        let isReleased = { [weak relay = fixture.relay] in relay == nil }
        let start = fixture.relay.start()
        let query = fixture.relay.query(try dnsQuery("binding.test"))
        fixture.relay = nil
        XCTAssertTrue(isReleased())
        XCTAssertThrowsError(try completed(start)) {
            XCTAssertEqual($0 as? DNSUpstreamError, .stopped)
        }
        XCTAssertThrowsError(try completed(query)) {
            XCTAssertEqual($0 as? DNSUpstreamError, .stopped)
        }
        try XCTUnwrap(fixture.binds.first).succeed(channel)
        fixture.loop.run()
        try completed(channel.closeFuture)
    }

    func testReleaseWithPendingQueriesClosesChannelAndFailsEachQuery() throws {
        var fixture = Fixture()
        let channel = EmbeddedChannel(loop: fixture.loop)
        defer {
            fixture.finish()
            XCTAssertTrue(try channel.finish(acceptAlreadyClosed: true).isClean)
        }
        let isReleased = { [weak relay = fixture.relay] in relay == nil }
        let started = fixture.relay.start()
        try XCTUnwrap(fixture.binds.first).succeed(channel)
        try completed(started)
        let queries = try ["one.test", "two.test"].map { name in
            fixture.relay.query(try dnsQuery(name))
        }
        for _ in queries {
            XCTAssertNotNil(try channel.readOutbound(as: AddressedEnvelope<ByteBuffer>.self))
        }
        fixture.relay = nil
        XCTAssertTrue(isReleased())
        fixture.loop.run()
        try completed(channel.closeFuture)
        for query in queries {
            XCTAssertThrowsError(try completed(query)) {
                XCTAssertEqual($0 as? DNSUpstreamError, .stopped)
            }
        }
    }

    func testStopCallbackCanSynchronouslyStartAnotherQuery() throws {
        let loop = EmbeddedEventLoop()
        let old = EmbeddedChannel(loop: loop)
        let live = EmbeddedChannel(loop: loop)
        let channels = NIOLoopBoundBox<[Channel]>([old, live], eventLoop: loop)
        let relay = DNSUpstreamUDPRelay(eventLoop: loop, upstream: Upstream(host: "127.0.0.1")) { initialize in
            guard let channel = channels.value.first else {
                return channels.eventLoop.makeFailedFuture(DNSUpstreamError.notReady)
            }
            channels.value.removeFirst()
            return initialize(channel).map { channel }
        }
        defer {
            relay.stop()
            XCTAssertTrue(try old.finish(acceptAlreadyClosed: true).isClean)
            XCTAssertTrue(try live.finish(acceptAlreadyClosed: true).isClean)
        }
        let original = relay.query(try dnsQuery("before.test"))
        XCTAssertNotNil(try old.readOutbound(as: AddressedEnvelope<ByteBuffer>.self))
        let next = try dnsQuery("after.test", id: 0xcafe)
        let retried = original.flatMapError { error in
            XCTAssertEqual(error as? DNSUpstreamError, .stopped)
            return relay.query(next)
        }
        relay.stop()
        let packet = try XCTUnwrap(live.readOutbound(as: AddressedEnvelope<ByteBuffer>.self))
        try live.writeInbound(packet)
        XCTAssertEqual(try completed(retried), next)
    }

    func testStalledBindTimesOutAndLateFailureCannotCancelRetry() throws {
        let fixture = Fixture()
        let live = EmbeddedChannel(loop: fixture.loop)
        defer {
            fixture.finish()
            XCTAssertTrue(try live.finish(acceptAlreadyClosed: true).isClean)
        }
        let start = fixture.relay.start()
        let waiting = fixture.relay.query(try dnsQuery("timeout.test"))
        fixture.loop.advanceTime(by: .seconds(3))
        XCTAssertThrowsError(try completed(start)) {
            XCTAssertEqual($0 as? DNSUpstreamError, .timeout)
        }
        XCTAssertThrowsError(try completed(waiting)) {
            XCTAssertEqual($0 as? DNSUpstreamError, .timeout)
        }
        let retry = fixture.relay.start()
        XCTAssertEqual(fixture.binds.count, 2)
        try XCTUnwrap(fixture.binds.first).fail(DNSUpstreamError.notReady)
        try XCTUnwrap(fixture.binds.last).succeed(live)
        try completed(retry)
    }

    func testInitializerAndInstalledHandlerDoNotRetainRelay() throws {
        let channel = EmbeddedChannel()
        defer { XCTAssertTrue(try channel.finish().isClean) }

        var relay: DNSUpstreamUDPRelay? = DNSUpstreamUDPRelay(
            eventLoop: channel.eventLoop,
            upstream: Upstream(host: "127.0.0.1")
        )
        let isReleased = { [weak relay] in relay == nil }
        let initialize = try XCTUnwrap(relay).makeChannelInitializer()
        try completed(initialize(channel))

        // Keep both the bootstrap callback and the pipeline alive across the release.
        relay = nil
        withExtendedLifetime(initialize) {
            XCTAssertTrue(isReleased())
        }

        let lateResponse = AddressedEnvelope(
            remoteAddress: try SocketAddress(ipAddress: "127.0.0.1", port: 53),
            data: ByteBuffer(bytes: [0, 1])
        )
        XCTAssertTrue(try channel.writeInbound(lateResponse).isEmpty)
    }
}

final class DNSUpstreamUDPRelayLoopbackLifecycleTests: DNSLoopbackTestCase {
    func testReleaseOffLoopStopsOutstandingQueryAndClosesSocket() throws {
        let eventLoop = try XCTUnwrap(loop)
        let closed = expectation(description: "UDP channel closed")
        let stopped = expectation(description: "Outstanding query failed with stopped")
        var relay: DNSUpstreamUDPRelay? = DNSUpstreamUDPRelay(
            eventLoop: eventLoop, upstream: Upstream(host: "127.0.0.1", port: UInt16(peer.port))
        ) { initialize in
            DatagramBootstrap(group: eventLoop).channelInitializer(initialize)
                .bind(host: "127.0.0.1", port: 0).map { channel in
                    channel.closeFuture.whenSuccess { closed.fulfill() }
                    return channel
                }
        }
        let isReleased = { [weak relay] in relay == nil }
        let bytes = try dnsQuery("release.test")
        let pending = eventLoop.flatSubmit { [weak relay] in
            relay?.query(bytes, timeout: .seconds(30))
                ?? eventLoop.makeFailedFuture(DNSUpstreamError.internalError)
        }
        pending.whenComplete { result in
            switch result {
            case .failure(let error):
                XCTAssertEqual(error as? DNSUpstreamError, .stopped)
            case .success:
                XCTFail("A silent peer cannot complete the query successfully")
            }
            stopped.fulfill()
        }
        _ = try peer.receive()
        XCTAssertFalse(eventLoop.inEventLoop)
        relay = nil
        wait(for: [closed, stopped], timeout: 2)
        XCTAssertTrue(isReleased())
    }
}
