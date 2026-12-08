#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import "../LC32/host_selector_hooks.h"
#include <initializer_list>

/*
 * A game's CloudKit container belongs to the game's own entitlements, which
 * the hosting app (LiveContainer) does not have. Native CloudKit does not
 * report that as an error: +[CKContainer defaultContainer] kills the process
 * (Terraria, on a worker thread a few seconds after launch).
 *
 * Guests therefore get stand-in containers that behave like a device with no
 * iCloud account signed in, a state every CloudKit game has to handle. They
 * are never initialized CKContainer/CKDatabase instances, so every public
 * method must be answered here rather than by CloudKit, and they are never
 * deallocated. The host app's own CloudKit calls are unaffected.
 *
 * CKOperation objects added to a stand-in are dropped: starting one would
 * look up the default container natively and hit the same trap.
 */

namespace {

// CKAccountStatusNoAccount, CKApplicationPermissionStatusCouldNotComplete,
// CKErrorNotAuthenticated, CKDatabaseScope*.
constexpr NSInteger kAccountStatusNoAccount = 3;
constexpr NSInteger kPermissionCouldNotComplete = 1;
constexpr NSInteger kErrorNotAuthenticated = 9;
enum : NSInteger { kScopePublic = 1, kScopePrivate = 2, kScopeShared = 3 };

using Completion = void (^)(id, NSError *);

Class ContainerClass, DatabaseClass;
char IdentifierKey, DatabasesKey, ScopeKey;

dispatch_queue_t CallbackQueue() {
    return dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0);
}

NSError *NotAuthenticated() {
    return [NSError errorWithDomain:@"CKErrorDomain"
        code:kErrorNotAuthenticated userInfo:@{NSLocalizedDescriptionKey:
            @"This request requires an authenticated account"}];
}

// All but the two status handlers below take an object and an error.
void FailLater(Completion completion) {
    if(!completion) return;
    dispatch_async(CallbackQueue(), ^{ completion(nil, NotAuthenticated()); });
}
void Fail1(id, SEL, Completion completion) { FailLater(completion); }
void Fail2(id, SEL, uintptr_t, Completion completion) { FailLater(completion); }
void Fail3(id, SEL, uintptr_t, uintptr_t, Completion completion) {
    FailLater(completion);
}

void AccountStatus(id, SEL, void (^completion)(NSInteger, NSError *)) {
    if(!completion) return;
    dispatch_async(CallbackQueue(), ^{
        completion(kAccountStatusNoAccount, nil);
    });
}

void ApplicationPermission(id, SEL, NSUInteger,
        void (^completion)(NSInteger, NSError *)) {
    if(!completion) return;
    dispatch_async(CallbackQueue(), ^{
        completion(kPermissionCouldNotComplete, NotAuthenticated());
    });
}

void DropOperation(id, SEL, id operation) {
    fprintf(stderr, "LC32: ignoring %s: no iCloud account\n",
        operation ? object_getClassName(operation) : "a nil CloudKit operation");
}

// Each container has its own databases, the same object on every access.
id Database(id container, NSInteger scope) {
    if(scope < kScopePublic || scope > kScopeShared) return nil;
    NSMutableDictionary<NSNumber *, id> *databases =
        objc_getAssociatedObject(container, &DatabasesKey);
    @synchronized(databases) {
        id database = databases[@(scope)];
        if(!database && (database = [DatabaseClass alloc])) {
            objc_setAssociatedObject(database, &ScopeKey, @(scope),
                OBJC_ASSOCIATION_RETAIN);
            databases[@(scope)] = database;
        }
        return database;
    }
}
id PublicDatabase(id self, SEL) { return Database(self, kScopePublic); }
id PrivateDatabase(id self, SEL) { return Database(self, kScopePrivate); }
id SharedDatabase(id self, SEL) { return Database(self, kScopeShared); }
id DatabaseWithScope(id self, SEL, NSInteger scope) {
    return Database(self, scope);
}
NSInteger DatabaseScope(id self, SEL) {
    return [objc_getAssociatedObject(self, &ScopeKey) integerValue];
}

id Container(NSString *identifier) {
    static NSMutableDictionary<NSString *, id> *containers;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        containers = [NSMutableDictionary new];
        fprintf(stderr,
            "LC32: CloudKit reports no iCloud account to this game\n");
    });
    @synchronized(containers) {
        id container = containers[identifier];
        if(!container && (container = [ContainerClass alloc])) {
            objc_setAssociatedObject(container, &IdentifierKey, identifier,
                OBJC_ASSOCIATION_COPY);
            objc_setAssociatedObject(container, &DatabasesKey,
                [NSMutableDictionary new], OBJC_ASSOCIATION_RETAIN);
            containers[identifier] = container;
        }
        return container;
    }
}
id DefaultContainer(id, SEL) {
    return Container([@"iCloud." stringByAppendingString:
        NSBundle.mainBundle.bundleIdentifier ?: @"default"]);
}
id ContainerWithIdentifier(id, SEL, NSString *identifier) {
    return identifier ? Container([identifier copy]) : nil;
}
id ContainerIdentifier(id self, SEL) {
    return objc_getAssociatedObject(self, &IdentifierKey);
}

void Override(Class cls, const char *name, IMP implementation,
        const char *fallbackTypes) {
    // The bridge marshals arguments by the native type encoding.
    const SEL selector = sel_registerName(name);
    Method native = class_getInstanceMethod(class_getSuperclass(cls), selector);
    const char *types = native ? method_getTypeEncoding(native) : nullptr;
    class_addMethod(cls, selector, implementation,
        types ? types : fallbackTypes);
}

void OverrideCompletions(Class cls, const char *const *names, size_t count) {
    for(size_t i = 0; i < count; i++) {
        size_t arguments = 0;
        for(const char *c = names[i]; *c; c++) arguments += *c == ':';
        if(arguments == 1) Override(cls, names[i], (IMP)Fail1, "v24@0:8@?16");
        else if(arguments == 2)
            Override(cls, names[i], (IMP)Fail2, "v32@0:8@16@?24");
        else Override(cls, names[i], (IMP)Fail3, "v40@0:8@16@24@?32");
    }
}

Class MakeStandIn(Class native, const char *name) {
    Class cls = objc_allocateClassPair(native, name, 0);
    if(!cls) return Nil;
    // CloudKit's versions read state that a stand-in does not have.
    for(const char *inherited : {"description", "debugDescription", "hash",
            "isEqual:"}) {
        Method method = class_getInstanceMethod(NSObject.class,
            sel_registerName(inherited));
        if(method) class_addMethod(cls, method_getName(method),
            method_getImplementation(method), method_getTypeEncoding(method));
    }
    Override(cls, "addOperation:", (IMP)DropOperation, "v24@0:8@16");
    return cls;
}

const char *const ContainerCompletions[] = {
    "fetchUserRecordIDWithCompletionHandler:",
    "discoverAllIdentitiesWithCompletionHandler:",
    "discoverUserIdentityWithEmailAddress:completionHandler:",
    "discoverUserIdentityWithPhoneNumber:completionHandler:",
    "discoverUserIdentityWithUserRecordID:completionHandler:",
    "discoverAllContactUserInfosWithCompletionHandler:",
    "discoverUserInfoWithEmailAddress:completionHandler:",
    "discoverUserInfoWithUserRecordID:completionHandler:",
    "fetchShareParticipantWithEmailAddress:completionHandler:",
    "fetchShareParticipantWithPhoneNumber:completionHandler:",
    "fetchShareParticipantWithUserRecordID:completionHandler:",
    "fetchShareMetadataWithURL:completionHandler:",
    "acceptShareMetadata:completionHandler:",
    "fetchAllLongLivedOperationIDsWithCompletionHandler:",
    "fetchLongLivedOperationWithID:completionHandler:",
};
const char *const DatabaseCompletions[] = {
    "fetchRecordWithID:completionHandler:",
    "saveRecord:completionHandler:",
    "deleteRecordWithID:completionHandler:",
    "performQuery:inZoneWithID:completionHandler:",
    "fetchAllRecordZonesWithCompletionHandler:",
    "fetchRecordZoneWithID:completionHandler:",
    "saveRecordZone:completionHandler:",
    "deleteRecordZoneWithID:completionHandler:",
    "fetchSubscriptionWithID:completionHandler:",
    "fetchAllSubscriptionsWithCompletionHandler:",
    "saveSubscription:completionHandler:",
    "deleteSubscriptionWithID:completionHandler:",
};

void HookClassMethod(Class cls, const char *name, const char *replacementName,
        IMP implementation, const char *types) {
    Class metaclass = object_getClass(cls);
    const SEL replacement = sel_registerName(replacementName);
    class_addMethod(metaclass, replacement, implementation, types);
    LC32RegisterHostSelectorHook(metaclass, sel_registerName(name),
        {replacement, nullptr});
}

void Install() {
    Class container = objc_lookUpClass("CKContainer");
    Class database = objc_lookUpClass("CKDatabase");
    if(!container || !database) return;

    DatabaseClass = MakeStandIn(database, "LC32NoAccountCKDatabase");
    if(DatabaseClass) {
        Override(DatabaseClass, "databaseScope", (IMP)DatabaseScope, "q16@0:8");
        OverrideCompletions(DatabaseClass, DatabaseCompletions,
            sizeof(DatabaseCompletions) / sizeof(*DatabaseCompletions));
        objc_registerClassPair(DatabaseClass);
    }
    ContainerClass = MakeStandIn(container, "LC32NoAccountCKContainer");
    if(ContainerClass) {
        Override(ContainerClass, "containerIdentifier",
            (IMP)ContainerIdentifier, "@16@0:8");
        Override(ContainerClass, "publicCloudDatabase", (IMP)PublicDatabase,
            "@16@0:8");
        Override(ContainerClass, "privateCloudDatabase", (IMP)PrivateDatabase,
            "@16@0:8");
        Override(ContainerClass, "sharedCloudDatabase", (IMP)SharedDatabase,
            "@16@0:8");
        Override(ContainerClass, "databaseWithDatabaseScope:",
            (IMP)DatabaseWithScope, "@24@0:8q16");
        Override(ContainerClass, "accountStatusWithCompletionHandler:",
            (IMP)AccountStatus, "v24@0:8@?16");
        for(const char *name : {
                "statusForApplicationPermission:completionHandler:",
                "requestApplicationPermission:completionHandler:"})
            Override(ContainerClass, name, (IMP)ApplicationPermission,
                "v32@0:8Q16@?24");
        OverrideCompletions(ContainerClass, ContainerCompletions,
            sizeof(ContainerCompletions) / sizeof(*ContainerCompletions));
        objc_registerClassPair(ContainerClass);
    }

    // If a stand-in class could not be made, these return nil: still no trap.
    HookClassMethod(container, "defaultContainer", "lc32_guestDefaultContainer",
        (IMP)DefaultContainer, "@16@0:8");
    HookClassMethod(container, "containerWithIdentifier:",
        "lc32_guestContainerWithIdentifier:", (IMP)ContainerWithIdentifier,
        "@24@0:8@16");
}

}

// Called when the guest CloudKit shim loads native CloudKit.
extern "C" void LC32CloudKitInstallGuestHooks(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{ Install(); });
}
