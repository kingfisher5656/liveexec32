#import <Foundation/Foundation.h>
#import <LC32/LC32.h>
#import <objc/runtime.h>

#include <stdint.h>
#include <stdlib.h>
#include <string.h>

/*
 * The selector generator leaves the raw-byte NSCoder methods out (decode) or
 * treats the buffer as a NUL-terminated C string (keyed encode). Both are
 * binary buffers with an explicit length:
 *
 *  - decodeBytes* return a native pointer that the guest cannot read. Copy
 *    the bytes into guest-only storage that lives as long as the coder (as
 *    Foundation documents) and, as an extension, the current pool. Ace
 *    Combat Xi keeps the pointer from -[Ace_Data initWithCoder:] and reads it
 *    after the unarchiver call returns.
 *  - encodeBytes* must hand native Foundation all `length` bytes even when
 *    they contain NULs (Ace Combat Xi's 2364-byte save blob).
 */
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wobjc-protocol-method-implementation"
#pragma clang diagnostic ignored "-Wobjc-method-access"

/* One guest-only owner per coder holds every decoded buffer, so earlier
 * pointers stay valid and teardown releases them iteratively. */
@interface LC32CoderDecodedBytesList : LC32GuestBuffer {
@public
    uint32_t _count;
}
@end

@implementation LC32CoderDecodedBytesList
- (void)dealloc {
    LC32GuestBuffer **items = (LC32GuestBuffer **)_bytes;
    for(uint32_t index = 0; index < _count; ++index) [items[index] release];
    [super dealloc];
}
@end

static const void *kLC32CoderDecodedBytes = &kLC32CoderDecodedBytes;

static BOOL LC32CoderKeepDecodedBytes(NSCoder *coder,
        LC32GuestBuffer *storage) {
    @synchronized(coder) {
        LC32CoderDecodedBytesList *list =
            objc_getAssociatedObject(coder, kLC32CoderDecodedBytes);
        if(!list) {
            list = [LC32CoderDecodedBytesList new];
            objc_setAssociatedObject(coder, kLC32CoderDecodedBytes, list,
                                     OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            [list release];
        }
        const uint32_t required = (list->_count + 1) * sizeof(id);
        if(list->_capacity < required) {
            const uint32_t grown = required < 64 ? 64 : required * 2;
            void *items = realloc(list->_bytes, grown);
            if(!items) return NO;
            list->_bytes = items;
            list->_capacity = grown;
        }
        ((LC32GuestBuffer **)list->_bytes)[list->_count++] = [storage retain];
    }
    return YES;
}

static const void *LC32CoderAdoptDecodedBytes(NSCoder *coder,
        uint64_t hostBytes, uint64_t hostLength, NSUInteger *returnedLength) {
    if(returnedLength) *returnedLength = 0;
    if(!hostBytes || hostLength >= UINT32_MAX) return NULL;
    const uint32_t length = (uint32_t)hostLength;

    LC32GuestBuffer *storage = [LC32GuestBuffer new];
    storage->_bytes = malloc(length + 1);
    if(!storage->_bytes) {
        [storage release];
        return NULL;
    }
    storage->_capacity = length + 1;
    ((uint8_t *)storage->_bytes)[length] = 0;

    if(length) {
        /* Wrap the native buffer without copying so the existing NSData
         * range bridge can copy it into guest memory. */
        static uint64_t wrapSelector __attribute__((aligned(8)));
        const uint64_t selector = LC32CachedHostSelector(&wrapSelector,
            @selector(dataWithBytesNoCopy:length:freeWhenDone:), NO);
        const uint64_t hostData = LC32InvokeHostSelector([NSData host_self],
            selector, hostBytes, hostLength, (uint64_t)NO, (uint64_t)0);
        if(!hostData || LC32CopyHostDataBytes(hostData, storage->_bytes,
                length, 0) != length) {
            [storage release];
            return NULL;
        }
    }

    if(!LC32CoderKeepDecodedBytes(coder, storage)) {
        [storage release];
        return NULL;
    }
    /* Apple ties the bytes to the unarchiver. Also keep them through the
     * current pool in case the guest coder proxy goes away first. */
    [storage autorelease];
    if(returnedLength) *returnedLength = length;
    return storage->_bytes;
}

/* DynarmicHostString's ownership bit (bit 63) on cross-page copies. The
 * bridge strips it only for '*' arguments, and encodeBytes:length: takes
 * r^v, so hand Foundation the plain address and keep the token to free. */
#define LC32_CODER_HOST_COPY_BIT (1ull << 63)

static void LC32CoderEncodeBytes(NSCoder *coder, const void *bytes,
        NSUInteger length, BOOL keyed, NSString *key) {
    /* A non-null empty buffer encodes as empty data, NULL as $null. Map one
     * readable byte so length 0 never falls into the strlen mode. */
    static const char emptyByte = 0;
    const uint64_t token = !bytes ? 0 : length
        ? LC32GuestToHostCString((const char *)bytes, length)
        : LC32GuestToHostCString(&emptyByte, 1);
    const uint64_t hostBytes = token & ~LC32_CODER_HOST_COPY_BIT;
    const uint64_t hostLength = bytes ? (uint64_t)length : 0;
    @try {
        if(keyed) {
            static uint64_t keyedSelector __attribute__((aligned(8)));
            const uint64_t selector = LC32CachedHostSelector(&keyedSelector,
                @selector(encodeBytes:length:forKey:), NO);
            (void)LC32InvokeHostSelector(coder.host_self, selector,
                hostBytes, hostLength, [key host_self], (uint64_t)0);
        } else {
            static uint64_t plainSelector __attribute__((aligned(8)));
            const uint64_t selector = LC32CachedHostSelector(&plainSelector,
                @selector(encodeBytes:length:), NO);
            (void)LC32InvokeHostSelector(coder.host_self, selector,
                hostBytes, hostLength, (uint64_t)0);
        }
    } @finally {
        LC32GuestToHostCStringFree(token);
    }
}

static const uint8_t *LC32CoderDecodeBytesForKey(NSCoder *coder,
        NSString *key, NSUInteger *returnedLength) {
    static uint64_t keyedSelector __attribute__((aligned(8)));
    const uint64_t selector = LC32CachedHostSelector(&keyedSelector,
        @selector(decodeBytesForKey:returnedLength:), NO);
    uint64_t hostLength = 0;
    const uint64_t hostBytes = LC32InvokeHostSelector(coder.host_self,
        selector, [key host_self], LC32HostIndirectArgument(&hostLength),
        (uint64_t)0);
    return LC32CoderAdoptDecodedBytes(coder, hostBytes, hostLength,
                                      returnedLength);
}

static void *LC32CoderDecodeBytes(NSCoder *coder,
        NSUInteger *returnedLength) {
    static uint64_t plainSelector __attribute__((aligned(8)));
    const uint64_t selector = LC32CachedHostSelector(&plainSelector,
        @selector(decodeBytesWithReturnedLength:), NO);
    uint64_t hostLength = 0;
    const uint64_t hostBytes = LC32InvokeHostSelector(coder.host_self,
        selector, LC32HostIndirectArgument(&hostLength), (uint64_t)0);
    return (void *)LC32CoderAdoptDecodedBytes(coder, hostBytes, hostLength,
                                              returnedLength);
}

#define LC32_CODER_BYTES_METHODS \
- (void)encodeBytes:(const void *)bytes length:(NSUInteger)length { \
    LC32CoderEncodeBytes(self, bytes, length, NO, nil); \
} \
- (void)encodeBytes:(const uint8_t *)bytes length:(NSUInteger)length \
             forKey:(NSString *)key { \
    LC32CoderEncodeBytes(self, bytes, length, YES, key); \
} \
- (void *)decodeBytesWithReturnedLength:(NSUInteger *)length { \
    return LC32CoderDecodeBytes(self, length); \
} \
- (const uint8_t *)decodeBytesForKey:(NSString *)key \
                      returnedLength:(NSUInteger *)length { \
    return LC32CoderDecodeBytesForKey(self, key, length); \
}

/* NSKeyedArchiver/NSKeyedUnarchiver carry their own generated entries, which
 * a category on NSCoder alone would not replace. */
@implementation NSCoder (LC32Bytes)
LC32_CODER_BYTES_METHODS
@end

@implementation NSKeyedArchiver (LC32Bytes)
LC32_CODER_BYTES_METHODS
@end

@implementation NSKeyedUnarchiver (LC32Bytes)
LC32_CODER_BYTES_METHODS
@end

#pragma clang diagnostic pop
