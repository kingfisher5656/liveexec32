#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import "../LC32/host_selector_hooks.h"

#include <cstdlib>
#include <cstring>
#include <mutex>

/*
 * Legacy iOS 3-7 SDKs (most notably OpenUDID, Tapjoy, Flurry, AdColony) scan
 * up to 100 custom named UIPasteboards (e.g. org.OpenUDID.slot.0..99) on every
 * launch. On modern iOS, cross-app persistent named pasteboards are deprecated
 * and no longer shared across apps, yet each +[UIPasteboard pasteboardWithName:create:]
 * and -dataForPasteboardType: still makes a synchronous XPC round-trip to
 * pasteboardd, adding 80-150 ms to launch (Grabatron, Cut the Rope, Snoopy).
 *
 * Intercept guest-only custom named pasteboards and back them with a
 * thread-safe in-process UIPasteboard stand-in subclass. System pasteboards
 * (generalPasteboard, UIPasteboardNameGeneral, UIPasteboardNameFind, and any
 * com.apple.* pasteboard) always pass straight through to native UIKit.
 * Set LC32_LOCAL_PASTEBOARD=0 to disable.
 */

@interface LC32LocalPasteboardState : NSObject {
@public
    std::mutex mutex;
    NSString *name;
    BOOL persistent;
    NSInteger changeCount;
    NSMutableArray<NSMutableDictionary<NSString *, id> *> *items;
}
@end

@implementation LC32LocalPasteboardState
- (instancetype)initWithName:(NSString *)pasteboardName {
    self = [super init];
    if(self) {
        name = [pasteboardName copy];
        items = [NSMutableArray array];
    }
    return self;
}
@end

namespace {

Class gLocalPasteboardClass = Nil;
char gStateKey;
std::mutex gRegistryMutex;
NSMutableDictionary<NSString *, UIPasteboard *> *gLocalPasteboards = nil;

bool LocalPasteboardEnabled() {
    const char *env = getenv("LC32_LOCAL_PASTEBOARD");
    return !env || strcmp(env, "0") != 0;
}

bool ShouldHandleLocally(NSString *name) {
    if(!LocalPasteboardEnabled()) return false;
    if(![name isKindOfClass:NSString.class] || name.length == 0) return false;
    if([name isEqualToString:UIPasteboardNameGeneral] ||
            [name isEqualToString:UIPasteboardNameFind] ||
            [name hasPrefix:@"com.apple."]) {
        return false;
    }
    return true;
}

LC32LocalPasteboardState *StateForPasteboard(id self) {
    return (LC32LocalPasteboardState *)objc_getAssociatedObject(self, &gStateKey);
}

id CopyStoredValue(id value) {
    if(!value) return nil;
    if([value conformsToProtocol:@protocol(NSCopying)]) {
        return [value copy];
    }
    return value;
}

NSArray<NSDictionary<NSString *, id> *> *SnapshotItemsLocked(
        LC32LocalPasteboardState *state) {
    NSMutableArray<NSDictionary<NSString *, id> *> *out =
        [NSMutableArray arrayWithCapacity:state->items.count];
    for(NSDictionary<NSString *, id> *item in state->items) {
        [out addObject:[item copy]];
    }
    return out;
}

NSIndexSet *EffectiveItemSetLocked(LC32LocalPasteboardState *state,
        NSIndexSet *itemSet) {
    if(state->items.count == 0) return [NSIndexSet indexSet];
    if(!itemSet) {
        return [NSIndexSet indexSetWithIndexesInRange:NSMakeRange(0, state->items.count)];
    }
    NSMutableIndexSet *clamped = [NSMutableIndexSet indexSet];
    const NSUInteger limit = state->items.count;
    [itemSet enumerateIndexesUsingBlock:^(NSUInteger idx, BOOL *stop) {
        if(idx >= limit) {
            *stop = YES;
            return;
        }
        [clamped addIndex:idx];
    }];
    return clamped;
}

NSData *CoerceToData(id value) {
    if(!value) return nil;
    if([value isKindOfClass:NSData.class]) return (NSData *)value;
    if([value isKindOfClass:NSString.class]) {
        return [(NSString *)value dataUsingEncoding:NSUTF8StringEncoding];
    }
    return nil;
}

NSString *CoerceToString(id value) {
    if(!value) return nil;
    if([value isKindOfClass:NSString.class]) return (NSString *)value;
    if([value isKindOfClass:NSData.class]) {
        return [[NSString alloc] initWithData:(NSData *)value
            encoding:NSUTF8StringEncoding];
    }
    return nil;
}

NSURL *CoerceToURL(id value) {
    if(!value) return nil;
    if([value isKindOfClass:NSURL.class]) return (NSURL *)value;
    if([value isKindOfClass:NSString.class]) {
        return [NSURL URLWithString:(NSString *)value];
    }
    return nil;
}

// Instance method implementations for LC32LocalPasteboard.
NSString *PBName(id self, SEL) {
    LC32LocalPasteboardState *state = StateForPasteboard(self);
    if(!state) return @"";
    std::lock_guard<std::mutex> lock(state->mutex);
    return state->name;
}

void PBSetName(id self, SEL, NSString *name) {
    LC32LocalPasteboardState *state = StateForPasteboard(self);
    if(!state || !name) return;
    std::lock_guard<std::mutex> lock(state->mutex);
    state->name = [name copy];
}

BOOL PBIsPersistent(id self, SEL) {
    LC32LocalPasteboardState *state = StateForPasteboard(self);
    if(!state) return NO;
    std::lock_guard<std::mutex> lock(state->mutex);
    return state->persistent;
}

void PBSetPersistent(id self, SEL, BOOL persistent) {
    LC32LocalPasteboardState *state = StateForPasteboard(self);
    if(!state) return;
    std::lock_guard<std::mutex> lock(state->mutex);
    state->persistent = persistent;
}

NSInteger PBChangeCount(id self, SEL) {
    LC32LocalPasteboardState *state = StateForPasteboard(self);
    if(!state) return 0;
    std::lock_guard<std::mutex> lock(state->mutex);
    return state->changeCount;
}

NSInteger PBNumberOfItems(id self, SEL) {
    LC32LocalPasteboardState *state = StateForPasteboard(self);
    if(!state) return 0;
    std::lock_guard<std::mutex> lock(state->mutex);
    return (NSInteger)state->items.count;
}

NSArray<NSDictionary<NSString *, id> *> *PBItems(id self, SEL) {
    LC32LocalPasteboardState *state = StateForPasteboard(self);
    if(!state) return @[];
    std::lock_guard<std::mutex> lock(state->mutex);
    return SnapshotItemsLocked(state);
}

void PBSetItems(id self, SEL, NSArray<NSDictionary<NSString *, id> *> *items) {
    LC32LocalPasteboardState *state = StateForPasteboard(self);
    if(!state) return;
    std::lock_guard<std::mutex> lock(state->mutex);
    [state->items removeAllObjects];
    if([items isKindOfClass:NSArray.class]) {
        for(NSDictionary<NSString *, id> *dict in items) {
            if(![dict isKindOfClass:NSDictionary.class]) continue;
            NSMutableDictionary<NSString *, id> *copy =
                [NSMutableDictionary dictionaryWithCapacity:dict.count];
            for(id key in dict) {
                if([key isKindOfClass:NSString.class]) {
                    id val = CopyStoredValue(dict[key]);
                    if(val) copy[(NSString *)key] = val;
                }
            }
            [state->items addObject:copy];
        }
    }
    ++state->changeCount;
}

void PBSetItemsOptions(id self, SEL _cmd,
        NSArray<NSDictionary<NSString *, id> *> *items, NSDictionary *) {
    PBSetItems(self, _cmd, items);
}

void PBAddItems(id self, SEL, NSArray<NSDictionary<NSString *, id> *> *items) {
    LC32LocalPasteboardState *state = StateForPasteboard(self);
    if(!state || ![items isKindOfClass:NSArray.class]) return;
    std::lock_guard<std::mutex> lock(state->mutex);
    for(NSDictionary<NSString *, id> *dict in items) {
        if(![dict isKindOfClass:NSDictionary.class]) continue;
        NSMutableDictionary<NSString *, id> *copy =
            [NSMutableDictionary dictionaryWithCapacity:dict.count];
        for(id key in dict) {
            if([key isKindOfClass:NSString.class]) {
                id val = CopyStoredValue(dict[key]);
                if(val) copy[(NSString *)key] = val;
            }
        }
        [state->items addObject:copy];
    }
    ++state->changeCount;
}

NSArray<NSString *> *PBPasteboardTypes(id self, SEL) {
    LC32LocalPasteboardState *state = StateForPasteboard(self);
    if(!state) return @[];
    std::lock_guard<std::mutex> lock(state->mutex);
    if(state->items.count == 0) return @[];
    return state->items[0].allKeys;
}

NSArray<NSArray<NSString *> *> *PBPasteboardTypesForItemSet(
        id self, SEL, NSIndexSet *itemSet) {
    LC32LocalPasteboardState *state = StateForPasteboard(self);
    if(!state) return @[];
    std::lock_guard<std::mutex> lock(state->mutex);
    NSIndexSet *effective = EffectiveItemSetLocked(state, itemSet);
    NSMutableArray<NSArray<NSString *> *> *result =
        [NSMutableArray arrayWithCapacity:effective.count];
    [effective enumerateIndexesUsingBlock:^(NSUInteger idx, BOOL *) {
        [result addObject:state->items[idx].allKeys];
    }];
    return result;
}

BOOL PBContainsPasteboardTypesInItemSet(id self, SEL,
        NSArray<NSString *> *pasteboardTypes, NSIndexSet *itemSet) {
    LC32LocalPasteboardState *state = StateForPasteboard(self);
    if(!state || ![pasteboardTypes isKindOfClass:NSArray.class] ||
            pasteboardTypes.count == 0) {
        return NO;
    }
    std::lock_guard<std::mutex> lock(state->mutex);
    NSIndexSet *effective = EffectiveItemSetLocked(state, itemSet);
    __block BOOL found = NO;
    [effective enumerateIndexesUsingBlock:^(NSUInteger idx, BOOL *stop) {
        NSDictionary<NSString *, id> *item = state->items[idx];
        for(NSString *type in pasteboardTypes) {
            if([type isKindOfClass:NSString.class] && item[type] != nil) {
                found = YES;
                *stop = YES;
                return;
            }
        }
    }];
    return found;
}

BOOL PBContainsPasteboardTypes(id self, SEL _cmd,
        NSArray<NSString *> *pasteboardTypes) {
    LC32LocalPasteboardState *state = StateForPasteboard(self);
    if(!state || ![pasteboardTypes isKindOfClass:NSArray.class] ||
            pasteboardTypes.count == 0) {
        return NO;
    }
    NSIndexSet *first = [NSIndexSet indexSetWithIndex:0];
    return PBContainsPasteboardTypesInItemSet(self, _cmd, pasteboardTypes, first);
}

NSIndexSet *PBItemSetWithPasteboardTypes(id self, SEL,
        NSArray<NSString *> *pasteboardTypes) {
    LC32LocalPasteboardState *state = StateForPasteboard(self);
    if(!state || ![pasteboardTypes isKindOfClass:NSArray.class] ||
            pasteboardTypes.count == 0) {
        return [NSIndexSet indexSet];
    }
    std::lock_guard<std::mutex> lock(state->mutex);
    NSMutableIndexSet *matches = [NSMutableIndexSet indexSet];
    for(NSUInteger idx = 0; idx < state->items.count; ++idx) {
        NSDictionary<NSString *, id> *item = state->items[idx];
        for(NSString *type in pasteboardTypes) {
            if([type isKindOfClass:NSString.class] && item[type] != nil) {
                [matches addIndex:idx];
                break;
            }
        }
    }
    return matches;
}

NSData *PBDataForPasteboardType(id self, SEL, NSString *pasteboardType) {
    LC32LocalPasteboardState *state = StateForPasteboard(self);
    if(!state || ![pasteboardType isKindOfClass:NSString.class]) return nil;
    std::lock_guard<std::mutex> lock(state->mutex);
    if(state->items.count == 0) return nil;
    return CoerceToData(state->items[0][pasteboardType]);
}

NSArray<NSData *> *PBDataForPasteboardTypeInItemSet(id self, SEL,
        NSString *pasteboardType, NSIndexSet *itemSet) {
    LC32LocalPasteboardState *state = StateForPasteboard(self);
    if(!state || ![pasteboardType isKindOfClass:NSString.class]) return nil;
    std::lock_guard<std::mutex> lock(state->mutex);
    NSIndexSet *effective = EffectiveItemSetLocked(state, itemSet);
    NSMutableArray<NSData *> *result = [NSMutableArray array];
    [effective enumerateIndexesUsingBlock:^(NSUInteger idx, BOOL *) {
        NSData *data = CoerceToData(state->items[idx][pasteboardType]);
        if(data) [result addObject:data];
    }];
    return result.count > 0 ? result : nil;
}

id PBValueForPasteboardType(id self, SEL, NSString *pasteboardType) {
    LC32LocalPasteboardState *state = StateForPasteboard(self);
    if(!state || ![pasteboardType isKindOfClass:NSString.class]) return nil;
    std::lock_guard<std::mutex> lock(state->mutex);
    if(state->items.count == 0) return nil;
    return state->items[0][pasteboardType];
}

NSArray *PBValuesForPasteboardTypeInItemSet(id self, SEL,
        NSString *pasteboardType, NSIndexSet *itemSet) {
    LC32LocalPasteboardState *state = StateForPasteboard(self);
    if(!state || ![pasteboardType isKindOfClass:NSString.class]) return nil;
    std::lock_guard<std::mutex> lock(state->mutex);
    NSIndexSet *effective = EffectiveItemSetLocked(state, itemSet);
    NSMutableArray *result = [NSMutableArray array];
    [effective enumerateIndexesUsingBlock:^(NSUInteger idx, BOOL *) {
        id value = state->items[idx][pasteboardType];
        if(value) [result addObject:value];
    }];
    return result.count > 0 ? result : nil;
}

void PBSetDataForPasteboardType(id self, SEL, NSData *data,
        NSString *pasteboardType) {
    LC32LocalPasteboardState *state = StateForPasteboard(self);
    if(!state || ![pasteboardType isKindOfClass:NSString.class]) return;
    std::lock_guard<std::mutex> lock(state->mutex);
    [state->items removeAllObjects];
    if(data) {
        NSMutableDictionary<NSString *, id> *item = [NSMutableDictionary dictionary];
        item[pasteboardType] = CopyStoredValue(data);
        [state->items addObject:item];
    }
    ++state->changeCount;
}

void PBSetValueForPasteboardType(id self, SEL, id value,
        NSString *pasteboardType) {
    LC32LocalPasteboardState *state = StateForPasteboard(self);
    if(!state || ![pasteboardType isKindOfClass:NSString.class]) return;
    std::lock_guard<std::mutex> lock(state->mutex);
    [state->items removeAllObjects];
    if(value) {
        NSMutableDictionary<NSString *, id> *item = [NSMutableDictionary dictionary];
        item[pasteboardType] = CopyStoredValue(value);
        [state->items addObject:item];
    }
    ++state->changeCount;
}

// Convenience typed properties.
NSString *PBString(id self, SEL) {
    LC32LocalPasteboardState *state = StateForPasteboard(self);
    if(!state) return nil;
    std::lock_guard<std::mutex> lock(state->mutex);
    for(NSDictionary<NSString *, id> *item in state->items) {
        for(NSString *key in @[@"public.utf8-plain-text", @"public.plain-text", @"public.text"]) {
            NSString *s = CoerceToString(item[key]);
            if(s) return s;
        }
    }
    return nil;
}

void PBSetString(id self, SEL _cmd, NSString *value) {
    PBSetValueForPasteboardType(self, _cmd, value, @"public.utf8-plain-text");
}

NSArray<NSString *> *PBStrings(id self, SEL) {
    LC32LocalPasteboardState *state = StateForPasteboard(self);
    if(!state) return nil;
    std::lock_guard<std::mutex> lock(state->mutex);
    NSMutableArray<NSString *> *out = [NSMutableArray array];
    for(NSDictionary<NSString *, id> *item in state->items) {
        for(NSString *key in @[@"public.utf8-plain-text", @"public.plain-text", @"public.text"]) {
            NSString *s = CoerceToString(item[key]);
            if(s) {
                [out addObject:s];
                break;
            }
        }
    }
    return out.count > 0 ? out : nil;
}

void PBSetStrings(id self, SEL, NSArray<NSString *> *strings) {
    LC32LocalPasteboardState *state = StateForPasteboard(self);
    if(!state) return;
    std::lock_guard<std::mutex> lock(state->mutex);
    [state->items removeAllObjects];
    if([strings isKindOfClass:NSArray.class]) {
        for(NSString *s in strings) {
            if([s isKindOfClass:NSString.class]) {
                [state->items addObject:[@{@"public.utf8-plain-text": [s copy]} mutableCopy]];
            }
        }
    }
    ++state->changeCount;
}

NSURL *PBURL(id self, SEL) {
    LC32LocalPasteboardState *state = StateForPasteboard(self);
    if(!state) return nil;
    std::lock_guard<std::mutex> lock(state->mutex);
    for(NSDictionary<NSString *, id> *item in state->items) {
        NSURL *u = CoerceToURL(item[@"public.url"]);
        if(u) return u;
    }
    return nil;
}

void PBSetURL(id self, SEL _cmd, NSURL *url) {
    PBSetValueForPasteboardType(self, _cmd, url, @"public.url");
}

NSArray<NSURL *> *PBURLs(id self, SEL) {
    LC32LocalPasteboardState *state = StateForPasteboard(self);
    if(!state) return nil;
    std::lock_guard<std::mutex> lock(state->mutex);
    NSMutableArray<NSURL *> *out = [NSMutableArray array];
    for(NSDictionary<NSString *, id> *item in state->items) {
        NSURL *u = CoerceToURL(item[@"public.url"]);
        if(u) [out addObject:u];
    }
    return out.count > 0 ? out : nil;
}

void PBSetURLs(id self, SEL, NSArray<NSURL *> *urls) {
    LC32LocalPasteboardState *state = StateForPasteboard(self);
    if(!state) return;
    std::lock_guard<std::mutex> lock(state->mutex);
    [state->items removeAllObjects];
    if([urls isKindOfClass:NSArray.class]) {
        for(NSURL *u in urls) {
            if([u isKindOfClass:NSURL.class]) {
                [state->items addObject:[@{@"public.url": [u copy]} mutableCopy]];
            }
        }
    }
    ++state->changeCount;
}

UIImage *PBImage(id self, SEL) {
    LC32LocalPasteboardState *state = StateForPasteboard(self);
    if(!state) return nil;
    std::lock_guard<std::mutex> lock(state->mutex);
    for(NSDictionary<NSString *, id> *item in state->items) {
        for(NSString *key in @[@"public.png", @"public.jpeg", @"public.image"]) {
            id v = item[key];
            if([v isKindOfClass:UIImage.class]) return (UIImage *)v;
        }
    }
    return nil;
}

void PBSetImage(id self, SEL _cmd, UIImage *image) {
    PBSetValueForPasteboardType(self, _cmd, image, @"public.png");
}

NSArray<UIImage *> *PBImages(id self, SEL) {
    LC32LocalPasteboardState *state = StateForPasteboard(self);
    if(!state) return nil;
    std::lock_guard<std::mutex> lock(state->mutex);
    NSMutableArray<UIImage *> *out = [NSMutableArray array];
    for(NSDictionary<NSString *, id> *item in state->items) {
        for(NSString *key in @[@"public.png", @"public.jpeg", @"public.image"]) {
            id v = item[key];
            if([v isKindOfClass:UIImage.class]) {
                [out addObject:(UIImage *)v];
                break;
            }
        }
    }
    return out.count > 0 ? out : nil;
}

void PBSetImages(id self, SEL, NSArray<UIImage *> *images) {
    LC32LocalPasteboardState *state = StateForPasteboard(self);
    if(!state) return;
    std::lock_guard<std::mutex> lock(state->mutex);
    [state->items removeAllObjects];
    if([images isKindOfClass:NSArray.class]) {
        for(UIImage *img in images) {
            if([img isKindOfClass:UIImage.class]) {
                [state->items addObject:[@{@"public.png": img} mutableCopy]];
            }
        }
    }
    ++state->changeCount;
}

UIColor *PBColor(id self, SEL) {
    LC32LocalPasteboardState *state = StateForPasteboard(self);
    if(!state) return nil;
    std::lock_guard<std::mutex> lock(state->mutex);
    for(NSDictionary<NSString *, id> *item in state->items) {
        id v = item[@"com.apple.uikit.color"];
        if([v isKindOfClass:UIColor.class]) return (UIColor *)v;
    }
    return nil;
}

void PBSetColor(id self, SEL _cmd, UIColor *color) {
    PBSetValueForPasteboardType(self, _cmd, color, @"com.apple.uikit.color");
}

NSArray<UIColor *> *PBColors(id self, SEL) {
    LC32LocalPasteboardState *state = StateForPasteboard(self);
    if(!state) return nil;
    std::lock_guard<std::mutex> lock(state->mutex);
    NSMutableArray<UIColor *> *out = [NSMutableArray array];
    for(NSDictionary<NSString *, id> *item in state->items) {
        id v = item[@"com.apple.uikit.color"];
        if([v isKindOfClass:UIColor.class]) [out addObject:(UIColor *)v];
    }
    return out.count > 0 ? out : nil;
}

void PBSetColors(id self, SEL, NSArray<UIColor *> *colors) {
    LC32LocalPasteboardState *state = StateForPasteboard(self);
    if(!state) return;
    std::lock_guard<std::mutex> lock(state->mutex);
    [state->items removeAllObjects];
    if([colors isKindOfClass:NSArray.class]) {
        for(UIColor *c in colors) {
            if([c isKindOfClass:UIColor.class]) {
                [state->items addObject:[@{@"com.apple.uikit.color": [c copy]} mutableCopy]];
            }
        }
    }
    ++state->changeCount;
}

BOOL PBHasStrings(id self, SEL _cmd) { return PBString(self, _cmd) != nil; }
BOOL PBHasURLs(id self, SEL _cmd) { return PBURL(self, _cmd) != nil; }
BOOL PBHasImages(id self, SEL _cmd) { return PBImage(self, _cmd) != nil; }
BOOL PBHasColors(id self, SEL _cmd) { return PBColor(self, _cmd) != nil; }

void OverridePB(Class cls, const char *selName, IMP imp, const char *fallbackTypes) {
    const SEL sel = sel_registerName(selName);
    Method existing = class_getInstanceMethod(UIPasteboard.class, sel);
    const char *types = existing ? method_getTypeEncoding(existing) : fallbackTypes;
    class_addMethod(cls, sel, imp, types);
}

Class CreateLocalPasteboardClass() {
    Class cls = objc_allocateClassPair(UIPasteboard.class, "LC32LocalPasteboard", 0);
    if(!cls) return Nil;
    // Never run UIPasteboard's own allocator/dealloc/equality/description on a
    // stand-in instance that skips -[UIPasteboard init].
    Class meta = object_getClass(cls);
    Method allocWithZone = class_getClassMethod(NSObject.class, sel_registerName("allocWithZone:"));
    if(meta && allocWithZone) {
        class_addMethod(meta, method_getName(allocWithZone),
            method_getImplementation(allocWithZone), method_getTypeEncoding(allocWithZone));
    }
    for(const char *inherited : {"description", "debugDescription", "hash",
            "isEqual:", "dealloc"}) {
        Method method = class_getInstanceMethod(NSObject.class,
            sel_registerName(inherited));
        if(method) {
            class_addMethod(cls, method_getName(method),
                method_getImplementation(method), method_getTypeEncoding(method));
        }
    }
    OverridePB(cls, "name", (IMP)PBName, "@16@0:8");
    OverridePB(cls, "setName:", (IMP)PBSetName, "v24@0:8@16");
    OverridePB(cls, "isPersistent", (IMP)PBIsPersistent, "B16@0:8");
    OverridePB(cls, "setPersistent:", (IMP)PBSetPersistent, "v20@0:8B16");
    OverridePB(cls, "changeCount", (IMP)PBChangeCount, "q16@0:8");
    OverridePB(cls, "numberOfItems", (IMP)PBNumberOfItems, "q16@0:8");
    OverridePB(cls, "items", (IMP)PBItems, "@16@0:8");
    OverridePB(cls, "setItems:", (IMP)PBSetItems, "v24@0:8@16");
    OverridePB(cls, "setItems:options:", (IMP)PBSetItemsOptions, "v32@0:8@16@24");
    OverridePB(cls, "addItems:", (IMP)PBAddItems, "v24@0:8@16");
    OverridePB(cls, "pasteboardTypes", (IMP)PBPasteboardTypes, "@16@0:8");
    OverridePB(cls, "pasteboardTypesForItemSet:", (IMP)PBPasteboardTypesForItemSet, "@24@0:8@16");
    OverridePB(cls, "containsPasteboardTypes:", (IMP)PBContainsPasteboardTypes, "B24@0:8@16");
    OverridePB(cls, "containsPasteboardTypes:inItemSet:", (IMP)PBContainsPasteboardTypesInItemSet, "B32@0:8@16@24");
    OverridePB(cls, "itemSetWithPasteboardTypes:", (IMP)PBItemSetWithPasteboardTypes, "@24@0:8@16");
    OverridePB(cls, "dataForPasteboardType:", (IMP)PBDataForPasteboardType, "@24@0:8@16");
    OverridePB(cls, "dataForPasteboardType:inItemSet:", (IMP)PBDataForPasteboardTypeInItemSet, "@32@0:8@16@24");
    OverridePB(cls, "valueForPasteboardType:", (IMP)PBValueForPasteboardType, "@24@0:8@16");
    OverridePB(cls, "valuesForPasteboardType:inItemSet:", (IMP)PBValuesForPasteboardTypeInItemSet, "@32@0:8@16@24");
    OverridePB(cls, "setData:forPasteboardType:", (IMP)PBSetDataForPasteboardType, "v32@0:8@16@24");
    OverridePB(cls, "setValue:forPasteboardType:", (IMP)PBSetValueForPasteboardType, "v32@0:8@16@24");
    OverridePB(cls, "string", (IMP)PBString, "@16@0:8");
    OverridePB(cls, "setString:", (IMP)PBSetString, "v24@0:8@16");
    OverridePB(cls, "strings", (IMP)PBStrings, "@16@0:8");
    OverridePB(cls, "setStrings:", (IMP)PBSetStrings, "v24@0:8@16");
    OverridePB(cls, "URL", (IMP)PBURL, "@16@0:8");
    OverridePB(cls, "setURL:", (IMP)PBSetURL, "v24@0:8@16");
    OverridePB(cls, "URLs", (IMP)PBURLs, "@16@0:8");
    OverridePB(cls, "setURLs:", (IMP)PBSetURLs, "v24@0:8@16");
    OverridePB(cls, "image", (IMP)PBImage, "@16@0:8");
    OverridePB(cls, "setImage:", (IMP)PBSetImage, "v24@0:8@16");
    OverridePB(cls, "images", (IMP)PBImages, "@16@0:8");
    OverridePB(cls, "setImages:", (IMP)PBSetImages, "v24@0:8@16");
    OverridePB(cls, "color", (IMP)PBColor, "@16@0:8");
    OverridePB(cls, "setColor:", (IMP)PBSetColor, "v24@0:8@16");
    OverridePB(cls, "colors", (IMP)PBColors, "@16@0:8");
    OverridePB(cls, "setColors:", (IMP)PBSetColors, "v24@0:8@16");
    OverridePB(cls, "hasStrings", (IMP)PBHasStrings, "B16@0:8");
    OverridePB(cls, "hasURLs", (IMP)PBHasURLs, "B16@0:8");
    OverridePB(cls, "hasImages", (IMP)PBHasImages, "B16@0:8");
    OverridePB(cls, "hasColors", (IMP)PBHasColors, "B16@0:8");
    objc_registerClassPair(cls);
    return cls;
}

UIPasteboard *GuestPasteboardWithName(id self, SEL, NSString *name, BOOL create) {
    if(ShouldHandleLocally(name) && gLocalPasteboardClass) {
        std::lock_guard<std::mutex> lock(gRegistryMutex);
        if(!gLocalPasteboards) gLocalPasteboards = [NSMutableDictionary dictionary];
        UIPasteboard *existing = gLocalPasteboards[name];
        if(existing || !create) return existing;
        UIPasteboard *pb = (UIPasteboard *)[gLocalPasteboardClass alloc];
        if(pb) {
            LC32LocalPasteboardState *state =
                [[LC32LocalPasteboardState alloc] initWithName:name];
            objc_setAssociatedObject(pb, &gStateKey, state,
                OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            gLocalPasteboards[[name copy]] = pb;
            return pb;
        }
    }
    const SEL original = @selector(pasteboardWithName:create:);
    using NativeFn = UIPasteboard *(*)(id, SEL, NSString *, BOOL);
    return ((NativeFn)LC32NativeHostMethod(self, original))(self, original, name, create);
}

void GuestRemovePasteboardWithName(id self, SEL, NSString *name) {
    if(ShouldHandleLocally(name)) {
        UIPasteboard *removed = nil;
        {
            std::lock_guard<std::mutex> lock(gRegistryMutex);
            removed = gLocalPasteboards[name];
            if(removed) [gLocalPasteboards removeObjectForKey:name];
        }
        if(removed) {
            LC32LocalPasteboardState *state = StateForPasteboard(removed);
            if(state) {
                std::lock_guard<std::mutex> lock(state->mutex);
                [state->items removeAllObjects];
                ++state->changeCount;
            }
        }
        return;
    }
    const SEL original = @selector(removePasteboardWithName:);
    using NativeFn = void (*)(id, SEL, NSString *);
    ((NativeFn)LC32NativeHostMethod(self, original))(self, original, name);
}

}  // namespace

@interface UIPasteboard (LC32LegacyPasteboard)
@end

@implementation UIPasteboard (LC32LegacyPasteboard)
+ (void)load {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        gLocalPasteboardClass = CreateLocalPasteboardClass();
        if(!gLocalPasteboardClass) return;
        Class metaclass = object_getClass(self);
        const SEL getReplacement = sel_registerName("lc32_guestPasteboardWithName:create:");
        const SEL remReplacement = sel_registerName("lc32_guestRemovePasteboardWithName:");
        Method getNative = class_getClassMethod(self, @selector(pasteboardWithName:create:));
        Method remNative = class_getClassMethod(self, @selector(removePasteboardWithName:));
        class_addMethod(metaclass, getReplacement, (IMP)GuestPasteboardWithName,
            getNative ? method_getTypeEncoding(getNative) : "@28@0:8@16B24");
        class_addMethod(metaclass, remReplacement, (IMP)GuestRemovePasteboardWithName,
            remNative ? method_getTypeEncoding(remNative) : "v24@0:8@16");
        LC32RegisterHostSelectorHook(metaclass, @selector(pasteboardWithName:create:),
            {getReplacement, nullptr});
        LC32RegisterHostSelectorHook(metaclass, @selector(removePasteboardWithName:),
            {remReplacement, nullptr});
    });
}
@end
