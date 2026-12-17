#import <Foundation/Foundation.h>
#include <stdint.h>
#include <stdio.h>

static unsigned failures;
static void check(const char *name, BOOL passed) {
    printf("invocation-block-%s: %s\n", name, passed ? "PASS" : "FAIL");
    failures += !passed;
}

__attribute__((noinline))
static NSInvocation *retainedInvocation(NSMutableArray *results, int marker) {
    NSInvocation *call = nil;
    @autoreleasepool {
        SEL selector = @selector(blockOperationWithBlock:);
        call = [[NSInvocation invocationWithMethodSignature:
            [NSBlockOperation methodSignatureForSelector:selector]] retain];
        call.target = [NSBlockOperation class];
        call.selector = selector;
        void (^block)(void) = ^{ [results addObject:@(marker)]; };
        [call setArgument:&block atIndex:2];
        [call retainArguments];
    }
    return call;
}

@interface LC32InvocationPointerTarget : NSObject
@property (nonatomic, assign) SEL observedSelector;
@property (nonatomic, retain) id observedTarget;
@property (nonatomic, retain) id observedRequest;
@property (nonatomic, assign) int observedAmount;
@property (nonatomic, assign) BOOL sawNullAmount;
@property (nonatomic, assign) uint64_t observedWide;
- (void)callSelectorCallback:(SEL *)selector
                  withTarget:(id *)target
                     request:(id)request
                      amount:(void *)amount;
- (void)storeWide:(uint64_t)value into:(int *)output;
@end

@implementation LC32InvocationPointerTarget
- (void)dealloc {
    [_observedTarget release];
    [_observedRequest release];
    [super dealloc];
}

- (void)callSelectorCallback:(SEL *)selector
                  withTarget:(id *)target
                     request:(id)request
                      amount:(void *)amount {
    self.observedSelector = selector ? *selector : (SEL)0;
    self.observedTarget = target ? *target : nil;
    self.observedRequest = request;
    if(amount) {
        self.observedAmount = *(int *)amount;
        self.sawNullAmount = NO;
    } else {
        self.observedAmount = 0;
        self.sawNullAmount = YES;
    }
}

- (void)storeWide:(uint64_t)value into:(int *)output {
    self.observedWide = value;
    if(output) *output = (int)(value >> 32);
}
@end

static void testPointerArguments(void) {
    LC32InvocationPointerTarget *receiver = [LC32InvocationPointerTarget new];
    SEL cbSelector = @selector(description);
    SEL *cbSelectorPtr = &cbSelector;
    id cbTarget = @"pointer-target";
    id *cbTargetPtr = &cbTarget;
    id cbRequest = @"pointer-request";
    int amountValue = 42;
    void *amountPtr = &amountValue;

    SEL methodSel = @selector(callSelectorCallback:withTarget:request:amount:);
    NSMethodSignature *sig = [receiver methodSignatureForSelector:methodSel];
    NSInvocation *inv = [NSInvocation invocationWithMethodSignature:sig];
    inv.selector = methodSel;
    [inv setArgument:&cbSelectorPtr atIndex:2];
    [inv setArgument:&cbTargetPtr atIndex:3];
    [inv setArgument:&cbRequest atIndex:4];
    [inv setArgument:&amountPtr atIndex:5];
    [inv retainArguments];

    struct {
        uint32_t before;
        SEL *selPtr;
        uint32_t mid1;
        id *idPtr;
        uint32_t mid2;
        void *voidPtr;
        uint32_t after;
    } out = {0x11111111, NULL, 0x22222222, NULL, 0x33333333, NULL, 0x44444444};
    [inv getArgument:&out.selPtr atIndex:2];
    [inv getArgument:&out.idPtr atIndex:3];
    [inv getArgument:&out.voidPtr atIndex:5];
    check("pointer-argument-roundtrip",
        out.selPtr == cbSelectorPtr && out.idPtr == cbTargetPtr &&
        out.voidPtr == amountPtr);
    check("pointer-argument-32bit-canaries",
        out.before == 0x11111111 && out.mid1 == 0x22222222 &&
        out.mid2 == 0x33333333 && out.after == 0x44444444);

    [inv invokeWithTarget:receiver];
    check("pointer-invoke-guest",
        receiver.observedSelector == cbSelector &&
        [receiver.observedTarget isEqual:@"pointer-target"] &&
        [receiver.observedRequest isEqual:@"pointer-request"] &&
        receiver.observedAmount == 42 && !receiver.sawNullAmount);

    void *nullAmount = NULL;
    [inv setArgument:&nullAmount atIndex:5];
    [inv invokeWithTarget:receiver];
    check("pointer-invoke-null", receiver.sawNullAmount);

    NSInvocation *ptrReturn = [NSInvocation invocationWithMethodSignature:
        [NSMethodSignature signatureWithObjCTypes:"^v8@0:4"]];
    [ptrReturn setReturnValue:&amountPtr];
    out.voidPtr = NULL;
    [ptrReturn getReturnValue:&out.voidPtr];
    check("pointer-return-roundtrip", out.voidPtr == amountPtr);
    check("pointer-return-32bit-canaries",
        out.mid2 == 0x33333333 && out.after == 0x44444444);

    uint64_t wideInput = 0x1122334455667788ULL;
    int wideOut = 0;
    int *wideOutPtr = &wideOut;
    SEL wideSel = @selector(storeWide:into:);
    NSInvocation *wideInv = [NSInvocation invocationWithMethodSignature:
        [receiver methodSignatureForSelector:wideSel]];
    wideInv.selector = wideSel;
    [wideInv setArgument:&wideInput atIndex:2];
    [wideInv setArgument:&wideOutPtr atIndex:3];
    [wideInv invokeWithTarget:receiver];
    check("pointer-mixed-u64-invoke",
        receiver.observedWide == wideInput && wideOut == 0x11223344);

    [receiver release];
}

int main(void) {
    setvbuf(stdout, NULL, _IONBF, 0);
    @autoreleasepool {
        NSMutableArray *results = [NSMutableArray new];
        NSInvocation *first = retainedInvocation(results, 11);
        NSInvocation *second = retainedInvocation(results, 22);
        // Both native invocations must keep independent copies after the
        // conversion pool and original guest stack frame have gone away.
        [first invoke];
        [second invoke];
        NSBlockOperation *operation = nil;
        [first getReturnValue:&operation];
        [operation start];
        [second getReturnValue:&operation];
        [operation start];
        check("retained-captures", [results isEqual:@[@11, @22]]);

        struct {
            uint32_t before;
            void (^block)(void);
            uint32_t after;
        } output = {0x12345678, nil, 0x87654321};
        [first getArgument:&output.block atIndex:2];
        if(output.block) output.block();
        check("argument-roundtrip", [results isEqual:@[@11, @22, @11]]);
        check("argument-32bit-canaries",
            output.before == 0x12345678 && output.after == 0x87654321);

        NSInvocation *returnOnly = [NSInvocation invocationWithMethodSignature:
            [NSMethodSignature signatureWithObjCTypes:"@?8@0:4"]];
        void (^block)(void) = ^{ [results addObject:@33]; };
        [returnOnly setReturnValue:&block];
        output.block = nil;
        [returnOnly getReturnValue:&output.block];
        if(output.block) output.block();
        check("return-roundtrip", [results isEqual:@[@11, @22, @11, @33]]);
        check("return-32bit-canaries",
            output.before == 0x12345678 && output.after == 0x87654321);

        block = nil;
        [first setArgument:&block atIndex:2];
        [first getArgument:&output.block atIndex:2];
        check("nil-argument", output.block == nil);
        [returnOnly setReturnValue:&block];
        [returnOnly getReturnValue:&output.block];
        check("nil-return", output.block == nil);
        [first release];
        [second release];
        [results release];

        testPointerArguments();
    }
    printf("invocation-block regression: %s\n", failures ? "FAIL" : "PASS");
    return failures != 0;
}
