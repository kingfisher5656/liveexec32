#import <CoreFoundation/CoreFoundation+LC32.h>
#import "LC32CFAllocator.h"
#import <objc/runtime.h>

#include <pthread.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

enum {
    LC32MaximumDictionaryApplyEntries = 1024 * 1024,
};

enum {
    LC32CustomDictionarySlotEmpty = 0,
    LC32CustomDictionarySlotOccupied = 1,
    LC32CustomDictionarySlotTombstone = 2,
};

typedef struct {
    const void *key;
    const void *value;
    CFHashCode hash;
    uint8_t state;
} LC32CustomCFDictionaryEntry;

@interface LC32CustomCFDictionary : NSObject <NSCopying, NSMutableCopying> {
@public
    CFAllocatorRef allocator;
    CFDictionaryKeyCallBacks keyCallbacks;
    CFDictionaryValueCallBacks valueCallbacks;
    LC32CustomCFDictionaryEntry *entries;
    size_t capacity;
    size_t count;
    size_t used;
    BOOL isMutable;
}
- (id)objectForKey:(id)key;
- (id)objectForKeyedSubscript:(id)key;
- (NSArray *)allKeys;
- (NSArray *)allValues;
- (void)setObject:(id)object forKey:(id)key;
- (void)setObject:(id)object forKeyedSubscript:(id)key;
- (void)removeObjectForKey:(id)key;
@end

static LC32CoreFoundationCallbacksMode LC32DictionaryKeyCallbacksMode(
    const CFDictionaryKeyCallBacks *callbacks);
static LC32CoreFoundationCallbacksMode LC32DictionaryValueCallbacksMode(
    const CFDictionaryValueCallBacks *callbacks);
static LC32CoreFoundationCallbacksMode LC32DictionaryKeyMode(
    CFDictionaryRef dictionary);
extern const void *__CFTypeCollectionRetain(CFAllocatorRef allocator,
                                             const void *ptr);
extern void __CFTypeCollectionRelease(CFAllocatorRef allocator,
                                      const void *ptr);

static Class LC32CustomCFDictionaryCachedClass;
static pthread_once_t LC32CustomCFDictionaryClassOnce = PTHREAD_ONCE_INIT;
static volatile int32_t LC32CustomCFDictionaryLiveCount;

static void LC32InitCustomCFDictionaryClass(void) {
    LC32CustomCFDictionaryCachedClass = [LC32CustomCFDictionary class];
}

Boolean LC32CFDictionaryIsCustom(CFTypeRef object) {
    if(!object) return false;
    pthread_once(&LC32CustomCFDictionaryClassOnce,
        LC32InitCustomCFDictionaryClass);
    return object_getClass((id)object) == LC32CustomCFDictionaryCachedClass;
}

Boolean LC32CFDictionaryHasLiveCustomInstances(void) {
    return __atomic_load_n(&LC32CustomCFDictionaryLiveCount,
        __ATOMIC_RELAXED) > 0;
}

static LC32CoreFoundationCallbacksMode LC32DictionaryValueMode(
    CFDictionaryRef dictionary);

Boolean LC32CFDictionaryHasNullCallbacks(CFDictionaryRef dictionary) {
    return dictionary != NULL && !LC32CFDictionaryIsCustom(dictionary) &&
        (LC32DictionaryKeyMode(dictionary) == LC32CoreFoundationCallbacksNull ||
         LC32DictionaryValueMode(dictionary) == LC32CoreFoundationCallbacksNull);
}

static inline LC32CustomCFDictionary *LC32CustomDictionary(
        CFDictionaryRef dictionary) {
    return LC32CFDictionaryIsCustom(dictionary)
        ? (LC32CustomCFDictionary *)(id)dictionary : nil;
}

CFAllocatorRef LC32CFDictionaryGetAllocator(CFTypeRef object) {
    LC32CustomCFDictionary *custom =
        LC32CustomDictionary((CFDictionaryRef)object);
    return custom ? custom->allocator : kCFAllocatorSystemDefault;
}

static inline CFAllocatorRef LC32CustomEffectiveAllocator(
        CFAllocatorRef allocator) {
    return allocator ? allocator : kCFAllocatorSystemDefault;
}

static CFHashCode LC32CustomKeyHash(
        const CFDictionaryKeyCallBacks *callbacks, const void *key) {
    if(callbacks->hash) return callbacks->hash(key);
    uintptr_t value = (uintptr_t)key;
    value ^= value >> 16;
    value *= 0x7feb352du;
    value ^= value >> 15;
    return (CFHashCode)value;
}

static Boolean LC32CustomKeyEqual(
        const CFDictionaryKeyCallBacks *callbacks,
        const void *first, const void *second) {
    if(first == second) return true;
    if(callbacks->equal) return callbacks->equal(first, second) != 0;
    return false;
}

static Boolean LC32CustomValueEqual(
        const CFDictionaryValueCallBacks *callbacks,
        const void *first, const void *second) {
    if(first == second) return true;
    if(callbacks->equal) return callbacks->equal(first, second) != 0;
    return false;
}

static size_t LC32CustomDictionaryBucketCapacity(size_t requested) {
    size_t capacity = 16;
    while(capacity < requested) {
        if(capacity > SIZE_MAX / 2) return 0;
        capacity <<= 1;
    }
    if(capacity > SIZE_MAX / sizeof(LC32CustomCFDictionaryEntry)) return 0;
    return capacity;
}

static Boolean LC32CustomDictionaryRehash(LC32CustomCFDictionary *dict,
                                          size_t minCapacity) {
    const size_t newCapacity = LC32CustomDictionaryBucketCapacity(minCapacity);
    if(!newCapacity) return false;
    const size_t bytes = newCapacity * sizeof(LC32CustomCFDictionaryEntry);
    if(bytes > (size_t)INT32_MAX) return false;
    LC32CustomCFDictionaryEntry *newEntries =
        (LC32CustomCFDictionaryEntry *)CFAllocatorAllocate(
            dict->allocator, (CFIndex)bytes, 0);
    if(!newEntries) return false;
    memset(newEntries, 0, bytes);
    const size_t mask = newCapacity - 1;
    for(size_t index = 0; index < dict->capacity; ++index) {
        const LC32CustomCFDictionaryEntry *oldEntry = &dict->entries[index];
        if(oldEntry->state != LC32CustomDictionarySlotOccupied) continue;
        size_t slot = (size_t)oldEntry->hash & mask;
        while(newEntries[slot].state == LC32CustomDictionarySlotOccupied)
            slot = (slot + 1) & mask;
        newEntries[slot] = *oldEntry;
    }
    if(dict->entries) {
        CFAllocatorDeallocate(dict->allocator, dict->entries);
    }
    dict->entries = newEntries;
    dict->capacity = newCapacity;
    dict->used = dict->count;
    return true;
}

static LC32CustomCFDictionaryEntry *LC32CustomDictionaryFindWithHash(
        LC32CustomCFDictionary *dict, const void *key, CFHashCode hash) {
    if(!dict->count || !dict->capacity) return NULL;
    const size_t mask = dict->capacity - 1;
    size_t slot = (size_t)hash & mask;
    for(size_t step = 0; step < dict->capacity; ++step) {
        LC32CustomCFDictionaryEntry *entry = &dict->entries[slot];
        if(entry->state == LC32CustomDictionarySlotEmpty) return NULL;
        if(entry->state == LC32CustomDictionarySlotOccupied &&
           entry->hash == hash &&
           LC32CustomKeyEqual(&dict->keyCallbacks, entry->key, key)) {
            return entry;
        }
        slot = (slot + 1) & mask;
    }
    return NULL;
}

static LC32CustomCFDictionaryEntry *LC32CustomDictionaryFind(
        LC32CustomCFDictionary *dict, const void *key, CFHashCode *outHash) {
    const CFHashCode hash = LC32CustomKeyHash(&dict->keyCallbacks, key);
    if(outHash) *outHash = hash;
    return LC32CustomDictionaryFindWithHash(dict, key, hash);
}

static void LC32CustomDictionarySet(LC32CustomCFDictionary *dict,
                                    const void *key, const void *value,
                                    BOOL replaceExisting,
                                    BOOL insertMissing) {
    if(!dict->isMutable) return;
    CFHashCode hash = 0;
    const void *retainedKey = NULL;
    const void *retainedValue = NULL;
    LC32CustomCFDictionaryEntry *existing =
        LC32CustomDictionaryFind(dict, key, &hash);
    if(existing) {
        if(!replaceExisting) return;
        retainedKey = dict->keyCallbacks.retain
            ? dict->keyCallbacks.retain(dict->allocator, key)
            : key;
        retainedValue = dict->valueCallbacks.retain
            ? dict->valueCallbacks.retain(dict->allocator, value)
            : value;
        const CFHashCode newHash =
            LC32CustomKeyHash(&dict->keyCallbacks, retainedKey);
        // Re-locate in case a custom retain callback mutated this dictionary.
        existing = LC32CustomDictionaryFindWithHash(dict, key, hash);
        if(existing && existing->hash == newHash) {
            const void *oldKey = existing->key;
            const void *oldValue = existing->value;
            existing->key = retainedKey;
            existing->value = retainedValue;
            if(dict->keyCallbacks.release) {
                dict->keyCallbacks.release(dict->allocator, oldKey);
            }
            if(dict->valueCallbacks.release) {
                dict->valueCallbacks.release(dict->allocator, oldValue);
            }
            return;
        }
        if(existing) {
            // Rare: retain returned a key whose hash differs from the lookup key.
            const void *oldKey = existing->key;
            const void *oldValue = existing->value;
            existing->key = NULL;
            existing->value = NULL;
            existing->hash = 0;
            existing->state = LC32CustomDictionarySlotTombstone;
            --dict->count;
            if(dict->keyCallbacks.release) {
                dict->keyCallbacks.release(dict->allocator, oldKey);
            }
            if(dict->valueCallbacks.release) {
                dict->valueCallbacks.release(dict->allocator, oldValue);
            }
        } else if(!insertMissing) {
            if(dict->keyCallbacks.release) {
                dict->keyCallbacks.release(dict->allocator, retainedKey);
            }
            if(dict->valueCallbacks.release) {
                dict->valueCallbacks.release(dict->allocator, retainedValue);
            }
            return;
        }
        hash = newHash;
    } else if(!insertMissing) {
        return;
    } else {
        retainedKey = dict->keyCallbacks.retain
            ? dict->keyCallbacks.retain(dict->allocator, key)
            : key;
        retainedValue = dict->valueCallbacks.retain
            ? dict->valueCallbacks.retain(dict->allocator, value)
            : value;
        // Re-hash the retained key in case retain returned a copy or canonical key.
        hash = LC32CustomKeyHash(&dict->keyCallbacks, retainedKey);
    }

    if(!dict->capacity || (dict->used + 1) * 10 >= dict->capacity * 7) {
        size_t target = dict->capacity ? dict->capacity : 16;
        if((dict->count + 1) * 2 >= target) {
            if(target > SIZE_MAX / 2) {
                if(dict->keyCallbacks.release) {
                    dict->keyCallbacks.release(dict->allocator, retainedKey);
                }
                if(dict->valueCallbacks.release) {
                    dict->valueCallbacks.release(dict->allocator, retainedValue);
                }
                CRSetCrashLogMessage("LC32: CFDictionary capacity overflow");
                HALT;
            }
            target <<= 1;
        }
        if(!LC32CustomDictionaryRehash(dict, target)) {
            if(dict->keyCallbacks.release) {
                dict->keyCallbacks.release(dict->allocator, retainedKey);
            }
            if(dict->valueCallbacks.release) {
                dict->valueCallbacks.release(dict->allocator, retainedValue);
            }
            CRSetCrashLogMessage("LC32: CFDictionary allocation failed");
            HALT;
        }
    }

    const size_t mask = dict->capacity - 1;
    size_t slot = (size_t)hash & mask;
    LC32CustomCFDictionaryEntry *firstTombstone = NULL;
    for(size_t step = 0; step < dict->capacity; ++step) {
        LC32CustomCFDictionaryEntry *entry = &dict->entries[slot];
        if(entry->state == LC32CustomDictionarySlotEmpty) {
            LC32CustomCFDictionaryEntry *dest =
                firstTombstone ? firstTombstone : entry;
            if(dest->state == LC32CustomDictionarySlotEmpty) ++dict->used;
            dest->key = retainedKey;
            dest->value = retainedValue;
            dest->hash = hash;
            dest->state = LC32CustomDictionarySlotOccupied;
            ++dict->count;
            return;
        }
        if(entry->state == LC32CustomDictionarySlotTombstone) {
            if(!firstTombstone) firstTombstone = entry;
        } else if(entry->hash == hash &&
                  LC32CustomKeyEqual(&dict->keyCallbacks, entry->key,
                                     retainedKey)) {
            // A reentrant retain callback inserted the same key.
            if(!replaceExisting) {
                if(dict->keyCallbacks.release) {
                    dict->keyCallbacks.release(dict->allocator, retainedKey);
                }
                if(dict->valueCallbacks.release) {
                    dict->valueCallbacks.release(dict->allocator, retainedValue);
                }
                return;
            }
            const void *oldKey = entry->key;
            const void *oldValue = entry->value;
            entry->key = retainedKey;
            entry->value = retainedValue;
            if(dict->keyCallbacks.release) {
                dict->keyCallbacks.release(dict->allocator, oldKey);
            }
            if(dict->valueCallbacks.release) {
                dict->valueCallbacks.release(dict->allocator, oldValue);
            }
            return;
        }
        slot = (slot + 1) & mask;
    }

    if(firstTombstone) {
        firstTombstone->key = retainedKey;
        firstTombstone->value = retainedValue;
        firstTombstone->hash = hash;
        firstTombstone->state = LC32CustomDictionarySlotOccupied;
        ++dict->count;
        return;
    }
    CRSetCrashLogMessage("LC32: CFDictionary table unexpectedly full");
    HALT;
}

static void LC32CustomDictionaryRemove(LC32CustomCFDictionary *dict,
                                       const void *key) {
    if(!dict->isMutable || !dict->count) return;
    LC32CustomCFDictionaryEntry *entry =
        LC32CustomDictionaryFind(dict, key, NULL);
    if(!entry) return;
    const void *oldKey = entry->key;
    const void *oldValue = entry->value;
    entry->key = NULL;
    entry->value = NULL;
    entry->hash = 0;
    entry->state = LC32CustomDictionarySlotTombstone;
    --dict->count;
    if(dict->keyCallbacks.release) {
        dict->keyCallbacks.release(dict->allocator, oldKey);
    }
    if(dict->valueCallbacks.release) {
        dict->valueCallbacks.release(dict->allocator, oldValue);
    }
}

static void LC32CustomDictionaryClearEntries(LC32CustomCFDictionary *dict) {
    LC32CustomCFDictionaryEntry *oldEntries = dict->entries;
    const size_t oldCapacity = dict->capacity;
    dict->entries = NULL;
    dict->capacity = 0;
    dict->count = 0;
    dict->used = 0;
    if(!oldEntries) return;
    for(size_t index = 0; index < oldCapacity; ++index) {
        if(oldEntries[index].state != LC32CustomDictionarySlotOccupied)
            continue;
        if(dict->keyCallbacks.release) {
            dict->keyCallbacks.release(dict->allocator,
                                       oldEntries[index].key);
        }
        if(dict->valueCallbacks.release) {
            dict->valueCallbacks.release(dict->allocator,
                                         oldEntries[index].value);
        }
    }
    CFAllocatorDeallocate(dict->allocator, oldEntries);
}

static LC32CustomCFDictionary *LC32CustomDictionaryCreate(
        CFAllocatorRef allocator,
        CFIndex capacity,
        const CFDictionaryKeyCallBacks *keyCallbacks,
        const CFDictionaryValueCallBacks *valueCallbacks,
        BOOL isMutable) {
    if(capacity < 0) return nil;
    LC32CustomCFDictionary *dict = [[LC32CustomCFDictionary alloc] init];
    if(!dict) return nil;
    __atomic_add_fetch(&LC32CustomCFDictionaryLiveCount, 1, __ATOMIC_RELAXED);
    dict->allocator = LC32CustomEffectiveAllocator(allocator);
    if(!LC32CFAllocatorIsBuiltin(dict->allocator)) {
        CFRetain(dict->allocator);
    }
    if(keyCallbacks) dict->keyCallbacks = *keyCallbacks;
    if(valueCallbacks) dict->valueCallbacks = *valueCallbacks;
    dict->isMutable = isMutable;
    if(capacity > 0) {
        const size_t requested = (size_t)capacity <= SIZE_MAX / 2
            ? (size_t)capacity * 2 : SIZE_MAX;
        if(requested == SIZE_MAX ||
           !LC32CustomDictionaryRehash(dict, requested)) {
            [dict release];
            return nil;
        }
    }
    return dict;
}

static LC32CustomCFDictionary *LC32CustomDictionaryClone(
        CFAllocatorRef allocator,
        LC32CustomCFDictionary *source, CFIndex capacity, BOOL isMutable) {
    if(capacity < 0) return nil;
    const CFAllocatorRef effectiveAllocator =
        LC32CustomEffectiveAllocator(allocator);
    if(!isMutable && !source->isMutable &&
       effectiveAllocator == source->allocator) {
        return [source retain];
    }
    const CFIndex initialCapacity =
        (size_t)capacity > source->count ? capacity : (CFIndex)source->count;
    LC32CustomCFDictionary *copy = LC32CustomDictionaryCreate(
        allocator, initialCapacity, &source->keyCallbacks,
        &source->valueCallbacks, YES);
    if(!copy) return nil;
    for(size_t index = 0; index < source->capacity; ++index) {
        if(source->entries[index].state != LC32CustomDictionarySlotOccupied)
            continue;
        LC32CustomDictionarySet(copy, source->entries[index].key,
            source->entries[index].value, YES, YES);
    }
    copy->isMutable = isMutable;
    return copy;
}

static Boolean LC32CustomKeyCallbacksAreCFType(
        const CFDictionaryKeyCallBacks *callbacks) {
    if(callbacks && callbacks->equal == (CFDictionaryEqualCallBack)CFEqual) {
        return true;
    }
    switch(LC32DictionaryKeyCallbacksMode(callbacks)) {
        case LC32CoreFoundationCallbacksCFType:
        case LC32CoreFoundationCallbacksCopyString:
        case LC32CoreFoundationCallbacksWeakCFType:
        case LC32CoreFoundationCallbacksWeakCFTypeNoDescription:
            return true;
        case LC32CoreFoundationCallbacksNull:
        case LC32CoreFoundationCallbacksRetainedObjectNoDescriptionOrEqual:
        case LC32CoreFoundationCallbacksInvalid:
            return false;
    }
    return false;
}

static Boolean LC32CustomValueCallbacksAreCFType(
        const CFDictionaryValueCallBacks *callbacks) {
    if(callbacks &&
       (callbacks->equal == (CFDictionaryEqualCallBack)CFEqual ||
        callbacks->retain == (CFDictionaryRetainCallBack)CFRetain ||
        callbacks->retain == __CFTypeCollectionRetain)) {
        return true;
    }
    switch(LC32DictionaryValueCallbacksMode(callbacks)) {
        case LC32CoreFoundationCallbacksCFType:
        case LC32CoreFoundationCallbacksWeakCFType:
        case LC32CoreFoundationCallbacksWeakCFTypeNoDescription:
            return true;
        case LC32CoreFoundationCallbacksNull:
        case LC32CoreFoundationCallbacksCopyString:
        case LC32CoreFoundationCallbacksRetainedObjectNoDescriptionOrEqual:
        case LC32CoreFoundationCallbacksInvalid:
            return false;
    }
    return false;
}

@implementation LC32CustomCFDictionary

- (void)dealloc {
    LC32CustomDictionaryClearEntries(self);
    if(self->allocator && !LC32CFAllocatorIsBuiltin(self->allocator)) {
        CFRelease(self->allocator);
        self->allocator = NULL;
    }
    __atomic_sub_fetch(&LC32CustomCFDictionaryLiveCount, 1, __ATOMIC_RELAXED);
    [super dealloc];
}

- (NSUInteger)count {
    return (NSUInteger)self->count;
}

- (id)objectForKey:(id)key {
    if(!key) return nil;
    return (id)CFDictionaryGetValue((CFDictionaryRef)(id)self, (const void *)key);
}

- (id)objectForKeyedSubscript:(id)key {
    return [self objectForKey:key];
}

- (NSArray *)allKeys {
    if(self->count == 0) {
        return [(id)CFArrayCreate(kCFAllocatorDefault, NULL, 0,
            &kCFTypeArrayCallBacks) autorelease];
    }
    const void **items = malloc(self->count * sizeof(const void *));
    if(!items) return nil;
    Boolean useCFTypeCallbacks =
        LC32CustomKeyCallbacksAreCFType(&self->keyCallbacks);
    CFIndex outIndex = 0;
    for(size_t index = 0; index < self->capacity; ++index) {
        if(self->entries[index].state == LC32CustomDictionarySlotOccupied) {
            const void *key = self->entries[index].key;
            if(!key || LC32CFAllocatorIsBuiltin((CFAllocatorRef)key)) {
                useCFTypeCallbacks = false;
            }
            items[outIndex++] = key;
        }
    }
    CFArrayRef arr = CFArrayCreate(kCFAllocatorDefault, items, outIndex,
        useCFTypeCallbacks ? &kCFTypeArrayCallBacks : NULL);
    free(items);
    return [(id)arr autorelease];
}

- (NSArray *)allValues {
    if(self->count == 0) {
        return [(id)CFArrayCreate(kCFAllocatorDefault, NULL, 0,
            &kCFTypeArrayCallBacks) autorelease];
    }
    const void **items = malloc(self->count * sizeof(const void *));
    if(!items) return nil;
    Boolean useCFTypeCallbacks =
        LC32CustomValueCallbacksAreCFType(&self->valueCallbacks);
    CFIndex outIndex = 0;
    for(size_t index = 0; index < self->capacity; ++index) {
        if(self->entries[index].state == LC32CustomDictionarySlotOccupied) {
            const void *value = self->entries[index].value;
            if(!value || LC32CFAllocatorIsBuiltin((CFAllocatorRef)value)) {
                useCFTypeCallbacks = false;
            }
            items[outIndex++] = value;
        }
    }
    CFArrayRef arr = CFArrayCreate(kCFAllocatorDefault, items, outIndex,
        useCFTypeCallbacks ? &kCFTypeArrayCallBacks : NULL);
    free(items);
    return [(id)arr autorelease];
}

- (void)setObject:(id)object forKey:(id)key {
    if(!self->isMutable || !key || !object) return;
    CFDictionarySetValue((CFMutableDictionaryRef)(id)self,
        (const void *)key, (const void *)object);
}

- (void)setObject:(id)object forKeyedSubscript:(id)key {
    if(object) [self setObject:object forKey:key];
    else [self removeObjectForKey:key];
}

- (void)removeObjectForKey:(id)key {
    if(!self->isMutable || !key) return;
    CFDictionaryRemoveValue((CFMutableDictionaryRef)(id)self, (const void *)key);
}

- (void)removeAllObjects {
    if(self->isMutable) LC32CustomDictionaryClearEntries(self);
}

- (id)copyWithZone:(NSZone *)zone {
    (void)zone;
    return LC32CustomDictionaryClone(self->allocator, self, 0, NO);
}

- (id)mutableCopyWithZone:(NSZone *)zone {
    (void)zone;
    return LC32CustomDictionaryClone(self->allocator, self, 0, YES);
}

- (NSUInteger)hash {
    return (NSUInteger)self->count;
}

- (BOOL)isEqual:(id)object {
    if(self == object) return YES;
    if(!object || CFGetTypeID((CFTypeRef)object) != CFDictionaryGetTypeID()) {
        return NO;
    }
    CFDictionaryRef otherDict = (CFDictionaryRef)object;
    if((CFIndex)self->count != CFDictionaryGetCount(otherDict)) return NO;
    if(self->count == 0) return YES;

    LC32CustomCFDictionary *other = LC32CustomDictionary(otherDict);
    if(other) {
        for(size_t index = 0; index < self->capacity; ++index) {
            if(self->entries[index].state != LC32CustomDictionarySlotOccupied)
                continue;
            LC32CustomCFDictionaryEntry *match = LC32CustomDictionaryFind(
                other, self->entries[index].key, NULL);
            if(!match || !LC32CustomValueEqual(&self->valueCallbacks,
                    self->entries[index].value, match->value)) {
                return NO;
            }
        }
        return YES;
    }

    const LC32CoreFoundationCallbacksMode otherKeyMode =
        LC32DictionaryKeyMode(otherDict);
    if(otherKeyMode != LC32CoreFoundationCallbacksNull &&
       !LC32CustomKeyCallbacksAreCFType(&self->keyCallbacks)) {
        return NO;
    }
    for(size_t index = 0; index < self->capacity; ++index) {
        if(self->entries[index].state != LC32CustomDictionarySlotOccupied)
            continue;
        const void *otherValue = NULL;
        if(!CFDictionaryGetValueIfPresent(
                otherDict, self->entries[index].key, &otherValue) ||
           !LC32CustomValueEqual(&self->valueCallbacks,
                self->entries[index].value, otherValue)) {
            return NO;
        }
    }
    return YES;
}

- (NSString *)description {
    NSMutableString *result = [NSMutableString stringWithFormat:
        @"<CFBasicHash %p>{type = %s dict, count = %zu, entries =>\n",
        self, self->isMutable ? "mutable" : "immutable", self->count];
    size_t printed = 0;
    for(size_t index = 0; index < self->capacity; ++index) {
        if(self->entries[index].state != LC32CustomDictionarySlotOccupied)
            continue;
        const void *key = self->entries[index].key;
        const void *value = self->entries[index].value;
        CFStringRef keyDesc = self->keyCallbacks.copyDescription
            ? self->keyCallbacks.copyDescription(key) : NULL;
        CFStringRef valueDesc = self->valueCallbacks.copyDescription
            ? self->valueCallbacks.copyDescription(value) : NULL;
        [result appendFormat:@"\t%zu : %@ = %@\n", printed++,
            keyDesc ? (NSString *)keyDesc
                    : [NSString stringWithFormat:@"%p", key],
            valueDesc ? (NSString *)valueDesc
                      : [NSString stringWithFormat:@"%p", value]];
        if(keyDesc) CFRelease(keyDesc);
        if(valueDesc) CFRelease(valueDesc);
    }
    [result appendString:@"}"];
    return result;
}

@end

@interface LC32CFDictionaryCallbackModes : NSObject {
@public
    LC32CoreFoundationCallbacksMode keyMode;
    LC32CoreFoundationCallbacksMode valueMode;
}
@end

@implementation LC32CFDictionaryCallbackModes
@end

static char LC32DictionaryCallbackModesAssociationKey;

static void LC32SetDictionaryCallbackModes(
        CFDictionaryRef dictionary,
        LC32CoreFoundationCallbacksMode keyMode,
        LC32CoreFoundationCallbacksMode valueMode) {
    if(!dictionary) return;
    LC32CFDictionaryCallbackModes *modes =
        [LC32CFDictionaryCallbackModes new];
    modes->keyMode = keyMode;
    modes->valueMode = valueMode;
    objc_setAssociatedObject((id)dictionary,
        &LC32DictionaryCallbackModesAssociationKey, modes,
        OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [modes release];
}

static LC32CFDictionaryCallbackModes *LC32DictionaryCallbackModes(
        CFDictionaryRef dictionary) {
    return dictionary ? objc_getAssociatedObject((id)dictionary,
        &LC32DictionaryCallbackModesAssociationKey) : nil;
}

static LC32CoreFoundationCallbacksMode LC32DictionaryKeyMode(
        CFDictionaryRef dictionary) {
    LC32CFDictionaryCallbackModes *modes =
        LC32DictionaryCallbackModes(dictionary);
    return modes ? modes->keyMode : LC32CoreFoundationCallbacksCFType;
}

static LC32CoreFoundationCallbacksMode LC32DictionaryValueMode(
        CFDictionaryRef dictionary) {
    LC32CFDictionaryCallbackModes *modes =
        LC32DictionaryCallbackModes(dictionary);
    return modes ? modes->valueMode : LC32CoreFoundationCallbacksCFType;
}

static uint64_t LC32DictionaryOperand(
        const void *value, LC32CoreFoundationCallbacksMode mode) {
    return mode == LC32CoreFoundationCallbacksNull
        ? LC32_CF_U32((uintptr_t)value) : LC32_CF_HOST(value);
}

static void LC32CopyObjectDictionaryEntry(
        const void *key, const void *value, void *context) {
    CFDictionarySetValue((CFMutableDictionaryRef)context, key, value);
}

static CFDictionaryRef LC32CopyDictionaryWithObjectEntriesDepth(
        CFDictionaryRef dictionary, unsigned depth,
        Boolean requireCFTypeCallbacks) {
    if(!dictionary || depth > 512) return NULL;
    LC32CustomCFDictionary *custom = LC32CustomDictionary(dictionary);
    if(custom) {
        if(requireCFTypeCallbacks &&
           (!LC32CustomKeyCallbacksAreCFType(&custom->keyCallbacks) ||
            !LC32CustomValueCallbacksAreCFType(&custom->valueCallbacks))) {
            return NULL;
        }
        CFMutableDictionaryRef copy = CFDictionaryCreateMutable(
            NULL, (CFIndex)custom->count, &kCFTypeDictionaryKeyCallBacks,
            &kCFTypeDictionaryValueCallBacks);
        if(!copy) return NULL;
        for(size_t index = 0; index < custom->capacity; ++index) {
            if(custom->entries[index].state != LC32CustomDictionarySlotOccupied)
                continue;
            const void *key = custom->entries[index].key;
            const void *value = custom->entries[index].value;
            if(!key || !value ||
               LC32CFAllocatorIsBuiltin((CFAllocatorRef)key) ||
               LC32CFAllocatorIsBuiltin((CFAllocatorRef)value)) {
                CFRelease(copy);
                return NULL;
            }
            if(LC32CFDictionaryIsCustom(value)) {
                CFDictionaryRef nested =
                    LC32CopyDictionaryWithObjectEntriesDepth(
                        (CFDictionaryRef)value, depth + 1,
                        requireCFTypeCallbacks);
                if(!nested) {
                    CFRelease(copy);
                    return NULL;
                }
                CFDictionarySetValue(copy, key, nested);
                CFRelease(nested);
            } else {
                CFDictionarySetValue(copy, key, value);
            }
        }
        return copy;
    }
    if(LC32DictionaryKeyMode(dictionary) != LC32CoreFoundationCallbacksNull &&
       LC32DictionaryValueMode(dictionary) != LC32CoreFoundationCallbacksNull)
        return (CFDictionaryRef)CFRetain(dictionary);

    // Raw CF containers must keep guest pointer identity for normal CF calls.
    // Only an explicitly object-valued consumer may request this native-object
    // snapshot. ApplyFunction decodes each side using the source's own modes;
    // SetValue then converts the guest objects using the destination's modes.
    CFMutableDictionaryRef copy = CFDictionaryCreateMutable(NULL, 0,
        &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    if(copy) CFDictionaryApplyFunction(dictionary, LC32CopyObjectDictionaryEntry, copy);
    return copy;
}

CFDictionaryRef LC32CopyDictionaryWithObjectEntries(CFDictionaryRef dictionary) {
    return LC32CopyDictionaryWithObjectEntriesDepth(dictionary, 0, false);
}

CFDictionaryRef LC32CopyPropertyListDictionary(CFDictionaryRef dictionary) {
    return LC32CopyDictionaryWithObjectEntriesDepth(dictionary, 0, true);
}

extern const void *__CFTypeCollectionRetain(CFAllocatorRef allocator,
                                             const void *ptr);
extern void __CFTypeCollectionRelease(CFAllocatorRef allocator,
                                      const void *ptr);

static CFHashCode LC32CFTypeCollectionHash(const void *ptr) {
    return [(id)ptr hash];
}

const CFDictionaryKeyCallBacks kCFTypeDictionaryKeyCallBacks = {
    0,
    __CFTypeCollectionRetain,
    __CFTypeCollectionRelease,
    (CFDictionaryCopyDescriptionCallBack)CFCopyDescription,
    (CFDictionaryEqualCallBack)CFEqual,
    LC32CFTypeCollectionHash,
};

const CFDictionaryValueCallBacks kCFTypeDictionaryValueCallBacks = {
    0,
    __CFTypeCollectionRetain,
    __CFTypeCollectionRelease,
    (CFDictionaryCopyDescriptionCallBack)CFCopyDescription,
    (CFDictionaryEqualCallBack)CFEqual,
};

static LC32CoreFoundationCallbacksMode LC32DictionaryKeyCallbacksMode(
        const CFDictionaryKeyCallBacks *callbacks) {
    if(!callbacks) return LC32CoreFoundationCallbacksNull;
    const CFDictionaryKeyCallBacks zeroCallbacks = {};
    if(memcmp(callbacks, &zeroCallbacks, sizeof(*callbacks)) == 0)
        return LC32CoreFoundationCallbacksNull;
    if(callbacks == &kCFTypeDictionaryKeyCallBacks ||
       memcmp(callbacks, &kCFTypeDictionaryKeyCallBacks,
              sizeof(*callbacks)) == 0) {
        return LC32CoreFoundationCallbacksCFType;
    }
    if(callbacks == &kCFCopyStringDictionaryKeyCallBacks ||
       memcmp(callbacks, &kCFCopyStringDictionaryKeyCallBacks,
              sizeof(*callbacks)) == 0) {
        return LC32CoreFoundationCallbacksCopyString;
    }
    if(callbacks->version == 0 && !callbacks->retain &&
       !callbacks->release &&
       callbacks->equal == (CFDictionaryEqualCallBack)CFEqual &&
       callbacks->hash == LC32CFTypeCollectionHash) {
        if(callbacks->copyDescription ==
                (CFDictionaryCopyDescriptionCallBack)CFCopyDescription) {
            return LC32CoreFoundationCallbacksWeakCFType;
        }
        if(!callbacks->copyDescription)
            return LC32CoreFoundationCallbacksWeakCFTypeNoDescription;
    }
    return LC32CoreFoundationCallbacksInvalid;
}

CFDictionaryRef CFDictionaryCreate(
        CFAllocatorRef allocator, const void **keys, const void **values,
        CFIndex numValues, const CFDictionaryKeyCallBacks *keyCallbacks,
        const CFDictionaryValueCallBacks *valueCallbacks) {
    if(numValues < 0 || (numValues && (!keys || !values))) return NULL;

    CFMutableDictionaryRef mutableDictionary = CFDictionaryCreateMutable(
        allocator, numValues, keyCallbacks, valueCallbacks);
    if(!mutableDictionary) return NULL;
    LC32CustomCFDictionary *custom = LC32CustomDictionary(mutableDictionary);
    for(CFIndex index = 0; index < numValues; ++index) {
        if(!custom && (!keys[index] || !values[index])) {
            CFRelease(mutableDictionary);
            return NULL;
        }
        CFDictionaryAddValue(mutableDictionary, keys[index], values[index]);
    }
    if(custom) {
        custom->isMutable = NO;
        return (CFDictionaryRef)mutableDictionary;
    }

    CFDictionaryRef dictionary =
        (CFDictionaryRef)[(NSDictionary *)mutableDictionary copy];
    LC32SetDictionaryCallbackModes(dictionary,
        LC32DictionaryKeyMode(mutableDictionary),
        LC32DictionaryValueMode(mutableDictionary));
    CFRelease(mutableDictionary);
    return dictionary;
}

static LC32CoreFoundationCallbacksMode LC32DictionaryValueCallbacksMode(
        const CFDictionaryValueCallBacks *callbacks) {
    if(!callbacks) return LC32CoreFoundationCallbacksNull;
    const CFDictionaryValueCallBacks zeroCallbacks = {};
    if(memcmp(callbacks, &zeroCallbacks, sizeof(*callbacks)) == 0)
        return LC32CoreFoundationCallbacksNull;
    if(callbacks == &kCFTypeDictionaryValueCallBacks ||
       memcmp(callbacks, &kCFTypeDictionaryValueCallBacks,
              sizeof(*callbacks)) == 0) {
        return LC32CoreFoundationCallbacksCFType;
    }
    if(callbacks->version == 0 && !callbacks->retain &&
       !callbacks->release &&
       callbacks->equal == (CFDictionaryEqualCallBack)CFEqual) {
        if(callbacks->copyDescription ==
                (CFDictionaryCopyDescriptionCallBack)CFCopyDescription) {
            return LC32CoreFoundationCallbacksWeakCFType;
        }
        if(!callbacks->copyDescription)
            return LC32CoreFoundationCallbacksWeakCFTypeNoDescription;
    }
    /*
     * Only bridge standard CFType retain/release callbacks directly to native
     * CF.  Arbitrary guest retain/release pointers may manage raw C structs
     * (e.g., FontLabel's FontTable cmap cache) or custom ObjC assertions
     * rather than plain CFType objects, so route them through
     * LC32CustomCFDictionary where the guest callbacks actually execute.
     */
    if(callbacks->version == 0 &&
       callbacks->retain == __CFTypeCollectionRetain &&
       callbacks->release == __CFTypeCollectionRelease &&
       !callbacks->copyDescription && !callbacks->equal) {
        return
            LC32CoreFoundationCallbacksRetainedObjectNoDescriptionOrEqual;
    }
    return LC32CoreFoundationCallbacksInvalid;
}

CFMutableDictionaryRef CFDictionaryCreateMutable(
        CFAllocatorRef allocator, CFIndex capacity,
        const CFDictionaryKeyCallBacks *keyCallbacks,
        const CFDictionaryValueCallBacks *valueCallbacks) {
    (void)allocator;
    if(capacity < 0) return NULL;
    const LC32CoreFoundationCallbacksMode keyMode =
        LC32DictionaryKeyCallbacksMode(keyCallbacks);
    const LC32CoreFoundationCallbacksMode valueMode =
        LC32DictionaryValueCallbacksMode(valueCallbacks);
    if(keyMode == LC32CoreFoundationCallbacksInvalid ||
       valueMode == LC32CoreFoundationCallbacksInvalid) {
        return (CFMutableDictionaryRef)(id)LC32CustomDictionaryCreate(
            allocator, capacity, keyCallbacks, valueCallbacks, YES);
    }
    CFMutableDictionaryRef dictionary =
        (CFMutableDictionaryRef)LC32_CF_CALL(
        LC32CoreFoundationOpDictionaryCreateMutable,
        LC32_CF_U32(capacity), LC32_CF_U32(keyMode),
        LC32_CF_U32(valueMode));
    LC32SetDictionaryCallbackModes(dictionary, keyMode, valueMode);
    return dictionary;
}

CFDictionaryRef CFDictionaryCreateCopy(CFAllocatorRef allocator,
                                       CFDictionaryRef dictionary) {
    if(!dictionary) return NULL;
    LC32CustomCFDictionary *custom = LC32CustomDictionary(dictionary);
    if(custom) {
        return (CFDictionaryRef)(id)LC32CustomDictionaryClone(
            allocator, custom, 0, NO);
    }
    (void)allocator;
    CFDictionaryRef copy =
        (CFDictionaryRef)[(NSDictionary *)dictionary copy];
    LC32SetDictionaryCallbackModes(copy,
        LC32DictionaryKeyMode(dictionary),
        LC32DictionaryValueMode(dictionary));
    return copy;
}

CFMutableDictionaryRef CFDictionaryCreateMutableCopy(
        CFAllocatorRef allocator, CFIndex capacity,
        CFDictionaryRef dictionary) {
    if(capacity < 0 || !dictionary) return NULL;
    LC32CustomCFDictionary *custom = LC32CustomDictionary(dictionary);
    if(custom) {
        return (CFMutableDictionaryRef)(id)LC32CustomDictionaryClone(
            allocator, custom, capacity, YES);
    }
    (void)allocator;
    CFMutableDictionaryRef copy = (CFMutableDictionaryRef)
        [(NSDictionary *)dictionary mutableCopy];
    LC32SetDictionaryCallbackModes(copy,
        LC32DictionaryKeyMode(dictionary),
        LC32DictionaryValueMode(dictionary));
    return copy;
}

CFIndex CFDictionaryGetCount(CFDictionaryRef dictionary) {
    LC32CustomCFDictionary *custom = LC32CustomDictionary(dictionary);
    if(custom) return (CFIndex)custom->count;
    return dictionary ? (CFIndex)LC32_CF_CALL(
        LC32CoreFoundationOpDictionaryGetCount,
        LC32_CF_HOST(dictionary)) : 0;
}

CFIndex CFDictionaryGetCountOfKey(CFDictionaryRef dictionary,
                                  const void *key) {
    return CFDictionaryContainsKey(dictionary, key) ? 1 : 0;
}

Boolean CFDictionaryContainsKey(CFDictionaryRef dictionary,
                                const void *key) {
    if(!dictionary) return false;
    LC32CustomCFDictionary *custom = LC32CustomDictionary(dictionary);
    if(custom) return LC32CustomDictionaryFind(custom, key, NULL) != NULL;
    if(!key) return false;
    const LC32CoreFoundationCallbacksMode keyMode =
        LC32DictionaryKeyMode(dictionary);
    return LC32_CF_CALL(LC32CoreFoundationOpDictionaryContainsKey,
        LC32_CF_HOST(dictionary), LC32_CF_U32(keyMode),
        LC32DictionaryOperand(key, keyMode)) != 0;
}

typedef struct {
    const void *candidate;
    LC32CoreFoundationCallbacksMode mode;
    CFIndex count;
} LC32CFDictionaryValueCountContext;

static Boolean LC32DictionaryValuesEqual(
        const void *first, const void *second,
        LC32CoreFoundationCallbacksMode mode) {
    if(first == second) return true;
    if(!first || !second) return false;
    switch(mode) {
        case LC32CoreFoundationCallbacksCFType:
        case LC32CoreFoundationCallbacksWeakCFType:
        case LC32CoreFoundationCallbacksWeakCFTypeNoDescription:
        case LC32CoreFoundationCallbacksCopyString:
            return CFEqual(first, second);
        case LC32CoreFoundationCallbacksNull:
        case LC32CoreFoundationCallbacksRetainedObjectNoDescriptionOrEqual:
        case LC32CoreFoundationCallbacksInvalid:
            return false;
    }
    return false;
}

static void LC32CountMatchingDictionaryValue(
        const void *key, const void *value, void *opaqueContext) {
    (void)key;
    LC32CFDictionaryValueCountContext *context = opaqueContext;
    if(LC32DictionaryValuesEqual(value, context->candidate,
                                 context->mode)) {
        ++context->count;
    }
}

CFIndex CFDictionaryGetCountOfValue(CFDictionaryRef dictionary,
                                    const void *value) {
    if(!dictionary) return 0;
    LC32CustomCFDictionary *custom = LC32CustomDictionary(dictionary);
    if(custom) {
        CFIndex count = 0;
        for(size_t index = 0; index < custom->capacity; ++index) {
            if(custom->entries[index].state == LC32CustomDictionarySlotOccupied &&
               LC32CustomValueEqual(&custom->valueCallbacks,
                   custom->entries[index].value, value)) {
                ++count;
            }
        }
        return count;
    }
    if(!value) return 0;
    LC32CFDictionaryValueCountContext context = {
        .candidate = value,
        .mode = LC32DictionaryValueMode(dictionary),
        .count = 0,
    };
    CFDictionaryApplyFunction(dictionary,
        LC32CountMatchingDictionaryValue, &context);
    return context.count;
}

Boolean CFDictionaryContainsValue(CFDictionaryRef dictionary,
                                  const void *value) {
    LC32CustomCFDictionary *custom = LC32CustomDictionary(dictionary);
    if(custom) {
        for(size_t index = 0; index < custom->capacity; ++index) {
            if(custom->entries[index].state == LC32CustomDictionarySlotOccupied &&
               LC32CustomValueEqual(&custom->valueCallbacks,
                   custom->entries[index].value, value)) {
                return true;
            }
        }
        return false;
    }
    return CFDictionaryGetCountOfValue(dictionary, value) != 0;
}

const void *CFDictionaryGetValue(CFDictionaryRef dictionary,
                                 const void *key) {
    if(!dictionary) return NULL;
    LC32CustomCFDictionary *custom = LC32CustomDictionary(dictionary);
    if(custom) {
        LC32CustomCFDictionaryEntry *entry =
            LC32CustomDictionaryFind(custom, key, NULL);
        return entry ? entry->value : NULL;
    }
    if(!key) return NULL;
    const LC32CoreFoundationCallbacksMode keyMode =
        LC32DictionaryKeyMode(dictionary);
    const LC32CoreFoundationCallbacksMode valueMode =
        LC32DictionaryValueMode(dictionary);
    return (const void *)LC32_CF_CALL(
        LC32CoreFoundationOpDictionaryGetValue,
        LC32_CF_HOST(dictionary), LC32_CF_U32(keyMode),
        LC32DictionaryOperand(key, keyMode), LC32_CF_U32(valueMode));
}

Boolean CFDictionaryGetValueIfPresent(CFDictionaryRef dictionary,
                                      const void *key,
                                      const void **value) {
    LC32CustomCFDictionary *custom = LC32CustomDictionary(dictionary);
    if(custom) {
        LC32CustomCFDictionaryEntry *entry =
            LC32CustomDictionaryFind(custom, key, NULL);
        if(!entry) return false;
        if(value) *value = entry->value;
        return true;
    }
    const void *result = CFDictionaryGetValue(dictionary, key);
    if(!result) return false;
    if(value) *value = result;
    return true;
}

void CFDictionaryGetKeysAndValues(CFDictionaryRef dictionary,
                                  const void **keys,
                                  const void **values) {
    if(!dictionary || (!keys && !values)) return;
    LC32CustomCFDictionary *custom = LC32CustomDictionary(dictionary);
    if(custom) {
        size_t out = 0;
        for(size_t index = 0; index < custom->capacity; ++index) {
            if(custom->entries[index].state != LC32CustomDictionarySlotOccupied)
                continue;
            if(keys) keys[out] = custom->entries[index].key;
            if(values) values[out] = custom->entries[index].value;
            ++out;
        }
        return;
    }
    LC32_CF_CALL(LC32CoreFoundationOpDictionaryGetKeysAndValues,
        LC32_CF_HOST(dictionary), LC32_CF_U32((uintptr_t)keys),
        LC32_CF_U32((uintptr_t)values),
        LC32_CF_U32(LC32DictionaryKeyMode(dictionary)),
        LC32_CF_U32(LC32DictionaryValueMode(dictionary)));
}

void CFDictionaryApplyFunction(CFDictionaryRef dictionary,
                               CFDictionaryApplierFunction applier,
                               void *context) {
    if(!dictionary || !applier) return;

    const CFIndex count = CFDictionaryGetCount(dictionary);
    if(count <= 0) return;
    if((uint64_t)count > LC32MaximumDictionaryApplyEntries ||
       (uint64_t)count > SIZE_MAX / (2 * sizeof(void *))) {
        CRSetCrashLogMessage(
            "LC32: CFDictionaryApplyFunction collection is too large");
        HALT;
    }

    /*
     * The applier is an ARM32 function pointer, so it must never cross the
     * bridge into the native CoreFoundation implementation.  Snapshot the
     * bridged guest object pointers, then invoke the callback in guest code.
     */
    const size_t bytes = (size_t)count * sizeof(void *);
    const void **entries = calloc(1, bytes * 2);
    if(!entries) {
        CRSetCrashLogMessage(
            "LC32: CFDictionaryApplyFunction allocation failed");
        HALT;
    }
    const void **keys = entries;
    const void **values = (const void **)((uint8_t *)entries + bytes);

    CFRetain(dictionary);
    if(LC32CFDictionaryIsCustom(dictionary)) {
        CFDictionaryGetKeysAndValues(dictionary, keys, values);
    } else {
        const uint32_t snapshotOK = LC32_CF_CALL(
            LC32CoreFoundationOpDictionaryGetKeysAndValues,
            LC32_CF_HOST(dictionary), LC32_CF_U32((uintptr_t)keys),
            LC32_CF_U32((uintptr_t)values),
            LC32_CF_U32(LC32DictionaryKeyMode(dictionary)),
            LC32_CF_U32(LC32DictionaryValueMode(dictionary)));
        if(!snapshotOK) {
            CFRelease(dictionary);
            free(entries);
            CRSetCrashLogMessage(
                "LC32: CFDictionaryApplyFunction snapshot failed");
            HALT;
        }
    }
    for(CFIndex index = 0; index < count; ++index)
        applier(keys[index], values[index], context);
    CFRelease(dictionary);
    free(entries);
}

void CFDictionaryAddValue(CFMutableDictionaryRef dictionary,
                          const void *key, const void *value) {
    LC32CustomCFDictionary *custom = LC32CustomDictionary(dictionary);
    if(custom) {
        LC32CustomDictionarySet(custom, key, value, NO, YES);
        return;
    }
    if(!CFDictionaryContainsKey(dictionary, key))
        CFDictionarySetValue(dictionary, key, value);
}

void CFDictionarySetValue(CFMutableDictionaryRef dictionary,
                          const void *key, const void *value) {
    if(!dictionary) return;
    LC32CustomCFDictionary *custom = LC32CustomDictionary(dictionary);
    if(custom) {
        LC32CustomDictionarySet(custom, key, value, YES, YES);
        return;
    }
    if(!key || !value) return;
    const LC32CoreFoundationCallbacksMode keyMode =
        LC32DictionaryKeyMode(dictionary);
    const LC32CoreFoundationCallbacksMode valueMode =
        LC32DictionaryValueMode(dictionary);
    LC32_CF_CALL(LC32CoreFoundationOpDictionarySetValue,
        LC32_CF_HOST(dictionary), LC32_CF_U32(keyMode),
        LC32DictionaryOperand(key, keyMode), LC32_CF_U32(valueMode),
        LC32DictionaryOperand(value, valueMode));
}

void CFDictionaryReplaceValue(CFMutableDictionaryRef dictionary,
                              const void *key, const void *value) {
    LC32CustomCFDictionary *custom = LC32CustomDictionary(dictionary);
    if(custom) {
        LC32CustomDictionarySet(custom, key, value, YES, NO);
        return;
    }
    if(CFDictionaryContainsKey(dictionary, key))
        CFDictionarySetValue(dictionary, key, value);
}

void CFDictionaryRemoveValue(CFMutableDictionaryRef dictionary,
                             const void *key) {
    if(!dictionary) return;
    LC32CustomCFDictionary *custom = LC32CustomDictionary(dictionary);
    if(custom) {
        LC32CustomDictionaryRemove(custom, key);
        return;
    }
    if(!key) return;
    const LC32CoreFoundationCallbacksMode keyMode =
        LC32DictionaryKeyMode(dictionary);
    LC32_CF_CALL(LC32CoreFoundationOpDictionaryRemoveValue,
        LC32_CF_HOST(dictionary), LC32_CF_U32(keyMode),
        LC32DictionaryOperand(key, keyMode));
}

void CFDictionaryRemoveAllValues(CFMutableDictionaryRef dictionary) {
    LC32CustomCFDictionary *custom = LC32CustomDictionary(dictionary);
    if(custom) {
        if(custom->isMutable) LC32CustomDictionaryClearEntries(custom);
        return;
    }
    if(dictionary) [(NSMutableDictionary *)dictionary removeAllObjects];
}
