//
//  TFGlobalSchedulerTests.m
//  TunForgeCoreTests — queue-specific key binding and re-entrant sync safety
//

#import <XCTest/XCTest.h>

#import "TunForgeCore.h"
#import "TFQueueHelpers.h"
#import "TFTCPConnectionTestEnvironment.h"
#import "lwip/sys.h"
#import "tf_lwip_log.h"

@interface TFGlobalSchedulerTests : XCTestCase
@end

@interface TFGlobalScheduler (TunForgeCoreTests)
- (instancetype)initPrivate;
@end

@implementation TFGlobalSchedulerTests

- (void)setUp {
    [super setUp];
    [TFTCPConnectionTestEnvironment installOnce];
}

- (void)testPacketsQueueKey_isBoundInsidePacketsPerform {
    __block BOOL onQueueInside = NO;
    [TFGlobalScheduler.shared packetsPerformSync:^{
        onQueueInside = TFIsOnQueue(TFGetPacketsQueueKey());
    }];
    XCTAssertTrue(onQueueInside, @"packets key must be bound to packetsQueue");
}

- (void)testConnectionsQueueKey_isBoundInsideConnectionsPerform {
    __block BOOL onQueueInside = NO;
    [TFGlobalScheduler.shared connectionsPerformSync:^{
        onQueueInside = TFIsOnQueue(TFGetConnectionsQueueKey());
    }];
    XCTAssertTrue(onQueueInside, @"connections key must be bound to connectionsQueue");
}

- (void)testConnectionsAsync_serializesAndReentersOnlyItsOwnQueue {
    TFGlobalScheduler *scheduler = TFGlobalScheduler.shared;
    __block NSInteger step = 0;
    [scheduler connectionsPerformAsync:^{
        TFAssertOnQueue(TFGetConnectionsQueueKey(), __func__, __FILE__, __LINE__);
        XCTAssertTrue(TFIsOnQueue(TFGetConnectionsQueueKey()));
        XCTAssertFalse(TFIsOnQueue(TFGetPacketsQueueKey()));
        [scheduler connectionsPerformAsync:^{ step++; }];
        XCTAssertEqual(step, 1);
        step++;
    }];
    [scheduler connectionsPerformSync:^{ XCTAssertEqual(step, 2); }];
}

- (void)testLwIPJiffiesUseThePacketClock {
    [TFGlobalScheduler.shared packetsPerformSync:^{
        TFAssertOnQueue(TFGetPacketsQueueKey(), __func__, __FILE__, __LINE__);
        u32_t before = sys_now();
        u32_t ticks = sys_jiffies();
        // Unsigned differences also work across the millisecond counter wrap.
        XCTAssertLessThanOrEqual(ticks - before, sys_now() - before);
    }];
}

- (void)testLogging_coreAndLwIPLevelsAreIndependentAcrossInitialization {
    [TFGlobalScheduler.shared packetsPerformSync:^{
        TFTunForgeLogLevel coreLevel = [TFTunForgeLog level];
        tf_lwip_log_level_t lwipLevel = tf_log_get_level();
        @try {
            [TFTunForgeLog setLevel:TFTunForgeLogLevelDebug];
            tf_log_set_level(TF_LWIP_LOG_LEVEL_OFF);
            [TFTunForgeLog initializeLogging];
            XCTAssertEqual([TFTunForgeLog level], TFTunForgeLogLevelDebug);
            XCTAssertEqual(tf_log_get_level(), TF_LWIP_LOG_LEVEL_OFF);
            lwip_platform_log("suppressed while off");
            [TFTunForgeLog debug:@"packet"];
            [TFTunForgeLog info:@"connected"];
            [TFTunForgeLog warn:@"delayed"];
            [TFTunForgeLog error:@"disconnected"];

            [TFTunForgeLog setLevel:TFTunForgeLogLevelOff];
            [TFTunForgeLog error:@"suppressed while off"];
            tf_log_set_level(TF_LWIP_LOG_LEVEL_INFO);
            lwip_platform_log("packet %s, %u bytes", "ACK", 40u);
            XCTAssertEqual([TFTunForgeLog level], TFTunForgeLogLevelOff);
            XCTAssertEqual(tf_log_get_level(), TF_LWIP_LOG_LEVEL_INFO);
        } @finally {
            tf_log_set_level(lwipLevel);
            [TFTunForgeLog setLevel:coreLevel];
        }
    }];
}

- (void)testNestedPacketsPerformSync_doesNotDeadlock {
    __block NSInteger depth = 0;
    [TFGlobalScheduler.shared packetsPerformSync:^{
        depth++;
        // Re-entrant sync on the same serial queue must run inline (no dispatch_sync).
        [TFGlobalScheduler.shared packetsPerformSync:^{
            depth++;
        }];
    }];
    XCTAssertEqual(depth, 2);
}

- (void)testNestedConnectionsPerformSync_doesNotDeadlock {
    __block NSInteger depth = 0;
    [TFGlobalScheduler.shared connectionsPerformSync:^{
        depth++;
        [TFGlobalScheduler.shared connectionsPerformSync:^{
            depth++;
        }];
    }];
    XCTAssertEqual(depth, 2);
}

- (void)testOffQueue_isNotReportedOnQueue {
    XCTAssertFalse(TFIsOnQueue(TFGetPacketsQueueKey()),
                   @"test thread must not be reported as on packetsQueue");
    XCTAssertFalse(TFIsOnQueue(TFGetConnectionsQueueKey()),
                   @"test thread must not be reported as on connectionsQueue");
}

- (void)testPacketsPerformAsync_onPacketsQueue_runsInline {
    __block NSInteger order = 0;
    __block NSInteger asyncSaw = 0;
    [TFGlobalScheduler.shared packetsPerformSync:^{
        order = 1;
        [TFGlobalScheduler.shared packetsPerformAsync:^{
            // Already on packetsQueue → fast path runs inline before async returns.
            asyncSaw = order;
            order = 2;
        }];
        XCTAssertEqual(asyncSaw, 1);
        XCTAssertEqual(order, 2);
    }];
}

- (void)testConfigure_nilPacketsQueue_throwsWithoutLeavingPartialConfiguration {
    TFGlobalScheduler *scheduler = [[TFGlobalScheduler alloc] initPrivate];
    dispatch_queue_t connectionsQueue =
        dispatch_queue_create("com.tunforge.tests.validation.connections", DISPATCH_QUEUE_SERIAL);
    dispatch_queue_t nilQueue = NULL;

    XCTAssertThrowsSpecificNamed([scheduler configureWithPacketsQueue:nilQueue
                                                     connectionsQueue:connectionsQueue],
                                 NSException,
                                 NSInvalidArgumentException);

    dispatch_queue_t packetsQueue =
        dispatch_queue_create("com.tunforge.tests.validation.packets", DISPATCH_QUEUE_SERIAL);
    [scheduler configureWithPacketsQueue:packetsQueue connectionsQueue:connectionsQueue];

    __block BOOL ranOnPacketsQueue = NO;
    [scheduler packetsPerformSync:^{
        ranOnPacketsQueue = TFIsOnQueue(TFGetPacketsQueueKey());
    }];
    XCTAssertTrue(ranOnPacketsQueue);
}

- (void)testConfigure_nilConnectionsQueue_throwsWithoutLeavingPartialConfiguration {
    TFGlobalScheduler *scheduler = [[TFGlobalScheduler alloc] initPrivate];
    dispatch_queue_t packetsQueue =
        dispatch_queue_create("com.tunforge.tests.validation.packets", DISPATCH_QUEUE_SERIAL);
    dispatch_queue_t nilQueue = NULL;

    XCTAssertThrowsSpecificNamed([scheduler configureWithPacketsQueue:packetsQueue
                                                     connectionsQueue:nilQueue],
                                 NSException,
                                 NSInvalidArgumentException);

    dispatch_queue_t connectionsQueue =
        dispatch_queue_create("com.tunforge.tests.validation.connections", DISPATCH_QUEUE_SERIAL);
    [scheduler configureWithPacketsQueue:packetsQueue connectionsQueue:connectionsQueue];

    __block BOOL ranOnConnectionsQueue = NO;
    [scheduler connectionsPerformSync:^{
        ranOnConnectionsQueue = TFIsOnQueue(TFGetConnectionsQueueKey());
    }];
    XCTAssertTrue(ranOnConnectionsQueue);
}

@end
