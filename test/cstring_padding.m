#import <Foundation/Foundation.h>

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

/* Ace Combat Xi copies 40 bytes from -[UIDevice uniqueIdentifier].UTF8String
 * (a 36-character UUID here) into its save checksum. The bytes past the NUL
 * must not be stale heap data, or each launch computes a different hash. */

static unsigned checks;
static unsigned failures;

static void check(const char *name, BOOL passed) {
    ++checks;
    failures += !passed;
    printf("cstring-padding-%s: %s\n", name, passed ? "PASS" : "FAIL");
}

static void dirtyHeap(void) {
    for(unsigned round = 0; round < 64; ++round) {
        void *blocks[16];
        for(unsigned index = 0; index < 16; ++index) {
            const size_t size = 37 + index % 12;
            blocks[index] = malloc(size);
            if(blocks[index]) memset(blocks[index], 0xa5, size);
        }
        for(unsigned index = 0; index < 16; ++index) free(blocks[index]);
    }
}

/* 36 characters + NUL is padded through offset 47 (16-byte boundary). */
static BOOL zeroTail(const char *string, size_t length, size_t tail) {
    if(!string || strlen(string) != length) return NO;
    for(size_t index = length; index < length + tail; ++index)
        if(string[index]) return NO;
    return YES;
}

int main(void) {
    setvbuf(stdout, NULL, _IONBF, 0);
    @autoreleasepool {
        dirtyHeap();
        NSString *uuid = [[NSUUID UUID] UUIDString];
        check("utf8-uuid", zeroTail(uuid.UTF8String, 36, 12));

        dirtyHeap();
        NSString *other = [[NSUUID UUID] UUIDString];
        check("cstring-encoding", zeroTail(
            [other cStringUsingEncoding:NSASCIIStringEncoding], 36, 12));

        dirtyHeap();
        NSString *lossy = [[NSUUID UUID] UUIDString];
        check("lossy-cstring", zeroTail([lossy lossyCString], 36, 12));

        /* A live CFStringGetCharactersPtr result survives UTF8String. */
        NSString *shared = [[[NSUUID UUID] UUIDString] copy];
        const UniChar *characters =
            CFStringGetCharactersPtr((CFStringRef)shared);
        UniChar expected[36];
        if(characters) memcpy(expected, characters, sizeof(expected));
        (void)shared.UTF8String;
        check("characters-ptr-intact", !characters ||
            memcmp(characters, expected, sizeof(expected)) == 0);
        [shared release];

        /* A longer string first, then a shorter one on the same proxy. */
        NSMutableString *mutable = [NSMutableString
            stringWithString:@"0123456789012345678901234567890123456789XYZ"];
        (void)mutable.UTF8String;
        [mutable setString:@"short"];
        check("reused-buffer", zeroTail(mutable.UTF8String, 5, 11));
    }
    printf("cstring-padding: %u checks, %u failures\n", checks, failures);
    return failures ? 1 : 0;
}
