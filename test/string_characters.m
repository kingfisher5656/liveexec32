#import <Foundation/Foundation.h>

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static unsigned failures;
static unsigned checks;

static void Check(const char *name, BOOL passed) {
    ++checks;
    failures += !passed;
    printf("%s: %s\n", name, passed ? "PASS" : "FAIL");
}

static BOOL HasCharacters(NSString *string, const unichar *characters,
                          NSUInteger length) {
    if(!string || string.length != length) return NO;
    for(NSUInteger i = 0; i < length; ++i) {
        if([string characterAtIndex:i] != characters[i]) return NO;
    }
    return YES;
}

int main(int argc, const char **argv) {
    @autoreleasepool {
        const unichar name[] = {'k', 'c', 'i', 'n', 'i'};
        NSString *string = [[NSString alloc] initWithCharacters:name length:5];
        Check("characters-extension-name", [string isEqualToString:@"kcini"]);
        [string release];
        // Safely reproduce the old scalar-pointer adapter without exercising
        // its no-copy variant, which could hand native free() guest storage.
        if(argc > 1 && !strcmp(argv[1], "--probe")) return failures != 0;

        // Counted UTF-16: no terminator, embedded NUL, supplementary character,
        // and unmatched surrogates. Do not decode through a byte encoding.
        const unichar units[] = {'A', 0, 0x03b1, 0xd83d, 0xde00, 0xd800,
                                 'B', 0xdc00, 0xfeff};
        const NSUInteger count = sizeof(units) / sizeof(*units);
        for(unsigned mutable = 0; mutable != 2; ++mutable) {
            Class cls = mutable ? NSMutableString.class : NSString.class;
            string = [[cls alloc] initWithCharacters:units length:count];
            Check(mutable ? "characters-mutable-init" : "characters-init",
                HasCharacters(string, units, count));
            if(mutable) {
                [(NSMutableString *)string appendString:@"!"];
                Check("characters-mutable-append", string.length == count + 1 &&
                    [string characterAtIndex:count] == '!');
            }
            [string release];

            string = [cls stringWithCharacters:units length:count];
            Check(mutable ? "characters-mutable-factory" : "characters-factory",
                HasCharacters(string, units, count));
            if(mutable) {
                [(NSMutableString *)string appendString:@"!"];
                Check("characters-mutable-factory-append",
                    string.length == count + 1);
            }
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wnonnull"
            string = [[cls alloc] initWithCharacters:NULL length:0];
#pragma clang diagnostic pop
            Check("characters-empty-null", string && string.length == 0);
            [string release];
            string = [cls stringWithCharacters:units length:0];
            Check("characters-empty-buffer", string && string.length == 0);

            for(unsigned transfer = 0; transfer != 2; ++transfer) {
                unichar *owned = malloc(sizeof(units));
                if(!owned) return 2;
                memcpy(owned, units, sizeof(units));
                string = [[cls alloc] initWithCharactersNoCopy:owned
                    length:count freeWhenDone:transfer];
                Check(transfer ? "characters-no-copy-owned" :
                                 "characters-no-copy-borrowed",
                    HasCharacters(string, units, count));
                [string release];
                if(!transfer) {
                    Check("characters-borrowed-buffer-retained",
                        !memcmp(owned, units, sizeof(units)));
                    free(owned);
                }
            }
        }

        const NSUInteger largeCount = 10000;
        unichar *large = malloc(largeCount * sizeof(*large));
        if(!large) return 2;
        for(NSUInteger i = 0; i < largeCount; ++i) large[i] = 'A' + i % 26;
        string = [[NSString alloc] initWithCharacters:large length:largeCount];
        Check("characters-multipage", HasCharacters(string, large, largeCount));
        large[0] = '!';
        free(large);
        Check("characters-input-copied", string.length == largeCount &&
            [string characterAtIndex:0] == 'A' &&
            [string characterAtIndex:largeCount - 1] == 'A' + (largeCount - 1) % 26);
        [string release];

        UniChar extA[] = {'H', 'e', 'l', 'l', 'o'};
        UniChar extB[] = {'B', 'y', 'e'};
        CFMutableStringRef ext = CFStringCreateMutableWithExternalCharactersNoCopy(
            NULL, NULL, 0, 0, kCFAllocatorNull);
        Check("cfstring-external-empty",
            ext && CFStringGetLength(ext) == 0);
        if(ext) {
            CFStringSetExternalCharactersNoCopy(ext, extA, 5, 5);
            Check("cfstring-external-set-first",
                HasCharacters((NSString *)ext, extA, 5));
            CFStringSetExternalCharactersNoCopy(ext, extB, 3, 3);
            Check("cfstring-external-set-second",
                HasCharacters((NSString *)ext, extB, 3));
            CFRelease(ext);
        }
        CFMutableStringRef extInit = CFStringCreateMutableWithExternalCharactersNoCopy(
            NULL, extA, 5, 5, kCFAllocatorNull);
        Check("cfstring-external-init",
            extInit && HasCharacters((NSString *)extInit, extA, 5));
        if(extInit) CFRelease(extInit);

        /* Negative 32-bit signed indices (e.g. i - 1 at i == 0 -> 0xFFFFFFFF)
         * bypassed 32-bit CoreFoundation's signed `idx >= length` check. */
        NSString *heapStr = [NSString stringWithFormat:@"%s",
            "I can surely find a great adventure out on the continent..."];
        NSString *shortStr = [NSString stringWithFormat:@"%s", "Okay~"];
        NSString *constStr = @"SEED";
        NSString *emptyStr = @"";
        Check("characterAtIndex-negative-heap",
            [heapStr characterAtIndex:(NSUInteger)-1] == 0 &&
            [heapStr characterAtIndex:0x80000000U] == 0 &&
            [heapStr characterAtIndex:0] == 'I' &&
            [heapStr characterAtIndex:heapStr.length - 1] == '.');
        Check("characterAtIndex-negative-short",
            [shortStr characterAtIndex:(NSUInteger)-1] == 0 &&
            [shortStr characterAtIndex:0] == 'O' &&
            [shortStr characterAtIndex:4] == '~');
        Check("characterAtIndex-negative-const",
            [constStr characterAtIndex:(NSUInteger)-1] == 0 &&
            [constStr characterAtIndex:0] == 'S' &&
            [constStr characterAtIndex:3] == 'D');
        Check("characterAtIndex-negative-empty",
            [emptyStr characterAtIndex:(NSUInteger)-1] == 0);

        printf("characters: %u checks, %u failures\n", checks, failures);
        return failures != 0;
    }
}
