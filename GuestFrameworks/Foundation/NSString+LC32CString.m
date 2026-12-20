#import <Foundation/Foundation+LC32.h>
#import <CoreFoundation/CoreFoundation.h>
#import <LC32/LC32.h>
#import <objc/runtime.h>

#include <pthread.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

/*
 * Returns guest storage for a `required`-byte C string (NUL included) whose
 * bytes past the NUL are zero through a 16-byte boundary, at least 4 bytes.
 * Native Foundation usually leaves zeros there, and pre-iOS 7 code assumed
 * a 40-character UDID: Ace Combat Xi memcpys 40 bytes from
 * -[UIDevice uniqueIdentifier].UTF8String (36 characters here) into its
 * save checksum, so stale heap bytes made every save fail on reload.
 *
 * C strings get their own associated storage: the generic guest buffer also
 * backs CFStringGetCharactersPtr, whose UniChar pointer must survive a later
 * UTF8String on the same string.
 *
 * Legacy iOS 2/3 games (notably Gameloft's H.A.W.X across all seven profile
 * and settings save/load paths) fetch -[NSString UTF8String], immediately
 * release the enclosing NSAutoreleasePool, and then pass the pointer to
 * fopen(). On original iOS, CFString / _NSInlineData bytes sit past the
 * ObjC header and pool drain did not allocate, so the path survived. Here
 * the bytes start at offset 0 of a standalone malloc block, so free() inside
 * [pool release] immediately overwrote bytes 0..9 with tiny_free_list
 * metadata or recycled the block before fopen(). Quarantining recently freed
 * small C-string buffers in a bounded FIFO ring keeps those bytes intact
 * across an immediate pool drain and fopen() sequence without leaking.
 */
static const void *kLC32CStringBuffer = &kLC32CStringBuffer;

enum {
    kLC32CStringQuarantineSlots = 64,
    kLC32CStringQuarantineMaxBytes = 4096,
};

static pthread_mutex_t gLC32CStringQuarantineLock = PTHREAD_MUTEX_INITIALIZER;
static void *gLC32CStringQuarantine[kLC32CStringQuarantineSlots];
static uint32_t gLC32CStringQuarantineHead = 0;

static void LC32QuarantineOrFreeCStringBytes(void *bytes, uint32_t capacity) {
    if(!bytes) return;
    if(capacity > kLC32CStringQuarantineMaxBytes) {
        free(bytes);
        return;
    }
    pthread_mutex_lock(&gLC32CStringQuarantineLock);
    void *evicted = gLC32CStringQuarantine[gLC32CStringQuarantineHead];
    gLC32CStringQuarantine[gLC32CStringQuarantineHead] = bytes;
    gLC32CStringQuarantineHead =
        (gLC32CStringQuarantineHead + 1u) % kLC32CStringQuarantineSlots;
    pthread_mutex_unlock(&gLC32CStringQuarantineLock);
    free(evicted);
}

@interface LC32CStringGuestBuffer : LC32GuestBuffer
@end

@implementation LC32CStringGuestBuffer
- (void)dealloc {
    void *bytes = _bytes;
    uint32_t capacity = _capacity;
    _bytes = NULL;
    _capacity = 0;
    LC32QuarantineOrFreeCStringBytes(bytes, capacity);
    [super dealloc];
}
@end

static char *LC32ZeroPaddedCStringBuffer(id string, uint32_t required) {
    if(!string || !required || required > UINT32_MAX - 32) return NULL;
    const uint32_t capacity = (required + 4 + 15) & ~(uint32_t)15;
    @synchronized(string) {
        LC32GuestBuffer *buffer =
            objc_getAssociatedObject(string, kLC32CStringBuffer);
        if(!buffer) {
            buffer = [LC32CStringGuestBuffer new];
            objc_setAssociatedObject(string, kLC32CStringBuffer, buffer,
                                     OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            [buffer release];
        }
        if(buffer->_capacity < capacity) {
            void *grown = realloc(buffer->_bytes, capacity);
            if(!grown) return NULL;
            buffer->_bytes = grown;
            buffer->_capacity = capacity;
        }
        char *bytes = buffer->_bytes;
        memset(bytes + required, 0, capacity - required);
        return bytes;
    }
}

@implementation NSString (LC32CString)

- (BOOL)getCString:(char *)buffer
          maxLength:(NSUInteger)maximumLength
           encoding:(NSStringEncoding)encoding {
    /*
     * The generated selector bridge cannot pass an ARM32 output pointer to
     * native Foundation.  CoreFoundation already stages the destination in
     * guest memory, including the terminating NUL required by this method.
     */
    if(!buffer || maximumLength == 0 || maximumLength > INT32_MAX)
        return NO;
    const CFStringEncoding cfEncoding =
        CFStringConvertNSStringEncodingToEncoding(encoding);
    if(cfEncoding == kCFStringEncodingInvalidId) return NO;
    return CFStringGetCString((CFStringRef)self, buffer,
                              (CFIndex)maximumLength, cfEncoding);
}

- (const char *)UTF8String {
    uint32_t required = LC32CopyHostStringUTF8(self.host_self, NULL, 0);
    if(!required) return NULL;
    char *bytes = LC32ZeroPaddedCStringBuffer(self, required);
    if(!bytes) return NULL;
    return LC32CopyHostStringUTF8(self.host_self, bytes, required) == required
        ? bytes : NULL;
}

- (const char *)cStringUsingEncoding:(NSStringEncoding)encoding {
    uint32_t required = LC32CopyHostStringBytes(
        self.host_self, (uint32_t)encoding, NULL, 0);
    if(!required) return NULL;
    char *bytes = LC32ZeroPaddedCStringBuffer(self, required);
    if(!bytes) return NULL;
    return LC32CopyHostStringBytes(
        self.host_self, (uint32_t)encoding, bytes, required) == required
        ? bytes : NULL;
}

- (const char *)cString {
    /* This deprecated API uses the process's default C-string encoding,
     * not necessarily UTF-8. Reuse the guest-owned buffer adapter rather
     * than forwarding a native char pointer into ARM32 address space. */
    return [self cStringUsingEncoding:[NSString defaultCStringEncoding]];
}

/*
 * Pre-iOS 2 C-string API in the default C-string encoding. The generated
 * bridge skips these because native Foundation cannot write into an ARM32
 * buffer, so a call fell into forwarding and aborted on the char * argument
 * (N.O.V.A. getCString:s -[UIDevice uniqueIdentifier] on its online thread).
 * Convert through CF's staged bytes instead. Unconvertible characters become
 * '?' rather than raising NSCharacterConversionException: these games never
 * catch it, and lossy output beats a crash.
 */
static CFStringEncoding LC32DefaultCStringCFEncoding(void) {
    return CFStringConvertNSStringEncodingToEncoding(
        [NSString defaultCStringEncoding]);
}

- (void)getCString:(char *)buffer
         maxLength:(NSUInteger)maximumLength
             range:(NSRange)range
    remainingRange:(NSRangePointer)remainingRange {
    const NSUInteger length = self.length;
    if(range.location > length || range.length > length - range.location) {
        [NSException raise:NSRangeException
                    format:@"-[NSString getCString:maxLength:range:"
                           "remainingRange:]: range {%lu, %lu} out of "
                           "bounds; string length %lu",
                           (unsigned long)range.location,
                           (unsigned long)range.length,
                           (unsigned long)length];
    }
    if(!buffer || range.length > INT32_MAX) {
        if(remainingRange) *remainingRange = range;
        return;
    }
    const CFStringEncoding encoding = LC32DefaultCStringCFEncoding();
    const CFRange cfRange =
        CFRangeMake((CFIndex)range.location, (CFIndex)range.length);
    /* Native CF stages maxBufferLength bytes on the host, so never pass the
     * unbounded NSMaximumStringLength of -getCString: through. */
    CFIndex required = 0;
    CFStringGetBytes((CFStringRef)self, cfRange, encoding, '?', false,
                     NULL, 0, &required);
    CFIndex capacity = (CFIndex)(maximumLength > INT32_MAX
        ? INT32_MAX : maximumLength);
    if(required < capacity) capacity = required;
    CFIndex used = 0;
    const CFIndex converted = capacity > 0
        ? CFStringGetBytes((CFStringRef)self, cfRange, encoding, '?', false,
                           (UInt8 *)buffer, capacity, &used)
        : 0;
    if(used < 0 || used > capacity) used = 0;
    buffer[used] = '\0';
    if(remainingRange) {
        const NSUInteger done = converted > 0 &&
            (NSUInteger)converted <= range.length ? (NSUInteger)converted : 0;
        *remainingRange =
            NSMakeRange(range.location + done, range.length - done);
    }
}

- (void)getCString:(char *)buffer maxLength:(NSUInteger)maximumLength {
    [self getCString:buffer
           maxLength:maximumLength
               range:NSMakeRange(0, self.length)
      remainingRange:NULL];
}

- (void)getCString:(char *)buffer {
    [self getCString:buffer maxLength:NSMaximumStringLength];
}

- (const char *)lossyCString {
    NSData *data = [self dataUsingEncoding:[NSString defaultCStringEncoding]
                      allowLossyConversion:YES];
    if(!data) return NULL;
    const NSUInteger size = data.length;
    if(size >= UINT32_MAX) return NULL;
    char *bytes = LC32ZeroPaddedCStringBuffer(self, (uint32_t)size + 1);
    if(!bytes) return NULL;
    if(size) [data getBytes:bytes length:size];
    bytes[size] = '\0';
    return bytes;
}

- (const char *)fileSystemRepresentation {
    /* Darwin paths are UTF-8.  Keep the bytes in guest-owned associated
     * storage so POSIX calls can safely consume the returned pointer. */
    return self.UTF8String;
}

- (BOOL)getFileSystemRepresentation:(char *)buffer
                           maxLength:(NSUInteger)maximumLength {
    if(!buffer) return NO;
    const char *source = self.fileSystemRepresentation;
    if(!source) return NO;
    const size_t required = strlen(source) + 1;
    if(required > maximumLength) return NO;
    memcpy(buffer, source, required);
    return YES;
}

@end

@implementation NSFileManager (LC32PathRepresentation)

- (const char *)fileSystemRepresentationWithPath:(NSString *)path {
    return path.fileSystemRepresentation;
}

- (BOOL)getFileSystemRepresentation:(char *)buffer
                           maxLength:(NSUInteger)maximumLength
                            withPath:(NSString *)path {
    return [path getFileSystemRepresentation:buffer maxLength:maximumLength];
}

@end
