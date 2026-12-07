#import <Foundation/Foundation.h>
#include <stdio.h>

// Unity 5 keeps its displays in an NSMapTable and walks it with for-in.
int main(void) {
    @autoreleasepool {
        BOOL valid = YES;
        NSPointerFunctionsOptions options =
            NSPointerFunctionsStrongMemory |
            NSPointerFunctionsObjectPointerPersonality;
        NSMapTable *map = [NSMapTable mapTableWithKeyOptions:options
                                                valueOptions:options];
        for(id key in map) valid = key == nil; // empty
        NSMutableSet *expected = [NSMutableSet set];
        NSMutableArray *keys = [NSMutableArray array];
        for(int i = 0; i < 40; i++) {
            NSObject *key = [[[NSObject alloc] init] autorelease];
            [keys addObject:key];
            [expected addObject:key];
            [map setObject:[NSNumber numberWithInt:i] forKey:key];
        }
        unsigned seen = 0;
        for(NSObject *key in map) {
            NSNumber *value = [map objectForKey:key];
            valid = valid && value && [keys objectAtIndex:value.intValue] == key;
            [expected removeObject:key];
            seen++;
        }
        valid = valid && seen == 40 && expected.count == 0;

        NSHashTable *table = [NSHashTable weakObjectsHashTable];
        for(id object in keys) [table addObject:object];
        seen = 0;
        for(id object in table) {
            valid = valid && [keys containsObject:object];
            if(++seen == 5) break;
        }
        seen = 0;
        for(id object in table) seen += [keys containsObject:object];
        valid = valid && seen == 40;
        puts(valid ? "hashed table enumeration: PASS" : "hashed table enumeration: FAIL");
        return !valid;
    }
}
