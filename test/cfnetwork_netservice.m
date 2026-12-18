#import <CFNetwork/CFNetwork.h>
#import <CoreFoundation/CoreFoundation.h>
#import <Foundation/Foundation.h>

#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

_Static_assert(sizeof(CFStreamError) == 8, "guest CFStreamError must be 8 bytes");
_Static_assert(offsetof(CFStreamError, error) == 4, "guest error follows 32-bit domain");
_Static_assert(sizeof(CFNetServiceClientContext) == 5 * sizeof(uint32_t),
    "guest CFNetServiceClientContext must be 20 bytes");

typedef struct {
    uint64_t before;
    CFStreamError error;
    uint64_t after;
} ErrorGuard;

static const uint64_t beforeCanary = UINT64_C(0x13579bdf2468ace0);
static const uint64_t afterCanary = UINT64_C(0xfedcba9876543210);
static int failures;

static void check(const char *name, BOOL condition) {
    printf("%s: %s\n", name, condition ? "PASS" : "FAIL");
    failures += !condition;
}

static BOOL canariesIntact(const ErrorGuard *guard) {
    return guard->before == beforeCanary && guard->after == afterCanary;
}

typedef struct {
    int retainCount;
    int releaseCount;
    int callbackCount;
    CFNetServiceRef lastService;
    CFNetServiceBrowserRef lastBrowser;
    CFOptionFlags lastFlags;
    BOOL sawDomainOrService;
    BOOL sawError;
    CFStreamError lastError;
    BOOL stopRunLoopOnCallback;
    BOOL clearClientInCallback;
} CallbackState;

static const void *testRetain(const void *info) {
    CallbackState *state = (CallbackState *)info;
    if(state) state->retainCount++;
    return info;
}

static void testRelease(const void *info) {
    CallbackState *state = (CallbackState *)info;
    if(state) state->releaseCount++;
}

static CFStringRef testCopyDescription(const void *info) {
    (void)info;
    return CFSTR("test-netservice-info");
}

static void testServiceCallback(CFNetServiceRef service,
                                CFStreamError *error,
                                void *info) {
    CallbackState *state = (CallbackState *)info;
    if(!state) return;
    state->callbackCount++;
    state->lastService = service;
    if(error) {
        state->sawError = YES;
        state->lastError = *error;
    }
    if(state->clearClientInCallback) {
        CFNetServiceSetClient(service, NULL, NULL);
    }
    if(state->stopRunLoopOnCallback) {
        CFRunLoopStop(CFRunLoopGetCurrent());
    }
}

static void testBrowserCallback(CFNetServiceBrowserRef browser,
                                CFOptionFlags flags,
                                CFTypeRef domainOrService,
                                CFStreamError *error,
                                void *info) {
    CallbackState *state = (CallbackState *)info;
    if(!state) return;
    state->callbackCount++;
    state->lastBrowser = browser;
    state->lastFlags = flags;
    if(domainOrService) state->sawDomainOrService = YES;
    if(error) {
        state->sawError = YES;
        state->lastError = *error;
    }
    if(state->stopRunLoopOnCallback) {
        CFRunLoopStop(CFRunLoopGetCurrent());
    }
}

static void testServiceClientLifecycle(void) {
    CFNetServiceRef service = CFNetServiceCreate(
        kCFAllocatorDefault, CFSTR("local."), CFSTR("_lc32test._tcp."),
        CFSTR("LC32UnitTestService"), 45678);
    check("netservice-create", service != NULL);
    if(!service) return;

    CallbackState state1 = {0};
    CFNetServiceClientContext badCtx = {
        1, &state1, testRetain, testRelease, testCopyDescription
    };
    check("netservice-set-client-bad-version",
        !CFNetServiceSetClient(service, testServiceCallback, &badCtx));
    check("netservice-bad-version-no-retain",
        state1.retainCount == 0 && state1.releaseCount == 0);

    CFNetServiceClientContext ctx1 = {
        0, &state1, testRetain, testRelease, testCopyDescription
    };
    check("netservice-set-client",
        CFNetServiceSetClient(service, testServiceCallback, &ctx1));
    check("netservice-set-client-retained",
        state1.retainCount == 1 && state1.releaseCount == 0);

    CFStringRef desc = CFCopyDescription(service);
    check("netservice-description", desc != NULL);
    if(desc) CFRelease(desc);

    CallbackState state2 = {0};
    CFNetServiceClientContext ctx2 = {
        0, &state2, testRetain, testRelease, NULL
    };
    check("netservice-replace-client",
        CFNetServiceSetClient(service, testServiceCallback, &ctx2));
    check("netservice-replace-releases-old",
        state1.releaseCount == 1 && state2.retainCount == 1 &&
        state2.releaseCount == 0);

    // Clear via NULL callback
    check("netservice-clear-client",
        CFNetServiceSetClient(service, NULL, NULL));
    check("netservice-clear-releases", state2.releaseCount == 1);

    // Schedule, register/resolve/cancel with error canaries
    CallbackState state3 = {0};
    state3.stopRunLoopOnCallback = YES;
    state3.clearClientInCallback = YES;
    CFNetServiceClientContext ctx3 = {
        0, &state3, testRetain, testRelease, NULL
    };
    check("netservice-reattach-client",
        CFNetServiceSetClient(service, testServiceCallback, &ctx3));

    CFRunLoopRef rl = CFRunLoopGetCurrent();
    CFNetServiceScheduleWithRunLoop(service, rl, kCFRunLoopCommonModes);

    // Resolve an unpublished service with a very short timeout so the
    // callback fires with a timeout CFStreamError staged on the guest stack.
    ErrorGuard guard = {beforeCanary, {-77, -12345}, afterCanary};
    Boolean started = CFNetServiceResolveWithTimeout(service, 0.25, &guard.error);
    check("netservice-resolve-started", started);
    check("netservice-resolve-canaries", canariesIntact(&guard));
    if(started) {
        CFRunLoopRunInMode(kCFRunLoopDefaultMode, 2.0, false);
        check("netservice-resolve-callback-fired", state3.callbackCount >= 1);
        check("netservice-resolve-callback-service",
            state3.lastService == service);
        check("netservice-resolve-callback-error",
            state3.sawError &&
            state3.lastError.domain == kCFStreamErrorDomainNetServices &&
            state3.lastError.error == kCFNetServicesErrorTimeout);
        check("netservice-clear-in-callback-released",
            state3.releaseCount == 1);
    }

    CFNetServiceCancel(service);
    CFNetServiceUnscheduleFromRunLoop(service, rl, kCFRunLoopCommonModes);
    CFRelease(service);
    check("netservice-final-released", state3.releaseCount == 1);
}

static void testBrowserLifecycle(void) {
    check("browser-type-id", CFNetServiceBrowserGetTypeID() != 0);

    CallbackState badState = {0};
    CFNetServiceClientContext badCtx = {
        1, &badState, testRetain, testRelease, NULL
    };
    check("browser-create-null-cb",
        CFNetServiceBrowserCreate(kCFAllocatorDefault, NULL, &badCtx) == NULL);
    check("browser-create-null-ctx",
        CFNetServiceBrowserCreate(
            kCFAllocatorDefault, testBrowserCallback, NULL) == NULL);
    check("browser-create-bad-version",
        CFNetServiceBrowserCreate(
            kCFAllocatorDefault, testBrowserCallback, &badCtx) == NULL);
    check("browser-bad-version-no-retain",
        badState.retainCount == 0 && badState.releaseCount == 0);

    CallbackState state = {0};
    state.stopRunLoopOnCallback = YES;
    CFNetServiceClientContext ctx = {
        0, &state, testRetain, testRelease, testCopyDescription
    };
    CFNetServiceBrowserRef browser = CFNetServiceBrowserCreate(
        kCFAllocatorDefault, testBrowserCallback, &ctx);
    check("browser-create", browser != NULL);
    if(!browser) return;
    check("browser-type-match",
        CFGetTypeID(browser) == CFNetServiceBrowserGetTypeID());
    check("browser-retained",
        state.retainCount == 1 && state.releaseCount == 0);

    CFStringRef desc = CFCopyDescription(browser);
    check("browser-description", desc != NULL);
    if(desc) CFRelease(desc);

    CFRunLoopRef rl = CFRunLoopGetCurrent();
    CFNetServiceBrowserScheduleWithRunLoop(browser, rl, kCFRunLoopCommonModes);

    ErrorGuard guard = {beforeCanary, {-77, -12345}, afterCanary};
    Boolean searching = CFNetServiceBrowserSearchForServices(
        browser, CFSTR("local."), CFSTR("_lc32test._tcp."), &guard.error);
    check("browser-search-started", searching);
    check("browser-search-canaries", canariesIntact(&guard));

    if(searching) {
        ErrorGuard stopGuard = {
            beforeCanary, {kCFStreamErrorDomainNetServices, kCFNetServicesErrorCancel}, afterCanary
        };
        CFNetServiceBrowserStopSearch(browser, &stopGuard.error);
        check("browser-stop-canaries", canariesIntact(&stopGuard));
        CFRunLoopRunInMode(kCFRunLoopDefaultMode, 1.0, false);
        check("browser-stop-callback-fired", state.callbackCount >= 1);
        check("browser-stop-callback-browser", state.lastBrowser == browser);
        check("browser-stop-callback-error",
            state.sawError &&
            state.lastError.domain == kCFStreamErrorDomainNetServices &&
            state.lastError.error == kCFNetServicesErrorCancel);
    }

    CFNetServiceBrowserUnscheduleFromRunLoop(browser, rl, kCFRunLoopCommonModes);
    CFNetServiceBrowserInvalidate(browser);
    CFRelease(browser);
    check("browser-final-released", state.releaseCount == 1);
}

static void testArrayRoundTripProxyRefresh(void) {
    // Store service and browser in a native CFMutableArray, release the
    // original guest proxies, then retrieve fresh proxies and confirm the
    // callbacks receive the live proxy (not the freed original address).
    CFMutableArrayRef array = CFArrayCreateMutable(
        kCFAllocatorDefault, 0, &kCFTypeArrayCallBacks);
    check("roundtrip-array-create", array != NULL);
    if(!array) return;

    CallbackState svcState = {0};
    svcState.stopRunLoopOnCallback = YES;
    CFNetServiceClientContext svcCtx = {
        0, &svcState, testRetain, testRelease, NULL
    };
    CFNetServiceRef svc = CFNetServiceCreate(
        kCFAllocatorDefault, CFSTR("local."), CFSTR("_lc32rt._tcp."),
        CFSTR("LC32RoundTripSvc"), 45679);
    check("roundtrip-service-create", svc != NULL);
    if(svc) {
        check("roundtrip-service-set-client",
            CFNetServiceSetClient(svc, testServiceCallback, &svcCtx));
        CFArrayAppendValue(array, svc);
        CFRelease(svc);
        // Allocate intervening objects to encourage heap address reuse.
        CFMutableArrayRef churn = CFArrayCreateMutable(
            kCFAllocatorDefault, 0, &kCFTypeArrayCallBacks);
        for(int i = 0; i < 32; ++i) {
            CFNetServiceRef tmp = CFNetServiceCreate(
                kCFAllocatorDefault, CFSTR("local."), CFSTR("_lc32rt._tcp."),
                CFSTR("Churn"), 40000 + i);
            if(tmp) {
                CFArrayAppendValue(churn, tmp);
                CFRelease(tmp);
            }
        }
        CFNetServiceRef liveSvc = (CFNetServiceRef)CFArrayGetValueAtIndex(array, 0);
        check("roundtrip-service-retrieved", liveSvc != NULL);
        if(liveSvc) {
            CFRunLoopRef rl = CFRunLoopGetCurrent();
            CFNetServiceScheduleWithRunLoop(liveSvc, rl, kCFRunLoopCommonModes);
            Boolean started = CFNetServiceResolveWithTimeout(liveSvc, 0.25, NULL);
            check("roundtrip-service-resolve-started", started);
            if(started) {
                CFRunLoopRunInMode(kCFRunLoopDefaultMode, 2.0, false);
                check("roundtrip-service-callback-live-proxy",
                    svcState.callbackCount >= 1 &&
                    svcState.lastService == liveSvc &&
                    CFEqual(CFNetServiceGetName(svcState.lastService),
                            CFSTR("LC32RoundTripSvc")));
            }
            CFNetServiceCancel(liveSvc);
            CFNetServiceUnscheduleFromRunLoop(liveSvc, rl, kCFRunLoopCommonModes);
            CFNetServiceSetClient(liveSvc, NULL, NULL);
        }
        if(churn) CFRelease(churn);
    }

    CallbackState brState = {0};
    brState.stopRunLoopOnCallback = YES;
    CFNetServiceClientContext brCtx = {
        0, &brState, testRetain, testRelease, NULL
    };
    CFNetServiceBrowserRef br = CFNetServiceBrowserCreate(
        kCFAllocatorDefault, testBrowserCallback, &brCtx);
    check("roundtrip-browser-create", br != NULL);
    if(br) {
        CFArrayAppendValue(array, br);
        CFRelease(br);
        CFNetServiceBrowserRef liveBr =
            (CFNetServiceBrowserRef)CFArrayGetValueAtIndex(array, 1);
        check("roundtrip-browser-retrieved", liveBr != NULL);
        if(liveBr) {
            CFRunLoopRef rl = CFRunLoopGetCurrent();
            CFNetServiceBrowserScheduleWithRunLoop(liveBr, rl, kCFRunLoopCommonModes);
            Boolean started = CFNetServiceBrowserSearchForServices(
                liveBr, CFSTR("local."), CFSTR("_lc32rt._tcp."), NULL);
            check("roundtrip-browser-search-started", started);
            if(started) {
                CFStreamError stopErr = {
                    kCFStreamErrorDomainNetServices, kCFNetServicesErrorCancel
                };
                CFNetServiceBrowserStopSearch(liveBr, &stopErr);
                CFRunLoopRunInMode(kCFRunLoopDefaultMode, 1.0, false);
                check("roundtrip-browser-callback-live-proxy",
                    brState.callbackCount >= 1 &&
                    brState.lastBrowser == liveBr &&
                    CFGetTypeID(brState.lastBrowser) ==
                        CFNetServiceBrowserGetTypeID());
            }
            CFNetServiceBrowserUnscheduleFromRunLoop(
                liveBr, rl, kCFRunLoopCommonModes);
            CFNetServiceBrowserInvalidate(liveBr);
        }
    }

    CFRelease(array);
    check("roundtrip-contexts-released",
        svcState.releaseCount == 1 && brState.releaseCount == 1);
}

int main(void) {
    @autoreleasepool {
        testServiceClientLifecycle();
        testBrowserLifecycle();
        testArrayRoundTripProxyRefresh();
    }
    return failures ? 1 : 0;
}
