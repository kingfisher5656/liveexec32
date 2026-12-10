#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <CoreImage/CoreImage.h>
#import <LC32/LC32.h>
#import <objc/runtime.h>
#include <stdio.h>

@interface NSObject (LC32CFTypeOwnershipTest)
- (NSUInteger)LC32_retainCount;
@end

static unsigned deallocations;
static char probeKey;
static int failures;

@interface LC32CFTypeDeallocProbe : LC32GuestBuffer
@end
@implementation LC32CFTypeDeallocProbe
- (void)dealloc {
    ++deallocations;
    [super dealloc];
}
@end

static void check(const char *name, BOOL passed) {
    printf("cf-type-ownership-%s: %s\n", name, passed ? "PASS" : "FAIL");
    failures += !passed;
}

static uint64_t rawSend(uint64_t host, SEL selector) {
    // Each call here has a real native owner independent of weak support.
    return LC32InvokeHostSelector(host,
        LC32HostSelectorAllowingUnmappedReceiver(LC32GetHostSelector(selector)),
        (uint64_t)0);
}

static CGColorSpaceRef createPattern(void) {
    // Unlike device RGB/Gray spaces, this is not a cached immortal object.
    CGColorSpaceRef space = CGColorSpaceCreatePattern(NULL);
    if(!space) return NULL;
    LC32CFTypeDeallocProbe *probe = [LC32CFTypeDeallocProbe new];
    objc_setAssociatedObject((id)space, &probeKey, probe,
        OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [probe release];
    return space;
}

static void testOwnedReferences(unsigned mode) {
    const unsigned baseline = deallocations;
    CGColorSpaceRef space = createPattern();
    if(!space) { check("pattern-create", NO); return; }
    const uint32_t guest = (uint32_t)(uintptr_t)space;
    const uint64_t host = [(id)space host_self];
    check("create-owns-one-paired-reference",
        [(id)space LC32_retainCount] == 1 &&
        rawSend(host, @selector(retainCount)) == 1);

    check("retain-identity", CGColorSpaceRetain(space) == space &&
        CFRetain(space) == space && [(id)space retain] == (id)space);
    check("retains-reach-native",
        rawSend(host, @selector(retainCount)) == 4 &&
        [(id)space LC32_retainCount] == 4);
    CGColorSpaceRelease(space);
    CFRelease(space);
    [(id)space release];
    check("balanced-releases-preserve-final-owner",
        deallocations == baseline &&
        rawSend(host, @selector(retainCount)) == 1 &&
        [(id)space LC32_retainCount] == 1 &&
        CGColorSpaceGetModel(space) == kCGColorSpaceModelPattern);

    if(mode == 0) CGColorSpaceRelease(space);
    else if(mode == 1) CFRelease(space);
    else [(id)space release];
    static const char *names[] = {"cg-final-release", "cf-final-release",
        "objc-final-release"};
    check(names[mode], LC32LookupHostMapping(guest) == 0 &&
        deallocations == baseline + 1);
}

static void testNativeOnlyOwner(void) {
    CGColorSpaceRef space = createPattern();
    if(!space) { check("borrowed-create", NO); return; }
    const unsigned baseline = deallocations;
    const uint32_t guest = (uint32_t)(uintptr_t)space;
    const uint64_t host = [(id)space host_self];
    rawSend(host, @selector(retain));
    CGColorSpaceRelease(space);
    check("native-only-owner-outlives-proxy",
        LC32LookupHostMapping(guest) == 0 && deallocations == baseline + 1 &&
        rawSend(host, @selector(retainCount)) == 1);

    NSAutoreleasePool *reimportPool = [NSAutoreleasePool new];
    id reimported = LC32HostToGuestObject(host);
    const uint32_t newGuest = (uint32_t)(uintptr_t)reimported;
    check("reimport-cleared-reverse-mapping", reimported &&
        LC32LookupHostMapping(newGuest) == host &&
        [reimported LC32_retainCount] == 1 &&
        rawSend(host, @selector(retainCount)) == 2);
    rawSend(host, @selector(release));
    check("borrowed-proxy-keeps-native-live",
        CGColorSpaceGetModel((CGColorSpaceRef)reimported) == kCGColorSpaceModelPattern);
    [reimportPool drain];
    check("borrowed-proxy-expires-with-pool", LC32LookupHostMapping(newGuest) == 0);
}

static void testAutorelease(void) {
    const unsigned baseline = deallocations;
    NSAutoreleasePool *pool = [NSAutoreleasePool new];
    CGColorSpaceRef space = createPattern();
    const uint32_t guest = (uint32_t)(uintptr_t)space;
    check("autorelease-identity", space && CFAutorelease(space) == space);
    [pool drain];
    check("autorelease-cleans-both-halves",
        LC32LookupHostMapping(guest) == 0 && deallocations == baseline + 1);
}

static void testSharedSpaces(void) {
    const unsigned baseline = deallocations;
    BOOL balanced = YES;
    for(unsigned i = 0; i < 8; ++i) {
        CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
        CGColorSpaceRef second = CGColorSpaceCreateDeviceRGB();
        if(!space || !second) { balanced = NO; break; }
        const uint32_t guest = (uint32_t)(uintptr_t)space;
        LC32CFTypeDeallocProbe *probe = [LC32CFTypeDeallocProbe new];
        objc_setAssociatedObject((id)space, &probeKey, probe,
            OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [probe release];
        balanced &= space == second && [(id)space LC32_retainCount] == 2;
        CGColorSpaceRelease(second);
        balanced &= CGColorSpaceGetNumberOfComponents(space) == 3;
        CFRelease(space);
        balanced &= LC32LookupHostMapping(guest) == 0 &&
            deallocations == baseline + i + 1;
    }
    check("shared-colorspace-repeated-create-release", balanced);
}

static void testCIContextCreateCGImage(void) {
    for(unsigned mode = 0; mode < 2; ++mode) {
        const unsigned baseline = deallocations;
        uint32_t guest = 0;
        BOOL ok = NO;
        @autoreleasepool {
            CIContext *ctx = [CIContext contextWithOptions:
                @{kCIContextUseSoftwareRenderer: @YES}];
            CIImage *ci = [CIImage imageWithColor:
                [CIColor colorWithRed:1.0f green:0.5f blue:0.25f alpha:1.0f]];
            CGImageRef cg = [ctx createCGImage:ci
                                      fromRect:CGRectMake(0.0f, 0.0f, 16.0f, 16.0f)];
            if(cg) {
                guest = (uint32_t)(uintptr_t)cg;
                const uint64_t host = [(id)cg host_self];
                LC32CFTypeDeallocProbe *probe = [LC32CFTypeDeallocProbe new];
                objc_setAssociatedObject((id)cg, &probeKey, probe,
                    OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                [probe release];
                ok = CGImageGetWidth(cg) == 16 && CGImageGetHeight(cg) == 16 &&
                    [(id)cg LC32_retainCount] == 1 &&
                    rawSend(host, @selector(retainCount)) == 1;
                if(mode == 0) [(id)cg release];
                else CGImageRelease(cg);
                ok &= LC32LookupHostMapping(guest) == 0 &&
                    deallocations == baseline + 1;
            }
        }
        check(mode == 0 ? "ci-create-cgimage-objc-release-pool-drain"
                        : "ci-create-cgimage-cg-release-pool-drain",
              ok && deallocations == baseline + 1);
    }
}

static void testBorrowedLayerContextLifetime(void) {
    const unsigned baseline = deallocations;
    uint8_t pixels[4 * 4 * 4] = {0};
    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    CGContextRef bitmap = CGBitmapContextCreate(pixels, 4, 4, 8, 16, space,
        kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
    CGLayerRef layer = CGLayerCreateWithContext(bitmap, CGSizeMake(4, 4), NULL);
    CGContextRef drawing = NULL;
    uint32_t drawingGuest = 0;
    NSAutoreleasePool *pool = [NSAutoreleasePool new];
    drawing = layer ? CGLayerGetContext(layer) : NULL;
    if(drawing) {
        drawingGuest = (uint32_t)(uintptr_t)drawing;
        LC32CFTypeDeallocProbe *probe = [LC32CFTypeDeallocProbe new];
        objc_setAssociatedObject((id)drawing, &probeKey, probe,
            OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [probe release];
    }
    [pool drain];
    const BOOL stillAlive = drawing && drawingGuest &&
        LC32LookupHostMapping(drawingGuest) != 0 &&
        deallocations == baseline;
    CGLayerRef child = stillAlive
        ? CGLayerCreateWithContext(drawing, CGSizeMake(2, 2), NULL) : NULL;
    check("borrowed-layer-context-survives-pool-drain",
        stillAlive &&
        CGLayerGetContext(layer) == drawing &&
        child != NULL);
    if(child) CGLayerRelease(child);
    if(layer) CGLayerRelease(layer);
    check("borrowed-layer-context-released-with-layer",
        drawingGuest != 0 &&
        LC32LookupHostMapping(drawingGuest) == 0 &&
        deallocations == baseline + 1);
    if(bitmap) CGContextRelease(bitmap);
    if(space) CGColorSpaceRelease(space);
}

int main(void) {
    setvbuf(stdout, NULL, _IONBF, 0);
    @autoreleasepool {
        for(unsigned mode = 0; mode < 3; ++mode) testOwnedReferences(mode);
        if(!failures) {
            testNativeOnlyOwner();
            testAutorelease();
            testSharedSpaces();
            testCIContextCreateCGImage();
            testBorrowedLayerContextLifetime();
        }
        CGColorSpaceRelease(NULL);
        check("null-retain", CGColorSpaceRetain(NULL) == NULL);
    }
    check("all-probes-destroyed-once", deallocations == 16);
    return failures != 0;
}
