#import <CoreData/CoreData.h>
#import <Foundation/Foundation.h>
#include <stdio.h>

/* NSFetchedResultsController hands out sections as a private native class.
 * They must reach the guest as objects that answer the public
 * NSFetchedResultsSectionInfo protocol (PartyTrack in Houkai Gakuen 2 asks
 * the first section for -numberOfObjects at launch). */

static unsigned checks, failures;
static void check(const char *name, BOOL result) {
    printf("coredata-section-%s: %s\n", name, result ? "PASS" : "FAIL");
    fflush(stdout);
    ++checks;
    failures += !result;
}

@interface LC32SectionDelegate : NSObject <NSFetchedResultsControllerDelegate> {
@public
    unsigned sectionInserts, objectInserts, finished;
    NSUInteger insertedIndex;
    BOOL sectionAnswers;
}
@end
@implementation LC32SectionDelegate
- (void)controller:(NSFetchedResultsController *)controller
        didChangeSection:(id<NSFetchedResultsSectionInfo>)section
        atIndex:(NSUInteger)index forChangeType:(NSFetchedResultsChangeType)type {
    if(type != NSFetchedResultsChangeInsert) return;
    ++sectionInserts;
    insertedIndex = index;
    sectionAnswers = [section.name isEqual:@"c"] && section.numberOfObjects == 1;
}
- (void)controller:(NSFetchedResultsController *)controller
        didChangeObject:(id)object atIndexPath:(NSIndexPath *)path
        forChangeType:(NSFetchedResultsChangeType)type
        newIndexPath:(NSIndexPath *)newPath {
    if(type == NSFetchedResultsChangeInsert) ++objectInserts;
}
- (void)controllerDidChangeContent:(NSFetchedResultsController *)controller {
    ++finished;
}
@end

static NSManagedObject *insert(NSManagedObjectContext *context,
        NSString *group, NSString *title) {
    NSManagedObject *item = [NSEntityDescription
        insertNewObjectForEntityForName:@"Item" inManagedObjectContext:context];
    [item setValue:group forKey:@"group"];
    [item setValue:title forKey:@"title"];
    return item;
}

int main(void) {
    @autoreleasepool {
        NSMutableArray *attributes = [NSMutableArray array];
        for(NSString *name in @[@"group", @"title"]) {
            NSAttributeDescription *attribute =
                [[[NSAttributeDescription alloc] init] autorelease];
            attribute.name = name;
            attribute.attributeType = NSStringAttributeType;
            attribute.optional = YES;
            [attributes addObject:attribute];
        }
        NSEntityDescription *entity = [[[NSEntityDescription alloc] init] autorelease];
        entity.name = @"Item";
        entity.properties = attributes;
        NSManagedObjectModel *model = [[[NSManagedObjectModel alloc] init] autorelease];
        model.entities = @[entity];
        NSPersistentStoreCoordinator *coordinator = [[[NSPersistentStoreCoordinator alloc]
            initWithManagedObjectModel:model] autorelease];
        NSError *error = nil;
        check("store", [coordinator addPersistentStoreWithType:NSInMemoryStoreType
            configuration:nil URL:nil options:nil error:&error] != nil && !error);
        NSManagedObjectContext *context = [[[NSManagedObjectContext alloc]
            initWithConcurrencyType:NSMainQueueConcurrencyType] autorelease];
        context.persistentStoreCoordinator = coordinator;

        NSFetchRequest *request = [NSFetchRequest fetchRequestWithEntityName:@"Item"];
        request.sortDescriptors = @[
            [NSSortDescriptor sortDescriptorWithKey:@"group" ascending:YES],
            [NSSortDescriptor sortDescriptorWithKey:@"title" ascending:YES]];

        /* No section key path and no rows: one empty section, PartyTrack's case. */
        NSFetchedResultsController *plain = [[[NSFetchedResultsController alloc]
            initWithFetchRequest:request managedObjectContext:context
            sectionNameKeyPath:nil cacheName:nil] autorelease];
        check("plain-fetch", [plain performFetch:&error] && !error);
        check("plain-one-section", plain.sections.count == 1);
        id<NSFetchedResultsSectionInfo> only = plain.sections.count
            ? [plain.sections objectAtIndex:0] : nil;
        check("plain-responds", [(NSObject *)only respondsToSelector:@selector(numberOfObjects)]);
        check("plain-conforms",
            [(NSObject *)only conformsToProtocol:@protocol(NSFetchedResultsSectionInfo)]);
        check("plain-empty", only && only.numberOfObjects == 0);
        check("plain-empty-objects", only && only.objects.count == 0);

        insert(context, @"a", @"a1");
        NSManagedObject *a2 = insert(context, @"a", @"a2");
        insert(context, @"b", @"b1");
        check("save", [context save:&error] && !error);

        NSFetchedResultsController *grouped = [[[NSFetchedResultsController alloc]
            initWithFetchRequest:request managedObjectContext:context
            sectionNameKeyPath:@"group" cacheName:nil] autorelease];
        LC32SectionDelegate *delegate = [[[LC32SectionDelegate alloc] init] autorelease];
        grouped.delegate = delegate;
        check("grouped-fetch", [grouped performFetch:&error] && !error);
        NSArray *sections = grouped.sections;
        check("grouped-count", sections.count == 2);
        id<NSFetchedResultsSectionInfo> first = sections.count == 2 ? sections[0] : nil;
        id<NSFetchedResultsSectionInfo> second = sections.count == 2 ? sections[1] : nil;
        check("names", [first.name isEqual:@"a"] && [second.name isEqual:@"b"]);
        check("index-title", [first.indexTitle isEqual:@"A"]);
        check("counts", first.numberOfObjects == 2 && second.numberOfObjects == 1);
        check("objects", first.objects.count == 2 &&
            [first.objects objectAtIndex:1] == a2);

        insert(context, @"c", @"c1");
        [context processPendingChanges];
        check("delegate-section", delegate->sectionInserts == 1 &&
            delegate->insertedIndex == 2);
        check("delegate-section-answers", delegate->sectionAnswers);
        check("delegate-object", delegate->objectInserts == 1 && delegate->finished == 1);
        grouped.delegate = nil;
    }
    printf("coredata-section: %u checks, %u failures\n", checks, failures);
    return failures ? 1 : 0;
}
