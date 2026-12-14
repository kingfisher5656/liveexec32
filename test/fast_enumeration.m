#import <Foundation/Foundation.h>

#include <stdio.h>

static int checkCount(const char *name, NSUInteger actual,
                      NSUInteger expected) {
    BOOL passed = actual == expected;
    printf("%s: %s (%u)\n", name, passed ? "PASS" : "FAIL",
           (unsigned)actual);
    return !passed;
}

static NSUInteger probeDeallocs;

@interface LC32EnumerationProbe : NSObject
@end

@implementation LC32EnumerationProbe
- (void)dealloc {
    probeDeallocs++;
    [super dealloc];
}
@end

static NSMutableArray *temporaryProbes(NSUInteger count) {
    NSMutableArray *array = [NSMutableArray array];
    for(NSUInteger index = 0; index < count; index++) {
        LC32EnumerationProbe *probe = [[LC32EnumerationProbe alloc] init];
        [array addObject:probe];
        [probe release];
    }
    return array;
}

// LevelHelper's bodyWithTag:touchedAtPoint: shape: return from inside a loop
// over a temporary array, which never makes the final exhausting call.
static __attribute__((noinline)) id firstProbe(NSArray *array) {
    for(id object in array) return object;
    return nil;
}

static __attribute__((noinline)) NSUInteger breakAfter(
        NSArray *array, NSUInteger limit) {
    NSUInteger seen = 0;
    for(id object in array) {
        if(object) seen++;
        if(seen == limit) break;
    }
    return seen;
}

static __attribute__((noinline)) NSUInteger enumerateAll(NSArray *array) {
    NSUInteger seen = 0;
    for(id object in array) if(object) seen++;
    return seen;
}

// The inner loop restarts in the same state slot on each outer iteration; the
// restart must retire the loop it left by break while the outer one goes on.
static __attribute__((noinline)) NSUInteger nestedBreaks(
        NSArray *outerArray, NSUInteger *innerSeen,
        NSUInteger *deallocsInside) {
    NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
    NSUInteger outer = 0;
    for(id first in outerArray) {
        for(id second in temporaryProbes(2)) {
            if(second) (*innerSeen)++;
            break;
        }
        if(first) outer++;
    }
    [pool drain];
    *deallocsInside = probeDeallocs;
    return outer;
}

int main(void) {
    int failed = 0;
    NSMutableArray *array = [NSMutableArray arrayWithCapacity:40];
    NSMutableDictionary *dictionary =
        [NSMutableDictionary dictionaryWithCapacity:40];
    for(NSUInteger index = 0; index < 40; index++) {
        NSString *key = [NSString stringWithFormat:@"key-%u",
                                                   (unsigned)index];
        [array addObject:key];
        [dictionary setObject:key forKey:key];
    }

    NSUInteger arrayCount = 0;
    for(id object in array) if(object) arrayCount++;
    failed += checkCount("array-fast-enumeration", arrayCount, 40);

    NSUInteger dictionaryCount = 0;
    NSUInteger dictionaryValues = 0;
    for(id key in dictionary) {
        dictionaryCount++;
        if([dictionary objectForKey:key]) dictionaryValues++;
    }
    failed += checkCount("dictionary-fast-enumeration",
                         dictionaryCount, 40);
    failed += checkCount("dictionary-yields-keys", dictionaryValues, 40);

    NSSet *set = [NSSet setWithArray:array];
    NSUInteger setCount = 0;
    for(id object in set) if(object) setCount++;
    failed += checkCount("set-fast-enumeration", setCount, 40);

    NSOrderedSet *orderedSet = [NSOrderedSet orderedSetWithArray:array];
    NSUInteger orderedCount = 0;
    for(id object in orderedSet) if(object) orderedCount++;
    failed += checkCount("ordered-set-fast-enumeration", orderedCount, 40);

    NSUInteger enumeratorCount = 0;
    for(id object in [array objectEnumerator]) if(object) enumeratorCount++;
    failed += checkCount("enumerator-fast-enumeration", enumeratorCount, 40);

    // A loop left early must not keep its temporary collection alive: the
    // next enumeration from an enclosing frame hands the enumerator to the
    // current pool. Guest @autoreleasepool does not drain host autoreleases
    // (the host run loop does), so these cases use NSAutoreleasePool.
    probeDeallocs = 0;
    NSAutoreleasePool *outerPool = [[NSAutoreleasePool alloc] init];
    NSUInteger found = 0;
    NSAutoreleasePool *innerPool = [[NSAutoreleasePool alloc] init];
    if(firstProbe(temporaryProbes(3))) found++;
    found += breakAfter(temporaryProbes(4), 2) == 2;
    [innerPool drain];
    failed += checkCount("early-exit-loops-ran", found, 2);
    // A helper at the same depth as the ended loops cannot tell whether they
    // ended; it must still enumerate correctly.
    failed += checkCount("early-exit-sibling-loop", enumerateAll(array), 40);
    NSUInteger enclosing = 0;
    for(id object in array) if(object) enclosing++;
    failed += checkCount("early-exit-enclosing-loop", enclosing, 40);
    [outerPool drain];
    failed += checkCount("early-exit-frees-collection", probeDeallocs, 7);

    // The enumerator must survive a pool drained inside the loop body.
    outerPool = [[NSAutoreleasePool alloc] init];
    NSMutableArray *probes = [temporaryProbes(30) retain];
    probeDeallocs = 0;
    NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
    NSUInteger drainedSeen = 0;
    for(id object in probes) {
        if(object) drainedSeen++;
        if(drainedSeen % 7 == 0) {
            [pool drain];
            pool = [[NSAutoreleasePool alloc] init];
        }
    }
    [pool drain];
    failed += checkCount("pool-drained-in-loop", drainedSeen, 30);
    failed += checkCount("pool-drained-keeps-objects", probeDeallocs, 0);
    [probes release];
    [outerPool drain];
    failed += checkCount("pool-drained-frees-objects", probeDeallocs, 30);

    // Nested loops: every inner loop left by break but the last is retired
    // when the next one starts; the last when an enclosing frame enumerates.
    probeDeallocs = 0;
    outerPool = [[NSAutoreleasePool alloc] init];
    NSUInteger inner = 0;
    NSUInteger deallocsInside = 0;
    const NSUInteger outer = nestedBreaks(array, &inner, &deallocsInside);
    failed += checkCount("nested-break-outer", outer, 40);
    failed += checkCount("nested-break-inner", inner, 40);
    failed += checkCount("nested-break-retires-restarted", deallocsInside, 78);
    NSUInteger after = 0;
    for(id object in array) if(object) after++;
    failed += checkCount("nested-break-enclosing-loop", after, 40);
    [outerPool drain];
    failed += checkCount("nested-break-frees-last", probeDeallocs, 80);
    return failed != 0;
}
