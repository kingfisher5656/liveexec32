#import <CoreData/CoreData.h>
#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#include <stdio.h>

static unsigned checks, failures;
static void check(const char *name, BOOL result) {
    printf("coredata-dynamic-%s: %s\n", name, result ? "PASS" : "FAIL");
    fflush(stdout);
    ++checks;
    failures += !result;
}

@interface LC32ManagedRecordBase : NSManagedObject
@property(nonatomic, retain) NSString *sessionId;
@end
@implementation LC32ManagedRecordBase
@dynamic sessionId;
@end

@interface LC32ManagedRecord : LC32ManagedRecordBase
@property(nonatomic, retain) NSString *URL;
@property(nonatomic, retain) NSNumber *timestamp;
@property(nonatomic, retain) LC32ManagedRecord *partner;
@property(nonatomic, retain) NSSet *units;
@property(nonatomic, retain, readonly) NSSet *tags;
@end
@interface LC32ManagedRecord (CoreDataGeneratedAccessors)
- (void)addUnitsObject:(NSManagedObject *)value;
- (void)removeUnitsObject:(NSManagedObject *)value;
- (void)addUnits:(NSSet *)values;
- (void)removeUnits:(NSSet *)values;
- (void)addTagsObject:(NSManagedObject *)value;
- (void)removeTagsObject:(NSManagedObject *)value;
@end
@implementation LC32ManagedRecord
@dynamic URL, timestamp, partner, units, tags;
@end

/* Accessors no class declares: the entity alone defines them. */
@interface NSObject (LC32UndeclaredAccessors)
- (id)event_id;
- (void)setEvent_id:(id)value;
- (id)payload;
- (void)setPayload:(id)value;
- (NSNumber *)retries;
- (void)setRetries:(id)value;
- (void)setUID:(id)value;
- (id)UID;
- (id)parent;
- (void)setParent:(id)value;
- (NSSet *)children;
- (void)addChildrenObject:(id)value;
- (void)removeChildrenObject:(id)value;
- (void)addChildren:(NSSet *)values;
- (void)removeChildren:(NSSet *)values;
- (id)notModeled;
@end

static unsigned sqliteRecordDeallocCount;

@interface LC32ManagedSQLiteHit : LC32ManagedRecordBase
@property(nonatomic, retain) NSDictionary *parameters;
@property(nonatomic, retain) NSDate *createdAt;
@end
@implementation LC32ManagedSQLiteHit
@dynamic parameters, createdAt;
- (void)dealloc {
    ++sqliteRecordDeallocCount;
    [super dealloc];
}
@end

@interface LC32ManagedObserver : NSObject {
@public
    unsigned changes;
    BOOL correctChange;
}
@end
@implementation LC32ManagedObserver
- (void)observeValueForKeyPath:(NSString *)key ofObject:(id)object
        change:(NSDictionary *)change context:(void *)context {
    ++changes;
    correctChange = [key isEqual:@"sessionId"] &&
        [[change objectForKey:NSKeyValueChangeOldKey] isEqual:@"session-one"] &&
        [[change objectForKey:NSKeyValueChangeNewKey] isEqual:@"session-two"];
}
@end

static NSAttributeDescription *attribute(NSString *name, NSAttributeType type) {
    NSAttributeDescription *result = [[[NSAttributeDescription alloc] init] autorelease];
    result.name = name;
    result.attributeType = type;
    result.optional = YES;
    return result;
}

int main(void) {
    @autoreleasepool {
        NSManagedObjectModel *model = [[[NSManagedObjectModel alloc] init] autorelease];
        NSEntityDescription *entity = [[[NSEntityDescription alloc] init] autorelease];
        entity.name = @"Record";
        entity.managedObjectClassName = @"LC32ManagedRecord";
        NSRelationshipDescription *partner = [[[NSRelationshipDescription alloc] init] autorelease];
        partner.name = @"partner";
        partner.destinationEntity = entity;
        partner.minCount = 0;
        partner.maxCount = 1;
        partner.optional = YES;
        partner.inverseRelationship = partner;
        entity.properties = @[
            attribute(@"sessionId", NSStringAttributeType),
            attribute(@"URL", NSStringAttributeType),
            attribute(@"timestamp", NSInteger64AttributeType), partner];
        model.entities = @[entity];
        NSPersistentStoreCoordinator *coordinator = [[[NSPersistentStoreCoordinator alloc]
            initWithManagedObjectModel:model] autorelease];
        NSError *error = nil;
        check("store", [coordinator addPersistentStoreWithType:NSInMemoryStoreType
            configuration:nil URL:nil options:nil error:&error] != nil && !error);
        NSManagedObjectContext *context = [[[NSManagedObjectContext alloc]
            initWithConcurrencyType:NSMainQueueConcurrencyType] autorelease];
        context.persistentStoreCoordinator = coordinator;
        LC32ManagedRecord *record = [NSEntityDescription
            insertNewObjectForEntityForName:@"Record" inManagedObjectContext:context];
        check("guest-subclass", [record isKindOfClass:[LC32ManagedRecord class]]);
        record.sessionId = @"session-one";
        check("string-getter", [record.sessionId isEqual:@"session-one"]);
        check("kvc-sees-setter", [[record valueForKey:@"sessionId"] isEqual:@"session-one"]);
        record.URL = @"https://example.invalid/record";
        check("uppercase-key", [record.URL isEqual:@"https://example.invalid/record"]);
        record.timestamp = @4294967301LL;
        check("boxed-int64", record.timestamp.longLongValue == 4294967301LL);
        LC32ManagedObserver *observer = [[[LC32ManagedObserver alloc] init] autorelease];
        [record addObserver:observer forKeyPath:@"sessionId"
            options:NSKeyValueObservingOptionOld | NSKeyValueObservingOptionNew context:NULL];
        [record setValue:@"session-two" forKey:@"sessionId"];
        check("kvo-once", observer->changes == 1);
        check("kvo-values", observer->correctChange);
        [record removeObserver:observer forKeyPath:@"sessionId"];
        check("getter-sees-kvc", [record.sessionId isEqual:@"session-two"]);
        LC32ManagedRecord *other = [NSEntityDescription
            insertNewObjectForEntityForName:@"Record" inManagedObjectContext:context];
        other.sessionId = @"other-session";
        record.partner = other;
        check("relationship", record.partner == other);
        check("inverse", other.partner == record);
        check("save", [context save:&error] && !error);
        NSManagedObjectID *objectID = [[record objectID] retain];
        [context reset];
        record = (LC32ManagedRecord *)[context objectWithID:objectID];
        check("fault", record.isFault);
        check("fault-getter", [record.sessionId isEqual:@"session-two"]);
        check("fault-number", record.timestamp.longLongValue == 4294967301LL);
        check("fault-relationship", [record.partner.sessionId isEqual:@"other-session"]);
        check("fault-inverse", record.partner.partner == record);
        record.partner = nil;
        check("relationship-clear", record.partner == nil);
        record.sessionId = nil;
        check("nil-setter", record.sessionId == nil);
        check("updated", record.isUpdated);
        [objectID release];
    }

    @autoreleasepool {
        NSManagedObjectModel *model = [[[NSManagedObjectModel alloc] init] autorelease];
        NSEntityDescription *entity = [[[NSEntityDescription alloc] init] autorelease];
        entity.name = @"SQLiteHit";
        entity.managedObjectClassName = @"LC32ManagedSQLiteHit";
        entity.properties = @[
            attribute(@"sessionId", NSStringAttributeType),
            attribute(@"parameters", NSTransformableAttributeType),
            attribute(@"createdAt", NSDateAttributeType)];
        model.entities = @[entity];

        NSString *storePath = [NSTemporaryDirectory()
            stringByAppendingPathComponent:@"lc32_coredata_sqlite_refetch.sqlite"];
        NSFileManager *fm = [NSFileManager defaultManager];
        [fm removeItemAtPath:storePath error:nil];
        [fm removeItemAtPath:[storePath stringByAppendingString:@"-wal"] error:nil];
        [fm removeItemAtPath:[storePath stringByAppendingString:@"-shm"] error:nil];
        NSURL *storeURL = [NSURL fileURLWithPath:storePath];

        NSPersistentStoreCoordinator *coordinator = [[[NSPersistentStoreCoordinator alloc]
            initWithManagedObjectModel:model] autorelease];
        NSError *error = nil;
        check("sqlite-store", [coordinator addPersistentStoreWithType:NSSQLiteStoreType
            configuration:nil URL:storeURL options:nil error:&error] != nil && !error);

        NSManagedObjectContext *context = [[[NSManagedObjectContext alloc]
            initWithConcurrencyType:NSPrivateQueueConcurrencyType] autorelease];
        context.persistentStoreCoordinator = coordinator;
        context.undoManager = nil;
        context.retainsRegisteredObjects = NO;

        __block NSManagedObjectID *permanentID = nil;
        __block BOOL saveOK = NO;
        [context performBlockAndWait:^{
            @autoreleasepool {
                LC32ManagedSQLiteHit *hit = [NSEntityDescription
                    insertNewObjectForEntityForName:@"SQLiteHit"
                    inManagedObjectContext:context];
                hit.sessionId = @"hit-alpha";
                hit.parameters = @{@"screen": @"tutorial", @"count": @1};
                hit.createdAt = [NSDate dateWithTimeIntervalSince1970:1700000000.0];
                NSError *saveErr = nil;
                saveOK = [context obtainPermanentIDsForObjects:@[hit] error:&saveErr] &&
                    !saveErr && [context save:&saveErr] && !saveErr;
                permanentID = [hit.objectID retain];
            }
        }];
        check("sqlite-save", saveOK && permanentID != nil);

        __block BOOL firstFetchOK = NO;
        [context performBlockAndWait:^{
            @autoreleasepool {
                NSFetchRequest *req = [NSFetchRequest fetchRequestWithEntityName:@"SQLiteHit"];
                req.includesPendingChanges = NO;
                NSError *fetchErr = nil;
                NSArray *rows = [context executeFetchRequest:req error:&fetchErr];
                LC32ManagedSQLiteHit *row = rows.count == 1 ? rows[0] : nil;
                firstFetchOK = !fetchErr && row != nil &&
                    [row.sessionId isEqual:@"hit-alpha"] &&
                    [row.parameters[@"screen"] isEqual:@"tutorial"];
            }
        }];
        check("sqlite-first-fetch", firstFetchOK);

        // Wait briefly for any deferred guest-pin teardown on a background queue.
        for(int attempt = 0; attempt < 20 && sqliteRecordDeallocCount == 0; ++attempt) {
            [[NSRunLoop currentRunLoop]
                runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
        }
        check("sqlite-first-instance-deallocated", sqliteRecordDeallocCount >= 1);

        __block BOOL secondFetchOK = NO;
        [context performBlockAndWait:^{
            @autoreleasepool {
                NSFetchRequest *req = [NSFetchRequest fetchRequestWithEntityName:@"SQLiteHit"];
                req.includesPendingChanges = NO;
                NSError *fetchErr = nil;
                NSArray *rows = [context executeFetchRequest:req error:&fetchErr];
                LC32ManagedSQLiteHit *row = rows.count == 1 ? rows[0] : nil;
                secondFetchOK = !fetchErr && row != nil &&
                    [row.objectID isEqual:permanentID] &&
                    [row.sessionId isEqual:@"hit-alpha"] &&
                    [row.parameters[@"screen"] isEqual:@"tutorial"] &&
                    [row.parameters[@"count"] isEqual:@1];
            }
        }];
        check("sqlite-same-context-refetch", secondFetchOK);
        [permanentID release];
        [fm removeItemAtPath:storePath error:nil];
        [fm removeItemAtPath:[storePath stringByAppendingString:@"-wal"] error:nil];
        [fm removeItemAtPath:[storePath stringByAppendingString:@"-shm"] error:nil];
    }

    @autoreleasepool {
        /* PartyTrack's pattern: a model made in code, no managed object class. */
        NSEntityDescription *action = [[[NSEntityDescription alloc] init] autorelease];
        NSEntityDescription *other = [[[NSEntityDescription alloc] init] autorelease];
        action.name = @"Action";
        other.name = @"Other";
        NSAttributeDescription *retries = attribute(@"retries", NSInteger32AttributeType);
        retries.defaultValue = @7;
        NSRelationshipDescription *parent = [[[NSRelationshipDescription alloc] init] autorelease];
        parent.name = @"parent";
        parent.destinationEntity = action;
        parent.minCount = 0;
        parent.maxCount = 1;
        parent.optional = YES;
        action.properties = @[
            attribute(@"event_id", NSStringAttributeType),
            attribute(@"payload", NSTransformableAttributeType),
            attribute(@"UID", NSStringAttributeType),
            attribute(@"uID", NSStringAttributeType), retries, parent];
        other.properties = @[attribute(@"title", NSStringAttributeType)];
        NSManagedObjectModel *model = [[[NSManagedObjectModel alloc] init] autorelease];
        model.entities = @[action, other];
        NSPersistentStoreCoordinator *coordinator = [[[NSPersistentStoreCoordinator alloc]
            initWithManagedObjectModel:model] autorelease];
        NSError *error = nil;
        check("plain-store", [coordinator addPersistentStoreWithType:NSInMemoryStoreType
            configuration:nil URL:nil options:nil error:&error] != nil && !error);
        NSManagedObjectContext *context = [[[NSManagedObjectContext alloc]
            initWithConcurrencyType:NSMainQueueConcurrencyType] autorelease];
        context.persistentStoreCoordinator = coordinator;
        NSManagedObject *item = [NSEntityDescription
            insertNewObjectForEntityForName:@"Action" inManagedObjectContext:context];
        NSManagedObject *unrelated = [NSEntityDescription
            insertNewObjectForEntityForName:@"Other" inManagedObjectContext:context];
        check("plain-responds", [item respondsToSelector:@selector(setEvent_id:)] &&
            [item respondsToSelector:@selector(event_id)]);
        check("plain-entity-scoped", ![unrelated respondsToSelector:@selector(setEvent_id:)] &&
            ![item respondsToSelector:@selector(notModeled)]);
        check("plain-nil-getter", [item event_id] == nil);
        check("plain-default", [[item retries] intValue] == 7);
        [item setEvent_id:@"event-one"];
        [item setRetries:[NSNumber numberWithInt:3]];
        [item setPayload:@{@"k": @"v"}];
        [item setUID:@"uid-one"];
        check("plain-string", [[item event_id] isEqual:@"event-one"] &&
            [[item valueForKey:@"event_id"] isEqual:@"event-one"]);
        check("plain-number", [[item retries] intValue] == 3);
        check("plain-transformable", [[[item payload] objectForKey:@"k"] isEqual:@"v"]);
        check("plain-uppercase-key", [[item UID] isEqual:@"uid-one"] &&
            [item valueForKey:@"uID"] == nil);
        check("plain-perform", [[item performSelector:@selector(event_id)]
            isEqual:@"event-one"]);
        NSManagedObject *child = [NSEntityDescription
            insertNewObjectForEntityForName:@"Action" inManagedObjectContext:context];
        [child setParent:item];
        check("plain-relationship", [child parent] == item);
        check("plain-save", [context save:&error] && !error);
        NSManagedObjectID *objectID = [[item objectID] retain];
        [context reset];
        item = [context objectWithID:objectID];
        check("plain-fault", item.isFault && [[item event_id] isEqual:@"event-one"] &&
            [[item retries] intValue] == 3);
        [item setEvent_id:nil];
        check("plain-nil-setter", [item event_id] == nil && item.isUpdated);
        [objectID release];
    }

    @autoreleasepool {
        /* Battleship Craft pattern: to-many NSSet relationships (both @dynamic
         * subclass properties, including readonly, and undeclared entity
         * relationships) with inverse updates. */
        NSEntityDescription *shipEntity = [[[NSEntityDescription alloc] init] autorelease];
        NSEntityDescription *unitEntity = [[[NSEntityDescription alloc] init] autorelease];
        NSEntityDescription *plainEntity = [[[NSEntityDescription alloc] init] autorelease];
        shipEntity.name = @"Ship";
        shipEntity.managedObjectClassName = @"LC32ManagedRecord";
        unitEntity.name = @"Unit";
        plainEntity.name = @"PlainNode";

        NSRelationshipDescription *unitsRel = [[[NSRelationshipDescription alloc] init] autorelease];
        unitsRel.name = @"units";
        unitsRel.destinationEntity = unitEntity;
        unitsRel.minCount = 0;
        unitsRel.maxCount = 0;
        unitsRel.optional = YES;

        NSRelationshipDescription *shipRel = [[[NSRelationshipDescription alloc] init] autorelease];
        shipRel.name = @"ship";
        shipRel.destinationEntity = shipEntity;
        shipRel.minCount = 0;
        shipRel.maxCount = 1;
        shipRel.optional = YES;

        unitsRel.inverseRelationship = shipRel;
        shipRel.inverseRelationship = unitsRel;

        NSRelationshipDescription *tagsRel = [[[NSRelationshipDescription alloc] init] autorelease];
        tagsRel.name = @"tags";
        tagsRel.destinationEntity = unitEntity;
        tagsRel.minCount = 0;
        tagsRel.maxCount = 0;
        tagsRel.optional = YES;

        shipEntity.properties = @[unitsRel, tagsRel];
        unitEntity.properties = @[shipRel];

        NSRelationshipDescription *childrenRel = [[[NSRelationshipDescription alloc] init] autorelease];
        childrenRel.name = @"children";
        childrenRel.destinationEntity = plainEntity;
        childrenRel.minCount = 0;
        childrenRel.maxCount = 0;
        childrenRel.optional = YES;

        NSRelationshipDescription *parentRel = [[[NSRelationshipDescription alloc] init] autorelease];
        parentRel.name = @"parent";
        parentRel.destinationEntity = plainEntity;
        parentRel.minCount = 0;
        parentRel.maxCount = 1;
        parentRel.optional = YES;

        childrenRel.inverseRelationship = parentRel;
        parentRel.inverseRelationship = childrenRel;
        plainEntity.properties = @[childrenRel, parentRel];

        NSManagedObjectModel *model = [[[NSManagedObjectModel alloc] init] autorelease];
        model.entities = @[shipEntity, unitEntity, plainEntity];
        NSPersistentStoreCoordinator *coordinator = [[[NSPersistentStoreCoordinator alloc]
            initWithManagedObjectModel:model] autorelease];
        NSError *error = nil;
        check("tomany-store", [coordinator addPersistentStoreWithType:NSInMemoryStoreType
            configuration:nil URL:nil options:nil error:&error] != nil && !error);
        NSManagedObjectContext *context = [[[NSManagedObjectContext alloc]
            initWithConcurrencyType:NSMainQueueConcurrencyType] autorelease];
        context.persistentStoreCoordinator = coordinator;

        LC32ManagedRecord *ship = [NSEntityDescription
            insertNewObjectForEntityForName:@"Ship" inManagedObjectContext:context];
        NSManagedObject *u1 = [NSEntityDescription
            insertNewObjectForEntityForName:@"Unit" inManagedObjectContext:context];
        NSManagedObject *u2 = [NSEntityDescription
            insertNewObjectForEntityForName:@"Unit" inManagedObjectContext:context];
        NSManagedObject *u3 = [NSEntityDescription
            insertNewObjectForEntityForName:@"Unit" inManagedObjectContext:context];

        [ship addUnitsObject:u1];
        check("tomany-add-object", ship.units.count == 1 &&
            [ship.units containsObject:u1] && [u1 valueForKey:@"ship"] == ship);
        [ship addUnits:[NSSet setWithObjects:u2, u3, nil]];
        check("tomany-add-set", ship.units.count == 3 &&
            [u2 valueForKey:@"ship"] == ship && [u3 valueForKey:@"ship"] == ship);
        [ship removeUnitsObject:u2];
        check("tomany-remove-object", ship.units.count == 2 &&
            ![ship.units containsObject:u2] && [u2 valueForKey:@"ship"] == nil);
        [ship removeUnits:ship.units];
        check("tomany-remove-all-self-set", ship.units.count == 0 &&
            [u1 valueForKey:@"ship"] == nil && [u3 valueForKey:@"ship"] == nil);
        [ship addUnitsObject:nil];
        [ship removeUnitsObject:nil];
        [ship addUnits:nil];
        [ship removeUnits:nil];
        check("tomany-nil-safe", ship.units.count == 0);

        [ship addTagsObject:u1];
        check("tomany-readonly-add-remove", ship.tags.count == 1 &&
            [ship.tags containsObject:u1]);
        [ship removeTagsObject:u1];
        check("tomany-readonly-removed", ship.tags.count == 0);

        NSManagedObject *root = [NSEntityDescription
            insertNewObjectForEntityForName:@"PlainNode" inManagedObjectContext:context];
        NSManagedObject *c1 = [NSEntityDescription
            insertNewObjectForEntityForName:@"PlainNode" inManagedObjectContext:context];
        NSManagedObject *c2 = [NSEntityDescription
            insertNewObjectForEntityForName:@"PlainNode" inManagedObjectContext:context];
        [root addChildrenObject:c1];
        check("plain-tomany-add-object", [[root children] count] == 1 &&
            [c1 parent] == root);
        [root addChildren:[NSSet setWithObject:c2]];
        check("plain-tomany-add-set", [[root children] count] == 2 &&
            [c2 parent] == root);
        [root removeChildrenObject:c1];
        check("plain-tomany-remove-object", [[root children] count] == 1 &&
            [c1 parent] == nil);
        [root removeChildren:[NSSet setWithObject:c2]];
        check("plain-tomany-remove-set", [[root children] count] == 0 &&
            [c2 parent] == nil);
    }
    printf("coredata-dynamic: %u checks, %u failures\n", checks, failures);
    return failures ? 1 : 0;
}
