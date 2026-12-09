#import <CoreData/CoreData.h>
#import <Foundation/Foundation+LC32.h>

/*
 * NSFetchedResultsController describes its sections with the private class
 * _NSDefaultSectionInfo; only the NSFetchedResultsSectionInfo protocol is
 * public. The generator works from public classes, so without a guest class
 * of that name the bridge walks up to NSObject and the first protocol
 * message (-numberOfObjects) is an unrecognized selector.
 */
@interface _NSDefaultSectionInfo : NSObject <NSFetchedResultsSectionInfo>
@end

@implementation _NSDefaultSectionInfo

- (NSString *)name {
    static uint64_t hostSelector __attribute__((aligned(8)));
    return LC32ReturnBorrowedGuestObject(LC32InvokeHostObjectSelector(
        self.host_self, LC32CachedHostSelector(&hostSelector, _cmd, NO),
        (uint64_t)0));
}

- (NSString *)indexTitle {
    static uint64_t hostSelector __attribute__((aligned(8)));
    return LC32ReturnBorrowedGuestObject(LC32InvokeHostObjectSelector(
        self.host_self, LC32CachedHostSelector(&hostSelector, _cmd, NO),
        (uint64_t)0));
}

- (NSUInteger)numberOfObjects {
    static uint64_t hostSelector __attribute__((aligned(8)));
    return (NSUInteger)LC32InvokeHostSelector(
        self.host_self, LC32CachedHostSelector(&hostSelector, _cmd, NO),
        (uint64_t)0);
}

- (NSArray *)objects {
    static uint64_t hostSelector __attribute__((aligned(8)));
    return LC32ReturnBorrowedGuestObject(LC32InvokeHostObjectSelector(
        self.host_self, LC32CachedHostSelector(&hostSelector, _cmd, NO),
        (uint64_t)0));
}

@end
