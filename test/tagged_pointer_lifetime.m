#import <CoreFoundation/CoreFoundation.h>
#import <Foundation/Foundation.h>
#import <objc/runtime.h>

#include <pthread.h>
#include <stdint.h>
#include <stdio.h>

@interface NSObject (LC32TestHostSelf)
- (uint64_t)host_self;
@end

static BOOL hostIsTaggedPointer(id obj) {
    return (([obj host_self] >> 63) & 1ULL) != 0;
}

static pthread_mutex_t gDeallocLock = PTHREAD_MUTEX_INITIALIZER;
static int32_t gDeallocCount = 0;

static int32_t currentDeallocCount(void) {
    pthread_mutex_lock(&gDeallocLock);
    int32_t value = gDeallocCount;
    pthread_mutex_unlock(&gDeallocLock);
    return value;
}

@interface LC32TaggedProbe : NSObject
@end

@implementation LC32TaggedProbe
- (void)dealloc {
    pthread_mutex_lock(&gDeallocLock);
    ++gDeallocCount;
    pthread_mutex_unlock(&gDeallocLock);
    [super dealloc];
}
@end

static const void *kProbeKey = &kProbeKey;

static void attachProbe(id object) {
    LC32TaggedProbe *probe = [LC32TaggedProbe new];
    objc_setAssociatedObject(object, kProbeKey, probe,
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [probe release];
}

static unsigned testDateDeallocationAndChurn(void) {
    unsigned failures = 0;
    const int32_t before = currentDeallocCount();
    const int count = 200;
    unsigned taggedSeen = 0;

    for(int i = 0; i < count; ++i) {
        NSAutoreleasePool *pool = [NSAutoreleasePool new];
        NSDate *d = [NSDate date];
        if(!d || [d timeIntervalSince1970] <= 0) {
            ++failures;
        }
        if(hostIsTaggedPointer(d)) ++taggedSeen;
        attachProbe(d);

        NSDate *initDate = [[NSDate alloc] init];
        if(!initDate || [initDate timeIntervalSince1970] <= 0) {
            ++failures;
        }
        if(hostIsTaggedPointer(initDate)) ++taggedSeen;
        attachProbe(initDate);
        [initDate release];

        CFDateRef cfDate = CFDateCreate(kCFAllocatorDefault, 1000.0 + i);
        if(!cfDate || CFDateGetAbsoluteTime(cfDate) != 1000.0 + i) {
            ++failures;
        }
        if(hostIsTaggedPointer((id)cfDate)) ++taggedSeen;
        attachProbe((id)cfDate);
        CFRelease(cfDate);

        [pool drain];
    }

    const int32_t deallocs = currentDeallocCount() - before;
    const BOOL ok = failures == 0 && deallocs == count * 3;
    printf("tagged-date-dealloc: %s (deallocs=%d expected=%d tagged=%u failures=%u)\n",
           ok ? "PASS" : "FAIL", (int)deallocs, count * 3, taggedSeen, failures);
    return ok ? 0 : 1;
}

static unsigned testCanonicalIdentityAndReclamation(void) {
    unsigned failures = 0;
    const int32_t before = currentDeallocCount();

    NSAutoreleasePool *outer = [NSAutoreleasePool new];
    NSString *s = [[NSString alloc] initWithFormat:@"tag-%d", 42];
    const BOOL sTagged = hostIsTaggedPointer(s);
    attachProbe(s);
    NSArray *arr = [[NSArray alloc] initWithObjects:s, nil];
    if([arr objectAtIndex:0] != s) {
        fprintf(stderr, "tagged-canonical: NSString identity mismatch\n");
        ++failures;
    }

    NSNumber *n = [[NSNumber alloc] initWithInt:12345];
    const BOOL nTagged = hostIsTaggedPointer(n);
    attachProbe(n);
    NSArray *numArr = [[NSArray alloc] initWithObjects:n, nil];
    if([numArr objectAtIndex:0] != n) {
        fprintf(stderr, "tagged-canonical: NSNumber identity mismatch\n");
        ++failures;
    }

    // A second initializer producing the same tagged address must adopt the
    // existing live canonical proxy instead of publishing a competing one.
    NSNumber *nDup = [[NSNumber alloc] initWithInt:12345];
    if(nTagged && (nDup != n || [numArr objectAtIndex:0] != n)) {
        fprintf(stderr,
                "tagged-canonical: duplicate NSNumber init did not adopt canonical proxy\n");
        ++failures;
    }
    [nDup release];

    NSString *sDup = [[NSString alloc] initWithFormat:@"tag-%d", 42];
    if(sTagged && (sDup != s || [arr objectAtIndex:0] != s)) {
        fprintf(stderr,
                "tagged-canonical: duplicate NSString init did not adopt canonical proxy\n");
        ++failures;
    }
    [sDup release];

    [s release];
    [n release];
    [outer drain];

    const int32_t expectedAfterOuter = (sTagged ? 1 : 0) + (nTagged ? 1 : 0);
    const int32_t deallocsAfterDrop = currentDeallocCount() - before;
    if(deallocsAfterDrop != expectedAfterOuter) {
        fprintf(stderr,
                "tagged-canonical: expected %d proxy deallocs after outer drain, got %d (sTagged=%d nTagged=%d)\n",
                (int)expectedAfterOuter, (int)deallocsAfterDrop,
                (int)sTagged, (int)nTagged);
        ++failures;
    }

    // Re-materializing from native containers must produce valid guest proxies
    // and reclaim them cleanly once containers and pools are dropped.
    NSAutoreleasePool *second = [NSAutoreleasePool new];
    NSString *s2 = [arr objectAtIndex:0];
    NSNumber *n2 = [numArr objectAtIndex:0];
    if(![s2 isEqualToString:@"tag-42"] || [n2 intValue] != 12345) {
        fprintf(stderr, "tagged-canonical: rematerialized value mismatch\n");
        ++failures;
    }
    if(sTagged) attachProbe(s2);
    if(nTagged) attachProbe(n2);
    [second drain];

    [arr release];
    [numArr release];

    const int32_t expectedTotal = 2 + (sTagged ? 1 : 0) + (nTagged ? 1 : 0);
    const int32_t deallocsTotal = currentDeallocCount() - before;
    if(deallocsTotal != expectedTotal) {
        fprintf(stderr,
                "tagged-canonical: expected %d total proxy deallocs, got %d\n",
                (int)expectedTotal, (int)deallocsTotal);
        ++failures;
    }

    printf("tagged-canonical-and-reclaim: %s (sTagged=%d nTagged=%d deallocs=%d/%d failures=%u)\n",
           failures ? "FAIL" : "PASS", (int)sTagged, (int)nTagged,
           (int)deallocsTotal, (int)expectedTotal, failures);
    return failures;
}

typedef struct {
    unsigned worker;
    unsigned failures;
} StressWorker;

static void *stressWorker(void *ctx) {
    StressWorker *w = ctx;
    unsigned failures = 0;
    for(unsigned i = 0; i < 400; ++i) {
        NSAutoreleasePool *pool = [NSAutoreleasePool new];
        NSDate *now = [NSDate date];
        NSDate *ref = [NSDate dateWithTimeIntervalSinceReferenceDate:1000.0];
        NSNumber *sharedNum = [NSNumber numberWithInt:(int)(i % 5)];
        NSString *shortStr = [NSString stringWithFormat:@"w%u-%u",
                              w->worker, i % 5];
        if(!now || !ref || [now timeIntervalSinceDate:ref] <= 0.0 ||
           [sharedNum intValue] != (int)(i % 5) ||
           [shortStr length] < 4) {
            ++failures;
        }
        [pool drain];
    }
    w->failures = failures;
    return NULL;
}

static unsigned testConcurrentTaggedStress(void) {
    pthread_t threads[4];
    StressWorker workers[4] = {};
    unsigned failures = 0;
    unsigned started = 0;
    for(; started < 4; ++started) {
        workers[started].worker = started;
        if(pthread_create(&threads[started], NULL, stressWorker,
                          &workers[started]) != 0) {
            ++failures;
            break;
        }
    }
    for(unsigned i = 0; i < started; ++i) {
        if(pthread_join(threads[i], NULL) != 0) ++failures;
        failures += workers[i].failures;
    }
    printf("tagged-concurrent-stress: %s (failures=%u)\n",
           failures ? "FAIL" : "PASS", failures);
    return failures;
}

int main(void) {
    setvbuf(stdout, NULL, _IONBF, 0);
    unsigned failures = 0;
    failures += testDateDeallocationAndChurn();
    failures += testCanonicalIdentityAndReclamation();
    failures += testConcurrentTaggedStress();
    return failures ? 1 : 0;
}
