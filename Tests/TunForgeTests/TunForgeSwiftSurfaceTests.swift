//
//  TunForgeSwiftSurfaceTests.swift
//  TunForgeTests — XCTest coverage for the Swift facade (see docs/TESTING.md)
//

import XCTest
@testable import TunForge
import TunForgeCore

final class TunForgeSwiftSurfaceTests: XCTestCase {

    func testOutboundHandlersShareOneSlotAndBridgePacketBatches() throws {
        // SwiftPM links both test targets into one XCTest bundle. Use its dispatch_once
        // fixture even when just this test is selected, before touching either singleton.
        let fixture: NSObject.Type = try XCTUnwrap(
            NSClassFromString("TFTCPConnectionTestEnvironment") as? NSObject.Type
        )
        let install = NSSelectorFromString("installOnce")
        guard fixture.responds(to: install) else { return XCTFail("Missing scheduler fixture") }
        _ = fixture.perform(install)

        TFGlobalScheduler.shared().packetsPerformSync {
            let stack = TFIPStackSwift.shared
            let runtime = TunForgeLwIPRuntimeSwift.shared
            XCTAssertTrue(stack === TFIPStack.default())
            XCTAssertTrue(runtime === TunForgeLwIPRuntime.default())
            let previous = runtime.outboundHandler
            defer { runtime.outboundHandler = previous }

            let packets = [Data([0x45, 0]), Data([0x60, 1, 2])]
            let families = [NSNumber(value: AF_INET), NSNumber(value: AF_INET6)]
            var stackCalls = 0
            stack.setOutboundHandler { (batch: [Data], numbers: [Int32]) in
                XCTAssertEqual(batch, packets)
                XCTAssertEqual(numbers, [AF_INET, AF_INET6])
                stackCalls += 1
            }
            runtime.outboundHandler?(packets, families)

            var runtimeCalls = 0
            runtime.setOutboundHandler { (batch: [Data], numbers: [Int32]) in
                XCTAssertEqual(batch, packets.reversed())
                XCTAssertEqual(numbers, [AF_INET6, AF_INET])
                runtimeCalls += 1
            }
            stack.outboundHandler?(packets.reversed(), families.reversed())
            XCTAssertEqual(stackCalls, 1)
            XCTAssertEqual(runtimeCalls, 1)
        }
    }

    func testUnknownTerminationReasonHasStableFallback() throws {
        let reason = try XCTUnwrap(TFTCPConnectionTerminationReason(rawValue: UInt.max))
        XCTAssertEqual(reason.description, "unknown")
    }

    func testTerminationReasonDescriptions() {
        XCTAssertEqual(TFTCPConnectionTerminationReason.none.description, "none")
        XCTAssertEqual(TFTCPConnectionTerminationReason.close.description, "close")
        XCTAssertEqual(TFTCPConnectionTerminationReason.reset.description, "reset")
        XCTAssertEqual(TFTCPConnectionTerminationReason.abort.description, "abort")
        XCTAssertEqual(TFTCPConnectionTerminationReason.destroyed.description, "destroyed")
    }

    func testSwiftTypealiasesResolve() {
        // Compile-time / metatype wiring for the public Swift surface.
        XCTAssertTrue(TFIPStackSwift.self == TFIPStack.self)
        XCTAssertTrue(TunForgeLwIPRuntimeSwift.self == TunForgeLwIPRuntime.self)
        XCTAssertTrue(TFTCPConnectionSwift.self == TFTCPConnection.self)
        XCTAssertTrue(TFTCPConnectionInfoSwift.self == TFTCPConnectionInfo.self)
        XCTAssertTrue(
            TFTCPConnectionTerminationReasonSwift.self == TFTCPConnectionTerminationReason.self
        )
    }
}
