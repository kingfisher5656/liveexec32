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

@interface LC32InitProperty : NSManagedObject
@property(nonatomic, retain) NSString *name;
@property(nonatomic, retain) NSString *string;
@property(nonatomic, retain) NSNumber *number;
+ (NSEntityDescription *)entityDescription;
@end

@implementation LC32InitProperty
@dynamic name, string, number;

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

    printf("coredata-init-entity: %u checks, %u failures\n", checks, failures);
    return failures ? 1 : 0;
}
