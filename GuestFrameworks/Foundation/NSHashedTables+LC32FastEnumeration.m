#import <Foundation/Foundation.h>

#include <stdint.h>

/* NSMapTable and NSHashTable belong to Foundation, so they cannot share the
 * CoreFoundation file that does this for the other collections. The guest
 * NSEnumerator keeps itself in extra[0] and fills the state (see
 * NSCollections+LC32FastEnumeration.m); later batches go back to it. */
static NSUInteger LC32CountByEnumeratingTable(
        NSEnumerator *enumerator, NSFastEnumerationState *state,
        id __unsafe_unretained objects[], NSUInteger count) {
    if(state && state->state)
        enumerator = (NSEnumerator *)(uintptr_t)state->extra[0];
    return [enumerator countByEnumeratingWithState:state
                                           objects:objects count:count];
}

@implementation NSMapTable (LC32FastEnumeration)
- (NSUInteger)countByEnumeratingWithState:(NSFastEnumerationState *)state
                                  objects:(id __unsafe_unretained [])objects
                                    count:(NSUInteger)count {
    // NSMapTable fast enumeration yields keys.
    return LC32CountByEnumeratingTable(
        state && !state->state ? [self keyEnumerator] : nil,
        state, objects, count);
}
@end

@implementation NSHashTable (LC32FastEnumeration)
- (NSUInteger)countByEnumeratingWithState:(NSFastEnumerationState *)state
                                  objects:(id __unsafe_unretained [])objects
                                    count:(NSUInteger)count {
    return LC32CountByEnumeratingTable(
        state && !state->state ? [self objectEnumerator] : nil,
        state, objects, count);
}
@end
