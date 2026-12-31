#import <CoreData/CoreData.h>
#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#include <stdio.h>

/*
 * Google Analytics iOS SDK 2.x (Battleship Craft): an app NSManagedObject
 * subclass created with +alloc and -initWithEntity:insertIntoManagedObjectContext:.
 * Current Core Data answers that initializer with a new object of its generated
 * subclass (GAIProperty_GAIProperty_), so the bridge's +alloc mirror is replaced.
 */

static unsigned checks, failures;
static void check(const char *name, BOOL result) {
    printf("coredata-init-entity-%s: %s\n", name, result ? "PASS" : "FAIL");
    fflush(stdout);
    ++checks;
    failures += !result;
}

static unsigned propertyDeallocCount;
static void *trackedObject;
static BOOL trackedObjectDeallocated;
static unsigned taggedProbeDeallocCount;

@interface LC32InitTaggedProbe : NSObject
@end

@implementation LC32InitTaggedProbe
- (void)dealloc {
    ++taggedProbeDeallocCount;
    [super dealloc];
}
@end

static const void *kInitTaggedProbeKey = &kInitTaggedProbeKey;

static void attachTaggedProbe(id obj) {
    LC32InitTaggedProbe *probe = [LC32InitTaggedProbe new];
    objc_setAssociatedObject(obj, kInitTaggedProbeKey, probe,
        OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [probe release];
}

@interface NSObject (LC32InitHostSelf)
- (uint64_t)host_self;
@end

static BOOL isHostTaggedPointer(id obj) {
    return (([obj host_self] >> 63) & 1ULL) != 0;
}

@interface LC32InitProperty : NSManagedObject
@property(nonatomic, retain) NSString *name;
@property(nonatomic, retain) NSString *string;
@property(nonatomic, retain) NSNumber *number;
+ (NSEntityDescription *)entityDescription;
@end

@implementation LC32InitProperty
@dynamic name, string, number;

- (NSString *)transientTag {
    return [NSString stringWithFormat:@"T%d", 99];
}

+ (NSEntityDescription *)entityDescription {
    NSEntityDescription *entity = [[[NSEntityDescription alloc] init] autorelease];
    entity.name = @"LC32InitProperty";
    entity.managedObjectClassName = NSStringFromClass(self);
    NSMutableArray *properties = [NSMutableArray array];
    for(NSString *key in @[@"name", @"string"]) {
        NSAttributeDescription *attribute = [[[NSAttributeDescription alloc] init] autorelease];
        attribute.name = key;
        attribute.attributeType = NSStringAttributeType;
        attribute.optional = YES;
        [properties addObject:attribute];
    }
    NSAttributeDescription *number = [[[NSAttributeDescription alloc] init] autorelease];
    number.name = @"number";
    number.attributeType = NSInteger64AttributeType;
    number.optional = YES;
    [properties addObject:number];
    entity.properties = properties;
    return entity;
}

- (void)dealloc {
    if((void *)self == trackedObject) trackedObjectDeallocated = YES;
    ++propertyDeallocCount;
    [super dealloc];
}
@end

int main(void) {
    @autoreleasepool {
        NSManagedObjectModel *model = [[[NSManagedObjectModel alloc] init] autorelease];
        NSEntityDescription *entity = [LC32InitProperty entityDescription];
        model.entities = @[entity];
        entity = model.entitiesByName[@"LC32InitProperty"];

        NSPersistentStoreCoordinator *coordinator = [[[NSPersistentStoreCoordinator alloc]
            initWithManagedObjectModel:model] autorelease];
        NSError *error = nil;
        check("store", [coordinator addPersistentStoreWithType:NSInMemoryStoreType
            configuration:nil URL:nil options:nil error:&error] != nil && !error);
        NSManagedObjectContext *context = [[[NSManagedObjectContext alloc] init] autorelease];
        context.persistentStoreCoordinator = coordinator;

        LC32InitProperty *property = [[LC32InitProperty alloc]
            initWithEntity:entity insertIntoManagedObjectContext:context];
        check("alloc-init", property != nil);
        check("guest-class", [property isKindOfClass:[LC32InitProperty class]]);
        check("entity", [property.entity.name isEqual:@"LC32InitProperty"]);
        check("inserted", [context.insertedObjects containsObject:property]);
        property.name = @"version";
        property.string = @"2.0";
        property.number = @42;
        check("getter", [property.name isEqual:@"version"] &&
            [property.string isEqual:@"2.0"] && property.number.intValue == 42);
        check("kvc", [[property valueForKey:@"string"] isEqual:@"2.0"]);
        check("save", [context save:&error] && !error);

        NSFetchRequest *request = [[[NSFetchRequest alloc] init] autorelease];
        request.entity = entity;
        NSArray *rows = [context executeFetchRequest:request error:&error];
        check("fetch-same", rows.count == 1 && rows[0] == property);

        /* No context: the object is inserted later, as GAI does for hits. */
        LC32InitProperty *detached = [[LC32InitProperty alloc]
            initWithEntity:entity insertIntoManagedObjectContext:nil];
        check("detached-init", detached != nil && detached.managedObjectContext == nil);
        trackedObject = detached;
        detached.name = @"detached";
        [context insertObject:detached];
        check("detached-insert", detached.managedObjectContext == context &&
            [detached.name isEqual:@"detached"]);
        check("detached-save", [context save:&error] && !error);

        [context deleteObject:detached];
        check("delete-save", [context save:&error] && !error);
        [detached release];
        [property release];
        [context reset];
    }

    /* The deleted object must be gone. The saved and fetched one is still
     * alive under LC32 whichever way it was created (insertNewObject... too);
     * natively it is freed here. That older leak is not this test's subject. */
    for(int attempt = 0; attempt < 20 && !trackedObjectDeallocated; ++attempt) {
        [[NSRunLoop currentRunLoop]
            runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
    }
    check("deleted-deallocated", trackedObjectDeallocated);

    /* Repeat to catch a stale pinned mapping on a reused guest address. */
    @autoreleasepool {
        NSManagedObjectModel *model = [[[NSManagedObjectModel alloc] init] autorelease];
        model.entities = @[[LC32InitProperty entityDescription]];
        NSEntityDescription *entity = model.entitiesByName[@"LC32InitProperty"];
        BOOL ok = YES;
        const unsigned deallocsBefore = propertyDeallocCount;
        for(int index = 0; index < 64; ++index) {
            LC32InitProperty *object = [[LC32InitProperty alloc]
                initWithEntity:entity insertIntoManagedObjectContext:nil];
            object.number = @(index);
            ok = ok && object.number.intValue == index;
            [object release];
        }
        check("repeat", ok);
        for(int attempt = 0; attempt < 20 &&
                propertyDeallocCount - deallocsBefore < 64; ++attempt) {
            [[NSRunLoop currentRunLoop]
                runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
        }
        check("repeat-deallocated", propertyDeallocCount - deallocsBefore == 64);
    }

    /* Borrowed tagged-pointer attributes from NSManagedObject (@dynamic /
     * primitiveValueForKey: / valueForKey:) stay alive across autorelease-pool
     * drains while owned by the managed object (Battleship Craft caches
     * [mission name] = @"DuelLv1" without -retain), and release once
     * overwritten or when the managed object deallocates. Use explicit
     * NSAutoreleasePool drain so the host autorelease pool drains as well. */
    {
        NSAutoreleasePool *outerPool = [NSAutoreleasePool new];
        NSManagedObjectModel *model = [[[NSManagedObjectModel alloc] init] autorelease];
        model.entities = @[[LC32InitProperty entityDescription]];
        NSEntityDescription *entity = model.entitiesByName[@"LC32InitProperty"];
        LC32InitProperty *mission = [[LC32InitProperty alloc]
            initWithEntity:entity insertIntoManagedObjectContext:nil];

        NSString *unretainedTag = nil;
        NSString *unretainedKvc = nil;
        BOOL sawTagged = NO;
        unsigned probesBefore = taggedProbeDeallocCount;

        {
            NSAutoreleasePool *pool = [NSAutoreleasePool new];
            mission.name = [NSString stringWithFormat:@"DuelLv%d", 1];
            mission.string = [NSString stringWithFormat:@"Tag%d", 7];
            unretainedTag = mission.name;
            unretainedKvc = [mission valueForKey:@"string"];
            sawTagged = isHostTaggedPointer(unretainedTag) &&
                isHostTaggedPointer(unretainedKvc);
            attachTaggedProbe(unretainedTag);
            attachTaggedProbe(unretainedKvc);
            [pool drain];
        }

        /* Drain + churn: both unretained pointers must still be alive. */
        for(int i = 0; i < 64; ++i) {
            NSAutoreleasePool *pool = [NSAutoreleasePool new];
            (void)[NSString stringWithFormat:@"pad%d", i];
            [pool drain];
        }
        printf("coredata-init-entity-tagged-info: sawTagged=%d\n", (int)sawTagged);
        check("tagged-attr-anchored",
            (!sawTagged || taggedProbeDeallocCount == probesBefore) &&
            [unretainedTag isEqualToString:@"DuelLv1"] &&
            [unretainedKvc isEqualToString:@"Tag7"]);

        /* Non-attribute computed KVC getter must stay unanchored. */
        unsigned transientBefore = taggedProbeDeallocCount;
        BOOL transientWasTagged = NO;
        {
            NSAutoreleasePool *pool = [NSAutoreleasePool new];
            NSString *transient = [mission valueForKey:@"transientTag"];
            transientWasTagged = isHostTaggedPointer(transient);
            attachTaggedProbe(transient);
            [pool drain];
        }
        check("tagged-nonattr-unanchored",
            !transientWasTagged || taggedProbeDeallocCount == transientBefore + 1);

        /* Overwriting attributes reconciles and releases replaced tagged proxies. */
        unsigned beforeOverwrite = taggedProbeDeallocCount;
        {
            NSAutoreleasePool *pool = [NSAutoreleasePool new];
            mission.name = [NSString stringWithFormat:@"DuelLv%d", 2];
            [mission setValue:[NSString stringWithFormat:@"Tag%d", 8] forKey:@"string"];
            [pool drain];
        }
        check("tagged-attr-reconciled",
            !sawTagged || taggedProbeDeallocCount == beforeOverwrite + 2);

        /* Release on managed object deallocation. */
        unsigned beforeDealloc = taggedProbeDeallocCount;
        BOOL newTagWasTagged = NO;
        {
            NSAutoreleasePool *pool = [NSAutoreleasePool new];
            NSString *tag2 = mission.name;
            newTagWasTagged = isHostTaggedPointer(tag2);
            attachTaggedProbe(tag2);
            [pool drain];
        }
        [mission release];
        for(int attempt = 0; attempt < 20 && newTagWasTagged &&
                taggedProbeDeallocCount == beforeDealloc; ++attempt) {
            NSAutoreleasePool *pool = [NSAutoreleasePool new];
            [[NSRunLoop currentRunLoop]
                runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
            [pool drain];
        }
        check("tagged-attr-dealloc-released",
            !newTagWasTagged || taggedProbeDeallocCount == beforeDealloc + 1);

        /* Getter-only anchoring on a freshly fetched managed object (no prior
         * setter call on the fetched instance, matching Battleship Craft's
         * SQLite-loaded BSMission). */
        NSPersistentStoreCoordinator *psc = [[[NSPersistentStoreCoordinator alloc]
            initWithManagedObjectModel:model] autorelease];
        NSError *err = nil;
        BOOL storeOk = [psc addPersistentStoreWithType:NSInMemoryStoreType
            configuration:nil URL:nil options:nil error:&err] != nil && !err;
        NSManagedObjectContext *writeCtx = [[[NSManagedObjectContext alloc] init] autorelease];
        writeCtx.persistentStoreCoordinator = psc;
        {
            NSAutoreleasePool *pool = [NSAutoreleasePool new];
            LC32InitProperty *row = [[LC32InitProperty alloc]
                initWithEntity:entity insertIntoManagedObjectContext:writeCtx];
            row.name = [NSString stringWithFormat:@"DuelLv%d", 9];
            row.string = [NSString stringWithFormat:@"Tag%d", 9];
            storeOk = storeOk && [writeCtx save:&err] && !err;
            [row release];
            [pool drain];
        }
        NSManagedObjectContext *readCtx = [[[NSManagedObjectContext alloc] init] autorelease];
        readCtx.persistentStoreCoordinator = psc;
        NSFetchRequest *req = [[[NSFetchRequest alloc] init] autorelease];
        req.entity = entity;
        NSArray *fetched = [readCtx executeFetchRequest:req error:&err];
        LC32InitProperty *fetchedMission = fetched.count == 1 ? [fetched[0] retain] : nil;
        NSString *fetchedTag = nil;
        NSString *fetchedKvc = nil;
        BOOL fetchedTagged = NO;
        unsigned fetchedBefore = taggedProbeDeallocCount;
        {
            NSAutoreleasePool *pool = [NSAutoreleasePool new];
            fetchedTag = fetchedMission.name;
            fetchedKvc = [fetchedMission valueForKey:@"string"];
            fetchedTagged = isHostTaggedPointer(fetchedTag) &&
                isHostTaggedPointer(fetchedKvc);
            attachTaggedProbe(fetchedTag);
            attachTaggedProbe(fetchedKvc);
            [pool drain];
        }
        check("tagged-fetched-getter-anchored",
            storeOk && fetchedMission != nil &&
            (!fetchedTagged || taggedProbeDeallocCount == fetchedBefore) &&
            [fetchedTag isEqualToString:@"DuelLv9"] &&
            [fetchedKvc isEqualToString:@"Tag9"]);

        /* Native collection KVC mutation ([rows setValue:forKey:]) updates
         * managed objects without going through guest setters; repeated reads
         * must still reconcile stale anchors so memory stays bounded by
         * attribute count. */
        NSArray *rows = fetchedMission ? @[fetchedMission] : [NSArray array];
        unsigned bulkDeallocBefore = taggedProbeDeallocCount;
        unsigned bulkTaggedCount = 0;
        NSString *lastBulkTag = nil;
        for(int i = 0; i < 100; ++i) {
            NSAutoreleasePool *pool = [NSAutoreleasePool new];
            [rows setValue:[NSString stringWithFormat:@"Bulk%d", i]
                    forKey:@"name"];
            NSString *val = [fetchedMission valueForKey:@"name"];
            if(isHostTaggedPointer(val)) {
                ++bulkTaggedCount;
                attachTaggedProbe(val);
            }
            if(i == 99) lastBulkTag = val;
            [pool drain];
        }
        for(int attempt = 0; attempt < 10 && bulkTaggedCount == 100 &&
                (taggedProbeDeallocCount - bulkDeallocBefore) < 95; ++attempt) {
            NSAutoreleasePool *pool = [NSAutoreleasePool new];
            [[NSRunLoop currentRunLoop]
                runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
            [pool drain];
        }
        unsigned bulkDeallocs = taggedProbeDeallocCount - bulkDeallocBefore;
        check("tagged-bulk-kvc-bounded",
            fetchedMission != nil &&
            [lastBulkTag isEqualToString:@"Bulk99"] &&
            [fetchedKvc isEqualToString:@"Tag9"] &&
            (bulkTaggedCount < 100 ||
                (bulkDeallocs >= 100 - (unsigned)entity.attributesByName.count &&
                 bulkDeallocs <= 100)));
        [fetchedMission release];
        [readCtx reset];
        [writeCtx reset];
        [outerPool drain];
    }

    printf("coredata-init-entity: %u checks, %u failures\n", checks, failures);
    return failures ? 1 : 0;
}
