#import <Foundation/Foundation.h>

#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

/* Ace Combat Xi archives a 2364-byte save blob (full of NULs) with
 * -encodeBytes:length:forKey: and keeps the -decodeBytesForKey:... pointer
 * from initWithCoder: after the unarchiver returns. */

enum { kBlobLength = 2364, kSmallLength = 7 };

static unsigned checks;
static unsigned failures;

static void check(const char *name, BOOL passed) {
    ++checks;
    failures += !passed;
    printf("nscoder-bytes-%s: %s\n", name, passed ? "PASS" : "FAIL");
}

static uint8_t *blobStorage;
static uint8_t *blob;
static const uint8_t small[kSmallLength] = { 0, 1, 0, 2, 0, 3, 0 };

@interface LC32BytesRecord : NSObject <NSCoding> {
@public
    const uint8_t *_blob;
    NSUInteger _blobLength;
    const uint8_t *_small;
    NSUInteger _smallLength;
    const uint8_t *_missing;
    NSUInteger _missingLength;
    const uint8_t *_empty;
    NSUInteger _emptyLength;
    const uint8_t *_unkeyed;
    NSUInteger _unkeyedLength;
}
@end

@implementation LC32BytesRecord
- (void)encodeWithCoder:(NSCoder *)coder {
    [coder encodeBytes:blob length:kBlobLength forKey:@"blob"];
    [coder encodeBytes:small length:kSmallLength forKey:@"small"];
    [coder encodeBytes:small length:0 forKey:@"empty"];
    [coder encodeBytes:blob length:kBlobLength];
}

- (instancetype)initWithCoder:(NSCoder *)coder {
    if((self = [super init])) {
        _blob = [coder decodeBytesForKey:@"blob" returnedLength:&_blobLength];
        _small = [coder decodeBytesForKey:@"small"
                           returnedLength:&_smallLength];
        _missingLength = 99;
        _missing = [coder decodeBytesForKey:@"missing"
                             returnedLength:&_missingLength];
        _empty = [coder decodeBytesForKey:@"empty"
                           returnedLength:&_emptyLength];
        _unkeyed = [coder decodeBytesWithReturnedLength:&_unkeyedLength];
    }
    return self;
}
@end

int main(void) {
    setvbuf(stdout, NULL, _IONBF, 0);
    @autoreleasepool {
        /* Start the blob 100 bytes before a page boundary so the guest
         * buffer crosses pages, and make its first byte a NUL. */
        blobStorage = malloc(3 * 4096);
        uintptr_t page = ((uintptr_t)blobStorage + 4095) & ~(uintptr_t)4095;
        blob = (uint8_t *)(page + 4096 - 100);
        for(unsigned index = 0; index < kBlobLength; ++index)
            blob[index] = (uint8_t)(index % 7 ? index * 31 : 0);

        LC32BytesRecord *record = [[LC32BytesRecord new] autorelease];
        NSData *archive = [NSKeyedArchiver archivedDataWithRootObject:record];
        check("archive", archive.length > kBlobLength);

        LC32BytesRecord *decoded = nil;
        @autoreleasepool {
            decoded = [[NSKeyedUnarchiver
                unarchiveObjectWithData:archive] retain];
            check("decoded-object", decoded != nil);
            /* Read after the unarchive call, as the game does. */
            check("blob-length", decoded && decoded->_blobLength ==
                                     kBlobLength);
            check("blob-bytes", decoded && decoded->_blob &&
                memcmp(decoded->_blob, blob, kBlobLength) == 0);
            check("small-bytes", decoded && decoded->_small &&
                decoded->_smallLength == kSmallLength &&
                memcmp(decoded->_small, small, kSmallLength) == 0);
            check("missing-key", decoded && !decoded->_missing &&
                decoded->_missingLength == 0);
            check("empty-key", decoded && decoded->_empty &&
                decoded->_emptyLength == 0);
            check("unkeyed-bytes", decoded && decoded->_unkeyed &&
                decoded->_unkeyedLength == kBlobLength &&
                memcmp(decoded->_unkeyed, blob, kBlobLength) == 0);
        }
        [decoded release];
        free(blobStorage);
    }
    printf("nscoder-bytes: %u checks, %u failures\n", checks, failures);
    return failures ? 1 : 0;
}
