#import <CoreFoundation/CoreFoundation.h>
#import <Foundation/Foundation.h>

#include <stdio.h>
#include <string.h>

static int gObjectValueRetains;
static int gObjectValueReleases;

static const void *RetainObject(CFAllocatorRef allocator, const void *value) {
    (void)allocator;
    ++gObjectValueRetains;
    return [(id)value retain];
}

static void ReleaseObject(CFAllocatorRef allocator, const void *value) {
    (void)allocator;
    ++gObjectValueReleases;
    [(id)value release];
}

typedef struct {
    uint32_t retainCount;
    uint32_t tag;
} CustomStructValue;

static int gStructValueFreed;

static const void *RetainStructValue(CFAllocatorRef allocator, const void *value) {
    (void)allocator;
    if(value) ++((CustomStructValue *)value)->retainCount;
    return value;
}

static void ReleaseStructValue(CFAllocatorRef allocator, const void *value) {
    (void)allocator;
    CustomStructValue *entry = (CustomStructValue *)value;
    if(entry && --entry->retainCount == 0) {
        ++gStructValueFreed;
        free(entry);
    }
}

static int gCStringKeyRetains;
static int gCStringKeyReleases;
static CFAllocatorRef gLastRetainAllocator;
static CFAllocatorRef gLastReleaseAllocator;

static const void *RetainCStringKey(CFAllocatorRef allocator, const void *value) {
    gLastRetainAllocator = allocator;
    ++gCStringKeyRetains;
    return value;
}

static void ReleaseCStringKey(CFAllocatorRef allocator, const void *value) {
    (void)value;
    gLastReleaseAllocator = allocator;
    ++gCStringKeyReleases;
}

static const void *IdentityValueRetain(CFAllocatorRef allocator, const void *value) {
    (void)allocator;
    return value;
}

static void NoOpValueRelease(CFAllocatorRef allocator, const void *value) {
    (void)allocator;
    (void)value;
}

static int gCustomAllocCount;
static int gCustomDeallocCount;

static void *CountingAlloc(CFIndex size, CFOptionFlags hint, void *info) {
    (void)hint;
    (void)info;
    ++gCustomAllocCount;
    return malloc((size_t)size);
}

static void CountingDealloc(void *ptr, void *info) {
    (void)info;
    ++gCustomDeallocCount;
    free(ptr);
}

static CFStringRef CopyCStringDescription(const void *value) {
    return CFStringCreateWithCString(
        kCFAllocatorDefault, (const char *)value, kCFStringEncodingUTF8);
}

static Boolean EqualCStringKey(const void *first, const void *second) {
    return strcmp((const char *)first, (const char *)second) == 0;
}

static CFHashCode HashCStringKey(const void *value) {
    const unsigned char *cursor = (const unsigned char *)value;
    uint32_t hash = 0;
    while(*cursor) {
        hash += (int8_t)*cursor++;
        hash += hash << 10;
        hash ^= hash >> 6;
    }
    hash += hash << 3;
    hash ^= hash >> 11;
    hash += hash << 15;
    return hash;
}

static void ApplyCount(const void *key, const void *value, void *context) {
    (void)key;
    (void)value;
    ++(*(int *)context);
}

static int report(const char *name, int passed) {
    printf("cfdictionary-callbacks-%s: %s\n", name,
        passed ? "PASS" : "FAIL");
    return passed;
}

int main(void) {
    setvbuf(stdout, NULL, _IONBF, 0);

    @autoreleasepool {
        static int firstKey;
        static int secondKey;
        const CFDictionaryValueCallBacks valueCallbacks = {
            0, RetainObject, ReleaseObject, NULL, NULL,
        };
        CFMutableDictionaryRef dictionary = CFDictionaryCreateMutable(
            kCFAllocatorDefault, 0, NULL, &valueCallbacks);
        int passed = report("create", dictionary != NULL);
        /* Direct builtin allocator to CFPropertyListIsValid before any custom
         * dictionary exists must return false without faulting. */
        passed &= report("direct-builtin-allocator-plist-invalid",
            !CFPropertyListIsValid(
                kCFAllocatorMalloc, kCFPropertyListBinaryFormat_v1_0));

        NSMutableString *first =
            [[NSMutableString alloc] initWithString:@"first"];
        CFDictionarySetValue(dictionary, &firstKey, first);
        [first release];
        NSMutableString *borrowed = (NSMutableString *)
            CFDictionaryGetValue(dictionary, &firstKey);
        passed &= report("retained-identity",
            borrowed == first && [borrowed isEqualToString:@"first"]);
        [borrowed appendString:@"-alive"];
        passed &= report("retained-use",
            [(NSString *)CFDictionaryGetValue(dictionary, &firstKey)
                isEqualToString:@"first-alive"]);

        NSMutableString *second =
            [[NSMutableString alloc] initWithString:@"second"];
        CFDictionarySetValue(dictionary, &firstKey, second);
        CFDictionarySetValue(dictionary, &secondKey, second);
        [second release];
        passed &= report("replace-and-alias",
            CFDictionaryGetCount(dictionary) == 2 &&
            CFDictionaryGetValue(dictionary, &firstKey) == second &&
            CFDictionaryGetValue(dictionary, &secondKey) == second);

        CFDictionaryRef copy = CFDictionaryCreateCopy(
            kCFAllocatorDefault, dictionary);
        CFDictionaryRemoveValue(dictionary, &firstKey);
        CFRelease(dictionary);
        passed &= report("copy-lifetime",
            copy != NULL && CFDictionaryGetCount(copy) == 2 &&
            CFDictionaryGetValue(copy, &firstKey) == second &&
            [(NSString *)CFDictionaryGetValue(copy, &secondKey)
                isEqualToString:@"second"]);
        CFRelease(copy);
        passed &= report("custom-object-callbacks-balanced",
            gObjectValueRetains > 0 &&
            gObjectValueRetains == gObjectValueReleases);

        /* Raw C struct values paired with standard CFType keys (FontLabel). */
        gStructValueFreed = 0;
        const CFDictionaryValueCallBacks structValueCallbacks = {
            0, RetainStructValue, ReleaseStructValue, NULL, NULL,
        };
        CFMutableDictionaryRef structDict = CFDictionaryCreateMutable(
            kCFAllocatorDefault, 0, &kCFTypeDictionaryKeyCallBacks,
            &structValueCallbacks);
        CustomStructValue *rawStruct = malloc(sizeof(CustomStructValue));
        rawStruct->retainCount = 1;
        rawStruct->tag = 0x54414731u;
        CFDictionarySetValue(structDict, CFSTR("cmap"), rawStruct);
        ReleaseStructValue(kCFAllocatorDefault, rawStruct);
        const void *foundStruct = NULL;
        Boolean structPresent = CFDictionaryGetValueIfPresent(
            structDict, CFSTR("cmap"), &foundStruct);
        BOOL structPlistInvalid = !CFPropertyListIsValid(
            structDict, kCFPropertyListBinaryFormat_v1_0);
        CFDictionaryRef structCopy = CFDictionaryCreateCopy(
            kCFAllocatorDefault, structDict);
        CFRelease(structDict);
        BOOL structAliveInCopy = gStructValueFreed == 0 &&
            structCopy != NULL &&
            CFDictionaryGetValue(structCopy, CFSTR("cmap")) == rawStruct &&
            rawStruct->retainCount == 1 &&
            rawStruct->tag == 0x54414731u;
        CFRelease(structCopy);
        passed &= report("custom-struct-value-with-cftype-keys",
            structPresent && foundStruct == rawStruct &&
            structPlistInvalid && structAliveInCopy &&
            gStructValueFreed == 1);

        /* Standard CFType retain/release without description/equal stays valid. */
        const CFDictionaryValueCallBacks cfRetRelCallbacks = {
            0,
            kCFTypeDictionaryValueCallBacks.retain,
            kCFTypeDictionaryValueCallBacks.release,
            NULL,
            NULL,
        };
        CFMutableDictionaryRef cfRetRelDict = CFDictionaryCreateMutable(
            kCFAllocatorDefault, 0, &kCFTypeDictionaryKeyCallBacks,
            &cfRetRelCallbacks);
        NSMutableString *cfRetVal =
            [[NSMutableString alloc] initWithString:@"cf-ret"];
        CFDictionarySetValue(cfRetRelDict, CFSTR("k"), cfRetVal);
        [cfRetVal release];
        passed &= report("cftype-retain-release-no-desc-equal",
            cfRetRelDict != NULL &&
            [(NSString *)CFDictionaryGetValue(cfRetRelDict, CFSTR("k"))
                isEqualToString:@"cf-ret"]);
        CFRelease(cfRetRelDict);

        /* Custom C-string key callbacks (mirrors Google Protobuf / TAGPBRootObject). */
        gCStringKeyRetains = 0;
        gCStringKeyReleases = 0;
        gLastRetainAllocator = NULL;
        gLastReleaseAllocator = NULL;
        const CFDictionaryKeyCallBacks cstrKeyCallbacks = {
            0,
            RetainCStringKey,
            ReleaseCStringKey,
            CopyCStringDescription,
            EqualCStringKey,
            HashCStringKey,
        };
        CFMutableDictionaryRef custom = CFDictionaryCreateMutable(
            kCFAllocatorMalloc, 0, &cstrKeyCallbacks,
            &kCFTypeDictionaryValueCallBacks);
        passed &= report("custom-create",
            custom != NULL &&
            CFGetTypeID(custom) == CFDictionaryGetTypeID() &&
            CFGetAllocator(custom) == kCFAllocatorMalloc);

        char keyBufA[32];
        char keyBufB[32];
        strcpy(keyBufA, "extension_alpha");
        strcpy(keyBufB, "extension_alpha");
        NSMutableString *extVal =
            [[NSMutableString alloc] initWithString:@"ext-one"];
        CFDictionarySetValue(custom, keyBufA, extVal);
        [extVal release];
        passed &= report("custom-cstring-lookup",
            CFDictionaryContainsKey(custom, keyBufB) &&
            [(NSString *)CFDictionaryGetValue(custom, keyBufB)
                isEqualToString:@"ext-one"] &&
            gCStringKeyRetains == 1 &&
            gLastRetainAllocator == kCFAllocatorMalloc);

        /* Add should not overwrite; Replace should install the new key pointer. */
        CFDictionaryAddValue(custom, keyBufB, @"ignored");
        passed &= report("custom-add-preserves-existing",
            [(NSString *)CFDictionaryGetValue(custom, keyBufB)
                isEqualToString:@"ext-one"]);
        CFDictionaryReplaceValue(custom, keyBufB, @"ext-two");
        CFDictionaryReplaceValue(custom, "missing_key", @"ignored");
        const void *storedKey = NULL;
        CFDictionaryGetKeysAndValues(custom, &storedKey, NULL);
        passed &= report("custom-replace",
            CFDictionaryGetCount(custom) == 1 &&
            storedKey == keyBufB &&
            [(NSString *)CFDictionaryGetValue(custom, keyBufA)
                isEqualToString:@"ext-two"] &&
            gCStringKeyRetains == 2 &&
            gCStringKeyReleases == 1 &&
            gLastReleaseAllocator == kCFAllocatorMalloc);

        /* Grow past initial capacity and exercise tombstones + apply + copies. */
        char dynKeys[32][32];
        for(int i = 0; i < 32; ++i) {
            snprintf(dynKeys[i], sizeof(dynKeys[i]), "item_%02d", i);
            NSString *val = [NSString stringWithFormat:@"val_%02d", i];
            CFDictionarySetValue(custom, dynKeys[i], val);
        }
        for(int i = 0; i < 16; ++i) {
            CFDictionaryRemoveValue(custom, dynKeys[i]);
        }
        int applied = 0;
        CFDictionaryApplyFunction(custom, ApplyCount, &applied);
        passed &= report("custom-grow-remove-apply",
            CFDictionaryGetCount(custom) == 17 && applied == 17 &&
            !CFDictionaryContainsKey(custom, dynKeys[0]) &&
            [(NSString *)CFDictionaryGetValue(custom, dynKeys[31])
                isEqualToString:@"val_31"]);

        CFDictionaryRef immutableCopy = CFDictionaryCreateCopy(
            kCFAllocatorDefault, custom);
        CFMutableDictionaryRef mutableCopy = CFDictionaryCreateMutableCopy(
            kCFAllocatorDefault, 0, immutableCopy);
        CFStringRef desc = CFCopyDescription(immutableCopy);
        passed &= report("custom-copy-equal-desc",
            immutableCopy != NULL && mutableCopy != NULL &&
            CFEqual(custom, immutableCopy) &&
            CFHash(custom) == (CFHashCode)17 &&
            desc != NULL &&
            [(NSString *)desc rangeOfString:@"extension_alpha"].location != NSNotFound);
        if(desc) CFRelease(desc);
        CFDictionaryRemoveAllValues(mutableCopy);
        passed &= report("custom-remove-all",
            CFDictionaryGetCount(mutableCopy) == 0 &&
            CFDictionaryGetCount(immutableCopy) == 17);
        CFRelease(mutableCopy);
        CFRelease(immutableCopy);
        CFRelease(custom);
        passed &= report("custom-key-retain-release-balanced",
            gCStringKeyRetains > 0 && gCStringKeyRetains == gCStringKeyReleases);

        /* Custom dictionary storing NULL value with GetValueIfPresent + dup create. */
        const void *nullKeys[2] = { keyBufA, keyBufB };
        const void *nullVals[2] = { NULL, (const void *)0x99 };
        CFDictionaryRef nullValDict = CFDictionaryCreate(
            kCFAllocatorDefault, nullKeys, nullVals, 2,
            &cstrKeyCallbacks, NULL);
        const void *foundVal = (const void *)0x1234;
        Boolean present = CFDictionaryGetValueIfPresent(
            nullValDict, "extension_alpha", &foundVal);
        passed &= report("custom-null-value-present",
            nullValDict != NULL && CFDictionaryGetCount(nullValDict) == 1 &&
            present && foundVal == NULL &&
            CFDictionaryContainsValue(nullValDict, NULL) &&
            CFDictionaryGetCountOfValue(nullValDict, NULL) == 1);
        CFRelease(nullValDict);

        /* Cross-representation CFEqual and CFPropertyListIsValid interop. */
        const CFDictionaryValueCallBacks identityValCallbacks = {
            0, IdentityValueRetain, NULL, NULL, NULL,
        };
        CFMutableDictionaryRef customPtr = CFDictionaryCreateMutable(
            kCFAllocatorDefault, 0, NULL, &identityValCallbacks);
        CFMutableDictionaryRef hostPtr = CFDictionaryCreateMutable(
            kCFAllocatorDefault, 0, NULL, NULL);
        passed &= report("custom-cross-equal-empty",
            CFEqual(customPtr, hostPtr) && CFEqual(hostPtr, customPtr));
        CFDictionarySetValue(customPtr, &firstKey, (const void *)0x42);
        CFDictionarySetValue(hostPtr, &firstKey, (const void *)0x42);
        passed &= report("custom-cross-equal-nonempty",
            CFEqual(customPtr, hostPtr) && CFEqual(hostPtr, customPtr));
        /* Raw-token custom dicts, NULL-callback arrays/dicts, and direct
         * builtin allocators must fail CFPropertyListIsValid without faulting. */
        CFMutableDictionaryRef rawValDict = CFDictionaryCreateMutable(
            kCFAllocatorDefault, 0, &kCFTypeDictionaryKeyCallBacks,
            &identityValCallbacks);
        CFDictionarySetValue(rawValDict, CFSTR("tok"), (const void *)0x42);
        CFDictionaryKeyCallBacks noDescKeyCallbacks =
            kCFTypeDictionaryKeyCallBacks;
        noDescKeyCallbacks.copyDescription = NULL;
        const CFDictionaryValueCallBacks noopRetRelValCallbacks = {
            0, IdentityValueRetain, NoOpValueRelease, NULL, NULL,
        };
        CFMutableDictionaryRef rawRetRelDict = CFDictionaryCreateMutable(
            kCFAllocatorDefault, 0, &noDescKeyCallbacks,
            &noopRetRelValCallbacks);
        CFDictionarySetValue(rawRetRelDict, CFSTR("tok"), (const void *)0x42);
        const void *rawArrItem = (const void *)0x42;
        CFArrayRef rawArr = CFArrayCreate(
            kCFAllocatorDefault, &rawArrItem, 1, NULL);
        CFMutableDictionaryRef stdNullValDict = CFDictionaryCreateMutable(
            kCFAllocatorDefault, 0, &kCFTypeDictionaryKeyCallBacks, NULL);
        CFDictionarySetValue(stdNullValDict, CFSTR("tok"), (const void *)0x42);
        passed &= report("custom-plist-raw-token-safe",
            !CFPropertyListIsValid(kCFAllocatorMalloc, kCFPropertyListBinaryFormat_v1_0) &&
            !CFPropertyListIsValid(customPtr, kCFPropertyListXMLFormat_v1_0) &&
            !CFPropertyListIsValid(rawValDict, kCFPropertyListXMLFormat_v1_0) &&
            !CFPropertyListIsValid(rawRetRelDict, kCFPropertyListXMLFormat_v1_0) &&
            !CFPropertyListIsValid(rawArr, kCFPropertyListXMLFormat_v1_0) &&
            !CFPropertyListIsValid(stdNullValDict, kCFPropertyListXMLFormat_v1_0));
        /* NULL callbacks with entries stored through Objective-C hold native
         * objects and stay ordinary property lists, at the root or nested,
         * and with custom dictionaries alive. */
        CFMutableArrayRef objcArr = CFArrayCreateMutable(NULL, 0, NULL);
        [(NSMutableArray *)objcArr addObject:@"setting"];
        CFMutableDictionaryRef objcDict =
            CFDictionaryCreateMutable(NULL, 0, NULL, NULL);
        [(NSMutableDictionary *)objcDict setObject:@"value" forKey:@"key"];
        NSArray *objcOuter = [NSArray arrayWithObjects:
            (id)objcArr, (id)objcDict, nil];
        CFDataRef objcData = CFPropertyListCreateData(NULL, objcOuter,
            kCFPropertyListBinaryFormat_v1_0, 0, NULL);
        id objcBack = objcData ? [(id)CFPropertyListCreateWithData(
            NULL, objcData, 0, NULL, NULL) autorelease] : nil;
        CFPreferencesSetAppValue(CFSTR("LC32NullCallbackArray"), objcArr,
            kCFPreferencesCurrentApplication);
        id objcPref = [(id)CFPreferencesCopyAppValue(
            CFSTR("LC32NullCallbackArray"),
            kCFPreferencesCurrentApplication) autorelease];
        CFPreferencesSetAppValue(CFSTR("LC32NullCallbackArray"), NULL,
            kCFPreferencesCurrentApplication);
        passed &= report("null-callback-native-entries-plist",
            CFPropertyListIsValid(objcArr, kCFPropertyListBinaryFormat_v1_0) &&
            CFPropertyListIsValid(objcDict, kCFPropertyListBinaryFormat_v1_0) &&
            [[[objcBack objectAtIndex:0] objectAtIndex:0]
                isEqualToString:@"setting"] &&
            [[[objcBack objectAtIndex:1] objectForKey:@"key"]
                isEqualToString:@"value"] &&
            [[objcPref objectAtIndex:0] isEqualToString:@"setting"]);
        if(objcData) CFRelease(objcData);
        CFRelease(objcDict);
        CFRelease(objcArr);
        CFRelease(stdNullValDict);
        CFRelease(rawArr);
        CFRelease(rawRetRelDict);
        CFRelease(rawValDict);
        CFRelease(customPtr);
        CFRelease(hostPtr);

        CFMutableDictionaryRef plistDict = CFDictionaryCreateMutable(
            kCFAllocatorDefault, 0, &noDescKeyCallbacks,
            &kCFTypeDictionaryValueCallBacks);
        CFDictionarySetValue(plistDict, CFSTR("k"), CFSTR("v"));
        CFMutableDictionaryRef outerPlist = CFDictionaryCreateMutable(
            kCFAllocatorDefault, 0, &noDescKeyCallbacks,
            &kCFTypeDictionaryValueCallBacks);
        CFDictionarySetValue(outerPlist, CFSTR("child"), plistDict);
        CFMutableDictionaryRef badPlist = CFDictionaryCreateMutable(
            kCFAllocatorDefault, 0, &noDescKeyCallbacks,
            &kCFTypeDictionaryValueCallBacks);
        CFDictionarySetValue(badPlist, CFSTR("alloc"), kCFAllocatorMalloc);
        NSArray *badValues = [(NSDictionary *)badPlist allValues];
        BOOL badAllValuesOk = badValues != nil &&
            CFArrayGetCount((CFArrayRef)badValues) == 1 &&
            CFArrayGetValueAtIndex((CFArrayRef)badValues, 0) == kCFAllocatorMalloc;
        const void *arrItems[1] = { plistDict };
        CFArrayRef plistArr = CFArrayCreate(
            kCFAllocatorDefault, arrItems, 1, &kCFTypeArrayCallBacks);
        /* 20-level shared DAG paired with a custom dictionary child must still
         * find and bridge the custom dictionary in O(V) time. */
        CFMutableArrayRef dag = CFArrayCreateMutable(
            kCFAllocatorDefault, 1, &kCFTypeArrayCallBacks);
        CFArrayAppendValue(dag, CFSTR("leaf"));
        for(int d = 0; d < 20; ++d) {
            const void *pair[2] = { dag, dag };
            CFArrayRef next = CFArrayCreate(
                kCFAllocatorDefault, pair, 2, &kCFTypeArrayCallBacks);
            CFRelease(dag);
            dag = (CFMutableArrayRef)next;
        }
        const void *dagAndCustom[2] = { plistArr, dag };
        CFArrayRef dagRoot = CFArrayCreate(
            kCFAllocatorDefault, dagAndCustom, 2, &kCFTypeArrayCallBacks);
        BOOL dagValid = CFPropertyListIsValid(
            dagRoot, kCFPropertyListBinaryFormat_v1_0);
        CFRelease(dagRoot);
        CFRelease(dag);
        passed &= report("custom-plist-valid",
            badAllValuesOk && dagValid &&
            CFPropertyListIsValid(plistDict, kCFPropertyListXMLFormat_v1_0) &&
            CFPropertyListIsValid(outerPlist, kCFPropertyListXMLFormat_v1_0) &&
            CFPropertyListIsValid(plistArr, kCFPropertyListXMLFormat_v1_0) &&
            !CFPropertyListIsValid(badPlist, kCFPropertyListXMLFormat_v1_0));
        CFRelease(plistArr);
        CFRelease(badPlist);
        CFRelease(outerPlist);
        CFRelease(plistDict);

        /* Cross-representation CFEqual, ObjC dictionary methods, and CFPreferences. */
        CFMutableDictionaryRef noDescDict = CFDictionaryCreateMutable(
            kCFAllocatorDefault, 0, &noDescKeyCallbacks,
            &kCFTypeDictionaryValueCallBacks);
        CFMutableDictionaryRef stdDict = CFDictionaryCreateMutable(
            kCFAllocatorDefault, 0, &kCFTypeDictionaryKeyCallBacks,
            &kCFTypeDictionaryValueCallBacks);
        CFDictionarySetValue(noDescDict, CFSTR("a"), CFSTR("1"));
        CFDictionarySetValue(stdDict, CFSTR("a"), CFSTR("1"));
        passed &= report("custom-cross-equal-nodesc",
            CFEqual(noDescDict, stdDict) && CFEqual(stdDict, noDescDict));
        NSMutableDictionary *noDescObj = (NSMutableDictionary *)noDescDict;
        BOOL objcDictOk = [[noDescObj objectForKey:@"a"] isEqualToString:@"1"] &&
            [[noDescObj allKeys] count] == 1 &&
            [[noDescObj allValues] count] == 1;
        [noDescObj setObject:@"2" forKey:@"b"];
        objcDictOk &= [[noDescObj objectForKey:@"b"] isEqualToString:@"2"];
        [noDescObj removeObjectForKey:@"b"];
        objcDictOk &= ([noDescObj objectForKey:@"b"] == nil);
        CFPreferencesSetAppValue(CFSTR("LC32CustomDictTestKey"), noDescDict,
            kCFPreferencesCurrentApplication);
        CFPreferencesAppSynchronize(kCFPreferencesCurrentApplication);
        CFPropertyListRef prefVal = CFPreferencesCopyAppValue(
            CFSTR("LC32CustomDictTestKey"), kCFPreferencesCurrentApplication);
        BOOL prefOk = prefVal != NULL && CFEqual(prefVal, stdDict);
        if(prefVal) CFRelease(prefVal);
        CFPreferencesSetAppValue(CFSTR("LC32CustomDictTestKey"), NULL,
            kCFPreferencesCurrentApplication);
        CFPreferencesAppSynchronize(kCFPreferencesCurrentApplication);
        passed &= report("custom-objc-methods-and-prefs", objcDictOk && prefOk);
        CFRelease(noDescDict);
        CFRelease(stdDict);

        /* Unrelated live custom dictionary must not break >64-level standard plists. */
        CFMutableArrayRef deepArr = CFArrayCreateMutable(
            kCFAllocatorDefault, 1, &kCFTypeArrayCallBacks);
        CFArrayAppendValue(deepArr, CFSTR("leaf"));
        for(int depth = 0; depth < 70; ++depth) {
            CFMutableArrayRef parent = CFArrayCreateMutable(
                kCFAllocatorDefault, 1, &kCFTypeArrayCallBacks);
            CFArrayAppendValue(parent, deepArr);
            CFRelease(deepArr);
            deepArr = parent;
        }
        CFDataRef beforeData = CFPropertyListCreateData(
            kCFAllocatorDefault, deepArr, kCFPropertyListBinaryFormat_v1_0, 0, NULL);
        CFMutableDictionaryRef unrelated = CFDictionaryCreateMutable(
            kCFAllocatorDefault, 0, &noDescKeyCallbacks,
            &kCFTypeDictionaryValueCallBacks);
        CFDataRef duringData = CFPropertyListCreateData(
            kCFAllocatorDefault, deepArr, kCFPropertyListBinaryFormat_v1_0, 0, NULL);
        CFRelease(unrelated);
        CFDataRef afterData = CFPropertyListCreateData(
            kCFAllocatorDefault, deepArr, kCFPropertyListBinaryFormat_v1_0, 0, NULL);
        passed &= report("deep-standard-plist-with-live-custom-dict",
            beforeData != NULL && duringData != NULL && afterData != NULL);
        if(beforeData) CFRelease(beforeData);
        if(duringData) CFRelease(duringData);
        if(afterData) CFRelease(afterData);
        CFRelease(deepArr);

        /* Builtin allocator retain/release/equal/hash/alloc safety. */
        CFAllocatorRef defAlloc = CFAllocatorGetDefault();
        CFRetain(defAlloc);
        void *tmpMem = CFAllocatorAllocate(defAlloc, 32, 0);
        if(tmpMem) CFAllocatorDeallocate(defAlloc, tmpMem);
        BOOL allocOk = defAlloc == kCFAllocatorSystemDefault &&
            CFGetTypeID(defAlloc) == CFAllocatorGetTypeID() &&
            CFEqual(defAlloc, kCFAllocatorSystemDefault) &&
            !CFEqual(defAlloc, kCFAllocatorMalloc) &&
            CFHash(defAlloc) != 0 &&
            CFGetRetainCount(defAlloc) > 0 &&
            tmpMem != NULL;
        CFRelease(defAlloc);
        passed &= report("builtin-allocator-retain-release", allocOk);

        /* Standard CFDictionaryCreate duplicate keys keep first value. */
        const void *stdKeys[2] = { CFSTR("dup"), CFSTR("dup") };
        const void *stdVals[2] = { CFSTR("first"), CFSTR("second") };
        CFDictionaryRef stdDup = CFDictionaryCreate(
            kCFAllocatorDefault, stdKeys, stdVals, 2,
            &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
        passed &= report("std-create-dup-keeps-first",
            stdDup != NULL &&
            [(NSString *)CFDictionaryGetValue(stdDup, CFSTR("dup"))
                isEqualToString:@"first"]);
        CFRelease(stdDup);

        /* Custom allocator handles custom dictionary table storage. */
        gCustomAllocCount = 0;
        gCustomDeallocCount = 0;
        CFAllocatorContext allocCtx = {
            0, NULL, NULL, NULL, NULL,
            CountingAlloc, NULL, CountingDealloc, NULL,
        };
        CFAllocatorRef countingAlloc = CFAllocatorCreate(
            kCFAllocatorDefault, &allocCtx);
        CFMutableDictionaryRef allocDict = CFDictionaryCreateMutable(
            countingAlloc, 0, &cstrKeyCallbacks, NULL);
        for(int i = 0; i < 20; ++i) {
            CFDictionarySetValue(allocDict, dynKeys[i], (const void *)(uintptr_t)(i + 1));
        }
        CFRelease(allocDict);
        CFRelease(countingAlloc);
        passed &= report("custom-allocator-storage",
            gCustomAllocCount >= 2 && gCustomAllocCount == gCustomDeallocCount);

        printf("cfdictionary-callbacks-regression: %s\n",
            passed ? "PASS" : "FAIL");
        return !passed;
    }
}
