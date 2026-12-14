#import <Foundation/Foundation.h>

#include <pthread.h>
#include <stdint.h>
#include <stdlib.h>

/*
 * The retained enumerator below must not outlive its loop. Fast enumeration
 * has no completion callback: a loop left by break, return, goto or an
 * exception never makes the final call that finds the enumerator exhausted,
 * and the enumerator keeps its host collection and every object in it alive.
 * (Collapse 'Em All: LevelHelper's bodyWithTag:touchedAtPoint: returns from
 * inside a loop over a temporary spritesWithTag: array, so a tapped block was
 * never freed and its Box2D body kept holding up the blocks above it.)
 *
 * The retain itself stays, so a pool drained inside the loop body cannot free
 * the enumerator. Each thread records which stack slot holds the state of
 * each loop it retained an enumerator for. A loop's state is a local of a
 * frame that encloses every later call continuing that loop, and host-to-guest
 * callbacks run below the current guest SP. So once a later call on the same
 * thread runs in a frame above that slot, or a new loop starts in the same
 * slot, the old loop has ended. Its enumerator then goes to the current
 * autorelease pool and is released at the next drain, as a native temporary
 * collection would be; never synchronously inside unrelated guest code.
 */
typedef struct {
    uintptr_t state;
    id enumerator;
} LC32FastEnumerationOwner;

typedef struct {
    uint32_t count;
    uint32_t capacity;
    LC32FastEnumerationOwner *owners;
} LC32FastEnumerationOwners;

/* Only a state on this thread's stack, above the current frame, is tracked.
 * Guest pthread stacks sit next to heap memory (a worker's stack top was
 * 0x10281000), and the bridge stages heap states when native code enumerates
 * a guest collection, so a distance test cannot tell them apart. When the
 * reported bounds do not contain the current frame, nothing is tracked and the
 * loop keeps the release-on-exhaustion behaviour only. */
static BOOL LC32StateIsCallerStackSlot(uintptr_t state, uintptr_t frame) {
    if(state <= frame) return NO;
    pthread_t thread = pthread_self();
    const uintptr_t top = (uintptr_t)pthread_get_stackaddr_np(thread);
    const uintptr_t size = (uintptr_t)pthread_get_stacksize_np(thread);
    if(!top || !size || size > top) return NO;
    if(frame < top - size || frame >= top) return NO;
    return state < top;
}

static pthread_key_t LC32FastEnumerationOwnersKey;
static pthread_once_t LC32FastEnumerationOwnersOnce = PTHREAD_ONCE_INIT;
static BOOL LC32FastEnumerationOwnersReady;

static void LC32DestroyFastEnumerationOwners(void *value) {
    LC32FastEnumerationOwners *list = value;
    if(!list) return;
    // The thread is exiting, so none of its loops can continue.
    for(uint32_t index = 0; index < list->count; index++) {
        [list->owners[index].enumerator release];
    }
    free(list->owners);
    free(list);
}

static void LC32CreateFastEnumerationOwnersKey(void) {
    LC32FastEnumerationOwnersReady = pthread_key_create(
        &LC32FastEnumerationOwnersKey,
        LC32DestroyFastEnumerationOwners) == 0;
}

static LC32FastEnumerationOwners *LC32FastEnumerationOwnersForThread(
        BOOL create) {
    pthread_once(&LC32FastEnumerationOwnersOnce,
        LC32CreateFastEnumerationOwnersKey);
    if(!LC32FastEnumerationOwnersReady) return NULL;
    LC32FastEnumerationOwners *list =
        pthread_getspecific(LC32FastEnumerationOwnersKey);
    if(!list && create) {
        list = calloc(1, sizeof(*list));
        if(list && pthread_setspecific(
                LC32FastEnumerationOwnersKey, list) != 0) {
            free(list);
            list = NULL;
        }
    }
    return list;
}

static void LC32TrackFastEnumeration(uintptr_t state, id enumerator) {
    LC32FastEnumerationOwners *list =
        LC32FastEnumerationOwnersForThread(YES);
    if(!list) return;
    if(list->count == list->capacity) {
        const uint32_t capacity = list->capacity ? list->capacity * 2 : 8;
        LC32FastEnumerationOwner *owners = realloc(
            list->owners, capacity * sizeof(*owners));
        if(!owners) return;
        list->owners = owners;
        list->capacity = capacity;
    }
    list->owners[list->count++] = (LC32FastEnumerationOwner){
        state, enumerator,
    };
}

/* Each entry stands for one retain of its enumerator, so the exhausting call
 * removes one: the entry of this state when there is one, otherwise one for the
 * same enumerator. The latter covers a state that moved between batches, as
 * the bridge's per-batch staging for native code enumerating a guest
 * collection does, so no entry is left behind for an enumerator released
 * here. */
static void LC32ForgetFastEnumeration(uintptr_t state, id enumerator) {
    LC32FastEnumerationOwners *list =
        LC32FastEnumerationOwnersForThread(NO);
    if(!list) return;
    uint32_t match = 0;
    for(uint32_t index = list->count; index > 0; index--) {
        const LC32FastEnumerationOwner *owner = &list->owners[index - 1];
        if(owner->enumerator != enumerator) continue;
        match = index;
        if(owner->state == state) break;
    }
    if(match) list->owners[match - 1] = list->owners[--list->count];
}

/* frame: this call's frame address. A recorded slot below it lies in a frame
 * which has returned. reusedState: the slot of a loop starting now, or 0. */
static void LC32RetireEndedFastEnumerations(uintptr_t frame,
                                            uintptr_t reusedState) {
    LC32FastEnumerationOwners *list =
        LC32FastEnumerationOwnersForThread(NO);
    if(!list) return;
    for(uint32_t index = list->count; index > 0; index--) {
        // -autorelease below only queues a release, but stay correct if
        // anything it reaches enumerates and edits this list.
        if(index > list->count) continue;
        const LC32FastEnumerationOwner owner = list->owners[index - 1];
        if(owner.state >= frame && owner.state != reusedState) continue;
        list->owners[index - 1] = list->owners[--list->count];
        [owner.enumerator autorelease];
    }
}

// NSFastEnumerationState contains NSUInteger values and pointers, so its host
// and guest layouts cannot be shared. Keep the state in ARM32 guest memory and
// drive an ordinary bridged NSEnumerator one object at a time instead.
static NSUInteger LC32CountByEnumerating(
        NSEnumerator *enumerator,
        NSFastEnumerationState *state,
        id __unsafe_unretained objects[],
        NSUInteger count) {
    if(!state || !objects || !count) return 0;

    const uintptr_t frame = (uintptr_t)__builtin_frame_address(0);
    const uintptr_t stateAddress = (uintptr_t)state;
    LC32RetireEndedFastEnumerations(
        frame, state->state == 0 ? stateAddress : 0);

    if(state->state == 0) {
        state->state = 1;
        enumerator = [enumerator retain];
        state->extra[0] = (NSUInteger)(uintptr_t)enumerator;
        // The host collection's mutation counter is not guest-addressable.
        // Use a stable guest sentinel while the host enumerator performs its
        // own mutation checks at each nextObject fetch.
        state->extra[4] = 1;
        if(enumerator && LC32StateIsCallerStackSlot(stateAddress, frame)) {
            LC32TrackFastEnumeration(stateAddress, enumerator);
        }
    } else {
        enumerator = (NSEnumerator *)(uintptr_t)state->extra[0];
    }

    state->itemsPtr = objects;
    state->mutationsPtr = &state->extra[4];

    // A guest mutation sentinel cannot mirror the host collection's internal
    // counter. Returning one object per batch forces the next host-enumerator
    // fetch between guest loop iterations, preserving its mutation checks.
    count = MIN(count, (NSUInteger)1);
    NSUInteger produced = 0;
    BOOL exhausted = NO;
    while(produced < count) {
        id object = [enumerator nextObject];
        if(!object) {
            exhausted = YES;
            break;
        }
        objects[produced++] = object;
    }
    state->state += produced;
    if(exhausted) {
        state->extra[0] = 0;
        if(enumerator) {
            LC32ForgetFastEnumeration(stateAddress, enumerator);
            [enumerator release];
        }
    }
    return produced;
}

@implementation NSArray (LC32FastEnumeration)
- (NSUInteger)countByEnumeratingWithState:(NSFastEnumerationState *)state
                                  objects:(id __unsafe_unretained [])objects
                                    count:(NSUInteger)count {
    NSEnumerator *enumerator = state && state->state
        ? (NSEnumerator *)(uintptr_t)state->extra[0]
        : [self objectEnumerator];
    return LC32CountByEnumerating(enumerator, state, objects, count);
}
@end

@implementation NSDictionary (LC32FastEnumeration)
- (NSUInteger)countByEnumeratingWithState:(NSFastEnumerationState *)state
                                  objects:(id __unsafe_unretained [])objects
                                    count:(NSUInteger)count {
    // NSDictionary fast enumeration yields keys.
    NSEnumerator *enumerator = state && state->state
        ? (NSEnumerator *)(uintptr_t)state->extra[0]
        : [self keyEnumerator];
    return LC32CountByEnumerating(enumerator, state, objects, count);
}
@end

@implementation NSSet (LC32FastEnumeration)
- (NSUInteger)countByEnumeratingWithState:(NSFastEnumerationState *)state
                                  objects:(id __unsafe_unretained [])objects
                                    count:(NSUInteger)count {
    NSEnumerator *enumerator = state && state->state
        ? (NSEnumerator *)(uintptr_t)state->extra[0]
        : [self objectEnumerator];
    return LC32CountByEnumerating(enumerator, state, objects, count);
}
@end

@implementation NSOrderedSet (LC32FastEnumeration)
- (NSUInteger)countByEnumeratingWithState:(NSFastEnumerationState *)state
                                  objects:(id __unsafe_unretained [])objects
                                    count:(NSUInteger)count {
    NSEnumerator *enumerator = state && state->state
        ? (NSEnumerator *)(uintptr_t)state->extra[0]
        : [self objectEnumerator];
    return LC32CountByEnumerating(enumerator, state, objects, count);
}
@end

@implementation NSEnumerator (LC32FastEnumeration)
- (NSUInteger)countByEnumeratingWithState:(NSFastEnumerationState *)state
                                  objects:(id __unsafe_unretained [])objects
                                    count:(NSUInteger)count {
    return LC32CountByEnumerating(self, state, objects, count);
}
@end
