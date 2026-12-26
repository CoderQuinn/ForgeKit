//
//  TFTCPConnectionPublicAPITests+Lifecycle.m
//  TunForgeCoreTests — lifecycle, activation, termination
//

#import "lwip/priv/tcp_priv.h"
#import "TFTCPConnectionPublicAPITests.h"
#import "TunForgeCore.h"
#import "TFTCPConnectionTestingAPI.h"
#import "TFQueueHelpers.h"
#import "TFIPPacketTestHelpers.h"

// Test-only declarations for late transport events and callback detachment.
@interface TFTCPConnection (LifecycleTests)
@property (nonatomic, assign) struct tcp_pcb *pcb;
- (void)clearCallbackLocked;
- (void)notifyActiveOnceLocked;
- (void)receivedPcbDestroyed;
- (void)terminateLocked:(TFTCPConnectionTerminationReason)reason;
- (err_t)tryGracefulCloseLocked;
@end

static struct tcp_pcb *TFActivePCBOnPort(u16_t port) {
    for (struct tcp_pcb *pcb = tcp_active_pcbs; pcb; pcb = pcb->next) {
        if (pcb->local_port == port) return pcb;
    }
    return NULL;
}

@implementation TFTCPConnectionPublicAPITests (Lifecycle)

- (void)testDefaultConstructionRejectsMissingPCB {
    // Dynamic Objective-C clients can still send +new despite NS_UNAVAILABLE.
    Class wrapper = TFTCPConnection.class;
#if defined(NS_BLOCK_ASSERTIONS)
    XCTAssertNil([wrapper new]);
#else
    XCTAssertThrowsSpecificNamed([wrapper new], NSException,
                                 NSInternalInconsistencyException);
#endif
}

- (void)testForeignAndMissingCallbackContextsCannotMutateEitherConnection {
    [TFGlobalScheduler.shared packetsPerformSync:^{
        struct tcp_pcb *first = TFTCPConnectionTestingCreateSyntheticEstablishedPCB();
        struct tcp_pcb *second = TFTCPConnectionTestingCreateSyntheticEstablishedPCB();
        if (!first || !second) {
            if (first) tcp_abort(first);
            if (second) tcp_abort(second);
            XCTFail(@"Expected two independent connections");
            return;
        }
        TFTCPConnection *a = [[TFTCPConnection alloc] initWithTCPPcb:first];
        TFTCPConnection *b = [[TFTCPConnection alloc] initWithTCPPcb:second];
        [a markActive];
        [b markActive];
        if (first->recv && first->sent && first->poll && first->errf) {
            // A late segment with the wrong owner must release the transferred
            // reference, without accepting the payload or aborting either host.
            struct pbuf *p = pbuf_alloc(PBUF_TRANSPORT, 1, PBUF_RAM);
            XCTAssertNotEqual(p, NULL);
            if (p) {
                pbuf_ref(p);
                err_t status = first->recv(first->callback_arg, second, p, ERR_OK);
                XCTAssertEqual(status, ERR_OK);
                if (status == ERR_MEM) pbuf_free(p);
                XCTAssertEqual(pbuf_free(p), 1);
            }
            // An error for a different PCB did not abort either transport.
            XCTAssertEqual(first->recv(first->callback_arg, second, NULL, ERR_BUF), ERR_OK);
            XCTAssertEqual(first->poll(NULL, NULL), ERR_OK);
            XCTAssertEqual(first->sent(first->callback_arg, second, 1), ERR_OK);
            XCTAssertEqual(first->poll(first->callback_arg, second), ERR_OK);
            first->errf(NULL, ERR_RST);
            // A well-formed Objective-C object, but not a callback bridge.
            first->errf((__bridge void *)b, ERR_ABRT);
            XCTAssertTrue(a.alive);
            XCTAssertTrue(b.alive);
            XCTAssertFalse(a.writable);
            XCTAssertFalse(b.writable);
        } else {
            XCTFail(@"Missing registered TCP callbacks");
        }
        [a abort];
        [b abort];
    }];
}

- (void)testTerminalEventDetachesLiveTransportAndRejectsLateNotifications {
    XCTestExpectation *terminated = [self expectationWithDescription:@"terminated once"];
    terminated.assertForOverFulfill = YES;
    [TFGlobalScheduler.shared packetsPerformSync:^{
        struct tcp_pcb *pcb = TFTCPConnectionTestingCreateSyntheticEstablishedPCB();
        XCTAssertNotEqual(pcb, NULL);
        if (!pcb) return;
        TFTCPConnection *conn = [[TFTCPConnection alloc] initWithTCPPcb:pcb];
        conn.onTerminated = ^(TFTCPConnection *c, TFTCPConnectionTerminationReason reason) {
            XCTAssertEqual(reason, TFTCPConnectionTerminationReasonReset);
            [terminated fulfill];
        };
        [conn markActive];
        [conn terminateLocked:TFTCPConnectionTerminationReasonReset];
        XCTAssertFalse(conn.alive);
        XCTAssertEqual(pcb->callback_arg, NULL);
        XCTAssertEqual(pcb->recv, NULL);
        XCTAssertEqual(pcb->sent, NULL);
        XCTAssertEqual(pcb->poll, NULL);
        XCTAssertEqual(pcb->errf, NULL);
        XCTAssertEqual([conn tryGracefulCloseLocked], ERR_OK);
        [conn terminateLocked:TFTCPConnectionTerminationReasonAbort];
        conn.pcb = NULL;
        tcp_abort(pcb);
    }];
    [self waitForExpectations:@[ terminated ] timeout:3];
}

- (void)testCloseAndCloseRetryAfterTransportDetachment {
    XCTestExpectation *closed = [self expectationWithDescription:@"both close paths finish"];
    closed.expectedFulfillmentCount = 2;
    closed.assertForOverFulfill = YES;
    [TFGlobalScheduler.shared packetsPerformSync:^{
        for (int retry = 0; retry < 2; retry++) {
            struct tcp_pcb *pcb = TFTCPConnectionTestingCreateSyntheticEstablishedPCB();
            XCTAssertNotEqual(pcb, NULL);
            if (!pcb) return;
            TFTCPConnection *conn = [[TFTCPConnection alloc] initWithTCPPcb:pcb];
            [conn markActive];
            conn.onTerminated = ^(TFTCPConnection *c, TFTCPConnectionTerminationReason reason) {
                XCTAssertEqual(reason, TFTCPConnectionTerminationReasonClose);
                [closed fulfill];
            };
            // Return ownership to lwIP first, as during transport teardown.
            [conn clearCallbackLocked];
            conn.pcb = NULL;
            tcp_abort(pcb);
            if (retry) {
                XCTAssertEqual([conn tryGracefulCloseLocked], ERR_OK);
            } else {
                [conn gracefulClose];
            }
            XCTAssertFalse(conn.alive);
            XCTAssertFalse(TFTCPConnectionTestingHasPCB(conn));
            [conn abort];
        }
    }];
    [self waitForExpectations:@[ closed ] timeout:3];
}

- (void)testAbortFromFirstWritableHintSuppressesQueuedActivationAndPeerAck {
    XCTestExpectation *terminated = [self expectationWithDescription:@"cancelled before activation delivery"];
    __block TFTCPConnection *connection = nil;
    [TFGlobalScheduler.shared packetsPerformSync:^{
        struct tcp_pcb *pcb = TFTCPConnectionTestingCreateSyntheticEstablishedPCB();
        XCTAssertNotEqual(pcb, NULL);
        if (!pcb) return;
        connection = [[TFTCPConnection alloc] initWithTCPPcb:pcb];
        connection.onWritableChanged = ^(TFTCPConnection *c, BOOL writable) {
            XCTAssertTrue(writable);
            [TFGlobalScheduler.shared packetsPerformSync:^{ [c abort]; }];
        };
        connection.onActivated = ^(TFTCPConnection *c) { XCTFail(@"Stale activation"); };
        connection.onSentBytes = ^(TFTCPConnection *c, NSUInteger bytes) { XCTFail(@"Stale ACK"); };
        connection.onTerminated = ^(TFTCPConnection *c, TFTCPConnectionTerminationReason reason) {
            XCTAssertEqual(reason, TFTCPConnectionTerminationReasonAbort);
            [terminated fulfill];
        };
        // The hint runs first and blocks on the packet queue until this whole
        // batch finishes. Both later callbacks must observe termination.
        XCTAssertEqual(TFTCPConnectionTestingTriggerPoll(connection), ERR_OK);
        [connection markActive];
        XCTAssertEqual([connection writeBytes:"x" length:1].status, TFTCPWriteOK);
        if (!connection.pcb) return;
        XCTAssertNotEqual(pcb->unacked, NULL);
        NSData *ack = TFIPPacketMakeTCPSegment(lwip_ntohl(pcb->remote_ip.addr),
                                               lwip_ntohl(pcb->local_ip.addr),
                                               pcb->remote_port, pcb->local_port,
                                               pcb->rcv_nxt, pcb->snd_nxt, TCP_ACK, 65535);
        [[TFIPStack defaultStack] inputPacket:ack];
        XCTAssertTrue(connection.alive);
        if (connection.pcb) XCTAssertEqual(connection.pcb->unacked, NULL);
    }];
    [self waitForExpectations:@[ terminated ] timeout:3];
    [TFGlobalScheduler.shared packetsPerformSync:^{ [connection abort]; }];
}

- (void)testInit_exposesNonNilInfo {
    [TFGlobalScheduler.shared packetsPerformSync:^{
        struct tcp_pcb *pcb = TFTCPConnectionTestingCreateSyntheticEstablishedPCB();
        XCTAssertNotEqual(pcb, NULL);
        TFTCPConnection *conn = [[TFTCPConnection alloc] initWithTCPPcb:pcb];
        XCTAssertNotNil(conn.info);
        XCTAssertTrue(conn.info.srcPort > 0);
        [conn abort];
    }];
}

- (void)testAliveWritable_initialState {
    [TFGlobalScheduler.shared packetsPerformSync:^{
        struct tcp_pcb *pcb = TFTCPConnectionTestingCreateSyntheticEstablishedPCB();
        XCTAssertNotEqual(pcb, NULL);
        TFTCPConnection *conn = [[TFTCPConnection alloc] initWithTCPPcb:pcb];
        XCTAssertTrue(conn.alive);
        XCTAssertFalse(conn.writable);
        [conn abort];
    }];
}

- (void)testMarkActive_secondCallIsIgnored {
    [TFGlobalScheduler.shared packetsPerformSync:^{
        struct tcp_pcb *pcb = TFTCPConnectionTestingCreateSyntheticEstablishedPCB();
        XCTAssertNotEqual(pcb, NULL);
        TFTCPConnection *conn = [[TFTCPConnection alloc] initWithTCPPcb:pcb];
        [conn markActive];
        XCTAssertTrue(conn.alive);
        [conn markActive];
        XCTAssertTrue(conn.alive);
        [conn abort];
    }];
}

- (void)testGracefulClose_invokesOnTerminated {
    XCTestExpectation *exp = [self expectationWithDescription:@"terminated"];
    __block TFTCPConnection *connRef = nil;
    [TFGlobalScheduler.shared packetsPerformSync:^{
        struct tcp_pcb *pcb = TFTCPConnectionTestingCreateSyntheticEstablishedPCB();
        XCTAssertNotEqual(pcb, NULL);
        connRef = [[TFTCPConnection alloc] initWithTCPPcb:pcb];
        [connRef markActive];
        connRef.onTerminated = ^(TFTCPConnection *c, TFTCPConnectionTerminationReason reason) {
            XCTAssertTrue(c == connRef);
            XCTAssertEqual(reason, TFTCPConnectionTerminationReasonClose);
            [exp fulfill];
        };
        [connRef gracefulClose];
    }];
    [self waitForExpectationsWithTimeout:3 handler:nil];
}

- (void)testAbort_invokesOnTerminatedWithAbortReason {
    XCTestExpectation *exp = [self expectationWithDescription:@"aborted"];
    __block TFTCPConnection *connRef = nil;
    [TFGlobalScheduler.shared packetsPerformSync:^{
        struct tcp_pcb *pcb = TFTCPConnectionTestingCreateSyntheticEstablishedPCB();
        XCTAssertNotEqual(pcb, NULL);
        connRef = [[TFTCPConnection alloc] initWithTCPPcb:pcb];
        [connRef markActive];
        connRef.onTerminated = ^(TFTCPConnection *c, TFTCPConnectionTerminationReason reason) {
            XCTAssertTrue(c == connRef);
            XCTAssertEqual(reason, TFTCPConnectionTerminationReasonAbort);
            [exp fulfill];
        };
        [connRef abort];
    }];
    [self waitForExpectationsWithTimeout:3 handler:nil];
}

- (void)testResetError_terminatesOnceAndRepeatedTeardownIsNoOp {
    XCTestExpectation *exp = [self expectationWithDescription:@"reset"];
    exp.assertForOverFulfill = YES;
    __block NSInteger terminationCount = 0;
    __block TFTCPConnection *connRef = nil;

    [TFGlobalScheduler.shared packetsPerformSync:^{
        struct tcp_pcb *pcb = TFTCPConnectionTestingCreateSyntheticEstablishedPCB();
        XCTAssertNotEqual(pcb, NULL);
        connRef = [[TFTCPConnection alloc] initWithTCPPcb:pcb];
        [connRef markActive];
        connRef.onTerminated = ^(TFTCPConnection *c, TFTCPConnectionTerminationReason reason) {
            XCTAssertTrue(c == connRef);
            terminationCount++;
            XCTAssertEqual(reason, TFTCPConnectionTerminationReasonReset);
            [exp fulfill];
        };

        XCTAssertEqual(TFTCPConnectionTestingTriggerError(connRef, ERR_RST), ERR_OK);
        XCTAssertFalse(connRef.alive);
        XCTAssertFalse(TFTCPConnectionTestingHasPCB(connRef));

        [connRef abort];
        [connRef gracefulClose];
        [connRef shutdownWrite];
        XCTAssertEqual(TFTCPConnectionTestingTriggerError(connRef, ERR_RST), ERR_ARG);
    }];

    [self waitForExpectationsWithTimeout:3 handler:nil];
    XCTAssertEqual(terminationCount, 1);
}

- (void)testLwIPDestroysActivePCB_beforeReportingAbort {
    XCTestExpectation *terminated = [self expectationWithDescription:@"destroyed once"];
    terminated.assertForOverFulfill = YES;
    [TFGlobalScheduler.shared packetsPerformSync:^{
        struct tcp_pcb *pcb = TFTCPConnectionTestingCreateSyntheticEstablishedPCB();
        XCTAssertNotEqual(pcb, NULL);
        if (!pcb) return;
        TFTCPConnection *conn = [[TFTCPConnection alloc] initWithTCPPcb:pcb];
        [conn markActive];
        conn.onTerminated = ^(TFTCPConnection *c, TFTCPConnectionTerminationReason reason) {
            XCTAssertEqual(reason, TFTCPConnectionTerminationReasonDestroyed);
            [terminated fulfill];
        };

        // lwIP releases the ext-arg before invoking tcp_err. Keep the wrapper alive
        // across both callbacks and never use the PCB after tcp_abort.
        tcp_abort(pcb);
        XCTAssertFalse(conn.alive);
        XCTAssertFalse(TFTCPConnectionTestingHasPCB(conn));
        [conn receivedPcbDestroyed];
        [conn markActive];
        [conn acknowledgeDeliveredBytes:1];
        [conn gracefulClose];
        [conn abort];
        XCTAssertEqual([conn writeBytes:"x" length:1].status, TFTCPWriteClosed);
    }];
    [self waitForExpectations:@[ terminated ] timeout:3];
}

- (void)testPollReclaimsOrphanAfterActiveHostDropsConnection {
    [TFGlobalScheduler.shared packetsPerformSync:^{
        struct tcp_pcb *pcb = TFTCPConnectionTestingCreateSyntheticEstablishedPCB();
        XCTAssertNotEqual(pcb, NULL);
        if (!pcb) return;
        const u16_t port = pcb->local_port;
        __weak TFTCPConnection *host;
        @autoreleasepool {
            TFTCPConnection *conn = [[TFTCPConnection alloc] initWithTCPPcb:pcb];
            host = conn;
            [conn markActive];
        }
        XCTAssertNil(host);
        if (host) {
            [host abort];
            return;
        }
        // Reacquire from lwIP after the host drops the wrapper. The PCB owns
        // the weak bridge until the registered poll reclaims this orphan.
        pcb = TFActivePCBOnPort(port);
        XCTAssertNotEqual(pcb, NULL);
        if (!pcb) return;
        if (!pcb->poll) {
            tcp_err(pcb, NULL);
            tcp_abort(pcb);
            XCTFail(@"Missing orphan cleanup callback");
            return;
        }
        err_t result = pcb->poll(pcb->callback_arg, pcb);
        XCTAssertEqual(result, ERR_ABRT);
        XCTAssertEqual(TFActivePCBOnPort(port), NULL);
    }];
}

- (void)testOnActivated_firesOnceAfterMarkActive {
    XCTestExpectation *exp = [self expectationWithDescription:@"activated"];
    __block NSInteger fireCount = 0;
    __block TFTCPConnection *connRef = nil;
    [TFGlobalScheduler.shared packetsPerformSync:^{
        struct tcp_pcb *pcb = TFTCPConnectionTestingCreateSyntheticEstablishedPCB();
        XCTAssertNotEqual(pcb, NULL);
        connRef = [[TFTCPConnection alloc] initWithTCPPcb:pcb];
        connRef.onActivated = ^(TFTCPConnection *c) {
            fireCount++;
            [exp fulfill];
        };
        [connRef markActive];
        [connRef notifyActiveOnceLocked];
    }];
    [self waitForExpectationsWithTimeout:3 handler:nil];
    XCTAssertEqual(fireCount, 1);
    [TFGlobalScheduler.shared packetsPerformSync:^{
        [connRef abort];
    }];
}

- (void)testNewStateTimeout_abortsWithoutMarkActive {
    XCTestExpectation *exp = [self expectationWithDescription:@"newTimeout"];
    exp.assertForOverFulfill = YES;
    __block TFTCPConnection *conn = nil;
    [TFGlobalScheduler.shared packetsPerformSync:^{
        struct tcp_pcb *pcb = TFTCPConnectionTestingCreateSyntheticEstablishedPCB();
        XCTAssertNotEqual(pcb, NULL);
        if (!pcb) return;
        u16_t port = pcb->local_port;
        conn = [[TFTCPConnection alloc] initWithTCPPcb:pcb];
        conn.onTerminated = ^(TFTCPConnection *c, TFTCPConnectionTerminationReason reason) {
            XCTAssertEqual(reason, TFTCPConnectionTerminationReasonAbort);
            [exp fulfill];
        };
        XCTAssertEqual(TFActivePCBOnPort(port), pcb);
        TFTCPConnectionTestingAccelerateNewStateTimeout(conn);
        XCTAssertEqual(TFTCPConnectionTestingTriggerPoll(conn), ERR_ABRT);
        XCTAssertFalse(conn.alive);
        XCTAssertFalse(TFTCPConnectionTestingHasPCB(conn));
        XCTAssertEqual(TFActivePCBOnPort(port), NULL);
        XCTAssertEqual(TFTCPConnectionTestingTriggerPoll(conn), ERR_ARG);
        [conn abort];
    }];
    [self waitForExpectations:@[ exp ] timeout:3];
    XCTAssertFalse(conn.alive);
}

- (void)testOnActivated_runsOnPerConnectionQueueNotConnectionsQueue {
    XCTestExpectation *exp = [self expectationWithDescription:@"activatedQueue"];
    __block BOOL onConnections = YES;
    __block BOOL onPackets = YES;
    __block TFTCPConnection *connRef = nil;
    [TFGlobalScheduler.shared packetsPerformSync:^{
        struct tcp_pcb *pcb = TFTCPConnectionTestingCreateSyntheticEstablishedPCB();
        XCTAssertNotEqual(pcb, NULL);
        connRef = [[TFTCPConnection alloc] initWithTCPPcb:pcb];
        connRef.onActivated = ^(TFTCPConnection *c) {
            (void)c;
            onConnections = TFIsOnQueue(TFGetConnectionsQueueKey());
            onPackets = TFIsOnQueue(TFGetPacketsQueueKey());
            [exp fulfill];
        };
        [connRef markActive];
    }];
    [self waitForExpectationsWithTimeout:3 handler:nil];
    XCTAssertFalse(onConnections);
    XCTAssertFalse(onPackets);
    [TFGlobalScheduler.shared packetsPerformSync:^{
        [connRef abort];
    }];
}

- (void)testGracefulClose_clearsPCBPointer {
    XCTestExpectation *exp = [self expectationWithDescription:@"terminated"];
    __block TFTCPConnection *connRef = nil;
    [TFGlobalScheduler.shared packetsPerformSync:^{
        struct tcp_pcb *pcb = TFTCPConnectionTestingCreateSyntheticEstablishedPCB();
        XCTAssertNotEqual(pcb, NULL);
        connRef = [[TFTCPConnection alloc] initWithTCPPcb:pcb];
        [connRef markActive];
        XCTAssertTrue(TFTCPConnectionTestingHasPCB(connRef));
        connRef.onTerminated = ^(TFTCPConnection *c, TFTCPConnectionTerminationReason reason) {
            (void)c;
            XCTAssertEqual(reason, TFTCPConnectionTerminationReasonClose);
            [exp fulfill];
        };
        [connRef gracefulClose];
        XCTAssertFalse(TFTCPConnectionTestingHasPCB(connRef));
    }];
    [self waitForExpectationsWithTimeout:3 handler:nil];
}

@end
