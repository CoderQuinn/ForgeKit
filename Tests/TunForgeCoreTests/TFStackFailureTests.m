// Parse lwIP's protocol constants before XCTest imports Darwin's network headers.
#import "lwip/tcp.h"
#import "lwip/netif.h"
#import "lwip/pbuf.h"

#import <XCTest/XCTest.h>
#import <sys/socket.h>

#import "TunForgeCore.h"
#import "TFIPPacketTestHelpers.h"
#import "TFObjectRef.h"
#import "TFTCPConnectionTestEnvironment.h"
#import "TFTCPConnectionTestingAPI.h"

// Use the callbacks registered by the adapter, including their real ownership rules.
@interface TFIPStack (TFStackFailureTests)
@property (nonatomic, readonly) struct tcp_pcb *listener;
- (void)setupTCPListenerLocked;
@end

@interface TunForgeLwIPRuntime (TFStackFailureTests)
@property (nonatomic, strong) dispatch_source_t timer;
- (void)setupLocked;
@end

static NSData *TFStrayACK(void) {
    return TFIPPacketMakeTCPSegment(0xc6120002, 0xc6120001, 45771, 443, 101, 202, 0x10, 65535);
}

// Only installed for one synchronous input call on the packets queue. Keep an
// independent reference so we can inspect the buffer after the caller's release.
static struct pbuf *TFRejectedInput;
static err_t TFRejectInput(struct pbuf *packet, struct netif *interface) {
    pbuf_ref(packet);
    TFRejectedInput = packet;
    return ERR_IF;
}

@interface TFStackDecisionProbe : NSObject <TFIPStackDelegate>
@property (nonatomic) NSUInteger calls;
@property (nonatomic, strong) TFTCPConnection *connection;
@property (nonatomic, copy) TFTCPAcceptHandler decision;
@end

@implementation TFStackDecisionProbe
- (void)didAcceptNewTCPConnection:(TFTCPConnection *)connection handler:(TFTCPAcceptHandler)handler {
    self.calls++;
    self.connection = connection;
    self.decision = handler;
}
@end

@interface TFStackFailureTests : XCTestCase
@end

@implementation TFStackFailureTests

- (void)setUp {
    [super setUp];
    [TFTCPConnectionTestEnvironment installOnce];
}

// Keep packet capture local to one queue turn, excluding unrelated timer traffic.
- (void)withOutput:(void (^)(TFIPStack *, NSMutableArray<NSData *> *))exercise {
    [TFGlobalScheduler.shared packetsPerformSync:^{
        TFIPStack *stack = TFIPStack.defaultStack;
        OutboundHandler previous = stack.outboundHandler;
        NSMutableArray<NSData *> *packets = [NSMutableArray array];
        @try {
            stack.outboundHandler = ^(NSArray<NSData *> *batch, NSArray<NSNumber *> *families) {
                XCTAssertEqualObjects(families, (@[ @(AF_INET) ]));
                [packets addObjectsFromArray:batch];
            };
            exercise(stack, packets);
        } @finally {
            stack.outboundHandler = previous;
        }
    }];
}

- (void)assertResetAfterRetry:(TFIPStack *)stack packets:(NSArray<NSData *> *)packets {
    XCTAssertEqual(packets.count, 0UL);
    [stack inputPacket:TFStrayACK()];
    XCTAssertEqual(packets.count, 1UL);
    uint16_t destination = 0;
    uint8_t flags = 0;
    XCTAssertTrue(TFIPPacketParseTCP(packets.firstObject, NULL, NULL, NULL, &destination,
                                     NULL, NULL, &flags));
    XCTAssertEqual(destination, 45771);
    XCTAssertNotEqual(flags & 0x04, 0);
}

- (void)testMissingThenRejectingInputReleasesRuntimeReferenceAndRecovers {
    [self withOutput:^(TFIPStack *stack, NSMutableArray<NSData *> *packets) {
        struct netif *interface = netif_default;
        if (!interface || !interface->input) {
            XCTFail(@"Expected a live netif");
            return;
        }
        netif_input_fn original = interface->input;
        NSData *ack = TFStrayACK();
        @try {
            interface->input = NULL;
            [stack inputPacket:ack];
            XCTAssertEqual(packets.count, 0UL);

            interface->input = TFRejectInput;
            [stack inputPacket:ack];
            XCTAssertNotEqual(TFRejectedInput, NULL);
            if (TFRejectedInput) {
                XCTAssertEqual(TFRejectedInput->ref, 1);
                XCTAssertEqual(TFRejectedInput->tot_len, ack.length);
                XCTAssertEqualObjects([NSData dataWithBytes:TFRejectedInput->payload
                                                     length:TFRejectedInput->len], ack);
            }
        } @finally {
            interface->input = original;
            if (TFRejectedInput) pbuf_free(TFRejectedInput);
            TFRejectedInput = NULL;
        }
        [self assertResetAfterRetry:stack packets:packets];
    }];
}

#if !MEMP_MEM_MALLOC && NO_SYS && TCP_QUEUE_OOSEQ && PBUF_POOL_FREE_OOSEQ
- (void)testExhaustedReceivePoolDropsInputUntilBuffersReturn {
    [self withOutput:^(TFIPStack *stack, NSMutableArray<NSData *> *packets) {
        // Only reserve the fixed lwIP pool. Never exhaust the process allocator.
        struct pbuf *held[PBUF_POOL_SIZE];
        NSUInteger count = 0;
        u8_t pending = pbuf_free_ooseq_pending;
        @try {
            while (count < PBUF_POOL_SIZE) {
                struct pbuf *p = pbuf_alloc(PBUF_RAW, 1, PBUF_POOL);
                if (!p) break;
                held[count++] = p;
            }
            XCTAssertGreaterThan(count, 0UL);
            pbuf_free_ooseq_pending = 0;
            [stack inputPacket:TFStrayACK()];
            // NO_SYS signals allocation failure by requesting deferred reclamation.
            const u8_t reclaimRequested = pbuf_free_ooseq_pending;
            XCTAssertNotEqual(reclaimRequested, 0);
        } @finally {
            while (count) pbuf_free(held[--count]);
            pbuf_free_ooseq_pending = pending;
        }
        [self assertResetAfterRetry:stack packets:packets];
    }];
}
#endif

- (void)testOutputDropsMissingContextAndTruncatedChainThenCopiesCompletePacket {
    [self withOutput:^(TFIPStack *stack, NSMutableArray<NSData *> *packets) {
        if (!netif_default || !netif_default->output) {
            XCTFail(@"Expected registered output callback");
            return;
        }
        struct netif local = *netif_default;
        void *owner = local.state;
        NSMutableData *bytes = [TFStrayACK() mutableCopy];
        struct pbuf tail = { .payload = (uint8_t *)bytes.mutableBytes + 20, .len = 20, .tot_len = 20 };
        struct pbuf head = { .payload = bytes.mutableBytes, .len = 20, .tot_len = 40 };
        XCTAssertEqual(local.output(&local, NULL, NULL), ERR_OK);
        // The head advertises the entire packet, but its second segment is missing.
        XCTAssertEqual(local.output(&local, &head, NULL), ERR_OK);
        head.next = &tail;
        local.state = NULL;
        XCTAssertEqual(local.output(&local, &head, NULL), ERR_OK);
        local.state = (__bridge void *)stack;
        XCTAssertEqual(local.output(&local, &head, NULL), ERR_OK);
        XCTAssertEqual(packets.count, 0UL);

        local.state = owner;
        XCTAssertEqual(local.output(&local, &head, NULL), ERR_OK);
        [bytes resetBytesInRange:NSMakeRange(0, bytes.length)];
        XCTAssertEqualObjects(packets, (@[ TFStrayACK() ]));
    }];
}

- (void)testRestartCancelsLeftoverTimerAndRepeatedSetupPreservesCallbackOwners {
    [self withOutput:^(TFIPStack *stack, NSMutableArray<NSData *> *packets) {
        TunForgeLwIPRuntime *runtime = TunForgeLwIPRuntime.defaultRuntime;
        [stack stop];
        dispatch_source_t old = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0,
                                                        TFGlobalScheduler.shared.packetsQueue);
        dispatch_resume(old);
        @try {
            // Simulate an interrupted start between timer creation and netif setup.
            runtime.timer = old;
            [stack start];
            XCTAssertTrue(dispatch_source_testcancel(old));
            XCTAssertTrue(runtime.running);
            XCTAssertNotNil(runtime.timer);
            XCTAssertNotEqual(runtime.timer, old);
            if (!netif_default || !stack.listener) {
                XCTFail(@"Restart did not install runtime and listener");
                return;
            }
            void *owner = netif_default->state;
            struct tcp_pcb *listener = stack.listener;
            [runtime setupLocked];
            [stack setupTCPListenerLocked];
            XCTAssertEqual(netif_default->state, owner);
            XCTAssertEqual(stack.listener, listener);
            [self assertResetAfterRetry:stack packets:packets];
        } @finally {
            dispatch_source_cancel(old);
            if (!stack.listener) [stack start];
        }
    }];
}

- (void)testInvalidAcceptContextsReleaseBacklogBeforeNextDecision {
    TFStackDecisionProbe *probe = [TFStackDecisionProbe new];
    __block NSUInteger baseline = 0;
    [self withOutput:^(TFIPStack *stack, NSMutableArray<NSData *> *packets) {
        struct tcp_pcb_listen *listener = (struct tcp_pcb_listen *)stack.listener;
        if (!listener || !listener->accept) {
            XCTFail(@"Missing accept callback");
            return;
        }
        id<TFIPStackDelegate> previous = stack.delegate;
        @try {
            stack.delegate = probe;
            baseline = listener->accepts_pending;
            tcp_accept_fn acceptCallback = listener->accept;
            XCTAssertEqual(acceptCallback(listener->callback_arg, NULL, ERR_MEM), ERR_ABRT);
            XCTAssertEqual(acceptCallback(listener->callback_arg, NULL, ERR_OK), ERR_ABRT);
            TFObjectRef *expired = [[TFObjectRef alloc] initWithObject:stack];
            [expired invalidate];
            TFObjectRef *wrongOwner = [[TFObjectRef alloc] initWithObject:probe];
            for (id context in @[ NSNull.null, probe, expired, wrongOwner ]) {
                struct tcp_pcb *pcb = TFTCPConnectionTestingCreateSyntheticEstablishedPCB();
                if (!pcb) {
                    XCTFail(@"Could not allocate accepted PCB");
                    return;
                }
                pcb->listener = listener;
                void *arg = context == NSNull.null ? NULL : (__bridge void *)context;
                uint16_t peer = pcb->remote_port;
                [packets removeAllObjects];
                // ERR_ABRT consumes the PCB. Verify disposal through the reset and backlog.
                XCTAssertEqual(acceptCallback(arg, pcb, ERR_OK), ERR_ABRT);
                XCTAssertEqual(listener->accepts_pending, baseline);
                uint16_t destination = 0;
                uint8_t flags = 0;
                XCTAssertTrue(TFIPPacketParseTCP(packets.lastObject, NULL, NULL, NULL,
                                                 &destination, NULL, NULL, &flags));
                XCTAssertEqual(destination, peer);
                XCTAssertNotEqual(flags & 0x04, 0);
            }
            struct tcp_pcb *next = TFTCPConnectionTestingCreateSyntheticEstablishedPCB();
            if (!next) {
                XCTFail(@"Could not allocate recovery PCB");
                return;
            }
            next->listener = listener;
            XCTAssertEqual(acceptCallback(listener->callback_arg, next, ERR_OK), ERR_OK);
            XCTAssertEqual(listener->accepts_pending, baseline + 1);
        } @finally {
            stack.delegate = previous;
        }
    }];

    // Drain the serial delegate queue before consuming its saved decision.
    [TFGlobalScheduler.shared connectionsPerformSync:^{
        XCTAssertEqual(probe.calls, 1UL);
    }];
    [TFGlobalScheduler.shared packetsPerformSync:^{
        TFTCPConnection *connection = probe.connection;
        @try {
            XCTAssertTrue(connection.alive);
            XCTAssertNotNil(probe.decision);
            if (!connection || !probe.decision) return;
            probe.decision(YES);
            [connection markActive];
            probe.decision(NO); // Late contradictory decision cannot revoke ownership.
            XCTAssertTrue(connection.alive);
            XCTAssertEqual([connection writeBytes:"x" length:1].status, TFTCPWriteOK);
            struct tcp_pcb_listen *listener = (struct tcp_pcb_listen *)TFIPStack.defaultStack.listener;
            if (listener) XCTAssertEqual(listener->accepts_pending, baseline);
        } @finally {
            [connection abort];
            probe.decision = nil;
            probe.connection = nil;
        }
    }];
}

- (void)testCancelledAllocationReleasesBothObjectsWithoutDisturbingLiveTCP {
    [self withOutput:^(TFIPStack *stack, NSMutableArray<NSData *> *packets) {
        TunForgeLwIPRuntime *runtime = TunForgeLwIPRuntime.defaultRuntime;
        struct tcp_pcb *listener = stack.listener;
        dispatch_source_t timer = runtime.timer;
        if (!listener || !timer || !runtime.running) {
            XCTFail(@"Expected the shared stack to be running before cancellation");
            return;
        }

        // A caller can abandon a two-stage construction before sending init.
        // Neither allocation should acquire the live singleton's resources.
        __weak TFIPStack *abandonedStack = nil;
        __weak TunForgeLwIPRuntime *abandonedRuntime = nil;
        @autoreleasepool {
            TFIPStack *pendingStack = [TFIPStack alloc];
            TunForgeLwIPRuntime *pendingRuntime = [TunForgeLwIPRuntime alloc];
            abandonedStack = pendingStack;
            abandonedRuntime = pendingRuntime;
            XCTAssertNotNil(abandonedStack);
            XCTAssertNotNil(abandonedRuntime);
            XCTAssertNotEqual(pendingStack, stack);
            XCTAssertNotEqual(pendingRuntime, runtime);
        }
        XCTAssertNil(abandonedStack);
        XCTAssertNil(abandonedRuntime);

        XCTAssertEqual(TFIPStack.defaultStack, stack);
        XCTAssertEqual(TunForgeLwIPRuntime.defaultRuntime, runtime);
        XCTAssertEqual(stack.listener, listener);
        XCTAssertEqual(runtime.timer, timer);
        XCTAssertFalse(dispatch_source_testcancel(timer));
        XCTAssertTrue(runtime.running);
        [self assertResetAfterRetry:stack packets:packets];
    }];
}

- (void)testDynamicConstructionCannotReplaceRunningSingletons {
    [TFGlobalScheduler.shared packetsPerformSync:^{
        TFIPStack *stack = TFIPStack.defaultStack;
        TunForgeLwIPRuntime *runtime = TunForgeLwIPRuntime.defaultRuntime;
        struct tcp_pcb *listener = stack.listener;
        for (Class singleton in @[ TFIPStack.class, TunForgeLwIPRuntime.class ]) {
#if defined(NS_BLOCK_ASSERTIONS)
            XCTAssertNil([singleton new]);
#else
            XCTAssertThrowsSpecificNamed([singleton new], NSException,
                                         NSInternalInconsistencyException);
#endif
        }
        XCTAssertEqual(TFIPStack.defaultStack, stack);
        XCTAssertEqual(TunForgeLwIPRuntime.defaultRuntime, runtime);
        XCTAssertTrue(runtime.running);
        XCTAssertNotEqual(listener, NULL);
        XCTAssertEqual(stack.listener, listener);
    }];
}

@end
