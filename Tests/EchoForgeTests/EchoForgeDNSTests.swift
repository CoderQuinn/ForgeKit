import ForgeBase
import Foundation
import NIO
#if canImport(Network)
import Network
#endif
import XCTest

@testable import EchoForge

final class FakeIPPoolTests: XCTestCase {
    func testAssignAndReverseLookup() {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        defer { try? group.syncShutdownGracefully() }
        let loop = group.next()
        let pool = FakeIPPool(on: loop)
        loop.execute {
            let domain = "example.com"
            let ip = pool.assign(domain: domain)
            XCTAssertNotNil(ip)
            XCTAssertEqual(pool.reverseLookup(ip!), domain)
            XCTAssertTrue(pool.isFakeIP(ip!))
        }
    }

    func testAssignIsStablePerDomain() {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        defer { try? group.syncShutdownGracefully() }
        let loop = group.next()
        let pool = FakeIPPool(on: loop)
        let exp = expectation(description: "stable assignment")

        loop.execute {
            let domain = "example.org"
            let first = pool.assign(domain: domain)
            let second = pool.assign(domain: domain)
            XCTAssertEqual(first, second)
            exp.fulfill()
        }

        wait(for: [exp], timeout: 1.0)
    }

    func testPoolExhaustionReturnsNil() {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        defer { try? group.syncShutdownGracefully() }
        let loop = group.next()
        let pool = FakeIPPool(cidr: "198.18.0.0/29", on: loop)  // 5 usable hosts
        let exp = expectation(description: "exhaustion")

        loop.execute {
            var allocated: [IPv4Address] = []
            for i in 0..<5 {
                let ip = pool.assign(domain: "d\(i).com")
                XCTAssertNotNil(ip)
                allocated.append(ip!)
            }
            let overflow = pool.assign(domain: "overflow.com")
            XCTAssertNil(overflow)
            exp.fulfill()
        }

        wait(for: [exp], timeout: 1.0)
    }

    func testReverseLookupMiss() {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        defer { try? group.syncShutdownGracefully() }
        let loop = group.next()
        let pool = FakeIPPool(on: loop)
        let exp = expectation(description: "reverse miss")

        loop.execute {
            let ip = IPv4Address("198.18.0.42")!
            XCTAssertNil(pool.reverseLookup(ip))
            exp.fulfill()
        }

        wait(for: [exp], timeout: 1.0)
    }
}

final class DNSCacheTests: XCTestCase {
    func testInsertAndLookup() {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        defer { try? group.syncShutdownGracefully() }
        let loop = group.next()
        let cache = DNSCache(eventLoop: loop)
        let key = DNSCacheKey(domain: "a.com", type: .a)
        let fake = IPv4Address("198.18.1.2")!
        let entry = DNSCacheEntry(
            key: key,
            fakeIP: fake,
            expireAt: .now() + .seconds(10),
            realIPs: [IPv4Address("1.2.3.4")!]
        )
        loop.execute {
            cache.insert(entry)
            let result = cache.lookup(key)
            XCTAssertNotNil(result)
            XCTAssertEqual(result?.realIPs?.first, IPv4Address("1.2.3.4"))
        }
    }

    func testSweepExpired() {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        defer { try? group.syncShutdownGracefully() }
        let loop = group.next()
        let cache = DNSCache(eventLoop: loop)
        let key = DNSCacheKey(domain: "b.com", type: .a)
        let fake = IPv4Address("198.18.1.3")!
        let entry = DNSCacheEntry(
            key: key,
            fakeIP: fake,
            expireAt: .now() - .seconds(1),
            realIPs: nil
        )
        loop.execute {
            cache.insert(entry)
            cache.sweepExpired { removed in
                XCTAssertEqual(removed.count, 1)
                XCTAssertEqual(removed.first?.key.domain, "b.com")
            }
            XCTAssertNil(cache.lookup(key))
        }
    }

    func testLookupExpiresEntry() {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        defer { try? group.syncShutdownGracefully() }
        let loop = group.next()
        let cache = DNSCache(eventLoop: loop)
        let key = DNSCacheKey(domain: "expired.com", type: .a)
        let entry = DNSCacheEntry(
            key: key,
            fakeIP: IPv4Address("198.18.1.10")!,
            expireAt: .now() - .seconds(1)
        )
        let exp = expectation(description: "lookup expired")

        loop.execute {
            cache.insert(entry)
            XCTAssertNil(cache.lookup(key))
            XCTAssertNil(cache.lookup(key))  // second lookup should also miss
            exp.fulfill()
        }

        wait(for: [exp], timeout: 1.0)
    }

    func testSweepKeepsValidEntries() {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        defer { try? group.syncShutdownGracefully() }
        let loop = group.next()
        let cache = DNSCache(eventLoop: loop)
        let expiredKey = DNSCacheKey(domain: "old.com", type: .a)
        let liveKey = DNSCacheKey(domain: "live.com", type: .a)
        let expiredEntry = DNSCacheEntry(
            key: expiredKey,
            fakeIP: IPv4Address("198.18.1.11")!,
            expireAt: .now() - .seconds(1)
        )
        let liveEntry = DNSCacheEntry(
            key: liveKey,
            fakeIP: IPv4Address("198.18.1.12")!,
            expireAt: .now() + .seconds(30)
        )
        let exp = expectation(description: "sweep mixed")

        loop.execute {
            cache.insert(expiredEntry)
            cache.insert(liveEntry)
            cache.sweepExpired { removed in
                XCTAssertEqual(removed.count, 1)
                XCTAssertEqual(removed.first?.key.domain, "old.com")
            }
            XCTAssertNotNil(cache.lookup(liveKey))
            exp.fulfill()
        }

        wait(for: [exp], timeout: 1.0)
    }
}

final class DNSUpstreamUDPRelayTests: DNSLoopbackTestCase {
    private func makeRelay() -> DNSUpstreamUDPRelay {
        let eventLoop = loop!
        let relay = DNSUpstreamUDPRelay(
            eventLoop: eventLoop,
            upstream: Upstream(host: "127.0.0.1", port: UInt16(peer.port))
        )
        addTeardownBlock { try await eventLoop.submit { relay.stop() }.get() }
        return relay
    }

    func testUpstreamQueryTimeouts() throws {
        let relay = makeRelay()
        let query = try dnsQuery("silent.test")
        let pending = loop.flatSubmit { relay.query(query, timeout: .milliseconds(100)) }
        XCTAssertEqual(try peer.receive().bytes.dropFirst(2), query.dropFirst(2))
        XCTAssertThrowsError(try pending.wait()) {
            XCTAssertEqual($0 as? DNSUpstreamError, .timeout)
        }
        let retry = loop.flatSubmit { relay.query(query) }
        let request = try peer.receive()
        try peer.send(request.noAnswers, to: request)
        var expected = query
        expected[2] = 0x81
        expected[3] = 0x80
        XCTAssertEqual(try retry.wait(), expected)
    }

    func testMaxPendingLimitRejectsNewQueries() throws {
        let relay = makeRelay()
        try loop.flatSubmit { relay.start() }.wait()
        let query = try dnsQuery("limit.test")
        // Fill the table and check the limit in one loop turn, before any timer can fire.
        let overflow = loop.flatSubmit {
            for _ in 0..<4096 {
                _ = relay.query(query, timeout: .seconds(10))
            }
            let result = relay.query(query)
            relay.stop()
            return result
        }
        XCTAssertThrowsError(try overflow.wait()) {
            XCTAssertEqual($0 as? DNSUpstreamError, .notReady)
        }
    }

    func testStopFailsPendingQueriesWithStoppedError() throws {
        let relay = makeRelay()
        let query = try dnsQuery("pending.test")
        let first = loop.flatSubmit { relay.query(query) }
        _ = try peer.receive()
        let second = loop.flatSubmit { relay.query(query) }
        _ = try peer.receive()
        try loop.submit { relay.stop() }.wait()
        for result in [first, second] {
            XCTAssertThrowsError(try result.wait()) {
                XCTAssertEqual($0 as? DNSUpstreamError, .stopped)
            }
        }
    }

    func testShortPayloadFailsBeforeOpeningRelay() throws {
        let relay = makeRelay()
        let short = Data(repeating: 0, count: 11)
        let result = loop.flatSubmit { relay.query(short) }
        XCTAssertThrowsError(try result.wait()) {
            XCTAssertEqual($0 as? DNSUpstreamError, .invalidPayload)
        }
    }

    func testSameClientIDRoutesOutOfOrderAndDropsUnrelatedPackets() throws {
        let relay = makeRelay()
        let other = try DNSLoopback(on: loop)
        addTeardownBlock { try await other.close() }
        let first = try dnsQuery("one.test", id: 0xbeef)
        let second = try dnsQuery("two.test", id: 0xbeef)
        let a = loop.flatSubmit { relay.query(first) }
        let one = try peer.receive()
        let b = loop.flatSubmit { relay.query(second) }
        let two = try peer.receive()
        XCTAssertEqual(one.sender, two.sender)
        XCTAssertNotEqual(one.bytes.prefix(2), two.bytes.prefix(2))
        XCTAssertEqual(one.bytes.dropFirst(2), first.dropFirst(2))
        XCTAssertEqual(two.bytes.dropFirst(2), second.dropFirst(2))

        // A matching ID from another source must not consume the pending query.
        var wrongSource = one.noAnswers
        wrongSource[3] = 0x83
        try other.send(wrongSource, to: one)
        try peer.send(Data([0]), to: one)
        var unknown = one.noAnswers
        unknown[0] = 0
        unknown[1] = 0
        try peer.send(unknown, to: one)
        try peer.send(two.noAnswers, to: two)
        try peer.send(one.noAnswers, to: one)

        for (pending, original) in [(a, first), (b, second)] {
            var expected = original
            expected[2] = 0x81
            expected[3] = 0x80
            XCTAssertEqual(try pending.wait(), expected)
        }
    }
}
