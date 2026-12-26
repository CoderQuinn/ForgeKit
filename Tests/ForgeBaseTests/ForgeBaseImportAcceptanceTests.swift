import ForgeBaseC
import Foundation
#if canImport(Network)
import Network
#endif
import XCTest

@testable import ForgeBase

final class ForgeBaseImportAcceptanceTests: XCTestCase {
    /// Mirrors upstream Scripts/test-udp-builder-consumer.py acceptance checks.
    func testBorrowedNonZeroOffsetSliceUDPBuilderAndDNSNameContract() throws {
        let payload = Data([1, 2, 3, 4])
        let backing = Data([99, 98, 1, 2, 3, 4, 97]).dropFirst()
        XCTAssertNotEqual(backing.startIndex, 0)

        let window: any FBPacketBuffer = try XCTUnwrap(
            FBDataPacketBuffer(backing).slice(from: 1, length: 4)
        )
        XCTAssertEqual(window.withUnsafeReadableBytes { Data($0) }, payload)

        let srcIP = try XCTUnwrap(IPv4Address("192.0.2.1"))
        let dstIP = try XCTUnwrap(IPv4Address("198.51.100.2"))
        let packet = try FBUDPIPPacketBuilder.buildUDPIPv4(
            srcIP: srcIP,
            dstIP: dstIP,
            srcPort: 1234,
            dstPort: 443,
            payloadBuffer: window
        )

        let ip = try XCTUnwrap(FBIPPacketView(buffer: FBDataPacketBuffer(packet)))
        let udp = try XCTUnwrap(FBUDPView(ip: ip))
        XCTAssertEqual(packet.count, 32)
        XCTAssertEqual(udp.srcPort, 1234)
        XCTAssertEqual(udp.dstPort, 443)
        XCTAssertEqual(udp.payload.materialize(), payload)

        var writer = FBPacketBufferWriter()
        try writer.writeDNSName("example.test")
        XCTAssertEqual(
            writer.data,
            Data([7]) + Data("example".utf8) + Data([4]) + Data("test".utf8) + Data([0])
        )

        XCTAssertThrowsError(
            try FBUDPIPPacketBuilder.buildUDPIPv4(
                srcIP: srcIP,
                dstIP: dstIP,
                srcPort: 1234,
                dstPort: 443,
                payloadBuffer: FBDataPacketBuffer(Data(count: 65_508))
            )
        ) { error in
            XCTAssertEqual(
                error as? FBUDPIPPacketBuilderError,
                .payloadTooLarge(actual: 65_508, maximum: 65_507)
            )
        }
    }

    func testPortableIPv4AddressStorageHandlesStringsSlicesAndValidation() throws {
        let fromString = try XCTUnwrap(FBPortableIPv4AddressStorage("192.0.2.42"))
        XCTAssertEqual(Array(fromString.rawValue), [192, 0, 2, 42])
        XCTAssertEqual(fromString.description, "192.0.2.42")
        XCTAssertEqual(fromString.debugDescription, "192.0.2.42")

        let sliceBacking = Data([0xAA, 192, 0, 2, 42, 0xBB]).dropFirst().dropLast()
        XCTAssertNotEqual(sliceBacking.startIndex, 0)
        let fromSlice = try XCTUnwrap(FBPortableIPv4AddressStorage(sliceBacking))
        XCTAssertEqual(fromSlice, fromString)
        XCTAssertEqual(fromSlice.hashValue, fromString.hashValue)
        XCTAssertEqual(fromSlice.rawValue.startIndex, 0)

        XCTAssertNil(FBPortableIPv4AddressStorage(""))
        XCTAssertNil(FBPortableIPv4AddressStorage("192.0.2"))
        XCTAssertNil(FBPortableIPv4AddressStorage("256.0.0.1"))
        XCTAssertNil(FBPortableIPv4AddressStorage("192.0.2.1 "))
        XCTAssertNil(FBPortableIPv4AddressStorage(Data()))
        XCTAssertNil(FBPortableIPv4AddressStorage(Data([1, 2, 3])))
        XCTAssertNil(FBPortableIPv4AddressStorage(Data([1, 2, 3, 4, 5])))
    }
}
