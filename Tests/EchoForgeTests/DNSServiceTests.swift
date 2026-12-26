import ForgeBase
import Foundation
import NIO
#if canImport(Network)
import Network
#endif
import XCTest

@testable import EchoForge

final class DNSServiceTests: DNSLoopbackTestCase {
    private var service: DNSService!

    override func setUpWithError() throws {
        try super.setUpWithError()
        let service = DNSService(eventLoop: loop, upstreamHost: "127.0.0.1", upstreamPort: peer.port)
        self.service = service
        addTeardownBlock {
            service.stopSweep()
            // stopSweep enqueues its work on this loop. Wait for it before closing the peer.
            try await service.eventLoop.submit {}.get()
        }
    }

    private func submit(_ bytes: Data) -> EventLoopFuture<Data?> {
        service.handleDNSPayload(FBDataPacketBuffer(bytes), loop)
    }

    private func response(_ bytes: Data) throws -> Data {
        try XCTUnwrap(submit(bytes).wait())
    }

    private func assignedIP(_ answer: Data) throws -> IPv4Address {
        let (ips, ttls) = MinimalDNSParser.extractAnswers(from: FBDataPacketBuffer(answer))
        XCTAssertEqual(ips.count, 1)
        XCTAssertEqual(ttls, [300])
        let ip = try XCTUnwrap(ips.first)
        XCTAssertEqual(Array(ip.rawValue.prefix(2)), [198, 18])
        return ip
    }

    // A subsequent forwarded query also acts as a barrier for prior datagrams
    // on this socket. An unexpected duplicate A prefetch fails the wire check.
    private func checkForwarding(_ query: Data) throws {
        let result = submit(query)
        let request = try peer.receive()
        XCTAssertEqual(request.bytes.dropFirst(2), query.dropFirst(2))
        try peer.send(request.noAnswers, to: request)
        var expected = query
        expected[2] = 0x81
        expected[3] = 0x80
        XCTAssertEqual(try result.wait(), expected)
    }

    func testAQueryCacheMiss() throws {
        let answer = try response(dnsQuery("New.Test"))
        XCTAssertEqual(answer.prefix(12), Data([0x12, 0x34, 0x84, 0x80, 0, 1, 0, 1, 0, 0, 0, 0]))
        _ = try assignedIP(answer)
        let request = try peer.receive()
        XCTAssertEqual(request.bytes.dropFirst(2), try dnsQuery("new.test").dropFirst(2))
    }

    func testAQueryCacheHit() throws {
        let first = try assignedIP(response(dnsQuery("Cached.Test")))
        let second = try response(dnsQuery("cached.test", id: 0x5678))
        XCTAssertEqual(second.prefix(2), Data([0x56, 0x78]))
        XCTAssertEqual(try assignedIP(second), first)
    }

    func testAAAAQueryFallback() throws {
        let query = try dnsQuery("ipv6.test", type: 28)
        var expected = query
        expected[2] = 0x80
        expected[3] = 0x80
        XCTAssertEqual(try response(query), expected)
    }

    func testPTRQueryForFakeIP() throws {
        let ip = try assignedIP(response(dnsQuery("Reverse.Test")))
        let octets = ip.rawValue.reversed().map { String($0) }.joined(separator: ".")
        let query = try dnsQuery("\(octets).in-addr.arpa", type: 12, id: 0x5678)
        let answer = try response(query)

        // Check the echoed question, compressed owner, PTR/IN, TTL, RDLENGTH
        // and the entire normalized target, including its terminating root.
        var expected = Data([0x56, 0x78, 0x84, 0x80, 0, 1, 0, 1, 0, 0, 0, 0])
        expected.append(contentsOf: query.dropFirst(12))
        expected.append(contentsOf: [0xc0, 12, 0, 12, 0, 1, 0, 0, 1, 44, 0, 14])
        expected.append(contentsOf: "\u{7}reverse\u{4}test\0".utf8)
        XCTAssertEqual(answer, expected)
    }

    func testPTRQueryForNonFakeIP() throws {
        try checkForwarding(dnsQuery("1.0.0.127.in-addr.arpa", type: 12))
        try checkForwarding(dnsQuery("42.0.18.198.in-addr.arpa", type: 12))
    }

    func testUpstreamForwarding() throws {
        try checkForwarding(dnsQuery("txt.test", type: 16))
    }

    func testForwardingTXTPayloadWithNonzeroStartIndex() throws {
        let original = try dnsQuery("slice.test", type: 16, id: 0xbeef)
        let slice = (Data([0xde, 0xad, 0x00, 0xff]) + original).dropFirst(4)
        XCTAssertEqual(slice.startIndex, 4)
        let pending = submit(slice)
        let request = try peer.receive()
        XCTAssertNotEqual(request.bytes.prefix(2), original.prefix(2))
        XCTAssertEqual(request.bytes.dropFirst(2), original.dropFirst(2))
        try peer.send(request.noAnswers, to: request)

        var expected = original
        expected[2] = 0x81
        expected[3] = 0x80
        XCTAssertEqual(try pending.wait(), expected)
        XCTAssertEqual(slice, original)
    }

    func testPolicyDecisionHandleLocally() throws {
        let query = try dnsQuery("local.test")
        let fast = try XCTUnwrap(DNSFastSniffer.sniffQuery(FBDataPacketBuffer(query)))
        guard case .handleLocally = DNSPolicyEngine.decide(fast) else {
            return XCTFail("A queries must be handled locally")
        }
        _ = try assignedIP(response(query))
    }

    func testPolicyDecisionPassthrough() throws {
        let query = try dnsQuery("any.test", type: 255)
        let fast = try XCTUnwrap(DNSFastSniffer.sniffQuery(FBDataPacketBuffer(query)))
        guard case .passthrough = DNSPolicyEngine.decide(fast) else {
            return XCTFail("ANY queries must be forwarded")
        }
        try checkForwarding(query)
        try checkForwarding(dnsQuery("mail.test", type: 15))
    }

    func testFastPathSuccess() throws {
        let query = try dnsQuery("fast.test")
        let fast = try XCTUnwrap(DNSFastSniffer.sniffQuery(FBDataPacketBuffer(query)))
        let answer = try response(query)
        XCTAssertEqual(answer.dropFirst(12).prefix(query.count - 12), fast.question.materialize())
        _ = try assignedIP(answer)
    }

    func testSlowPathFallback() throws {
        // The compressed root points to the zero high byte of QDCOUNT.
        let query = Data([0x33, 0x44, 1, 0, 0, 1, 0, 0, 0, 0, 0, 0, 1, 97, 0xc0, 4, 0, 1, 0, 1])
        XCTAssertNil(DNSFastSniffer.sniffQuery(FBDataPacketBuffer(query)))
        let answer = try response(query)
        XCTAssertEqual(answer.dropFirst(12).prefix(7), Data([1, 97, 0, 0, 1, 0, 1]))
        _ = try assignedIP(answer)
    }

    func testMalformedQueryHandling() throws {
        let old = EFLog.minimumLevel
        defer { EFLog.minimumLevel = old }
        EFLog.minimumLevel = .debug
        XCTAssertEqual(EFLog.minimumLevel, .debug)
        let answer = try response(Data([0x12, 0x34, 1, 0, 0, 1]))
        XCTAssertEqual(answer, Data([0, 0, 0x80, 0x81, 0, 0, 0, 0, 0, 0, 0, 0]))
    }

    func testResolveDialDecisionForRealIP() throws {
        for address in ["127.0.0.1", "198.18.0.2"] {
            let ip = try XCTUnwrap(IPv4Address(address))
            let decision = try service.resolveDialDecision(ip, loop).wait()
            XCTAssertFalse(decision.fromFakeIP)
            XCTAssertEqual(decision.dialIP, ip)
            XCTAssertNil(decision.dialHost)
        }
    }

    func testResolveDialDecisionForFakeIP() throws {
        let ip = try assignedIP(response(dnsQuery("Dial.Test")))
        let decision = try service.resolveDialDecision(ip, loop).wait()
        XCTAssertTrue(decision.fromFakeIP)
        XCTAssertEqual(decision.dialHost, "dial.test")
        XCTAssertNil(decision.dialIP)
    }

    func testSweepTaskStartStop() throws {
        let old = EFLog.minimumLevel
        defer { EFLog.minimumLevel = old }
        EFLog.minimumLevel = .debug
        service.startSweep()
        service.startSweep()
        let query = try dnsQuery("pending.test", type: 15)
        let pending = submit(query)
        let request = try peer.receive()
        XCTAssertEqual(request.bytes.dropFirst(2), query.dropFirst(2))
        service.stopSweep()
        XCTAssertNil(try pending.wait())
        try checkForwarding(query)
    }

    func testSweepTaskCleansExpiredEntries() throws {
        // Drive the cache's sweep cutoff explicitly, including the TTL boundary.
        let clock = EmbeddedEventLoop()
        let cache = DNSCache(eventLoop: clock)
        let key = DNSCacheKey(domain: "expiring.test", type: .a)
        let ip = try XCTUnwrap(IPv4Address("198.18.0.2"))
        let cutoff = NIODeadline.now() + .seconds(300)
        cache.insert(DNSCacheEntry(key: key, fakeIP: ip, expireAt: cutoff))
        cache.sweepExpired(cutoff - .nanoseconds(1)) { XCTAssertTrue($0.isEmpty) }
        XCTAssertEqual(cache.lookup(key)?.fakeIP, ip)
        cache.sweepExpired(cutoff) { XCTAssertEqual($0.map(\.key), [key]) }
        XCTAssertNil(cache.lookup(key))
        cache.sweepExpired(cutoff) { XCTAssertTrue($0.isEmpty) }
    }

    func testQueuedRequestSurvivesServiceShutdown() throws {
        let clock = EmbeddedEventLoop()
        var local: DNSService? = DNSService(
            eventLoop: clock, ttl: 1, upstreamHost: "127.0.0.1", upstreamPort: peer.port
        )
        let owner = { [weak local] in local }
        local?.startSweep()
        clock.advanceTime(by: .seconds(10))
        local?.stopSweep()
        clock.run()

        // A live service would synthesize an AAAA response. A queued request
        // whose owner has gone away must instead return the original bytes.
        let query = try dnsQuery("shutdown.test", type: 28)
        let pending = try XCTUnwrap(local?.handleDNSPayload(FBDataPacketBuffer(query), clock))
        local = nil
        XCTAssertNil(owner())
        clock.run()
        XCTAssertEqual(try pending.wait(), query)
    }

    func testThreeInterruptedForwardsOpenTheBreaker() throws {
        let query = try dnsQuery("interrupted.test", type: 255)
        for _ in 0..<3 {
            let pending = submit(query)
            XCTAssertEqual(try peer.receive().bytes.dropFirst(2), query.dropFirst(2))
            service.stopSweep()
            XCTAssertNil(try pending.wait())
        }
        // A forwarded query would wait for its three-second upstream deadline.
        let rejected = expectation(description: "Breaker rejects immediately")
        submit(query).whenSuccess { response in
            XCTAssertNil(response)
            rejected.fulfill()
        }
        wait(for: [rejected], timeout: 1)
    }

    func testMultipleConcurrentQueries() throws {
        // Ensure the lazy UDP bind has completed before issuing more misses.
        let first = try assignedIP(response(dnsQuery("one.test")))
        _ = try peer.receive()
        let others = try ["two.test", "three.test"].map { submit(try dnsQuery($0)) }
        let ips = try others.map { try assignedIP(XCTUnwrap($0.wait())) }
        XCTAssertEqual(Set([first] + ips).count, 3)
    }

    func testQueryWithEmptyDomain() throws {
        let answer = try response(dnsQuery(""))
        XCTAssertEqual(answer.dropFirst(12).prefix(5), Data([0, 0, 1, 0, 1]))
        _ = try assignedIP(answer)
    }

    func testPrefetchInflightTrackingPreventsDuplicateRequests() throws {
        let ip = try assignedIP(response(dnsQuery("pending.test")))
        let first = try peer.receive()
        XCTAssertEqual(first.bytes.dropFirst(2), try dnsQuery("pending.test").dropFirst(2))
        let decision = try service.resolveDialDecision(ip, loop).wait()
        XCTAssertEqual(decision.dialHost, "pending.test")
        try checkForwarding(dnsQuery("barrier.test", type: 255))
    }

    func testPrefetchCooldownEnforcedAfterFailure() throws {
        let query = try dnsQuery("cooldown.test")
        let ip = try assignedIP(response(query))
        _ = try peer.receive()
        // Wait for a later, longer relay deadline (3s vs 2s prefetch), not a sleep.
        let forwarded = try dnsQuery("silent.test", type: 255)
        let timeout = submit(forwarded)
        XCTAssertEqual(try peer.receive().bytes.dropFirst(2), forwarded.dropFirst(2))
        XCTAssertNil(try timeout.wait())
        XCTAssertEqual(try assignedIP(response(query)), ip)
        let decision = try service.resolveDialDecision(ip, loop).wait()
        XCTAssertEqual(decision.dialHost, "cooldown.test")
        try checkForwarding(dnsQuery("barrier.test", type: 255))
    }

    func testPrefetchConcurrentRequestsSameDomain() throws {
        let query = try dnsQuery("shared.test")
        let pending = (0..<3).map { _ in submit(query) }
        let ips = try pending.map { try assignedIP(XCTUnwrap($0.wait())) }
        XCTAssertEqual(Set(ips).count, 1)
        XCTAssertEqual(try peer.receive().bytes.dropFirst(2), query.dropFirst(2))
        try checkForwarding(dnsQuery("barrier.test", type: 255))
    }

    func testPrefetchSkipsWhenRealIPAlreadyCached() throws {
        let old = EFLog.minimumLevel
        defer { EFLog.minimumLevel = old }
        EFLog.minimumLevel = .debug
        let query = try dnsQuery("cached.test")
        let fake = try assignedIP(response(query))
        let request = try peer.receive()
        let parsed = try MinimalDNSParser.parseQuery(FBDataPacketBuffer(request.bytes))
        XCTAssertEqual(parsed.question.name, "cached.test")
        XCTAssertEqual(parsed.question.type, .a)
        let real = try XCTUnwrap(IPv4Address("127.0.0.42"))
        let answer = DNSMessageBuilder.buildAResponse(query: parsed, fakeIPv4: real, ttl: 5)
        try peer.send(answer, to: request)
        try checkForwarding(dnsQuery("first.test", type: 255))
        XCTAssertEqual(try assignedIP(response(query)), fake)
        let decision = try service.resolveDialDecision(fake, loop).wait()
        XCTAssertTrue(decision.fromFakeIP)
        XCTAssertEqual(decision.dialIP, real)
        XCTAssertNil(decision.dialHost)
        try checkForwarding(dnsQuery("second.test", type: 255))
    }
}
