#import <CoreFoundation/CoreFoundation+LC32.h>
#import "LC32CFAllocator.h"
#import <dispatch/dispatch.h>
#import <objc/runtime.h>

#include <stdint.h>
#include <stdlib.h>
#include <string.h>

static_assert(sizeof(CFPropertyListFormat) == sizeof(int32_t),
    "CFPropertyListFormat must use the ARM32 integer ABI");
static_assert(sizeof(CFErrorRef) == sizeof(uint32_t),
    "CFErrorRef must use the ARM32 pointer ABI");

static BOOL LC32IsDispatchData(id object) {
    for(Class cls = object_getClass(object); cls;
            cls = class_getSuperclass(cls)) {
        const char *name = class_getName(cls);
        if(name && strcmp(name, "OS_dispatch_data") == 0) return YES;
    }
    return NO;
}

/* Open-addressed visited pointer set so shared-DAG plists visit each
 * container at most once in O(V) instead of blowing up exponentially. */
typedef struct {
    const void **slots;
    size_t capacity;
    size_t count;
} LC32VisitedPtrSet;

static Boolean LC32VisitedPtrSetContains(const LC32VisitedPtrSet *set,
                                         const void *ptr) {
    if(!set->capacity) return false;
    const size_t mask = set->capacity - 1;
    size_t idx = (((uintptr_t)ptr >> 3) * 2654435761u) & mask;
    while(set->slots[idx]) {
        if(set->slots[idx] == ptr) return true;
        idx = (idx + 1) & mask;
    }
    return false;
}

static Boolean LC32VisitedPtrSetInsert(LC32VisitedPtrSet *set,
                                       const void *ptr,
                                       Boolean *outFailed) {
    if(set->count * 2 >= set->capacity) {
        size_t newCap = set->capacity ? set->capacity * 2 : 64;
        const void **newSlots = calloc(newCap, sizeof(const void *));
        if(!newSlots) {
            *outFailed = true;
            return false;
        }
        const size_t mask = newCap - 1;
        for(size_t i = 0; i < set->capacity; ++i) {
            const void *existing = set->slots[i];
            if(!existing) continue;
            size_t idx = (((uintptr_t)existing >> 3) * 2654435761u) & mask;
            while(newSlots[idx]) idx = (idx + 1) & mask;
            newSlots[idx] = existing;
        }
        free(set->slots);
        set->slots = newSlots;
        set->capacity = newCap;
    }
    const size_t mask = set->capacity - 1;
    size_t idx = (((uintptr_t)ptr >> 3) * 2654435761u) & mask;
    while(set->slots[idx]) {
        if(set->slots[idx] == ptr) return false;
        idx = (idx + 1) & mask;
    }
    set->slots[idx] = ptr;
    set->count++;
    return true;
}

/* Entries of a NULL-callback array or dictionary must not be read as guest
 * objects here: CF calls stored bare ARM32 words, Objective-C calls
 * (-addObject:) stored native objects. Only the latter make a property list,
 * and the host reads them itself, so such a container crosses unchanged. */
typedef enum {
    LC32PlistContainerOrdinary,
    LC32PlistContainerNativeEntries,
    LC32PlistContainerGuestWords,
} LC32PlistContainerKind;

static LC32PlistContainerKind LC32PlistArrayKind(CFArrayRef array) {
    if(!LC32CFArrayHasNullCallbacks(array)) return LC32PlistContainerOrdinary;
    return LC32_CF_CALL(LC32CoreFoundationOpCollectionHasGuestWords,
            LC32_CF_HOST(array))
        ? LC32PlistContainerGuestWords : LC32PlistContainerNativeEntries;
}

static LC32PlistContainerKind LC32PlistDictionaryKind(CFDictionaryRef dict) {
    if(!LC32CFDictionaryHasNullCallbacks(dict))
        return LC32PlistContainerOrdinary;
    return LC32_CF_CALL(LC32CoreFoundationOpCollectionHasGuestWords,
            LC32_CF_HOST(dict))
        ? LC32PlistContainerGuestWords : LC32PlistContainerNativeEntries;
}

static CFPropertyListRef LC32CopyBridgedPropertyListDepth(
        CFPropertyListRef plist, unsigned depth,
        LC32VisitedPtrSet *cleanContainers, Boolean *outChanged,
        Boolean *outInvalid) {
    *outChanged = false;
    *outInvalid = false;
    if(!plist || depth > 512 || LC32CFAllocatorIsBuiltin((CFAllocatorRef)plist)) {
        *outInvalid = true;
        return NULL;
    }
    if(cleanContainers && LC32VisitedPtrSetContains(cleanContainers, plist)) {
        return NULL;
    }
    if(LC32CFDictionaryIsCustom(plist)) {
        CFDictionaryRef shallow =
            LC32CopyPropertyListDictionary((CFDictionaryRef)plist);
        if(!shallow) {
            *outInvalid = true;
            return NULL;
        }
        Boolean nestedChanged = false;
        Boolean nestedInvalid = false;
        CFPropertyListRef normalized = LC32CopyBridgedPropertyListDepth(
            shallow, depth + 1, cleanContainers, &nestedChanged,
            &nestedInvalid);
        if(nestedInvalid) {
            CFRelease(shallow);
            *outInvalid = true;
            return NULL;
        }
        *outChanged = true;
        if(nestedChanged) {
            CFRelease(shallow);
            return normalized;
        }
        return shallow;
    }
    const CFTypeID typeID = CFGetTypeID(plist);
    if(typeID == CFArrayGetTypeID()) {
        const LC32PlistContainerKind kind =
            LC32PlistArrayKind((CFArrayRef)plist);
        if(kind != LC32PlistContainerOrdinary) {
            *outInvalid = kind == LC32PlistContainerGuestWords;
            return NULL;
        }
        const CFIndex count = CFArrayGetCount((CFArrayRef)plist);
        CFMutableArrayRef copy = NULL;
        for(CFIndex index = 0; index < count; ++index) {
            const void *item = CFArrayGetValueAtIndex((CFArrayRef)plist, index);
            Boolean itemChanged = false;
            Boolean itemInvalid = false;
            CFPropertyListRef bridged = LC32CopyBridgedPropertyListDepth(
                item, depth + 1, cleanContainers, &itemChanged, &itemInvalid);
            if(itemInvalid) {
                if(copy) CFRelease(copy);
                *outInvalid = true;
                return NULL;
            }
            if(itemChanged && !copy) {
                copy = CFArrayCreateMutable(
                    NULL, count, &kCFTypeArrayCallBacks);
                if(!copy) {
                    CFRelease(bridged);
                    *outInvalid = true;
                    return NULL;
                }
                for(CFIndex prev = 0; prev < index; ++prev) {
                    CFArrayAppendValue(copy,
                        CFArrayGetValueAtIndex((CFArrayRef)plist, prev));
                }
            }
            if(copy) {
                CFArrayAppendValue(copy, itemChanged ? bridged : item);
            }
            if(bridged) CFRelease(bridged);
        }
        if(copy) {
            *outChanged = true;
            return copy;
        }
        if(cleanContainers) {
            Boolean ignoredFail = false;
            LC32VisitedPtrSetInsert(cleanContainers, plist, &ignoredFail);
        }
        return NULL;
    }
    if(typeID == CFDictionaryGetTypeID()) {
        const CFIndex count = CFDictionaryGetCount((CFDictionaryRef)plist);
        if(count <= 0) return NULL;
        const LC32PlistContainerKind kind =
            LC32PlistDictionaryKind((CFDictionaryRef)plist);
        if(kind != LC32PlistContainerOrdinary) {
            *outInvalid = kind == LC32PlistContainerGuestWords;
            return NULL;
        }
        if((uint64_t)count > 1024 * 1024) return NULL;
        const void **keys = malloc((size_t)count * sizeof(void *));
        const void **values = malloc((size_t)count * sizeof(void *));
        if(!keys || !values) {
            free(keys);
            free(values);
            return NULL;
        }
        CFDictionaryGetKeysAndValues((CFDictionaryRef)plist, keys, values);
        CFMutableDictionaryRef copy = NULL;
        for(CFIndex index = 0; index < count; ++index) {
            Boolean valChanged = false;
            Boolean valInvalid = false;
            CFPropertyListRef bridged = LC32CopyBridgedPropertyListDepth(
                values[index], depth + 1, cleanContainers, &valChanged,
                &valInvalid);
            if(valInvalid) {
                if(copy) CFRelease(copy);
                free(keys);
                free(values);
                *outInvalid = true;
                return NULL;
            }
            if(valChanged && !copy) {
                copy = CFDictionaryCreateMutable(NULL, count,
                    &kCFTypeDictionaryKeyCallBacks,
                    &kCFTypeDictionaryValueCallBacks);
                if(!copy) {
                    CFRelease(bridged);
                    free(keys);
                    free(values);
                    *outInvalid = true;
                    return NULL;
                }
                for(CFIndex prev = 0; prev < index; ++prev) {
                    CFDictionarySetValue(copy, keys[prev], values[prev]);
                }
            }
            if(copy) {
                CFDictionarySetValue(
                    copy, keys[index], valChanged ? bridged : values[index]);
            }
            if(bridged) CFRelease(bridged);
        }
        free(keys);
        free(values);
        if(copy) {
            *outChanged = true;
            return copy;
        }
        if(cleanContainers) {
            Boolean ignoredFail = false;
            LC32VisitedPtrSetInsert(cleanContainers, plist, &ignoredFail);
        }
    }
    return NULL;
}

/* Iterative scan so an unrelated live custom dictionary never imposes a
 * recursion-depth cap on ordinary standard property lists. Fails safe to
 * needsBridge=true if memory or budget is exhausted, and rejects NULL-callback
 * arrays/dicts holding guest words without dereferencing them. */
static Boolean LC32PropertyListNeedsBridge(CFPropertyListRef root,
                                           Boolean *outInvalid) {
    *outInvalid = false;
    if(!root) return false;
    if(LC32CFAllocatorIsBuiltin((CFAllocatorRef)root)) {
        *outInvalid = true;
        return false;
    }
    if(LC32CFDictionaryIsCustom(root)) return true;
    const CFTypeID arrayTypeID = CFArrayGetTypeID();
    const CFTypeID dictTypeID = CFDictionaryGetTypeID();
    const CFTypeID rootTypeID = CFGetTypeID(root);
    if(rootTypeID != arrayTypeID && rootTypeID != dictTypeID) return false;

    const void *inlineStack[64];
    const void **stack = inlineStack;
    size_t capacity = 64;
    size_t count = 0;
    LC32VisitedPtrSet visited = { NULL, 0, 0 };
    const size_t maxVisited = 1u << 20;
    stack[count++] = root;

    Boolean needsBridge = false;
    while(count > 0) {
        const void *node = stack[--count];
        if(!node) continue;
        if(LC32CFAllocatorIsBuiltin((CFAllocatorRef)node)) {
            *outInvalid = true;
            break;
        }
        if(LC32CFDictionaryIsCustom(node)) {
            needsBridge = true;
            break;
        }
        Boolean setFailed = false;
        if(!LC32VisitedPtrSetInsert(&visited, node, &setFailed)) {
            if(setFailed) {
                needsBridge = true;
                break;
            }
            continue;
        }
        if(visited.count > maxVisited) {
            needsBridge = true;
            break;
        }
        const CFTypeID typeID = CFGetTypeID(node);
        if(typeID == arrayTypeID) {
            const LC32PlistContainerKind kind =
                LC32PlistArrayKind((CFArrayRef)node);
            if(kind == LC32PlistContainerGuestWords) {
                *outInvalid = true;
                break;
            }
            if(kind == LC32PlistContainerNativeEntries) continue;
            const CFIndex n = CFArrayGetCount((CFArrayRef)node);
            for(CFIndex i = 0; i < n; ++i) {
                const void *item = CFArrayGetValueAtIndex((CFArrayRef)node, i);
                if(!item) continue;
                if(LC32CFAllocatorIsBuiltin((CFAllocatorRef)item)) {
                    *outInvalid = true;
                    break;
                }
                if(LC32CFDictionaryIsCustom(item)) {
                    needsBridge = true;
                    break;
                }
                const CFTypeID itemType = CFGetTypeID(item);
                if(itemType == arrayTypeID || itemType == dictTypeID) {
                    if(count == capacity) {
                        size_t newCap = capacity * 2;
                        const void **grown = (stack == inlineStack)
                            ? malloc(newCap * sizeof(const void *))
                            : realloc(stack, newCap * sizeof(const void *));
                        if(!grown) {
                            needsBridge = true;
                            break;
                        }
                        if(stack == inlineStack) {
                            memcpy(grown, inlineStack,
                                count * sizeof(const void *));
                        }
                        stack = grown;
                        capacity = newCap;
                    }
                    stack[count++] = item;
                }
            }
            if(needsBridge || *outInvalid) break;
        } else if(typeID == dictTypeID) {
            const CFIndex n = CFDictionaryGetCount((CFDictionaryRef)node);
            if(n <= 0) continue;
            const LC32PlistContainerKind kind =
                LC32PlistDictionaryKind((CFDictionaryRef)node);
            if(kind == LC32PlistContainerGuestWords) {
                *outInvalid = true;
                break;
            }
            if(kind == LC32PlistContainerNativeEntries) continue;
            if((uint64_t)n > 1024 * 1024) {
                needsBridge = true;
                break;
            }
            const void **values = malloc((size_t)n * sizeof(const void *));
            if(!values) {
                needsBridge = true;
                break;
            }
            CFDictionaryGetKeysAndValues((CFDictionaryRef)node, NULL, values);
            for(CFIndex i = 0; i < n; ++i) {
                const void *val = values[i];
                if(!val) continue;
                if(LC32CFAllocatorIsBuiltin((CFAllocatorRef)val)) {
                    *outInvalid = true;
                    break;
                }
                if(LC32CFDictionaryIsCustom(val)) {
                    needsBridge = true;
                    break;
                }
                const CFTypeID valType = CFGetTypeID(val);
                if(valType == arrayTypeID || valType == dictTypeID) {
                    if(count == capacity) {
                        size_t newCap = capacity * 2;
                        const void **grown = (stack == inlineStack)
                            ? malloc(newCap * sizeof(const void *))
                            : realloc(stack, newCap * sizeof(const void *));
                        if(!grown) {
                            needsBridge = true;
                            break;
                        }
                        if(stack == inlineStack) {
                            memcpy(grown, inlineStack,
                                count * sizeof(const void *));
                        }
                        stack = grown;
                        capacity = newCap;
                    }
                    stack[count++] = val;
                }
            }
            free(values);
            if(needsBridge || *outInvalid) break;
        }
    }
    free(visited.slots);
    if(stack != inlineStack) free(stack);
    return needsBridge;
}

Boolean LC32PreparePropertyListForBridge(
        CFPropertyListRef *propertyList, CFPropertyListRef *ownedBridge) {
    *ownedBridge = NULL;
    if(*propertyList && LC32CFAllocatorIsBuiltin((CFAllocatorRef)*propertyList)) {
        return false;
    }
    if(*propertyList) {
        const CFTypeID rootType = CFGetTypeID(*propertyList);
        if(rootType == CFArrayGetTypeID() &&
           LC32PlistArrayKind((CFArrayRef)*propertyList) ==
                LC32PlistContainerGuestWords) {
            return false;
        }
        if(rootType == CFDictionaryGetTypeID() &&
           LC32PlistDictionaryKind((CFDictionaryRef)*propertyList) ==
                LC32PlistContainerGuestWords) {
            return false;
        }
    }
    if(!LC32CFDictionaryHasLiveCustomInstances()) return true;
    Boolean scanInvalid = false;
    if(!LC32PropertyListNeedsBridge(*propertyList, &scanInvalid)) {
        return !scanInvalid;
    }
    Boolean changed = false;
    Boolean invalid = false;
    LC32VisitedPtrSet cleanContainers = { NULL, 0, 0 };
    CFPropertyListRef bridged = LC32CopyBridgedPropertyListDepth(
        *propertyList, 0, &cleanContainers, &changed, &invalid);
    free(cleanContainers.slots);
    if(invalid) return false;
    if(changed) {
        *ownedBridge = bridged;
        *propertyList = bridged;
    }
    return true;
}

CFPropertyListRef CFPropertyListCreateDeepCopy(
        CFAllocatorRef allocator, CFPropertyListRef propertyList,
        CFOptionFlags mutabilityOption) {
    (void)allocator;
    if(!propertyList ||
       mutabilityOption > kCFPropertyListMutableContainersAndLeaves) {
        return NULL;
    }
    CFPropertyListRef bridged = NULL;
    if(!LC32PreparePropertyListForBridge(&propertyList, &bridged)) {
        return NULL;
    }
    CFPropertyListRef result = (CFPropertyListRef)LC32_CF_CALL(
        LC32CoreFoundationOpPropertyListCreateDeepCopy,
        LC32_CF_HOST(propertyList), LC32_CF_U32(mutabilityOption));
    if(bridged) CFRelease(bridged);
    return result;
}

CFPropertyListRef CFPropertyListCreateWithData(
        CFAllocatorRef allocator, CFDataRef data, CFOptionFlags options,
        CFPropertyListFormat *format, CFErrorRef *error) {
    /* Host allocators cannot be used with guest objects. */
    (void)allocator;
    if(!data) {
        if(error) *error = NULL;
        return NULL;
    }

    const void *bytes = NULL;
    size_t length = 0;
    dispatch_data_t mappedData = NULL;
    if(LC32IsDispatchData((id)data)) {
        /*
         * Security on iOS 10 passes dispatch_data_t to this API. That object
         * is native to the guest libdispatch and has no host Objective-C
         * peer; asking for host_self would manufacture an uninitialized
         * OS_dispatch_data on the host. Flatten it while the returned map is
         * alive, then let the synchronous bridge copy those guest bytes.
         */
        mappedData = dispatch_data_create_map(
            (dispatch_data_t)data, &bytes, &length);
        if(!mappedData) {
            if(error) *error = NULL;
            return NULL;
        }
    } else {
        const CFIndex dataLength = CFDataGetLength(data);
        if(dataLength < 0) {
            if(error) *error = NULL;
            return NULL;
        }
        length = (size_t)dataLength;
        bytes = CFDataGetBytePtr(data);
    }

    CFPropertyListRef result = NULL;
    if(length <= UINT32_MAX && (!length || bytes)) {
        result = (CFPropertyListRef)LC32_CF_CALL(
            LC32CoreFoundationOpPropertyListCreateWithData,
            LC32_CF_U32((uintptr_t)bytes), LC32_CF_U32(length),
            LC32_CF_U32(options), LC32_CF_U32((uintptr_t)format),
            LC32_CF_U32((uintptr_t)error));
    } else if(error) {
        *error = NULL;
    }

    if(mappedData) dispatch_release(mappedData);
    return result;
}

CFDataRef CFPropertyListCreateData(
        CFAllocatorRef allocator, CFPropertyListRef propertyList,
        CFPropertyListFormat format, CFOptionFlags options,
        CFErrorRef *error) {
    (void)allocator;
    if(!propertyList) {
        if(error) *error = NULL;
        return NULL;
    }
    CFPropertyListRef bridged = NULL;
    if(!LC32PreparePropertyListForBridge(&propertyList, &bridged)) {
        if(error) *error = NULL;
        return NULL;
    }
    CFDataRef result = (CFDataRef)LC32_CF_CALL(
        LC32CoreFoundationOpPropertyListCreateData,
        LC32_CF_HOST(propertyList), LC32_CF_U32(format),
        LC32_CF_U32(options), LC32_CF_U32((uintptr_t)error));
    if(bridged) CFRelease(bridged);
    return result;
}

Boolean CFPropertyListIsValid(CFPropertyListRef propertyList,
                              CFPropertyListFormat format) {
    if(!propertyList) return false;
    CFPropertyListRef bridged = NULL;
    if(!LC32PreparePropertyListForBridge(&propertyList, &bridged)) {
        return false;
    }
    Boolean valid = LC32_CF_CALL(
        LC32CoreFoundationOpPropertyListIsValid,
        LC32_CF_HOST(propertyList), LC32_CF_U32(format));
    if(bridged) CFRelease(bridged);
    return valid;
}

CFDataRef CFPropertyListCreateXMLData(CFAllocatorRef allocator,
                                      CFPropertyListRef propertyList) {
    return CFPropertyListCreateData(allocator, propertyList,
        kCFPropertyListXMLFormat_v1_0, 0, NULL);
}

CFPropertyListRef CFPropertyListCreateFromXMLData(
        CFAllocatorRef allocator, CFDataRef data,
        CFOptionFlags mutabilityOption, CFStringRef *errorString) {
    if(errorString) *errorString = NULL;

    CFErrorRef error = NULL;
    CFPropertyListRef propertyList = CFPropertyListCreateWithData(
        allocator, data, mutabilityOption, NULL, &error);
    if(error) {
        if(errorString) *errorString = CFErrorCopyDescription(error);
        CFRelease(error);
    }
    return propertyList;
}
