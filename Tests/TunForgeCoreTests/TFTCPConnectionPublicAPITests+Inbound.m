//
//  TFTCPConnectionPublicAPITests+Inbound.m
//  TunForgeCoreTests — inbound gate, receive paths, synthetic lwIP recv
//

#import "TFTCPConnectionPublicAPITests.h"
#import "TunForgeCore.h"
#import "TFTCPConnectionTestingAPI.h"

#import "lwip/pbuf.h"

@implementation TFTCPConnectionPublicAPITests (Inbound)

- (void)testSetInboundDeliveryEnabled_toggleNoopsWhenSame {
    [TFGlobalScheduler.shared packetsPerformSync:^{
        struct tcp_pcb *pcb = TFTCPConnectionTestingCreateSyntheticEstablishedPCB();
        XCTAssertNotEqual(pcb, NULL);
        TFTCPConnection *conn = [[TFTCPConnection alloc] initWithTCPPcb:pcb];
        [conn markActive];
        [conn setInboundDeliveryEnabled:NO];
        [conn setInboundDeliveryEnabled:NO];
        [conn setInboundDeliveryEnabled:YES];
        [conn setInboundDeliveryEnabled:YES];
        [conn abort];
    }];
}

- (void)testInboundDisabled_deliverReturnsErrMem_callerFreesPbuf {
    [TFGlobalScheduler.shared packetsPerformSync:^{
        struct tcp_pcb *pcb = TFTCPConnectionTestingCreateSyntheticEstablishedPCB();
        XCTAssertNotEqual(pcb, NULL);
        TFTCPConnection *conn = [[TFTCPConnection alloc] initWithTCPPcb:pcb];
        [conn markActive];
        [conn setInboundDeliveryEnabled:NO];
        struct pbuf *p = pbuf_alloc(PBUF_TRANSPORT, 4, PBUF_RAM);
        XCTAssertNotEqual(p, NULL);
        err_t r = TFTCPConnectionTestingDeliverInboundPbuf(conn, p);
        XCTAssertEqual(r, ERR_MEM);
        pbuf_free(p);
        [conn abort];
    }];
}

- (void)testEnabledBeforeActivation_retriesSameBufferAndDropsWhenNoReader {
    [TFGlobalScheduler.shared packetsPerformSync:^{
        struct tcp_pcb *pcb = TFTCPConnectionTestingCreateSyntheticEstablishedPCB();
        XCTAssertNotEqual(pcb, NULL);
        if (!pcb) return;
        TFTCPConnection *conn = [[TFTCPConnection alloc] initWithTCPPcb:pcb];
        [conn setInboundDeliveryEnabled:YES];
        [conn acknowledgeDeliveredBytes:1];
        struct pbuf *p = pbuf_alloc(PBUF_TRANSPORT, 1, PBUF_RAM);
        XCTAssertNotEqual(p, NULL);
        if (p) {
            memset(p->payload, 'a', 1);
            err_t status = TFTCPConnectionTestingDeliverInboundPbuf(conn, p);
            XCTAssertEqual(status, ERR_MEM);
            if (status == ERR_MEM) {
                [conn markActive];
                status = TFTCPConnectionTestingDeliverInboundPbuf(conn, p);
                XCTAssertEqual(status, ERR_OK);
                if (status != ERR_OK) pbuf_free(p);
            }
        }
        XCTAssertEqual(TFTCPConnectionTestingInflightAckBytes(conn), 0ULL);
        struct pbuf *empty = pbuf_alloc(PBUF_TRANSPORT, 0, PBUF_RAM);
        XCTAssertNotEqual(empty, NULL);
        if (empty) {
            err_t status = TFTCPConnectionTestingDeliverInboundPbuf(conn, empty);
            XCTAssertEqual(status, ERR_OK);
            if (status != ERR_OK) pbuf_free(empty);
        }
        XCTAssertEqual(TFTCPConnectionTestingDeliverInboundPbuf(conn, NULL), ERR_OK);
        XCTAssertEqual(TFTCPConnectionTestingDeliverInboundPbuf(conn, NULL), ERR_OK);
        XCTAssertEqual([conn writeBytes:"x" length:1].status, TFTCPWriteOK);
        [conn abort];
    }];
}

- (void)testAbortFromActivation_discardsQueuedEventsAndReleasesReceiveBuffer {
    XCTestExpectation *terminated = [self expectationWithDescription:@"abort after activation"];
    __block struct pbuf *held = NULL;
    __block TFTCPConnection *connection = nil;
    [TFGlobalScheduler.shared packetsPerformSync:^{
        struct tcp_pcb *pcb = TFTCPConnectionTestingCreateSyntheticEstablishedPCB();
        XCTAssertNotEqual(pcb, NULL);
        if (!pcb) return;
        connection = [[TFTCPConnection alloc] initWithTCPPcb:pcb];
        connection.onActivated = ^(TFTCPConnection *conn) {
            // This first callback waits for the packet batch to finish. Its abort
            // completes before the next callback on the connection's serial queue.
            [TFGlobalScheduler.shared packetsPerformSync:^{ [conn abort]; }];
        };
        connection.onWritableChanged = ^(TFTCPConnection *conn, BOOL writable) {
            XCTFail(@"Stale writable event");
        };
        connection.onReadEOF = ^(TFTCPConnection *conn) { XCTFail(@"Stale EOF"); };
        connection.onReadable = ^(TFTCPConnection *conn, NSData *data) { XCTFail(@"Stale data"); };
        connection.onTerminated = ^(TFTCPConnection *conn, TFTCPConnectionTerminationReason reason) {
            XCTAssertEqual(reason, TFTCPConnectionTerminationReasonAbort);
            [terminated fulfill];
        };
        [connection markActive];
        [connection setInboundDeliveryEnabled:YES];
        XCTAssertEqual([connection writeBytes:"x" length:1].status, TFTCPWriteOK);
        for (int i = 0; i < 2; i++) {
            struct pbuf *p = pbuf_alloc(PBUF_TRANSPORT, 1, PBUF_RAM);
            XCTAssertNotEqual(p, NULL);
            if (!p) break;
            memset(p->payload, 'x', 1);
            if (i == 1) {
                connection.onReadableBytes = ^(TFTCPConnection *conn, const TFBytesSlice *slices,
                                               NSUInteger count, NSUInteger length,
                                               TFTCPReceiveGateCompletion completion) {
                    completion();
                    XCTFail(@"Stale slices");
                };
                pbuf_ref(p); // Hold one independent reference through the cleanup hop.
                held = p;
            }
            err_t status = TFTCPConnectionTestingDeliverInboundPbuf(connection, p);
            XCTAssertEqual(status, ERR_OK);
            if (status != ERR_OK) pbuf_free(p);
        }
        XCTAssertEqual(TFTCPConnectionTestingInflightAckBytes(connection), 1ULL);
        XCTAssertEqual(TFTCPConnectionTestingDeliverInboundPbuf(connection, NULL), ERR_OK);
    }];
    [self waitForExpectations:@[ terminated ] timeout:3];
    [TFGlobalScheduler.shared packetsPerformSync:^{
        XCTAssertFalse(connection.alive);
        [connection abort];
        if (held) XCTAssertEqual(pbuf_free(held), 1);
    }];
}

- (void)testOnReadable_compatibility_deliversPayload {
    XCTestExpectation *exp = [self expectationWithDescription:@"onReadable"];
    __block TFTCPConnection *connRef = nil;
    [TFGlobalScheduler.shared packetsPerformSync:^{
        struct tcp_pcb *pcb = TFTCPConnectionTestingCreateSyntheticEstablishedPCB();
        XCTAssertNotEqual(pcb, NULL);
        connRef = [[TFTCPConnection alloc] initWithTCPPcb:pcb];
        [connRef markActive];
        [connRef setInboundDeliveryEnabled:YES];
        connRef.onReadable = ^(TFTCPConnection *c, NSData *data) {
            XCTAssertEqualObjects(data, [NSData dataWithBytes:"abc" length:3]);
            [exp fulfill];
        };
        struct pbuf *p = pbuf_alloc(PBUF_TRANSPORT, 3, PBUF_RAM);
        XCTAssertNotEqual(p, NULL);
        memcpy(p->payload, "abc", 3);
        err_t r = TFTCPConnectionTestingDeliverInboundPbuf(connRef, p);
        XCTAssertEqual(r, ERR_OK);
    }];
    [self waitForExpectationsWithTimeout:3 handler:nil];
    [TFGlobalScheduler.shared packetsPerformSync:^{
        [connRef abort];
    }];
}

- (void)testOnReadableBytes_completionFreesAndAllowsAck {
    XCTestExpectation *exp = [self expectationWithDescription:@"onReadableBytes"];
    __block TFTCPConnection *connRef = nil;
    [TFGlobalScheduler.shared packetsPerformSync:^{
        struct tcp_pcb *pcb = TFTCPConnectionTestingCreateSyntheticEstablishedPCB();
        XCTAssertNotEqual(pcb, NULL);
        connRef = [[TFTCPConnection alloc] initWithTCPPcb:pcb];
        [connRef markActive];
        [connRef setInboundDeliveryEnabled:YES];
        connRef.onReadableBytes = ^(TFTCPConnection *c, const TFBytesSlice *slices, NSUInteger sliceCount,
                                     NSUInteger totalBytesLength, TFTCPReceiveGateCompletion completion) {
            XCTAssertEqual(totalBytesLength, 2UL);
            XCTAssertEqual(sliceCount, 1UL);
            XCTAssertNotEqual(slices[0].bytes, NULL);
            XCTAssertEqual(slices[0].length, 2UL);
            completion();
            [exp fulfill];
        };
        struct pbuf *p = pbuf_alloc(PBUF_TRANSPORT, 2, PBUF_RAM);
        XCTAssertNotEqual(p, NULL);
        memcpy(p->payload, "xy", 2);
        err_t r = TFTCPConnectionTestingDeliverInboundPbuf(connRef, p);
        XCTAssertEqual(r, ERR_OK);
    }];
    [self waitForExpectationsWithTimeout:3 handler:nil];
    [TFGlobalScheduler.shared packetsPerformSync:^{
        [connRef abort];
    }];
}

- (void)testAcknowledgeDeliveredBytes_withNoInflight_isNoOp {
    [TFGlobalScheduler.shared packetsPerformSync:^{
        struct tcp_pcb *pcb = TFTCPConnectionTestingCreateSyntheticEstablishedPCB();
        XCTAssertNotEqual(pcb, NULL);
        TFTCPConnection *conn = [[TFTCPConnection alloc] initWithTCPPcb:pcb];
        [conn markActive];
        [conn acknowledgeDeliveredBytes:100];
        [conn abort];
    }];
}

- (void)testSyntheticRecvErr_abortsConnection {
    XCTestExpectation *exp = [self expectationWithDescription:@"terminatedAfterRecvErr"];
    exp.assertForOverFulfill = YES;
    __block TFTCPConnection *conn = nil;
    [TFGlobalScheduler.shared packetsPerformSync:^{
        struct tcp_pcb *pcb = TFTCPConnectionTestingCreateSyntheticEstablishedPCB();
        XCTAssertNotEqual(pcb, NULL);
        if (!pcb) return;
        conn = [[TFTCPConnection alloc] initWithTCPPcb:pcb];
        [conn markActive];
        conn.onTerminated = ^(TFTCPConnection *c, TFTCPConnectionTerminationReason reason) {
            XCTAssertEqual(reason, TFTCPConnectionTerminationReasonAbort);
            [exp fulfill];
        };
        struct pbuf *p = pbuf_alloc(PBUF_TRANSPORT, 1, PBUF_RAM);
        if (!p) {
            XCTFail(@"Expected incoming buffer");
            [conn abort];
            return;
        }
        // The registered recv callback owns one reference. Keep a second one
        // so its release can be checked independently of the callback status.
        pbuf_ref(p);
        err_t result = TFTCPConnectionTestingDeliverInboundWithErr(conn, p, ERR_BUF);
        XCTAssertEqual(result, ERR_ABRT);
        XCTAssertEqual(p->ref, 1);
        XCTAssertEqual(pbuf_free(p), 1);
        XCTAssertFalse(conn.alive);
        XCTAssertFalse(TFTCPConnectionTestingHasPCB(conn));
        XCTAssertEqual([conn writeBytes:"x" length:1].status, TFTCPWriteClosed);
        XCTAssertEqual(TFTCPConnectionTestingDeliverInboundWithErr(conn, NULL, ERR_BUF), ERR_ARG);
        [conn abort];
    }];
    [self waitForExpectations:@[ exp ] timeout:3];
    XCTAssertFalse(conn.alive);
}

- (void)testSyntheticFIN_invokesReadEOF {
    XCTestExpectation *exp = [self expectationWithDescription:@"readEOF"];
    __block TFTCPConnection *connRef = nil;
    [TFGlobalScheduler.shared packetsPerformSync:^{
        struct tcp_pcb *pcb = TFTCPConnectionTestingCreateSyntheticEstablishedPCB();
        XCTAssertNotEqual(pcb, NULL);
        connRef = [[TFTCPConnection alloc] initWithTCPPcb:pcb];
        [connRef markActive];
        connRef.onReadEOF = ^(TFTCPConnection *c) {
            [exp fulfill];
        };
        err_t r = TFTCPConnectionTestingDeliverInboundPbuf(connRef, NULL);
        XCTAssertEqual(r, ERR_OK);
    }];
    [self waitForExpectationsWithTimeout:3 handler:nil];
    [TFGlobalScheduler.shared packetsPerformSync:^{
        [connRef abort];
    }];
}

- (void)testOnReadableBytes_partialThenFullAck_clearsInflight {
    XCTestExpectation *exp = [self expectationWithDescription:@"readable"];
    __block TFTCPConnection *connRef = nil;
    [TFGlobalScheduler.shared packetsPerformSync:^{
        struct tcp_pcb *pcb = TFTCPConnectionTestingCreateSyntheticEstablishedPCB();
        XCTAssertNotEqual(pcb, NULL);
        connRef = [[TFTCPConnection alloc] initWithTCPPcb:pcb];
        [connRef markActive];
        [connRef setInboundDeliveryEnabled:YES];
        connRef.onReadableBytes = ^(TFTCPConnection *c, const TFBytesSlice *slices, NSUInteger sliceCount,
                                     NSUInteger totalBytesLength, TFTCPReceiveGateCompletion completion) {
            (void)c;
            (void)slices;
            (void)sliceCount;
            XCTAssertEqual(totalBytesLength, 4UL);
            completion();
            [exp fulfill];
        };
        struct pbuf *p = pbuf_alloc(PBUF_TRANSPORT, 4, PBUF_RAM);
        XCTAssertNotEqual(p, NULL);
        memcpy(p->payload, "abcd", 4);
        XCTAssertEqual(TFTCPConnectionTestingDeliverInboundPbuf(connRef, p), ERR_OK);
    }];
    [self waitForExpectationsWithTimeout:3 handler:nil];

    [TFGlobalScheduler.shared packetsPerformSync:^{
        XCTAssertEqual(TFTCPConnectionTestingInflightAckBytes(connRef), 4ULL);
        [connRef acknowledgeDeliveredBytes:2];
        XCTAssertEqual(TFTCPConnectionTestingInflightAckBytes(connRef), 2ULL);
        [connRef acknowledgeDeliveredBytes:2];
        XCTAssertEqual(TFTCPConnectionTestingInflightAckBytes(connRef), 0ULL);
        [connRef abort];
    }];
}

- (void)testOnReadableBytes_overAck_clampsToInflight {
    XCTestExpectation *exp = [self expectationWithDescription:@"readable"];
    __block TFTCPConnection *connRef = nil;
    [TFGlobalScheduler.shared packetsPerformSync:^{
        struct tcp_pcb *pcb = TFTCPConnectionTestingCreateSyntheticEstablishedPCB();
        XCTAssertNotEqual(pcb, NULL);
        connRef = [[TFTCPConnection alloc] initWithTCPPcb:pcb];
        [connRef markActive];
        [connRef setInboundDeliveryEnabled:YES];
        connRef.onReadableBytes = ^(TFTCPConnection *c, const TFBytesSlice *slices, NSUInteger sliceCount,
                                     NSUInteger totalBytesLength, TFTCPReceiveGateCompletion completion) {
            (void)c;
            (void)slices;
            (void)sliceCount;
            (void)totalBytesLength;
            completion();
            [exp fulfill];
        };
        struct pbuf *p = pbuf_alloc(PBUF_TRANSPORT, 3, PBUF_RAM);
        XCTAssertNotEqual(p, NULL);
        memcpy(p->payload, "xyz", 3);
        XCTAssertEqual(TFTCPConnectionTestingDeliverInboundPbuf(connRef, p), ERR_OK);
    }];
    [self waitForExpectationsWithTimeout:3 handler:nil];

    [TFGlobalScheduler.shared packetsPerformSync:^{
        XCTAssertEqual(TFTCPConnectionTestingInflightAckBytes(connRef), 3ULL);
        [connRef acknowledgeDeliveredBytes:100];
        XCTAssertEqual(TFTCPConnectionTestingInflightAckBytes(connRef), 0ULL);
        [connRef abort];
    }];
}

- (void)testOnReadableBytes_doubleCompletion_isSafe {
    XCTestExpectation *exp = [self expectationWithDescription:@"readable"];
    __block TFTCPConnection *connRef = nil;
    [TFGlobalScheduler.shared packetsPerformSync:^{
        struct tcp_pcb *pcb = TFTCPConnectionTestingCreateSyntheticEstablishedPCB();
        XCTAssertNotEqual(pcb, NULL);
        connRef = [[TFTCPConnection alloc] initWithTCPPcb:pcb];
        [connRef markActive];
        [connRef setInboundDeliveryEnabled:YES];
        connRef.onReadableBytes = ^(TFTCPConnection *c, const TFBytesSlice *slices, NSUInteger sliceCount,
                                     NSUInteger totalBytesLength, TFTCPReceiveGateCompletion completion) {
            (void)c;
            (void)slices;
            (void)sliceCount;
            (void)totalBytesLength;
            completion();
            completion(); // programmer error; must not double-free
            [exp fulfill];
        };
        struct pbuf *p = pbuf_alloc(PBUF_TRANSPORT, 1, PBUF_RAM);
        XCTAssertNotEqual(p, NULL);
        memset(p->payload, 'z', 1);
        XCTAssertEqual(TFTCPConnectionTestingDeliverInboundPbuf(connRef, p), ERR_OK);
    }];
    [self waitForExpectationsWithTimeout:3 handler:nil];
    // Allow both completion hops to drain on packetsQueue.
    [TFGlobalScheduler.shared packetsPerformSync:^{
        [connRef abort];
    }];
}

- (void)testInboundBeforeMarkActive_returnsErrMem {
    [TFGlobalScheduler.shared packetsPerformSync:^{
        struct tcp_pcb *pcb = TFTCPConnectionTestingCreateSyntheticEstablishedPCB();
        XCTAssertNotEqual(pcb, NULL);
        TFTCPConnection *conn = [[TFTCPConnection alloc] initWithTCPPcb:pcb];
        // New + recvEnabled default NO
        struct pbuf *p = pbuf_alloc(PBUF_TRANSPORT, 2, PBUF_RAM);
        XCTAssertNotEqual(p, NULL);
        err_t r = TFTCPConnectionTestingDeliverInboundPbuf(conn, p);
        XCTAssertEqual(r, ERR_MEM);
        pbuf_free(p);
        [conn abort];
    }];
}

@end
