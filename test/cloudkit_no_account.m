#import <CloudKit/CloudKit.h>
#import <Foundation/Foundation.h>

#include <stdio.h>

/* The host app has no iCloud entitlement, so native CloudKit would kill the
 * process in +defaultContainer. Guests must see a device without an iCloud
 * account instead. Nothing here touches the network. */
static unsigned failures;
static unsigned checks;

static void check(BOOL condition, const char *description) {
    checks++;
    if(!condition) failures++;
    printf("%s %s\n", condition ? "PASS" : "FAIL", description);
}

static dispatch_semaphore_t done;
static BOOL finished(void) {
    return dispatch_semaphore_wait(done,
        dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)) == 0;
}
static BOOL notAuthenticated(NSError *error) {
    return [error.domain isEqualToString:CKErrorDomain] &&
        error.code == CKErrorNotAuthenticated;
}

int main(void) {
    @autoreleasepool {
        done = dispatch_semaphore_create(0);
        CKContainer *container = [CKContainer defaultContainer];
        check([container isKindOfClass:CKContainer.class], "default container");
        check(container == [CKContainer defaultContainer],
            "default container is stable");
        check(container.description.length > 0, "container description");

        __block NSInteger status = -1;
        __block BOOL matched = NO;
        [container accountStatusWithCompletionHandler:
                ^(CKAccountStatus value, NSError *error) {
            status = value;
            matched = error == nil;
            dispatch_semaphore_signal(done);
        }];
        check(finished() && matched && status == CKAccountStatusNoAccount,
            "account status: no account, no error");

        status = -1;
        matched = NO;
        [container statusForApplicationPermission:
                CKApplicationPermissionUserDiscoverability
            completionHandler:^(CKApplicationPermissionStatus value,
                    NSError *error) {
            status = value;
            matched = notAuthenticated(error);
            dispatch_semaphore_signal(done);
        }];
        check(finished() && matched &&
            status == CKApplicationPermissionStatusCouldNotComplete,
            "permission status could not complete");

        CKDatabase *database = container.privateCloudDatabase;
        check([database isKindOfClass:CKDatabase.class], "private database");
        check(database == container.privateCloudDatabase,
            "private database is stable");
        check(database != container.publicCloudDatabase,
            "public database is separate");

        CKContainer *a = [CKContainer containerWithIdentifier:@"iCloud.a"];
        CKContainer *b = [CKContainer containerWithIdentifier:@"iCloud.b"];
        check([a.containerIdentifier isEqualToString:@"iCloud.a"] &&
            [b.containerIdentifier isEqualToString:@"iCloud.b"],
            "container identifiers");
        check(a.privateCloudDatabase != b.privateCloudDatabase,
            "containers have their own databases");

        CKRecordID *recordID =
            [[CKRecordID alloc] initWithRecordName:@"record"];
        matched = NO;
        [database fetchRecordWithID:recordID
                completionHandler:^(CKRecord *record, NSError *error) {
            matched = !record && notAuthenticated(error);
            dispatch_semaphore_signal(done);
        }];
        check(finished() && matched, "fetch fails: not authenticated");

        CKQuery *query = [[CKQuery alloc] initWithRecordType:@"CloudSave"
            predicate:[NSPredicate predicateWithValue:YES]];
        matched = NO;
        [database performQuery:query inZoneWithID:nil
                completionHandler:^(NSArray *results, NSError *error) {
            matched = !results && notAuthenticated(error);
            dispatch_semaphore_signal(done);
        }];
        check(finished() && matched, "query fails: not authenticated");
    }
    printf("%s %u/%u checks\n", failures ? "FAIL" : "PASS",
        checks - failures, checks);
    return failures != 0;
}
