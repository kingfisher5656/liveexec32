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

        /* H.A.W.X fetches -[NSString UTF8String], releases the enclosing
         * NSAutoreleasePool, and immediately passes the pointer to fopen()
         * (twice in CProfileManager::SaveProfilesInfo). Keep small C-string
         * buffers intact across the immediate pool drain and heap churn. */
        const char *expectedPath =
            "/var/mobile/Containers/Data/Application/12345678-1234-1234-1234-1234567890AB/"
            "Documents/Data/Application/ABCDEF01-2345-6789-ABCD-EF0123456789/Documents/Profiles";
        const size_t expectedLen = strlen(expectedPath);
        const size_t churnSize = (expectedLen + 1 + 4 + 15) & ~(size_t)15;
        void *anchor = malloc(churnSize);
        NSAutoreleasePool *innerPool = [[NSAutoreleasePool alloc] init];
        NSString *dir = [NSString stringWithUTF8String:
            "/var/mobile/Containers/Data/Application/12345678-1234-1234-1234-1234567890AB/"
            "Documents/Data/Application/ABCDEF01-2345-6789-ABCD-EF0123456789/Documents"];
        NSString *file = [NSString stringWithUTF8String:"Profiles"];
        NSString *fullPath = [dir stringByAppendingPathComponent:file];
        const char *cpath = [fullPath UTF8String];
        void *afterBlock = malloc(churnSize);
        [innerPool release];
        void *churn = malloc(churnSize);
        if(churn) memset(churn, 0x5a, churnSize);
        check("post-pool-release-intact",
              cpath && strlen(cpath) == expectedLen &&
              strcmp(cpath, expectedPath) == 0);
        free(churn);
        free(afterBlock);
        free(anchor);
    }
    printf("cstring-padding: %u checks, %u failures\n", checks, failures);
    return failures ? 1 : 0;
}
