import ForgeBase
import Foundation
import XCTest

@testable import EchoForge

final class DNSWireTests: XCTestCase {
    private let header = Data([0x12, 0x34, 1, 0, 0, 1, 0, 0, 0, 0, 0, 0])

    func testQuestionAndServerFailurePreserveWireData() throws {
        let bytes = DNSMessageBuilder.buildAQuery(domain: "a.test")
        let query = try MinimalDNSParser.parseQuery(FBDataPacketBuffer(bytes))
        XCTAssertNotEqual(query.header.id, 0)
        XCTAssertEqual(query.header.opcode, 0)
        XCTAssertEqual(query.header.rcode, .success)
        let question = Data([1, 97, 4, 116, 101, 115, 116, 0, 0, 1, 0, 1])
        XCTAssertEqual(query.question.materialize(), question)
        XCTAssertEqual(bytes.dropFirst(2), header.dropFirst(2) + question)

        let reply = DNSMessageBuilder.buildServFailResponse(id: 0x1234, originalQuestion: question)
        XCTAssertEqual(reply, Data([0x12, 0x34, 0x80, 0x82, 0, 1, 0, 0, 0, 0, 0, 0]) + question)
        let empty = DNSMessageBuilder.buildServFailResponse(id: 0x5678, originalQuestion: Data())
        XCTAssertEqual(empty, Data([0x56, 0x78, 0x80, 0x82, 0, 0, 0, 0, 0, 0, 0, 0]))
    }

    func testResponseCodesDoNotOverlapOpcodeOrFlags() throws {
        let statuses: [(UInt8, DNSReturnStatus)] = [
            (0, .success), (1, .formatError), (2, .serverFailure), (3, .nameError),
            (4, .notImplemented), (5, .refused), (15, .reserved(raw: 15)),
        ]
        for (code, status) in statuses {
            let reply = DNSMessageBuilder.buildRefuseResponse(id: 7, rcode: status, originalQuestion: Data())
            let flags = try XCTUnwrap(FBDataPacketBuffer(reply).loadUInt16(at: 2))
            XCTAssertEqual(flags, 0x8080 | UInt16(code))
            let header = DNSHeader(id: 7, flags: flags | 0x2f70, qdCount: 0, anCount: 0, nsCount: 0, arCount: 0)
            XCTAssertTrue(header.isResponse)
            XCTAssertEqual(header.opcode, 5)
            XCTAssertEqual(header.rcode, status)
        }
    }

    func testMalformedQuestionsReportTheSpecificFailure() {
        var response = header
        response[2] = 0x81
        var empty = header
        empty[5] = 0
        let label = Data([63]) + Data(repeating: 97, count: 63)
        let cases: [(Data, ParseError)] = [
            (response, .notQuery), (empty, .noQuestions), (header, .truncated),
            (header + Data([0, 0, 1, 0]), .truncated),  // partial QCLASS
            (header + Data([0xc0]), .truncated),
            (header + Data([0xc0, 14]), .truncated),  // pointer exactly at end
            (header + Data([0xc0, 14, 0xc0, 12]), .pointerLoop),
            (header + Data([64]), .invalidName),
            (header + label + label + label + label + Data([0]), .invalidName),
            (header + Data([2, 97]), .truncated),
            (header + Data([1, 0xff, 0]), .invalidName),
        ]
        for (packet, expected) in cases {
            XCTAssertThrowsError(try MinimalDNSParser.parseQuery(FBDataPacketBuffer(packet))) {
                XCTAssertEqual($0 as? ParseError, expected, "Question bytes: \(packet.dropFirst(12).prefix(8))")
            }
        }
    }

    func testSnifferCountsTheRootInThe255OctetLimit() {
        let label = Data([63]) + Data(repeating: 97, count: 63)
        let prefix = header + label + label + label
        let tail = Data([0, 0, 1, 0, 1])
        let valid = prefix + Data([61]) + Data(repeating: 98, count: 61) + tail
        let over = prefix + Data([62]) + Data(repeating: 98, count: 62) + tail
        XCTAssertNotNil(DNSFastSniffer.sniffQuery(FBDataPacketBuffer(valid)))
        XCTAssertNil(DNSFastSniffer.sniffQuery(FBDataPacketBuffer(over)))
    }

    func testOnlyCompleteSuccessfulResponsesYieldAddressTTLPairs() throws {
        var response = try dnsQuery("a.test")
        response[2] = 0x81
        response[7] = 3
        // A, TXT and A. Both addresses must retain their own TTLs.
        response.append(contentsOf: [0xc0, 12, 0, 1, 0, 1, 0, 0, 1, 44, 0, 4, 127, 0, 0, 1])
        response.append(contentsOf: [0xc0, 12, 0, 16, 0, 1, 0, 0, 0, 45, 0, 2, 1, 120])
        response.append(contentsOf: [0xc0, 12, 0, 1, 0, 1, 0, 1, 0, 2, 0, 4, 127, 0, 0, 2])
        let (ips, ttls) = MinimalDNSParser.extractAnswers(from: FBDataPacketBuffer(response))
        XCTAssertEqual(ips.map(\.rawValue), [Data([127, 0, 0, 1]), Data([127, 0, 0, 2])])
        XCTAssertEqual(ttls, [300, 65538])

        // Even truncation after the first A must discard the partial result.
        var query = response
        query[2] = 1
        var failure = response
        failure[3] = 3
        let invalid = [query, failure] + response.indices.map { Data(response.prefix($0)) }
        for packet in invalid {
            let (ips, ttls) = MinimalDNSParser.extractAnswers(from: FBDataPacketBuffer(packet))
            XCTAssertTrue(ips.isEmpty && ttls.isEmpty, "Unexpected partial answer for \(packet.count) bytes")
        }
    }

    func testUnavailableContiguousReadsFailSafely() throws {
        let query = try dnsQuery("a.test")
        let splitID = SplitPacket(bytes: FBDataPacketBuffer(query), split: 1)
        XCTAssertNil(DNSFastSniffer.sniffQuery(splitID))
        XCTAssertThrowsError(try MinimalDNSParser.parseQuery(splitID)) {
            XCTAssertEqual($0 as? ParseError, .truncated)
        }

        // The whole question straddles chunks, but its individual fields fit.
        let splitQuestion = SplitPacket(bytes: FBDataPacketBuffer(query), split: query.count - 4)
        XCTAssertNil(DNSFastSniffer.sniffQuery(splitQuestion))
        XCTAssertEqual(try MinimalDNSParser.parseQuery(splitQuestion).question.name, "a.test")

        var answer = query
        answer[2] = 0x81
        answer[7] = 1
        answer.append(contentsOf: [0xc0, 12, 0, 1, 0, 1, 0, 0, 0, 60, 0, 4, 127, 0, 0, 1])
        for split in [1, query.count + 3, query.count + 8] {  // ID, TYPE or TTL
            let packet = SplitPacket(bytes: FBDataPacketBuffer(answer), split: split)
            let (ips, ttls) = MinimalDNSParser.extractAnswers(from: packet)
            XCTAssertTrue(ips.isEmpty && ttls.isEmpty)
        }
    }
}

// A two-chunk buffer can materialize a snapshot but cannot lend a slice or
// perform a fixed-width load that straddles the chunk boundary.
private struct SplitPacket: FBPacketBuffer {
    let bytes: FBDataPacketBuffer
    let split: Int
    var readableBytes: Int { bytes.readableBytes }
    func materialize() -> Data { bytes.materialize() }
    func loadUInt8(at offset: Int) -> UInt8? { bytes.loadUInt8(at: offset) }
    func loadUInt16(at offset: Int) -> UInt16? {
        offset < split && offset + 2 > split ? nil : bytes.loadUInt16(at: offset)
    }
    func loadUInt32(at offset: Int) -> UInt32? {
        offset < split && offset + 4 > split ? nil : bytes.loadUInt32(at: offset)
    }
    func slice(from offset: Int, length: Int) -> FBPacketBuffer? {
        offset < split && offset + length > split ? nil : bytes.slice(from: offset, length: length)
    }
}
