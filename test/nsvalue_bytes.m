#import <Foundation/Foundation.h>
#import <QuartzCore/QuartzCore.h>
#import <CoreMedia/CoreMedia.h>
#import <LC32/LC32.h>
#import <objc/runtime.h>

#include <stdint.h>
#include <stdio.h>
#include <string.h>

static int Check(const char *name, BOOL passed) {
    printf("%s: %s\n", name, passed ? "PASS" : "FAIL");
    return !passed;
}

static int CheckTransformValues(void) {
    // Distinct, signed, fractional entries catch transposition and truncation.
    const CATransform3D expected = {
        1.25f, -2.5f, 3.75f, -4.125f,
        5.5f, -6.75f, 7.125f, -8.25f,
        9.75f, -10.125f, 11.25f, -12.5f,
        13.125f, -14.25f, 15.5f, -16.75f,
    };
    NSValue *value = [NSValue valueWithCATransform3D:expected];
    int failed = Check("nsvalue-transform-create", value != nil);
    if(!value) return failed;

    struct {
        uint32_t before;
        CATransform3D transform;
        uint32_t after;
    } output = { UINT32_C(0x12345678), {0}, UINT32_C(0x87654321) };
    [value getValue:&output.transform];
    failed += Check("nsvalue-transform-guest-round-trip",
        !memcmp(&output.transform, &expected, sizeof(expected)));
    failed += Check("nsvalue-transform-guest-write-width",
        output.before == UINT32_C(0x12345678) &&
        output.after == UINT32_C(0x87654321));
    failed += Check("nsvalue-transform-guest-type",
        !strcmp([value objCType], @encode(CATransform3D)));
    CATransform3D categoryResult = [value CATransform3DValue];
    failed += Check("nsvalue-transform-category-round-trip",
        !memcmp(&categoryResult, &expected, sizeof(expected)));

    // Bypass the guest adapter to inspect the box native Core Animation sees.
    struct {
        uint64_t before;
        double elements[16];
        uint64_t after;
    } native = { UINT64_C(0x123456789abcdef0), {0},
                 UINT64_C(0xfedcba9876543210) };
    LC32HostSizedIndirectDescriptor descriptor;
    LC32InitializeHostSizedIndirectDescriptor(
        &descriptor, native.elements, sizeof(native.elements));
    LC32InvokeHostSelector(value.host_self,
        LC32GetHostSelector(@selector(getValue:)),
        LC32HostSizedIndirectArgument(&descriptor), (uint64_t)0);
    float guestElements[16];
    memcpy(guestElements, &expected, sizeof(guestElements));
    BOOL widened = YES;
    for(unsigned i = 0; i < 16; i++) {
        widened &= native.elements[i] == (double)guestElements[i];
    }
    failed += Check("nsvalue-transform-native-layout", widened);
    failed += Check("nsvalue-transform-native-write-width",
        native.before == UINT64_C(0x123456789abcdef0) &&
        native.after == UINT64_C(0xfedcba9876543210));

    // Create a genuinely native box with no cached guest bytes, then exercise
    // objCType and getValue: in that order to cover cached-encoding narrowing.
    float narrowed[16];
    for(unsigned i = 0; i < 16; i++) {
        native.elements[i] = ((double)i - 7.0) / 3.0;
        narrowed[i] = (float)native.elements[i];
    }
    const uint64_t type = LC32GuestToHostCString(
        "{CATransform3D=dddddddddddddddd}", 0);
    NSValue *nativeValue = LC32InvokeHostObjectSelector(
        [(id)[NSValue class] host_self],
        LC32GetHostSelector(@selector(valueWithBytes:objCType:)),
        LC32HostSizedIndirectArgument(&descriptor), type, (uint64_t)0);
    LC32GuestToHostCStringFree(type);
    failed += Check("nsvalue-transform-native-create", nativeValue != nil);
    if(!nativeValue) return failed;
    failed += Check("nsvalue-transform-native-type",
        !strcmp([nativeValue objCType], @encode(CATransform3D)));
    memset(&output.transform, 0, sizeof(output.transform));
    [nativeValue getValue:&output.transform];
    failed += Check("nsvalue-transform-native-narrow",
        !memcmp(&output.transform, narrowed, sizeof(narrowed)));
    failed += Check("nsvalue-transform-native-to-guest-write-width",
        output.before == UINT32_C(0x12345678) &&
        output.after == UINT32_C(0x87654321));
    return failed;
}

static int CheckMediaTimeValue(const void *expected, uint32_t size, const char *type) {
    int failed = 0;
    NSValue *guestValue = [NSValue valueWithBytes:expected objCType:type];
    LC32HostSizedIndirectDescriptor descriptor;
    LC32InitializeHostSizedIndirectDescriptor(&descriptor, (void *)expected, size);
    const uint64_t hostType = LC32GuestToHostCString(type, 0);
    NSValue *nativeValue = LC32InvokeHostObjectSelector(
        [(id)[NSValue class] host_self],
        LC32GetHostSelector(@selector(valueWithBytes:objCType:)),
        LC32HostSizedIndirectArgument(&descriptor), hostType, (uint64_t)0);
    LC32GuestToHostCStringFree(hostType);
    failed += Check("nsvalue-media-time-create", guestValue && nativeValue);
    if(!guestValue || !nativeValue) return failed;
    for(NSValue *value in @[guestValue, nativeValue]) {
        // The native box deliberately has no original guest bytes cached.
        failed += Check("nsvalue-media-time-type", !strcmp(value.objCType, type));
        uint32_t guarded[sizeof(CMTimeRange) / sizeof(uint32_t) + 2];
        memset(guarded, 0xa5, sizeof(guarded));
        [value getValue:&guarded[1]];
        failed += Check("nsvalue-media-time-round-trip",
            !memcmp(&guarded[1], expected, size));
        failed += Check("nsvalue-media-time-write-width",
            guarded[0] == UINT32_C(0xa5a5a5a5) &&
            guarded[1 + size / sizeof(uint32_t)] == UINT32_C(0xa5a5a5a5));
    }
    return failed;
}

static int CheckNonretainedObjectValues(void) {
    NSObject *object = [NSObject new];
    int failed = 0;
    for(id expected in @[object, [NSNull null]]) {
        if(expected == [NSNull null]) expected = nil;
        NSValue *value = [NSValue valueWithNonretainedObject:expected];
        failed += Check("nsvalue-nonretained-create", value != nil);
        failed += Check("nsvalue-nonretained-object",
            value.nonretainedObjectValue == expected);
        failed += Check("nsvalue-nonretained-pointer",
            value.pointerValue == (void *)expected);
        failed += Check("nsvalue-nonretained-native-identity",
            LC32InvokeHostSelector(value.host_self,
                LC32GetHostSelector(@selector(pointerValue)), (uint64_t)0)
                == [expected host_self]);
        struct {
            void *pointer;
            uint32_t canary;
        } output = { (void *)1, UINT32_C(0x51ec70a5) };
        [value getValue:&output.pointer];
        failed += Check("nsvalue-nonretained-bytes",
            output.pointer == (void *)expected);
        failed += Check("nsvalue-nonretained-write-width",
            output.canary == UINT32_C(0x51ec70a5));
        failed += Check("nsvalue-nonretained-type",
            !strcmp(value.objCType, @encode(void *)));
    }
    NSAutoreleasePool *inner = [NSAutoreleasePool new];
    NSValue *boxed = [NSValue valueWithNonretainedObject:object];
    NSArray *array = [[NSArray alloc] initWithObjects:boxed, nil];
    [inner drain];
    NSValue *returned = [array objectAtIndex:0];
    failed += Check("nsvalue-nonretained-container-round-trip",
        returned.pointerValue == (void *)object &&
        returned.nonretainedObjectValue == object);
    [array release];
    [object release];
    return failed;
}

@interface NSValue (LC32TestAffine)
- (CGAffineTransform)CGAffineTransformValue;
@end

static int CheckPODStructValues(void) {
    int failed = 0;

    // 1. ABI-identical anonymous struct {?=ii} (AdColony rate limiter).
    typedef struct { int32_t count; int32_t interval; } RatePair;
    _Static_assert(sizeof(RatePair) == 8, "unexpected ARM32 RatePair size");
    const RatePair expectedRate = { 42, -7 };
    NSValue *rateValue = [NSValue valueWithBytes:&expectedRate
                                        objCType:@encode(RatePair)];
    failed += Check("nsvalue-pod-pair-create", rateValue != nil);
    if(rateValue) {
        struct {
            uint32_t before;
            RatePair rate;
            uint32_t after;
        } outRate = { UINT32_C(0x11223344), {0, 0}, UINT32_C(0x55667788) };
        [rateValue getValue:&outRate.rate];
        failed += Check("nsvalue-pod-pair-round-trip",
            outRate.rate.count == expectedRate.count &&
            outRate.rate.interval == expectedRate.interval);
        failed += Check("nsvalue-pod-pair-write-width",
            outRate.before == UINT32_C(0x11223344) &&
            outRate.after == UINT32_C(0x55667788));
        failed += Check("nsvalue-pod-pair-type",
            !strcmp(rateValue.objCType, @encode(RatePair)));

        RatePair hostOut = {0, 0};
        LC32HostSizedIndirectDescriptor desc;
        LC32InitializeHostSizedIndirectDescriptor(&desc, &hostOut, sizeof(hostOut));
        LC32InvokeHostSelector(rateValue.host_self,
            LC32GetHostSelector(@selector(getValue:)),
            LC32HostSizedIndirectArgument(&desc), (uint64_t)0);
        failed += Check("nsvalue-pod-pair-host-layout",
            hostOut.count == expectedRate.count &&
            hostOut.interval == expectedRate.interval);
    }

    // 2. Alignment-divergent POD struct {?=iq}: 12 bytes on ARM32, 16 on ARM64.
    typedef struct { int32_t tag; int64_t stamp; } PaddedStamp;
    _Static_assert(sizeof(PaddedStamp) == 12, "unexpected ARM32 PaddedStamp size");
    const PaddedStamp expectedStamp = { 0x13572468, INT64_C(0x1122334455667788) };
    NSValue *stampValue = [NSValue valueWithBytes:&expectedStamp
                                         objCType:@encode(PaddedStamp)];
    failed += Check("nsvalue-pod-padded-create", stampValue != nil);
    if(stampValue) {
        struct {
            uint32_t before;
            PaddedStamp stamp;
            uint32_t after;
        } outStamp = { UINT32_C(0xaaaaaaaa), {0, 0}, UINT32_C(0xbbbbbbbb) };
        [stampValue getValue:&outStamp.stamp];
        failed += Check("nsvalue-pod-padded-guest-round-trip",
            outStamp.stamp.tag == expectedStamp.tag &&
            outStamp.stamp.stamp == expectedStamp.stamp);
        failed += Check("nsvalue-pod-padded-guest-write-width",
            outStamp.before == UINT32_C(0xaaaaaaaa) &&
            outStamp.after == UINT32_C(0xbbbbbbbb));

        struct {
            int32_t tag;
            uint32_t pad;
            int64_t stamp;
        } hostStamp = { 0, UINT32_C(0xdeadbeef), 0 };
        _Static_assert(sizeof(hostStamp) == 16, "unexpected ARM64 PaddedStamp size");
        LC32HostSizedIndirectDescriptor desc;
        LC32InitializeHostSizedIndirectDescriptor(&desc, &hostStamp, sizeof(hostStamp));
        LC32InvokeHostSelector(stampValue.host_self,
            LC32GetHostSelector(@selector(getValue:)),
            LC32HostSizedIndirectArgument(&desc), (uint64_t)0);
        failed += Check("nsvalue-pod-padded-host-layout",
            hostStamp.tag == expectedStamp.tag &&
            hostStamp.pad == 0 &&
            hostStamp.stamp == expectedStamp.stamp);

        // Container + copy round-trip preserves guest storage and equality.
        NSDictionary *dict = [NSDictionary dictionaryWithObject:stampValue forKey:rateValue];
        NSValue *fetched = [dict objectForKey:rateValue];
        NSValue *copied = [fetched copy];
        memset(&outStamp.stamp, 0, sizeof(outStamp.stamp));
        [copied getValue:&outStamp.stamp];
        failed += Check("nsvalue-pod-padded-container-copy",
            fetched == stampValue &&
            [copied isEqualToValue:stampValue] &&
            outStamp.stamp.tag == expectedStamp.tag &&
            outStamp.stamp.stamp == expectedStamp.stamp &&
            outStamp.before == UINT32_C(0xaaaaaaaa) &&
            outStamp.after == UINT32_C(0xbbbbbbbb));
        [copied release];
    }

    // 3. CGAffineTransform must still widen to host double[6], not raw POD.
    const CGAffineTransform expectedAffine = { 1.5f, -2.25f, 3.75f, -4.5f, 5.125f, -6.875f };
    NSValue *affineValue = [NSValue valueWithBytes:&expectedAffine
                                          objCType:@encode(CGAffineTransform)];
    failed += Check("nsvalue-affine-create", affineValue != nil);
    if(affineValue) {
        double hostAffine[6] = {0};
        LC32HostSizedIndirectDescriptor desc;
        LC32InitializeHostSizedIndirectDescriptor(&desc, hostAffine, sizeof(hostAffine));
        LC32InvokeHostSelector(affineValue.host_self,
            LC32GetHostSelector(@selector(getValue:)),
            LC32HostSizedIndirectArgument(&desc), (uint64_t)0);
        failed += Check("nsvalue-affine-host-widened",
            hostAffine[0] == 1.5 && hostAffine[1] == -2.25 &&
            hostAffine[2] == 3.75 && hostAffine[3] == -4.5 &&
            hostAffine[4] == 5.125 && hostAffine[5] == -6.875);
        CGAffineTransform outAffine = [affineValue CGAffineTransformValue];
        failed += Check("nsvalue-affine-accessor",
            !memcmp(&outAffine, &expectedAffine, sizeof(expectedAffine)));

        // Native-created quoted CGAffineTransform must narrow via named-struct lookup.
        const uint64_t quotedType = LC32GuestToHostCString(
            "{CGAffineTransform=\"a\"d\"b\"d\"c\"d\"d\"d\"tx\"d\"ty\"d}", 0);
        NSValue *nativeQuotedAffine = LC32InvokeHostObjectSelector(
            [(id)[NSValue class] host_self],
            LC32GetHostSelector(@selector(valueWithBytes:objCType:)),
            LC32HostSizedIndirectArgument(&desc), quotedType, (uint64_t)0);
        LC32GuestToHostCStringFree(quotedType);
        failed += Check("nsvalue-affine-quoted-native-create", nativeQuotedAffine != nil);
        if(nativeQuotedAffine) {
            struct {
                uint32_t before;
                CGAffineTransform transform;
                uint32_t after;
            } quotedOut = { UINT32_C(0x12345678), {0}, UINT32_C(0x87654321) };
            failed += Check("nsvalue-affine-quoted-native-type",
                !strcmp(nativeQuotedAffine.objCType, @encode(CGAffineTransform)));
            [nativeQuotedAffine getValue:&quotedOut.transform];
            failed += Check("nsvalue-affine-quoted-native-narrow",
                !memcmp(&quotedOut.transform, &expectedAffine, sizeof(expectedAffine)) &&
                quotedOut.before == UINT32_C(0x12345678) &&
                quotedOut.after == UINT32_C(0x87654321));
        }
    }
    return failed;
}

int main(void) {
    setvbuf(stdout, NULL, _IONBF, 0);
    NSAutoreleasePool *pool = [NSAutoreleasePool new];

    const SEL expected = @selector(lc32SelectorRoundTrip:);
    NSValue *value = [NSValue valueWithBytes:&expected
                                    objCType:@encode(SEL)];
    NSDictionary *container = [NSDictionary dictionaryWithObject:value
                                                           forKey:@"selector"];

    struct {
        SEL selector;
        uint32_t canary;
    } output = { NULL, UINT32_C(0x51ec70a5) };
    [[container objectForKey:@"selector"] getValue:&output.selector];

    const BOOL selectorPassed = sel_isEqual(output.selector, expected);
    const BOOL canaryPassed = output.canary == UINT32_C(0x51ec70a5);
    const BOOL typePassed =
        !strcmp([[container objectForKey:@"selector"] objCType],
                @encode(SEL));
    printf("nsvalue-selector-round-trip: %s\n",
           selectorPassed ? "PASS" : "FAIL");
    printf("nsvalue-selector-write-width: %s\n",
           canaryPassed ? "PASS" : "FAIL");
    printf("nsvalue-selector-type: %s\n",
           typePassed ? "PASS" : "FAIL");

    uint32_t pointee = UINT32_C(0xc01df00d);
    const void *expectedPointer = &pointee;
    NSValue *pointerValue = [NSValue valueWithPointer:expectedPointer];
    NSDictionary *pointerContainer =
        [NSDictionary dictionaryWithObject:pointerValue forKey:@"pointer"];
    NSValue *storedPointer = [pointerContainer objectForKey:@"pointer"];

    const BOOL pointerPassed =
        [storedPointer pointerValue] == expectedPointer;
    struct {
        void *pointer;
        uint32_t canary;
    } pointerOutput = { NULL, UINT32_C(0xa11c32ed) };
    [storedPointer getValue:&pointerOutput.pointer];
    const BOOL pointerBytesPassed =
        pointerOutput.pointer == expectedPointer;
    const BOOL pointerCanaryPassed =
        pointerOutput.canary == UINT32_C(0xa11c32ed);
    const BOOL pointerTypePassed =
        !strcmp([storedPointer objCType], @encode(void *));
    printf("nsvalue-pointer-round-trip: %s\n",
           pointerPassed ? "PASS" : "FAIL");
    printf("nsvalue-pointer-get-value: %s\n",
           pointerBytesPassed ? "PASS" : "FAIL");
    printf("nsvalue-pointer-write-width: %s\n",
           pointerCanaryPassed ? "PASS" : "FAIL");
    printf("nsvalue-pointer-type: %s\n",
           pointerTypePassed ? "PASS" : "FAIL");

    const int transformFailures = CheckTransformValues();
    const CMTimeRange range = {
        {INT64_C(0x123456789), 600, kCMTimeFlags_Valid, -7},
        {INT64_C(0x23456789a), 300, kCMTimeFlags_Valid, 0},
    };
    const int nonretainedFailures = CheckNonretainedObjectValues();
    const int mediaFailures = CheckMediaTimeValue(&range.start, sizeof(range.start), @encode(CMTime)) +
        CheckMediaTimeValue(&range, sizeof(range), @encode(CMTimeRange));
    const int podFailures = CheckPODStructValues();
    [pool drain];
    return !(selectorPassed && canaryPassed && typePassed &&
             pointerPassed && pointerBytesPassed &&
             pointerCanaryPassed && pointerTypePassed && !transformFailures &&
             !mediaFailures && !nonretainedFailures && !podFailures);
}
