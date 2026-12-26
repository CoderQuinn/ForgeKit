//
//  TFTCPConnectionPublicAPITests+Lifecycle.m
//  TunForgeCoreTests — lifecycle, activation, termination
//

#import "lwip/tcp.h"
#import "TFTCPConnectionPublicAPITests.h"
#import "TunForgeCore.h"
#import "TFTCPConnectionTestingAPI.h"
#import "TFQueueHelpers.h"

@implementation TFTCPConnectionPublicAPITests (Lifecycle)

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
        // The PCB still owns the weak bridge. Its registered poll must reclaim
        // the orphan and tell lwIP that the PCB is no longer safe to touch.
        if (!pcb->poll) {
            tcp_abort(pcb);
            XCTFail(@"Missing orphan cleanup callback");
            return;
        }
        err_t result = pcb->poll(pcb->callback_arg, pcb);
        XCTAssertEqual(result, ERR_ABRT);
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
    }];
    [self waitForExpectationsWithTimeout:3 handler:nil];
    XCTAssertEqual(fireCount, 1);
    [TFGlobalScheduler.shared packetsPerformSync:^{
        [connRef abort];
    }];
}

- (void)testNewStateTimeout_abortsWithoutMarkActive {
    XCTestExpectation *exp = [self expectationWithDescription:@"newTimeout"];
    __block TFTCPConnection *connRef = nil;
    [TFGlobalScheduler.shared packetsPerformSync:^{
        struct tcp_pcb *pcb = TFTCPConnectionTestingCreateSyntheticEstablishedPCB();
        XCTAssertNotEqual(pcb, NULL);
        connRef = [[TFTCPConnection alloc] initWithTCPPcb:pcb];
        connRef.onTerminated = ^(TFTCPConnection *c, TFTCPConnectionTerminationReason reason) {
            (void)c;
            XCTAssertEqual(reason, TFTCPConnectionTerminationReasonAbort);
            [exp fulfill];
        };
        TFTCPConnectionTestingAccelerateNewStateTimeout(connRef);
        err_t r = TFTCPConnectionTestingTriggerPoll(connRef);
        XCTAssertEqual(r, ERR_OK);
    }];
    [self waitForExpectationsWithTimeout:3 handler:nil];
    XCTAssertFalse(connRef.alive);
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
