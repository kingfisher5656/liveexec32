#import <CoreData/CoreData.h>
#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#include <ctype.h>
#include <stdlib.h>
#include <string.h>

static NSString *LC32ManagedAccessorKey(id object, SEL selector) {
    for(Class cls = object_getClass(object); cls; cls = class_getSuperclass(cls)) {
        NSString *key = objc_getAssociatedObject(cls, selector);
        if(key) return key;
    }
    return nil;
}

static id LC32ManagedObjectValue(NSManagedObject *object, NSString *key) {
    [object willAccessValueForKey:key];
    id value = [object primitiveValueForKey:key];
    [object didAccessValueForKey:key];
    return value;
}

static void LC32ManagedObjectSetValue(NSManagedObject *object, NSString *key, id value) {
    [object willChangeValueForKey:key];
    [object setPrimitiveValue:value forKey:key];
    [object didChangeValueForKey:key];
}

static id LC32ManagedObjectGetter(NSManagedObject *object, SEL selector) {
    return LC32ManagedObjectValue(object, LC32ManagedAccessorKey(object, selector));
}

static void LC32ManagedObjectSetter(NSManagedObject *object, SEL selector, id value) {
    LC32ManagedObjectSetValue(object, LC32ManagedAccessorKey(object, selector), value);
}

/* The key read or written by an accessor which only the object's entity
 * defines, or nil. */
static NSString *LC32ManagedEntityAccessorKey(NSManagedObject *object,
        SEL selector, BOOL *isSetter) {
    const char *name = sel_getName(selector);
    const size_t length = strlen(name);
    const char *colon = strchr(name, ':');
    *isSetter = colon != NULL;
    if(colon && (colon != name + length - 1 || length < 5 ||
            strncmp(name, "set", 3) != 0)) return nil;

    NSDictionary *properties = object.entity.propertiesByName;
    NSString *key = [NSString stringWithUTF8String:name];
    if(*isSetter) {
        /* Like native Core Data, -setUID: prefers "UID" to "uID". */
        key = [key substringWithRange:NSMakeRange(3, key.length - 4)];
        if(![properties objectForKey:key]) {
            key = [[[key substringToIndex:1] lowercaseString]
                stringByAppendingString:[key substringFromIndex:1]];
        }
    }
    if(![properties objectForKey:key]) return nil;

    /* A property declared by a guest class fixes the accessor's ARM32 types:
     * a scalar must not be read or returned as an object pointer here. */
    for(Class cls = object_getClass(object); cls && cls != [NSManagedObject class];
            cls = class_getSuperclass(cls)) {
        objc_property_t property = class_getProperty(cls, key.UTF8String);
        if(!property) continue;
        char *type = property_copyAttributeValue(property, "T");
        const BOOL object = type && type[0] == '@' && type[1] != '?';
        free(type);
        return object ? key : nil;
    }
    return key;
}

@implementation NSManagedObject (LC32Accessors)

+ (BOOL)resolveInstanceMethod:(SEL)selector {
    /* Native Core Data synthesizes native IMPs, not ARM32 methods. Supply the
     * guest half of object-valued @dynamic accessors using Core Data's custom
     * accessor protocol, preserving faulting and change notifications. Never
     * treat a native IMP (or an arbitrary scalar property) as a guest method. */
    for(Class cls = self; cls && cls != [NSManagedObject class];
            cls = class_getSuperclass(cls)) {
        unsigned count = 0;
        objc_property_t *properties = class_copyPropertyList(cls, &count);
        for(unsigned i = 0; i < count; ++i) {
            objc_property_t property = properties[i];
            char *dynamic = property_copyAttributeValue(property, "D");
            char *type = property_copyAttributeValue(property, "T");
            BOOL supported = dynamic && type && type[0] == '@' && type[1] != '?';
            free(dynamic);
            free(type);
            if(!supported) continue;

            const char *name = property_getName(property);
            char *getter = property_copyAttributeValue(property, "G");
            BOOL isGetter = !strcmp(sel_getName(selector), getter ?: name);
            free(getter);
            char *readonly = property_copyAttributeValue(property, "R");
            char *setter = property_copyAttributeValue(property, "S");
            if(!setter) {
                size_t length = strlen(name);
                setter = malloc(length + 5);
                if(setter) {
                    memcpy(setter, "set", 3);
                    memcpy(setter + 3, name, length);
                    setter[3] = toupper((unsigned char)setter[3]);
                    setter[length + 3] = ':';
                    setter[length + 4] = 0;
                }
            }
            BOOL isSetter = !readonly && setter && !strcmp(sel_getName(selector), setter);
            free(readonly);
            free(setter);
            if(!isGetter && !isSetter) continue;

            /* Bind the exact property name before publishing the IMP. Do not
             * infer it from setURL:, custom accessors, or an inherited method. */
            objc_setAssociatedObject(self, selector,
                [NSString stringWithUTF8String:name], OBJC_ASSOCIATION_RETAIN);
            BOOL added = class_addMethod(self, selector, isGetter
                ? (IMP)LC32ManagedObjectGetter : (IMP)LC32ManagedObjectSetter,
                isGetter ? "@8@0:4" : "v12@0:4@8");
            free(properties);
            return added;
        }
        free(properties);
    }
    return [super resolveInstanceMethod:selector];
}

- (void)forwardInvocation:(NSInvocation *)invocation {
    /* Core Data also answers accessors for modeled properties no class
     * declares: PartyTrack (Houkai Gakuen 2) builds its model in code, keeps
     * the plain NSManagedObject class and sends it -setEvent_id:. They belong
     * to one entity, so they cannot be added to the shared guest class;
     * -respondsToSelector: and -methodSignatureForSelector: already reach the
     * native object, which knows its entity. */
    BOOL isSetter = NO;
    NSString *key = LC32ManagedEntityAccessorKey(self, invocation.selector, &isSetter);
    if(!key) {
        [super forwardInvocation:invocation];
        return;
    }
    id value = nil;
    if(isSetter) {
        [invocation getArgument:&value atIndex:2];
        LC32ManagedObjectSetValue(self, key, value);
    } else {
        value = LC32ManagedObjectValue(self, key);
        [invocation setReturnValue:&value];
    }
}

@end
