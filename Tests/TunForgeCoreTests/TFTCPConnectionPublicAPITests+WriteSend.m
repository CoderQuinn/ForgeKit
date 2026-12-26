//
//  TFTCPConnectionPublicAPITests+WriteSend.m
//  TunForgeCoreTests — writeBytes / writeData / shutdownWrite / writable hint
//

#import "lwip/tcp.h"
#import "TFTCPConnectionPublicAPITests.h"
#import "TunForgeCore.h"
#import "TFTCPConnectionTestingAPI.h"

@implementation TFTCPConnectionPublicAPITests (WriteSend)

- (void)testWrite_beforeMarkActive_returnsClosed {
    [TFGlobalScheduler.shared packetsPerformSync:^{
        struct tcp_pcb *pcb = TFTCPConnectionTestingCreateSyntheticEstablishedPCB();
        XCTAssertNotEqual(pcb, NULL);
        TFTCPConnection *conn = [[TFTCPConnection alloc] initWithTCPPcb:pcb];
        const char b[] = "x";
        TFTCPWriteResult r = [conn writeBytes:b length:1];
        XCTAssertEqual(r.status, TFTCPWriteClosed);
        XCTAssertEqual(r.written, 0UL);
        [conn abort];
    }];
}

- (void)testWrite_afterMarkActive_smallPayload_ok {
    [TFGlobalScheduler.shared packetsPerformSync:^{
        struct tcp_pcb *pcb = TFTCPConnectionTestingCreateSyntheticEstablishedPCB();
        XCTAssertNotEqual(pcb, NULL);
        TFTCPConnection *conn = [[TFTCPConnection alloc] initWithTCPPcb:pcb];
        [conn markActive];
        const char b[] = "hello";
        TFTCPWriteResult r = [conn writeBytes:b length:sizeof(b) - 1];
        XCTAssertEqual(r.status, TFTCPWriteOK);
        XCTAssertEqual(r.written, 5UL);
        [conn abort];
    }];
}

- (void)testWriteData_rejectsLengthOverU16 {
    [TFGlobalScheduler.shared packetsPerformSync:^{
        struct tcp_pcb *pcb = TFTCPConnectionTestingCreateSyntheticEstablishedPCB();
        XCTAssertNotEqual(pcb, NULL);
        TFTCPConnection *conn = [[TFTCPConnection alloc] initWithTCPPcb:pcb];
        [conn markActive];
        NSMutableData *d = [NSMutableData dataWithLength:(NSUInteger)UINT16_MAX + 1];
        TFTCPWriteResult r = [conn writeData:d];
        XCTAssertEqual(r.status, TFTCPWriteOverflow);
        XCTAssertEqual(r.written, 0UL);
        [conn abort];
    }];
}

- (void)testWriteBytes_invalidLengthsAreRejectedBeforeSending {
    [TFGlobalScheduler.shared packetsPerformSync:^{
        struct tcp_pcb *pcb = TFTCPConnectionTestingCreateSyntheticEstablishedPCB();
        XCTAssertNotEqual(pcb, NULL);
        if (!pcb) return;
        TFTCPConnection *conn = [[TFTCPConnection alloc] initWithTCPPcb:pcb];
        [conn markActive];
        NSData *buffer = [NSMutableData dataWithLength:(NSUInteger)UINT16_MAX + 1];
        for (NSNumber *size in @[ @0, @(buffer.length) ]) {
            NSUInteger length = size.unsignedIntegerValue;
#if defined(NS_BLOCK_ASSERTIONS)
            TFTCPWriteResult result = [conn writeBytes:buffer.bytes length:length];
            XCTAssertEqual(result.status, TFTCPWriteOverflow);
            XCTAssertEqual(result.written, 0UL);
#else
            XCTAssertThrowsSpecificNamed([conn writeBytes:buffer.bytes length:length],
                                         NSException, NSInternalInconsistencyException);
#endif
        }
        XCTAssertEqual([conn writeBytes:buffer.bytes length:1].status, TFTCPWriteOK);
        [conn abort];
    }];
}

- (void)testUnacknowledgedWrites_applyBackpressureWithoutAborting {
    [TFGlobalScheduler.shared packetsPerformSync:^{
        struct tcp_pcb *pcb = TFTCPConnectionTestingCreateSyntheticEstablishedPCB();
        XCTAssertNotEqual(pcb, NULL);
        if (!pcb) return;
        TFTCPConnection *conn = [[TFTCPConnection alloc] initWithTCPPcb:pcb];
        [conn markActive];
        NSData *chunk = [NSMutableData dataWithLength:16384];
        TFTCPWriteResult result = [conn writeData:chunk];
        XCTAssertEqual(result.status, TFTCPWriteOK);
        XCTAssertTrue(conn.writable);

        // No peer ACKs. Either the byte budget or lwIP's segment queue will fill.
        for (NSUInteger i = 0; i < TCP_SND_BUF / chunk.length && result.status == TFTCPWriteOK; i++) {
            XCTAssertEqual(result.written, chunk.length);
            result = [conn writeData:chunk];
        }
        XCTAssertEqual(result.status, TFTCPWriteWouldBlock);
        XCTAssertEqual(result.written, 0UL);
        XCTAssertFalse(conn.writable);
        XCTAssertTrue(conn.alive);
        [conn abort];
    }];
}

- (void)testTransportAlreadyShutDown_fatalWriteDetachesPCB {
    [TFGlobalScheduler.shared packetsPerformSync:^{
        struct tcp_pcb *pcb = TFTCPConnectionTestingCreateSyntheticEstablishedPCB();
        XCTAssertNotEqual(pcb, NULL);
        if (!pcb) return;
        TFTCPConnection *conn = [[TFTCPConnection alloc] initWithTCPPcb:pcb];
        [conn markActive];
        // A TX-only shutdown keeps the PCB alive but tcp_write now returns ERR_CONN.
        XCTAssertEqual(tcp_shutdown(pcb, 0, 1), ERR_OK);
        TFTCPWriteResult result = [conn writeBytes:"x" length:1];
        XCTAssertEqual(result.status, TFTCPWriteError);
        XCTAssertEqual(result.written, 0UL);
        XCTAssertFalse(conn.alive);
        XCTAssertFalse(TFTCPConnectionTestingHasPCB(conn));
        XCTAssertEqual([conn writeBytes:"x" length:1].status, TFTCPWriteClosed);
        [conn abort];
    }];
}

- (void)testShutdownWrite_thenWriteReturnsClosed {
    [TFGlobalScheduler.shared packetsPerformSync:^{
        struct tcp_pcb *pcb = TFTCPConnectionTestingCreateSyntheticEstablishedPCB();
        XCTAssertNotEqual(pcb, NULL);
        TFTCPConnection *conn = [[TFTCPConnection alloc] initWithTCPPcb:pcb];
        [conn markActive];
        [conn shutdownWrite];
        [conn shutdownWrite];
        XCTAssertTrue(conn.alive);
        const char b[] = "nope";
        TFTCPWriteResult r = [conn writeBytes:b length:4];
        XCTAssertEqual(r.status, TFTCPWriteClosed);
        [conn abort];
    }];
}

- (void)testOnWritableChanged_firesAfterSuccessfulWrite {
    XCTestExpectation *exp = [self expectationWithDescription:@"writable"];
    exp.assertForOverFulfill = NO;
    __block TFTCPConnection *connRef = nil;
    [TFGlobalScheduler.shared packetsPerformSync:^{
        struct tcp_pcb *pcb = TFTCPConnectionTestingCreateSyntheticEstablishedPCB();
        XCTAssertNotEqual(pcb, NULL);
        connRef = [[TFTCPConnection alloc] initWithTCPPcb:pcb];
        [connRef markActive];
        connRef.onWritableChanged = ^(TFTCPConnection *c, BOOL writable) {
            (void)writable;
            [exp fulfill];
        };
        const char b[] = "ping";
        TFTCPWriteResult wr = [connRef writeBytes:b length:4];
        XCTAssertEqual(wr.status, TFTCPWriteOK);
    }];
    [self waitForExpectationsWithTimeout:3 handler:nil];
    [TFGlobalScheduler.shared packetsPerformSync:^{
        [connRef abort];
    }];
}

@end
