import NIO
import XCTest

@testable import EchoForge

final class DNSUpstreamUDPRelayLifecycleTests: XCTestCase {
    func testInitializerAndInstalledHandlerDoNotRetainRelay() throws {
        let channel = EmbeddedChannel()
        defer { XCTAssertTrue(try channel.finish().isClean) }

        var relay: DNSUpstreamUDPRelay? = DNSUpstreamUDPRelay(
            eventLoop: channel.eventLoop,
            upstream: Upstream(host: "127.0.0.1")
        )
        let isReleased = { [weak relay] in relay == nil }
        let initialize = try XCTUnwrap(relay).makeChannelInitializer()
        try initialize(channel).wait()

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
