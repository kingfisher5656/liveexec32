#import <CoreFoundation/CoreFoundation.h>
#import <Foundation/Foundation.h>
#import <objc/runtime.h>

#include <pthread.h>
#include <stdint.h>
#include <stdio.h>

@interface NSObject (LC32TestHostSelf)
- (uint64_t)host_self;
@end

@interface NSSet (LC32TestComparatorSort)
- (NSArray *)sortedArrayUsingComparator:(NSComparator)cmptr;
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

    NSDateFormatter *formatter = [[NSDateFormatter alloc] init];
    [formatter setDateFormat:@"HH:mm:ss"];
    NSRunLoop *runLoop = [NSRunLoop currentRunLoop];

    unsigned expected = 0;

    for(int i = 0; i < count; ++i) {
        NSAutoreleasePool *pool = [NSAutoreleasePool new];
        NSDate *d = [NSDate date];
        if(!d || [d timeIntervalSince1970] <= 0) {
            ++failures;
        }
        if(hostIsTaggedPointer(d)) ++taggedSeen;
        attachProbe(d);
        ++expected;

        NSDate *initDate = [[NSDate alloc] init];
        if(!initDate || [initDate timeIntervalSince1970] <= 0) {
            ++failures;
        }
        if(hostIsTaggedPointer(initDate)) ++taggedSeen;
        attachProbe(initDate);
        ++expected;
        [initDate release];

        CFDateRef cfDate = CFDateCreate(kCFAllocatorDefault, 1000.0 + i);
        if(!cfDate || CFDateGetAbsoluteTime(cfDate) != 1000.0 + i) {
            ++failures;
        }
        if(hostIsTaggedPointer((id)cfDate)) ++taggedSeen;
        attachProbe((id)cfDate);
        ++expected;
        CFRelease(cfDate);

        // Transient value-producing instance methods must not accumulate on
        // long-lived receivers (NSDateFormatter, NSRunLoop, NSString).
        NSString *formatted = [formatter stringFromDate:d];
        if(!formatted || [formatted length] < 5) ++failures;
        attachProbe(formatted);
        ++expected;

        NSDate *limit = [runLoop limitDateForMode:NSDefaultRunLoopMode];
        if(limit && hostIsTaggedPointer(limit)) {
            attachProbe(limit);
            ++expected;
        }

        [pool drain];
    }

    [formatter release];

    const int32_t deallocs = currentDeallocCount() - before;
    const BOOL ok = failures == 0 && deallocs == (int32_t)expected;
    printf("tagged-date-dealloc: %s (deallocs=%d expected=%u tagged=%u failures=%u)\n",
           ok ? "PASS" : "FAIL", (int)deallocs, expected, taggedSeen, failures);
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

    // Owning containers must preserve the guest proxies across pool drain!
    const int32_t deallocsAfterOuter = currentDeallocCount() - before;
    if(deallocsAfterOuter != 0) {
        fprintf(stderr,
                "tagged-canonical: expected 0 proxy deallocs while arrays live, got %d\n",
                (int)deallocsAfterOuter);
        ++failures;
    }

    // Retrieving again must return the exact same live proxies.
    NSAutoreleasePool *second = [NSAutoreleasePool new];
    NSString *s2 = [arr objectAtIndex:0];
    NSNumber *n2 = [numArr objectAtIndex:0];
    if(s2 != s || n2 != n ||
       ![s2 isEqualToString:@"tag-42"] || [n2 intValue] != 12345) {
        fprintf(stderr, "tagged-canonical: post-drain identity or value mismatch\n");
        ++failures;
    }
    [second drain];

    [arr release];
    [numArr release];

    const int32_t deallocsTotal = currentDeallocCount() - before;
    if(deallocsTotal != 2) {
        fprintf(stderr,
                "tagged-canonical: expected 2 total proxy deallocs after container release, got %d\n",
                (int)deallocsTotal);
        ++failures;
    }

    printf("tagged-canonical-and-reclaim: %s (sTagged=%d nTagged=%d deallocs=%d/2 failures=%u)\n",
           failures ? "FAIL" : "PASS", (int)sTagged, (int)nTagged,
           (int)deallocsTotal, failures);
    return failures;
}

// Reproduces Battleship Craft -[BSViewController appVersion] /
// -[BSRootViewController showNoteBackupAlertView:]: unretained cache of a
// tagged NSString retrieved from a dictionary and passed through -description,
// then formatted after autorelease pool drains and heap churn.
static unsigned testBattleshipUnretainedDictionaryCache(void) {
    unsigned failures = 0;
    const int32_t before = currentDeallocCount();

    NSDictionary *info = nil;
    NSString *unretainedCached = nil;
    NSString *otherUnretained = nil;
    BOOL sawTagged = NO;

    NSAutoreleasePool *p1 = [NSAutoreleasePool new];
    NSString *v1 = [NSString stringWithFormat:@"%d.%d.%d", 1, 6, 1];
    NSString *v2 = [NSString stringWithFormat:@"%d.%d", 2, 0];
    sawTagged = hostIsTaggedPointer(v1) && hostIsTaggedPointer(v2);
    info = [[NSDictionary alloc] initWithObjectsAndKeys:
            v1, @"CFBundleShortVersionString",
            v2, @"OtherKey", nil];
    [p1 drain];

    NSAutoreleasePool *p2 = [NSAutoreleasePool new];
    unretainedCached = [[info objectForKey:@"CFBundleShortVersionString"] description];
    otherUnretained = [info objectForKey:@"OtherKey"];
    attachProbe(unretainedCached);
    attachProbe(otherUnretained);
    [p2 drain];

    // Churn guest heap allocations so a freed proxy would be scribbled/reused.
    NSAutoreleasePool *p3 = [NSAutoreleasePool new];
    for(int i = 0; i < 64; ++i) {
        NSString *noise = [NSString stringWithFormat:@"churn-%d-padding-text", i];
        if([noise length] == 0) ++failures;
    }
    NSString *combined = [NSString stringWithFormat:@"%@%@",
                          @"noteBackup", unretainedCached];
    NSString *combined2 = [NSString stringWithFormat:@"%@:%@",
                           unretainedCached, otherUnretained];
    if(![combined isEqualToString:@"noteBackup1.6.1"] ||
       ![combined2 isEqualToString:@"1.6.1:2.0"]) {
        fprintf(stderr, "battleship-cache: formatted mismatch (%s / %s)\n",
                combined.UTF8String ?: "(nil)",
                combined2.UTF8String ?: "(nil)");
        ++failures;
    }
    if(currentDeallocCount() - before != 0) {
        fprintf(stderr, "battleship-cache: premature proxy dealloc while dict live\n");
        ++failures;
    }
    [p3 drain];

    [info release];
    const int32_t deallocs = currentDeallocCount() - before;
    if(deallocs != 2) {
        fprintf(stderr, "battleship-cache: expected 2 deallocs after dict release, got %d\n",
                (int)deallocs);
        ++failures;
    }

    printf("tagged-battleship-cache: %s (tagged=%d deallocs=%d/2 failures=%u)\n",
           failures ? "FAIL" : "PASS", (int)sawTagged, (int)deallocs, failures);
    return failures;
}

static unsigned testCollectionMutationsAndReclamation(void) {
    unsigned failures = 0;
    const int32_t before = currentDeallocCount();

    // 1. Insert before first read, duplicate members, shared across containers.
    NSMutableArray *a1 = [[NSMutableArray alloc] init];
    NSMutableArray *a2 = [[NSMutableArray alloc] init];
    NSString *dup = nil;
    {
        NSAutoreleasePool *pool = [NSAutoreleasePool new];
        NSString *s = [[NSString alloc] initWithFormat:@"dup-%d", 7];
        dup = s;
        attachProbe(s);
        [a1 addObject:s];
        [a1 addObject:s];
        [a2 addObject:s];
        [s release];
        [pool drain];
    }
    if(currentDeallocCount() - before != 0) {
        fprintf(stderr, "collection-mut: dup dealloced before removal\n");
        ++failures;
    }
    [a1 removeObjectAtIndex:0];
    // Still present once in a1 and once in a2.
    {
        NSAutoreleasePool *pool = [NSAutoreleasePool new];
        if(currentDeallocCount() - before != 0 || [a1 objectAtIndex:0] != dup) {
            fprintf(stderr, "collection-mut: duplicate removal broke remaining entry\n");
            ++failures;
        }
        [pool drain];
    }
    [a1 removeObjectAtIndex:0];
    // Still owned by a2.
    {
        NSAutoreleasePool *pool = [NSAutoreleasePool new];
        if(currentDeallocCount() - before != 0 || [a2 objectAtIndex:0] != dup) {
            fprintf(stderr, "collection-mut: removing from a1 broke a2\n");
            ++failures;
        }
        [pool drain];
    }
    [a2 removeAllObjects];
    if(currentDeallocCount() - before != 1) {
        fprintf(stderr, "collection-mut: expected 1 dealloc after removeAllObjects, got %d\n",
                (int)(currentDeallocCount() - before));
        ++failures;
    }
    [a1 release];
    [a2 release];

    // 2. Rolling replacement in NSMutableDictionary & NSMutableArray must not leak.
    const int32_t rollingBefore = currentDeallocCount();
    NSMutableDictionary *dict = [[NSMutableDictionary alloc] init];
    NSMutableArray *arr = [[NSMutableArray alloc] init];
    [arr addObject:@"seed"];
    const int iterations = 250;
    for(int i = 0; i < iterations; ++i) {
        NSAutoreleasePool *pool = [NSAutoreleasePool new];
        NSNumber *num = [NSNumber numberWithInt:100000 + i];
        attachProbe(num);
        [dict setObject:num forKey:@"frame"];
        if([dict objectForKey:@"frame"] != num) ++failures;

        NSString *str = [NSString stringWithFormat:@"f%d", i];
        attachProbe(str);
        [arr replaceObjectAtIndex:0 withObject:str];
        if([arr objectAtIndex:0] != str) ++failures;
        [pool drain];
    }
    // Only the final 2 entries should still be alive (iterations - 1 replaced each).
    const int32_t rollingMid = currentDeallocCount() - rollingBefore;
    if(rollingMid != (iterations - 1) * 2) {
        fprintf(stderr, "collection-mut: rolling leak mid=%d expected=%d\n",
                (int)rollingMid, (iterations - 1) * 2);
        ++failures;
    }
    [dict removeObjectForKey:@"frame"];
    [arr removeLastObject];
    const int32_t rollingEnd = currentDeallocCount() - rollingBefore;
    if(rollingEnd != iterations * 2) {
        fprintf(stderr, "collection-mut: rolling end=%d expected=%d\n",
                (int)rollingEnd, iterations * 2);
        ++failures;
    }
    [dict release];
    [arr release];

    // 3. Fast enumeration must anchor through the underlying collection.
    const int32_t enumBefore = currentDeallocCount();
    NSArray *enumArr = nil;
    NSString *enumerated = nil;
    {
        NSAutoreleasePool *pool = [NSAutoreleasePool new];
        enumArr = [[NSArray alloc] initWithObjects:
                   [NSString stringWithFormat:@"en-%d", 9], nil];
        [pool drain];
    }
    {
        NSAutoreleasePool *pool = [NSAutoreleasePool new];
        for(NSString *item in enumArr) {
            enumerated = item;
            attachProbe(item);
        }
        [pool drain];
    }
    if(currentDeallocCount() - enumBefore != 0 ||
       ![enumerated isEqualToString:@"en-9"]) {
        fprintf(stderr, "collection-mut: fast-enum member died after pool drain\n");
        ++failures;
    }
    [enumArr release];
    if(currentDeallocCount() - enumBefore != 1) {
        fprintf(stderr, "collection-mut: fast-enum member leaked after array release\n");
        ++failures;
    }

    // 4. CF <-> ObjC parity & weak CFSet callbacks (no accidental ownership).
    const int32_t cfBefore = currentDeallocCount();
    CFMutableDictionaryRef cfDict = CFDictionaryCreateMutable(
        kCFAllocatorDefault, 0,
        &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    NSString *cfVal = nil;
    {
        NSAutoreleasePool *pool = [NSAutoreleasePool new];
        NSString *v = [NSString stringWithFormat:@"cf-%d", 3];
        CFDictionarySetValue(cfDict, CFSTR("k"), (const void *)v);
        [pool drain];
    }
    {
        NSAutoreleasePool *pool = [NSAutoreleasePool new];
        cfVal = (NSString *)CFDictionaryGetValue(cfDict, CFSTR("k"));
        attachProbe(cfVal);
        [pool drain];
    }
    if(currentDeallocCount() - cfBefore != 0 ||
       ![cfVal isEqualToString:@"cf-3"]) {
        fprintf(stderr, "collection-mut: CFDictionary value died prematurely\n");
        ++failures;
    }
    // Remove through Objective-C toll-free bridge -> must reconcile shared table!
    [(NSMutableDictionary *)cfDict removeObjectForKey:@"k"];
    if(currentDeallocCount() - cfBefore != 1) {
        fprintf(stderr, "collection-mut: CF->ObjC removal did not reconcile (%d)\n",
                (int)(currentDeallocCount() - cfBefore));
        ++failures;
    }
    CFRelease(cfDict);

    // Weak CFSet (NULL callbacks) must NOT anchor tagged proxies.
    const int32_t weakBefore = currentDeallocCount();
    CFSetCallBacks weakCbs = {0, NULL, NULL, NULL, NULL, NULL};
    CFMutableSetRef weakSet = CFSetCreateMutable(kCFAllocatorDefault, 0, &weakCbs);
    {
        NSAutoreleasePool *pool = [NSAutoreleasePool new];
        NSString *wv = [NSString stringWithFormat:@"wk-%d", 5];
        CFSetAddValue(weakSet, (const void *)wv);
        NSString *got = (NSString *)CFSetGetValue(weakSet, (const void *)wv);
        attachProbe(got);
        [pool drain];
    }
    const int32_t weakDeallocs = currentDeallocCount() - weakBefore;
    CFRelease(weakSet);
    if(weakDeallocs != 1) {
        fprintf(stderr, "collection-mut: weak CFSet accidentally retained tagged proxy (deallocs=%d)\n",
                (int)weakDeallocs);
        ++failures;
    }

    // 5. Dictionary KVC valueForKey: & nested valueForKeyPath: from JSON (no prior guest proxy).
    const int32_t kvcBefore = currentDeallocCount();
    NSDictionary *kvcDict = nil;
    NSString *kvcVal = nil;
    NSString *nestedVal = nil;
    BOOL cntProbed = NO;
    {
        NSAutoreleasePool *pool = [NSAutoreleasePool new];
        NSData *json = [@"{\"ver\":\"kv-1\",\"info\":{\"version\":\"1.6.1\"}}"
            dataUsingEncoding:NSUTF8StringEncoding];
        kvcDict = [[NSJSONSerialization JSONObjectWithData:json
                                                   options:0
                                                     error:NULL] retain];
        [pool drain];
    }
    {
        NSAutoreleasePool *pool = [NSAutoreleasePool new];
        kvcVal = [kvcDict valueForKey:@"ver"];
        attachProbe(kvcVal);
        nestedVal = [kvcDict valueForKeyPath:@"info.version"];
        attachProbe(nestedVal);
        NSNumber *cnt = [kvcDict valueForKey:@"@count"];
        if([cnt intValue] != 2) ++failures;
        // When tagged pointers are off (e.g. Catalyst), @(2) is an immortal
        // CFNumber singleton; only probe it when it is a tagged pointer.
        if(hostIsTaggedPointer(cnt)) {
            attachProbe(cnt);
            cntProbed = YES;
        }
        [pool drain];
    }
    // @count (computed) must have deallocated if tagged, while kvcVal & nestedVal stay alive.
    const int32_t expectedCntDealloc = cntProbed ? 1 : 0;
    if(currentDeallocCount() - kvcBefore != expectedCntDealloc ||
       ![kvcVal isEqualToString:@"kv-1"] ||
       ![nestedVal isEqualToString:@"1.6.1"]) {
        fprintf(stderr, "collection-mut: KVC ownership mismatch (deallocs=%d expected=%d)\n",
                (int)(currentDeallocCount() - kvcBefore), (int)expectedCntDealloc);
        ++failures;
    }
    [kvcDict release];
    if(currentDeallocCount() - kvcBefore != expectedCntDealloc + 2) {
        fprintf(stderr, "collection-mut: KVC member leaked after dict release (%d)\n",
                (int)(currentDeallocCount() - kvcBefore));
        ++failures;
    }

    // 5a. Immutable root dictionary mutating a nested mutable dict via setValue:forKeyPath:.
    const int32_t immKvcBefore = currentDeallocCount();
    NSMutableDictionary *immChild = [[NSMutableDictionary alloc] init];
    NSDictionary *immRoot = nil;
    {
        NSAutoreleasePool *pool = [NSAutoreleasePool new];
        immRoot = [[NSDictionary alloc] initWithObjectsAndKeys:immChild, @"info", nil];
        [pool drain];
    }
    NSNumber *immValPtr = nil;
    {
        NSAutoreleasePool *pool = [NSAutoreleasePool new];
        NSNumber *v = [[NSNumber alloc] initWithInt:771055];
        immValPtr = v;
        attachProbe(v);
        [immRoot setValue:v forKeyPath:@"info.version"];
        [v release];
        [pool drain];
    }
    if(currentDeallocCount() - immKvcBefore != 0) {
        fprintf(stderr, "collection-mut: immutable-root setValue:forKeyPath: lost proxy\n");
        ++failures;
    }
    {
        NSAutoreleasePool *pool = [NSAutoreleasePool new];
        if([immChild objectForKey:@"version"] != immValPtr) ++failures;
        [pool drain];
    }
    [immRoot release];
    [immChild release];
    if(currentDeallocCount() - immKvcBefore != 1) {
        fprintf(stderr, "collection-mut: immutable-root setValue:forKeyPath: leaked (%d)\n",
                (int)(currentDeallocCount() - immKvcBefore));
        ++failures;
    }

    // 5b. KVC mutations setValue:forKeyPath: & setValuesForKeysWithDictionary:.
    const int32_t kvcMutBefore = currentDeallocCount();
    NSMutableDictionary *kvcMut = [[NSMutableDictionary alloc] init];
    NSNumber *kvcMutFirst = nil;
    {
        NSAutoreleasePool *pool = [NSAutoreleasePool new];
        NSNumber *n1 = [[NSNumber alloc] initWithInt:771101];
        kvcMutFirst = n1;
        attachProbe(n1);
        [kvcMut setValue:n1 forKeyPath:@"version"];
        [n1 release];
        [pool drain];
    }
    if(currentDeallocCount() - kvcMutBefore != 0) {
        fprintf(stderr, "collection-mut: setValue:forKeyPath: lost proxy\n");
        ++failures;
    }
    {
        NSAutoreleasePool *pool = [NSAutoreleasePool new];
        if([kvcMut objectForKey:@"version"] != kvcMutFirst) ++failures;
        NSNumber *n2 = [NSNumber numberWithInt:771102];
        attachProbe(n2);
        [kvcMut setValuesForKeysWithDictionary:
            [NSDictionary dictionaryWithObject:n2 forKey:@"version"]];
        [pool drain];
    }
    if(currentDeallocCount() - kvcMutBefore != 1) {
        fprintf(stderr, "collection-mut: setValuesForKeysWithDictionary did not reclaim replaced proxy (%d)\n",
                (int)(currentDeallocCount() - kvcMutBefore));
        ++failures;
    }
    [kvcMut release];
    if(currentDeallocCount() - kvcMutBefore != 2) {
        fprintf(stderr, "collection-mut: KVC-mutated proxy leaked after release (%d)\n",
                (int)(currentDeallocCount() - kvcMutBefore));
        ++failures;
    }

    // 6. NSSet sortedArrayUsingDescriptors: / Comparator & NSCountedSet subclass factory.
    const int32_t setBefore = currentDeallocCount();
    NSArray *sortedArr = nil;
    NSArray *sortedCmpArr = nil;
    NSNumber *setNum = nil;
    {
        NSAutoreleasePool *pool = [NSAutoreleasePool new];
        NSNumber *orig = [[NSNumber alloc] initWithInt:555111];
        setNum = orig;
        attachProbe(orig);
        NSCountedSet *cs = [NSCountedSet setWithObject:orig];
        sortedArr = [[cs sortedArrayUsingDescriptors:[NSArray array]] retain];
        sortedCmpArr = [[cs sortedArrayUsingComparator:^NSComparisonResult(id a, id b) {
            return [a compare:b];
        }] retain];
        [orig release];
        [pool drain];
    }
    {
        NSAutoreleasePool *pool = [NSAutoreleasePool new];
        if(currentDeallocCount() - setBefore != 0 ||
           [sortedArr objectAtIndex:0] != setNum ||
           [sortedCmpArr objectAtIndex:0] != setNum) {
            fprintf(stderr, "collection-mut: sortedArray/NSCountedSet lost proxy\n");
            ++failures;
        }
        [pool drain];
    }
    [sortedArr release];
    if(currentDeallocCount() - setBefore != 0) {
        fprintf(stderr, "collection-mut: sortedCmpArr lost proxy after releasing sortedArr\n");
        ++failures;
    }
    [sortedCmpArr release];
    if(currentDeallocCount() - setBefore != 1) {
        fprintf(stderr, "collection-mut: sortedArray member leaked\n");
        ++failures;
    }

    // 6b. NSMutableOrderedSet live proxy views (both Foundation and CF getters) must not leak,
    // while reversedOrderedSet (an immutable snapshot) must keep its own anchor after source clear.
    const int32_t viewBefore = currentDeallocCount();
    NSMutableOrderedSet *orderedSet = [[NSMutableOrderedSet alloc] init];
    NSArray *liveView = [[orderedSet array] retain];
    NSSet *liveSetView = [[orderedSet set] retain];
    const int viewIters = 100;
    for(int i = 0; i < viewIters; ++i) {
        NSAutoreleasePool *pool = [NSAutoreleasePool new];
        NSNumber *num = [NSNumber numberWithInt:880000 + i];
        attachProbe(num);
        [orderedSet addObject:num];
        if([liveView objectAtIndex:0] != num) ++failures;
        if((NSNumber *)CFArrayGetValueAtIndex((CFArrayRef)liveView, 0) != num) ++failures;
        if((NSNumber *)CFSetGetValue((CFSetRef)liveSetView, (const void *)num) != num) ++failures;
        [orderedSet removeAllObjects];
        [pool drain];
    }
    if(currentDeallocCount() - viewBefore != viewIters) {
        fprintf(stderr, "collection-mut: live ordered-set view leaked anchors (%d/%d)\n",
                (int)(currentDeallocCount() - viewBefore), viewIters);
        ++failures;
    }
    [liveSetView release];
    [liveView release];

    const int32_t revBefore = currentDeallocCount();
    NSOrderedSet *revSnap = nil;
    NSNumber *revVal = nil;
    {
        NSAutoreleasePool *pool = [NSAutoreleasePool new];
        NSNumber *num = [NSNumber numberWithInt:889001];
        attachProbe(num);
        revVal = num;
        [orderedSet addObject:num];
        revSnap = [[orderedSet reversedOrderedSet] retain];
        [orderedSet removeAllObjects];
        [pool drain];
    }
    if(currentDeallocCount() - revBefore != 0) {
        fprintf(stderr, "collection-mut: reversedOrderedSet snapshot lost proxy on source clear\n");
        ++failures;
    }
    {
        NSAutoreleasePool *pool = [NSAutoreleasePool new];
        if([revSnap objectAtIndex:0] != revVal) ++failures;
        [pool drain];
    }
    [revSnap release];
    if(currentDeallocCount() - revBefore != 1) {
        fprintf(stderr, "collection-mut: reversedOrderedSet snapshot leaked (%d)\n",
                (int)(currentDeallocCount() - revBefore));
        ++failures;
    }
    [orderedSet release];

    // 6c. NSArray firstObjectCommonWithArray: must anchor borrowed tagged member.
    const int32_t commonBefore = currentDeallocCount();
    NSArray *commonArr = nil;
    NSString *commonMember = nil;
    {
        NSAutoreleasePool *pool = [NSAutoreleasePool new];
        NSData *json = [@"[\"c-1\",\"c-2\"]" dataUsingEncoding:NSUTF8StringEncoding];
        commonArr = [[NSJSONSerialization JSONObjectWithData:json options:0 error:NULL] retain];
        [pool drain];
    }
    {
        NSAutoreleasePool *pool = [NSAutoreleasePool new];
        commonMember = [commonArr firstObjectCommonWithArray:commonArr];
        attachProbe(commonMember);
        [pool drain];
    }
    if(currentDeallocCount() - commonBefore != 0 || ![commonMember isEqualToString:@"c-1"]) {
        fprintf(stderr, "collection-mut: firstObjectCommonWithArray: lost proxy\n");
        ++failures;
    }
    [commonArr release];
    if(currentDeallocCount() - commonBefore != 1) {
        fprintf(stderr, "collection-mut: firstObjectCommonWithArray: leaked (%d)\n",
                (int)(currentDeallocCount() - commonBefore));
        ++failures;
    }

    // 7. Weak CFArray mutableCopy must stay non-retaining even through CFArrayGetValueAtIndex.
    const int32_t weakArrBefore = currentDeallocCount();
    CFArrayCallBacks weakArrCbs = {0, NULL, NULL, NULL, CFEqual};
    CFMutableArrayRef weakArr = CFArrayCreateMutable(kCFAllocatorDefault, 0, &weakArrCbs);
    NSMutableArray *weakArrCopy = nil;
    {
        NSAutoreleasePool *pool = [NSAutoreleasePool new];
        NSString *item = [NSString stringWithFormat:@"wa-%d", 8];
        CFArrayAppendValue(weakArr, (const void *)item);
        weakArrCopy = [(NSArray *)weakArr mutableCopy];
        NSString *got = (NSString *)CFArrayGetValueAtIndex((CFArrayRef)weakArrCopy, 0);
        attachProbe(got);
        [pool drain];
    }
    const int32_t weakArrDeallocs = currentDeallocCount() - weakArrBefore;
    [weakArrCopy release];
    CFRelease(weakArr);
    if(weakArrDeallocs != 1) {
        fprintf(stderr, "collection-mut: weak CFArray mutableCopy retained tagged proxy (%d)\n",
                (int)weakArrDeallocs);
        ++failures;
    }

    // 7b. Weak-value CFDictionary mutableCopy + CFDictionarySetValue must not retain weak values.
    const int32_t weakDictBefore = currentDeallocCount();
    CFDictionaryValueCallBacks weakValCbs = {0, NULL, NULL, NULL, CFEqual};
    CFMutableDictionaryRef weakDict = CFDictionaryCreateMutable(
        kCFAllocatorDefault, 0, &kCFTypeDictionaryKeyCallBacks, &weakValCbs);
    NSMutableDictionary *weakDictCopy = [(NSDictionary *)weakDict mutableCopy];
    {
        NSAutoreleasePool *pool = [NSAutoreleasePool new];
        for(int i = 0; i < 260; ++i) {
            CFDictionarySetValue((CFMutableDictionaryRef)weakDictCopy,
                (const void *)[NSString stringWithFormat:@"k%d", i],
                (const void *)@"v");
        }
        NSNumber *weakNum = [NSNumber numberWithInt:661234];
        attachProbe(weakNum);
        CFDictionarySetValue((CFMutableDictionaryRef)weakDictCopy,
            CFSTR("target"), (const void *)weakNum);
        [pool drain];
    }
    const int32_t weakDictDeallocs = currentDeallocCount() - weakDictBefore;
    [weakDictCopy release];
    CFRelease(weakDict);
    if(weakDictDeallocs != 1) {
        fprintf(stderr, "collection-mut: weak CFDictionary mutableCopy retained value (%d)\n",
                (int)weakDictDeallocs);
        ++failures;
    }

    // 8. Set insertion rejecting an equal distinct-representation tagged number must not retain it.
    const int32_t dupSetBefore = currentDeallocCount();
    NSMutableSet *numSet = [[NSMutableSet alloc] init];
    {
        NSAutoreleasePool *pool = [NSAutoreleasePool new];
        NSNumber *first = [NSNumber numberWithInt:123456];
        [numSet addObject:first];
        NSNumber *second = [NSNumber numberWithDouble:123456.0];
        if([second host_self] != [first host_self]) {
            attachProbe(second);
            [numSet addObject:second];
        } else {
            // If host coalesced both to the same pointer, attach a dummy probe so count stays 1.
            NSNumber *dummy = [NSNumber numberWithDouble:987654.25];
            attachProbe(dummy);
        }
        [pool drain];
    }
    if(currentDeallocCount() - dupSetBefore != 1) {
        fprintf(stderr, "collection-mut: rejected equal set member stayed retained (%d)\n",
                (int)(currentDeallocCount() - dupSetBefore));
        ++failures;
    }
    [numSet release];

    printf("tagged-collection-mutations: %s (failures=%u)\n",
           failures ? "FAIL" : "PASS", failures);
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
        NSNumber *initShared = [[NSNumber alloc] initWithInt:(int)(i % 3)];
        if(!now || !ref || [now timeIntervalSinceDate:ref] <= 0.0 ||
           [sharedNum intValue] != (int)(i % 5) ||
           [shortStr length] < 4 ||
           [initShared intValue] != (int)(i % 3)) {
            ++failures;
        }
        [initShared release];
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
    failures += testBattleshipUnretainedDictionaryCache();
    failures += testCollectionMutationsAndReclamation();
    failures += testConcurrentTaggedStress();
    return failures ? 1 : 0;
}
