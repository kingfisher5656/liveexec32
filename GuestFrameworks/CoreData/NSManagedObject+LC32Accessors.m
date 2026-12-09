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

typedef enum {
    LC32ManagedAccessorNone = 0,
    LC32ManagedAccessorGetter,
    LC32ManagedAccessorSetter,
    LC32ManagedAccessorAddObject,
    LC32ManagedAccessorRemoveObject,
    LC32ManagedAccessorAddSet,
    LC32ManagedAccessorRemoveSet,
} LC32ManagedAccessorKind;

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

static void LC32ManagedObjectMutateSetObject(NSManagedObject *object,
        NSString *key, NSKeyValueSetMutationKind mutation, id value) {
    if(!value) return;
    NSSet *changed = [[NSSet alloc] initWithObjects:&value count:1];
    [object willChangeValueForKey:key
                  withSetMutation:mutation
                     usingObjects:changed];
    NSMutableSet *primitive = [object primitiveValueForKey:key];
    if(mutation == NSKeyValueUnionSetMutation) {
        [primitive addObject:value];
    } else {
        [primitive removeObject:value];
    }
    [object didChangeValueForKey:key
                 withSetMutation:mutation
                    usingObjects:changed];
    [changed release];
}

static void LC32ManagedObjectMutateSet(NSManagedObject *object,
        NSString *key, NSKeyValueSetMutationKind mutation, NSSet *values) {
    if(!values) return;
    NSSet *changed = [values copy];
    [object willChangeValueForKey:key
                  withSetMutation:mutation
                     usingObjects:changed];
    NSMutableSet *primitive = [object primitiveValueForKey:key];
    if(mutation == NSKeyValueUnionSetMutation) {
        [primitive unionSet:changed];
    } else {
        [primitive minusSet:changed];
    }
    [object didChangeValueForKey:key
                 withSetMutation:mutation
                    usingObjects:changed];
    [changed release];
}

static id LC32ManagedObjectGetter(NSManagedObject *object, SEL selector) {
    return LC32ManagedObjectValue(object, LC32ManagedAccessorKey(object, selector));
}

static void LC32ManagedObjectSetter(NSManagedObject *object, SEL selector, id value) {
    LC32ManagedObjectSetValue(object, LC32ManagedAccessorKey(object, selector), value);
}

static void LC32ManagedObjectAddObject(NSManagedObject *object, SEL selector, id value) {
    LC32ManagedObjectMutateSetObject(object, LC32ManagedAccessorKey(object, selector),
        NSKeyValueUnionSetMutation, value);
}

static void LC32ManagedObjectRemoveObject(NSManagedObject *object, SEL selector, id value) {
    LC32ManagedObjectMutateSetObject(object, LC32ManagedAccessorKey(object, selector),
        NSKeyValueMinusSetMutation, value);
}

static void LC32ManagedObjectAddSet(NSManagedObject *object, SEL selector, NSSet *values) {
    LC32ManagedObjectMutateSet(object, LC32ManagedAccessorKey(object, selector),
        NSKeyValueUnionSetMutation, values);
}

static void LC32ManagedObjectRemoveSet(NSManagedObject *object, SEL selector, NSSet *values) {
    LC32ManagedObjectMutateSet(object, LC32ManagedAccessorKey(object, selector),
        NSKeyValueMinusSetMutation, values);
}

static BOOL LC32SelectorMatchesAffixedKey(const char *selectorName,
        const char *prefix, const char *keyName, const char *suffix) {
    const size_t prefixLen = strlen(prefix);
    const size_t keyLen = strlen(keyName);
    const size_t suffixLen = strlen(suffix);
    if(!keyLen || strlen(selectorName) != prefixLen + keyLen + suffixLen) {
        return NO;
    }
    if(strncmp(selectorName, prefix, prefixLen) != 0) return NO;
    if((unsigned char)selectorName[prefixLen] !=
            (unsigned char)toupper((unsigned char)keyName[0])) {
        return NO;
    }
    if(keyLen > 1 &&
            strncmp(selectorName + prefixLen + 1, keyName + 1, keyLen - 1) != 0) {
        return NO;
    }
    return strcmp(selectorName + prefixLen + keyLen, suffix) == 0;
}

static NSString *LC32MatchCapitalizedEntityKey(NSDictionary *dictionary,
        const char *start, size_t length) {
    if(!length) return nil;
    /* Like native Core Data, -setUID: / -addURLsObject: prefer the capitalized
     * acronym key before lowercasing the first character. */
    NSString *key = [[[NSString alloc] initWithBytes:start
                                              length:length
                                            encoding:NSUTF8StringEncoding]
        autorelease];
    if([dictionary objectForKey:key]) return key;
    NSString *lowered = [[[key substringToIndex:1] lowercaseString]
        stringByAppendingString:[key substringFromIndex:1]];
    return [dictionary objectForKey:lowered] ? lowered : nil;
}

static NSString *LC32MatchToManySetRelationship(NSDictionary *relationships,
        const char *start, size_t length) {
    NSString *key = LC32MatchCapitalizedEntityKey(relationships, start, length);
    if(!key) return nil;
    NSRelationshipDescription *relationship = [relationships objectForKey:key];
    return (relationship && relationship.isToMany && !relationship.isOrdered)
        ? key : nil;
}

/* The key and kind for an accessor which only the object's entity defines,
 * or nil. */
static NSString *LC32ManagedEntityAccessorKey(NSManagedObject *object,
        SEL selector, LC32ManagedAccessorKind *kindOut) {
    const char *name = sel_getName(selector);
    const size_t length = strlen(name);
    const char *colon = strchr(name, ':');
    *kindOut = LC32ManagedAccessorNone;
    if(colon && colon != name + length - 1) return nil;

    NSEntityDescription *entity = object.entity;
    NSString *key = nil;
    LC32ManagedAccessorKind kind = LC32ManagedAccessorNone;
    if(!colon) {
        NSString *candidate = [NSString stringWithUTF8String:name];
        if([entity.propertiesByName objectForKey:candidate]) {
            key = candidate;
            kind = LC32ManagedAccessorGetter;
        }
    } else {
        if(length >= 5 && strncmp(name, "set", 3) == 0) {
            key = LC32MatchCapitalizedEntityKey(
                entity.propertiesByName, name + 3, length - 4);
            if(key) kind = LC32ManagedAccessorSetter;
        }
        if(!key) {
            NSDictionary *relationships = entity.relationshipsByName;
            if(length >= 11 && strncmp(name, "add", 3) == 0 &&
                    strcmp(name + length - 7, "Object:") == 0) {
                key = LC32MatchToManySetRelationship(
                    relationships, name + 3, length - 10);
                if(key) kind = LC32ManagedAccessorAddObject;
            } else if(length >= 14 && strncmp(name, "remove", 6) == 0 &&
                    strcmp(name + length - 7, "Object:") == 0) {
                key = LC32MatchToManySetRelationship(
                    relationships, name + 6, length - 13);
                if(key) kind = LC32ManagedAccessorRemoveObject;
            }
            if(!key && length >= 5 && strncmp(name, "add", 3) == 0) {
                key = LC32MatchToManySetRelationship(
                    relationships, name + 3, length - 4);
                if(key) kind = LC32ManagedAccessorAddSet;
            } else if(!key && length >= 8 && strncmp(name, "remove", 6) == 0) {
                key = LC32MatchToManySetRelationship(
                    relationships, name + 6, length - 7);
                if(key) kind = LC32ManagedAccessorRemoveSet;
            }
        }
    }
    if(!key) return nil;

    /* A property declared by a guest class fixes the accessor's ARM32 types:
     * a scalar must not be read or returned as an object pointer here. */
    for(Class cls = object_getClass(object); cls && cls != [NSManagedObject class];
            cls = class_getSuperclass(cls)) {
        objc_property_t property = class_getProperty(cls, key.UTF8String);
        if(!property) continue;
        char *type = property_copyAttributeValue(property, "T");
        const BOOL objectType = type && type[0] == '@' && type[1] != '?';
        free(type);
        if(!objectType) return nil;
        break;
    }
    *kindOut = kind;
    return key;
}

@implementation NSManagedObject (LC32Accessors)

+ (BOOL)resolveInstanceMethod:(SEL)selector {
    /* Native Core Data synthesizes native IMPs, not ARM32 methods. Supply the
     * guest half of object-valued @dynamic accessors using Core Data's custom
     * accessor protocol, preserving faulting and change notifications. Never
     * treat a native IMP (or an arbitrary scalar property) as a guest method. */
    const char *selectorName = sel_getName(selector);
    for(Class cls = self; cls && cls != [NSManagedObject class];
            cls = class_getSuperclass(cls)) {
        unsigned count = 0;
        objc_property_t *properties = class_copyPropertyList(cls, &count);
        for(unsigned i = 0; i < count; ++i) {
            objc_property_t property = properties[i];
            char *dynamic = property_copyAttributeValue(property, "D");
            char *type = property_copyAttributeValue(property, "T");
            BOOL supported = dynamic && type && type[0] == '@' && type[1] != '?';
            BOOL isSetProperty = supported && strcmp(type, "@\"NSSet\"") == 0;
            free(dynamic);
            free(type);
            if(!supported) continue;

            const char *name = property_getName(property);
            char *getter = property_copyAttributeValue(property, "G");
            BOOL isGetter = !strcmp(selectorName, getter ?: name);
            free(getter);
            char *readonly = property_copyAttributeValue(property, "R");
            char *setter = property_copyAttributeValue(property, "S");
            BOOL isSetter = NO;
            if(!readonly) {
                isSetter = setter
                    ? !strcmp(selectorName, setter)
                    : LC32SelectorMatchesAffixedKey(selectorName, "set", name, ":");
            }
            free(readonly);
            free(setter);

            IMP imp = NULL;
            const char *encoding = "v12@0:4@8";
            if(isGetter) {
                imp = (IMP)LC32ManagedObjectGetter;
                encoding = "@8@0:4";
            } else if(isSetter) {
                imp = (IMP)LC32ManagedObjectSetter;
            } else if(isSetProperty) {
                if(LC32SelectorMatchesAffixedKey(selectorName, "add", name, "Object:")) {
                    imp = (IMP)LC32ManagedObjectAddObject;
                } else if(LC32SelectorMatchesAffixedKey(selectorName, "remove", name, "Object:")) {
                    imp = (IMP)LC32ManagedObjectRemoveObject;
                } else if(LC32SelectorMatchesAffixedKey(selectorName, "add", name, ":")) {
                    imp = (IMP)LC32ManagedObjectAddSet;
                } else if(LC32SelectorMatchesAffixedKey(selectorName, "remove", name, ":")) {
                    imp = (IMP)LC32ManagedObjectRemoveSet;
                }
            }
            if(!imp) continue;

            /* Bind the exact property name before publishing the IMP. Do not
             * infer it from setURL:, custom accessors, or an inherited method. */
            objc_setAssociatedObject(self, selector,
                [NSString stringWithUTF8String:name], OBJC_ASSOCIATION_RETAIN);
            BOOL added = class_addMethod(self, selector, imp, encoding);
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
    LC32ManagedAccessorKind kind = LC32ManagedAccessorNone;
    NSString *key = LC32ManagedEntityAccessorKey(self, invocation.selector, &kind);
    if(!key) {
        [super forwardInvocation:invocation];
        return;
    }
    id value = nil;
    switch(kind) {
        case LC32ManagedAccessorGetter:
            value = LC32ManagedObjectValue(self, key);
            [invocation setReturnValue:&value];
            break;
        case LC32ManagedAccessorSetter:
            [invocation getArgument:&value atIndex:2];
            LC32ManagedObjectSetValue(self, key, value);
            break;
        case LC32ManagedAccessorAddObject:
            [invocation getArgument:&value atIndex:2];
            LC32ManagedObjectMutateSetObject(
                self, key, NSKeyValueUnionSetMutation, value);
            break;
        case LC32ManagedAccessorRemoveObject:
            [invocation getArgument:&value atIndex:2];
            LC32ManagedObjectMutateSetObject(
                self, key, NSKeyValueMinusSetMutation, value);
            break;
        case LC32ManagedAccessorAddSet:
            [invocation getArgument:&value atIndex:2];
            LC32ManagedObjectMutateSet(
                self, key, NSKeyValueUnionSetMutation, value);
            break;
        case LC32ManagedAccessorRemoveSet:
            [invocation getArgument:&value atIndex:2];
            LC32ManagedObjectMutateSet(
                self, key, NSKeyValueMinusSetMutation, value);
            break;
        default:
            [super forwardInvocation:invocation];
            break;
    }
}

@end
