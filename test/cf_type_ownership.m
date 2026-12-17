#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <CoreImage/CoreImage.h>
#import <LC32/LC32.h>
#import <objc/runtime.h>
#include <pthread.h>
#include <stdio.h>
#include <unistd.h>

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
    CGColorSpaceRef rgb = CGColorSpaceCreateDeviceRGB();
    CGColorSpaceRef gray = CGColorSpaceCreateDeviceGray();
    CGColorSpaceRef cmyk = CGColorSpaceCreateDeviceCMYK();
    BOOL ok = rgb != NULL && gray != NULL && cmyk != NULL;
    const uint32_t rgbGuest = (uint32_t)(uintptr_t)rgb;
    const uint64_t rgbHost = rgb ? [(id)rgb host_self] : 0;
    if(ok) {
        LC32CFTypeDeallocProbe *probe = [LC32CFTypeDeallocProbe new];
        objc_setAssociatedObject((id)rgb, &probeKey, probe,
            OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [probe release];
    }

    for(unsigned i = 0; ok && i < 8; ++i) {
        CGColorSpaceRef second = CGColorSpaceCreateDeviceRGB();
        ok &= second == rgb &&
            CGColorSpaceRetain(rgb) == rgb &&
            CFRetain(rgb) == rgb &&
            [(id)rgb retain] == (id)rgb;
        @autoreleasepool {
            ok &= CFAutorelease(rgb) == rgb;
        }
        /* Excess releases on an immortal device color space must not tear down
         * its guest proxy or corrupt objects allocated immediately afterward
         * (as happens when a game releases one DeviceRGB space per loop run). */
        CGColorSpaceRelease(rgb);
        CFRelease(rgb);
        [(id)rgb release];
        CGColorSpaceRelease(rgb);
        CGColorSpaceRelease(gray);
        CGColorSpaceRelease(cmyk);

        NSObject *neighbor = [NSObject new];
        CGFloat comps[4] = {1.0f, 0.5f, 0.25f, 1.0f};
        CGColorRef color = CGColorCreate(rgb, comps);
        CGColorSpaceRelease(rgb);
        ok &= neighbor != nil && color != NULL &&
            (uint32_t)(uintptr_t)neighbor != rgbGuest &&
            (uint32_t)(uintptr_t)color != rgbGuest &&
            LC32LookupHostMapping(rgbGuest) == rgbHost &&
            CGColorSpaceGetNumberOfComponents(rgb) == 3 &&
            CGColorSpaceGetNumberOfComponents(gray) == 1 &&
            CGColorSpaceGetNumberOfComponents(cmyk) == 4 &&
            deallocations == baseline;
        if(color) CGColorRelease(color);
        [neighbor release];
    }
    check("shared-colorspace-immortal-singleton", ok);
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

struct LC32WorkerRunLoopResult {
    CFRunLoopRef mainRunLoop;
    uint32_t guestRunLoop;
    BOOL distinctFromMain;
    BOOL survivedPoolDrain;
};

static void *workerRunLoopThread(void *arg) {
    struct LC32WorkerRunLoopResult *out = (struct LC32WorkerRunLoopResult *)arg;
    CFRunLoopRef workerRL = NULL;
    NSAutoreleasePool *pool = [NSAutoreleasePool new];
    workerRL = CFRunLoopGetCurrent();
    if(workerRL) {
        out->guestRunLoop = (uint32_t)(uintptr_t)workerRL;
        out->distinctFromMain = workerRL != out->mainRunLoop;
        if(out->distinctFromMain) {
            LC32CFTypeDeallocProbe *probe = [LC32CFTypeDeallocProbe new];
            objc_setAssociatedObject((id)workerRL, &probeKey, probe,
                OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            [probe release];
        }
    }
    [pool drain];
    out->survivedPoolDrain = workerRL && out->guestRunLoop &&
        LC32LookupHostMapping(out->guestRunLoop) != 0 &&
        CFRunLoopGetCurrent() == workerRL;
    return NULL;
}

static unsigned testBorrowedRunLoopLifetime(void) {
    const unsigned baseline = deallocations;
    CFReadStreamRef readStream = NULL;
    CFWriteStreamRef writeStream = NULL;
    CFStreamCreateBoundPair(kCFAllocatorDefault, &readStream, &writeStream, 64);

    CFRunLoopRef rl = NULL;
    CFRunLoopRef mainRL = NULL;
    NSAutoreleasePool *pool = [NSAutoreleasePool new];
    rl = CFRunLoopGetCurrent();
    mainRL = CFRunLoopGetMain();
    if(readStream && rl) {
        CFReadStreamScheduleWithRunLoop(readStream, rl, kCFRunLoopDefaultMode);
    }
    [pool drain];

    const uint32_t rlGuest = (uint32_t)(uintptr_t)rl;
    const BOOL mainSurvived = rl && mainRL && rl == mainRL &&
        LC32LookupHostMapping(rlGuest) != 0 &&
        CFRunLoopGetCurrent() == rl &&
        CFRunLoopGetMain() == rl &&
        [[NSRunLoop mainRunLoop] getCFRunLoop] == rl;
    if(readStream && mainSurvived) {
        CFReadStreamUnscheduleFromRunLoop(
            readStream, rl, kCFRunLoopDefaultMode);
    }
    check("borrowed-runloop-survives-pool-drain",
        readStream != NULL && mainSurvived);
    if(readStream) CFRelease(readStream);
    if(writeStream) CFRelease(writeStream);

    struct LC32WorkerRunLoopResult worker = {mainRL, 0, NO, NO};
    pthread_t thread = 0;
    const BOOL spawned = pthread_create(
        &thread, NULL, workerRunLoopThread, &worker) == 0;
    if(spawned) pthread_join(thread, NULL);
    check("worker-runloop-survives-pool-drain",
        spawned && worker.survivedPoolDrain);

    if(!spawned || !worker.distinctFromMain) {
        return 0;
    }

    /* Host pthread TSD teardown (NSRunLoop -dealloc -> deferred anchor release)
     * may finish shortly after guest pthread_join returns; drain in a bounded
     * loop until the worker proxy mapping clears and its probe deallocates. */
    BOOL released = NO;
    for(unsigned attempt = 0; attempt < 200; ++attempt) {
        @autoreleasepool {
            CGColorSpaceRef trigger = CGColorSpaceCreatePattern(NULL);
            if(trigger) CGColorSpaceRelease(trigger);
        }
        if(LC32LookupHostMapping(worker.guestRunLoop) == 0 &&
                deallocations == baseline + 1) {
            released = YES;
            break;
        }
        usleep(5000);
    }
    check("worker-runloop-released-on-thread-exit", released);
    return 1;
}

int main(void) {
    setvbuf(stdout, NULL, _IONBF, 0);
    unsigned expectedProbes = 8;
    @autoreleasepool {
        for(unsigned mode = 0; mode < 3; ++mode) testOwnedReferences(mode);
        if(!failures) {
            testNativeOnlyOwner();
            testAutorelease();
            testSharedSpaces();
            testCIContextCreateCGImage();
            testBorrowedLayerContextLifetime();
            expectedProbes += testBorrowedRunLoopLifetime();
        }
        CGColorSpaceRelease(NULL);
        check("null-retain", CGColorSpaceRetain(NULL) == NULL);
    }
    check("all-probes-destroyed-once", deallocations == expectedProbes);
    return failures != 0;
}
