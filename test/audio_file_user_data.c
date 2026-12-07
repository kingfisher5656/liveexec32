/*
 * AudioFileCountUserData / GetUserDataSize / GetUserData on a CAF 'mark'
 * chunk. Monster Hunter Freedom Unite reads its loop points this way; the
 * payload must arrive byte for byte.
 */
#include <AudioToolbox/AudioToolbox.h>
#include <CoreFoundation/CoreFoundation.h>

#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

static void put32(FILE *f, uint32_t v) {
    uint8_t b[4] = { v >> 24, v >> 16, v >> 8, v };
    fwrite(b, 1, 4, f);
}
static void put64(FILE *f, uint64_t v) {
    put32(f, (uint32_t)(v >> 32));
    put32(f, (uint32_t)v);
}

static int failures;
static void check(const char *name, int passed, int detail) {
    printf("%s: %s (%d)\n", name, passed ? "PASS" : "FAIL", detail);
    if(!passed) ++failures;
}

int main(int argc, char **argv) {
    /* Pass a path the guest can write, e.g. under the host's $TMPDIR. */
    if(argc != 2) {
        fprintf(stderr, "usage: %s scratch.caf\n", argv[0]);
        return 2;
    }
    const char *path = argv[1];
    FILE *f = fopen(path, "wb");
    if(!f) { perror(path); return 2; }

    uint8_t mark[92];
    for(unsigned i = 0; i < sizeof(mark); ++i) mark[i] = (uint8_t)(i * 7 + 1);
    put32(f, 'caff'); put32(f, 0x00010000);
    put32(f, 'desc'); put64(f, 32);
    put64(f, 0x40E5888000000000ull); /* 44100.0 */
    put32(f, 'lpcm'); put32(f, 2);   /* little-endian integer */
    put32(f, 2); put32(f, 1); put32(f, 1); put32(f, 16);
    put32(f, 'mark'); put64(f, sizeof(mark));
    fwrite(mark, 1, sizeof(mark), f);
    put32(f, 'data'); put64(f, 4 + 64);
    for(unsigned i = 0; i < 17; ++i) put32(f, 0);
    fclose(f);

    CFURLRef url = CFURLCreateFromFileSystemRepresentation(
        kCFAllocatorDefault, (const UInt8 *)path, (CFIndex)strlen(path), false);
    AudioFileID file = NULL;
    OSStatus status = AudioFileOpenURL(url, kAudioFileReadPermission, 0, &file);
    check("open", status == noErr && file, (int)status);
    if(file) {
        UInt32 count = 0;
        status = AudioFileCountUserData(file, 'mark', &count);
        check("count", status == noErr && count == 1, (int)status);

        UInt32 size = 0;
        status = AudioFileGetUserDataSize(file, 'mark', 0, &size);
        check("size", status == noErr && size == sizeof(mark), (int)status);

        uint8_t got[sizeof(mark) + 8];
        memset(got, 0xA5, sizeof(got));
        size = sizeof(mark);
        status = AudioFileGetUserData(file, 'mark', 0, &size, got);
        check("data", status == noErr && size == sizeof(mark) &&
            memcmp(got, mark, sizeof(mark)) == 0, (int)status);
        uint8_t large[4096];
        size = sizeof(large);
        status = AudioFileGetUserData(file, 'mark', 0, &size, large);
        check("larger-buffer", status == noErr && size == sizeof(mark) &&
            memcmp(large, mark, sizeof(mark)) == 0, (int)status);
        int guard = 1;
        for(unsigned i = sizeof(mark); i < sizeof(got); ++i)
            if(got[i] != 0xA5) guard = 0;
        check("no-overrun", guard, 0);

        size = 0x1234;
        status = AudioFileGetUserDataSize(file, 'zzzz', 0, &size);
        check("missing-chunk", status != noErr, (int)status);
        check("null-size", AudioFileGetUserDataSize(file, 'mark', 0, NULL) ==
            kAudio_ParamError, 0);
        AudioFileClose(file);
    }
    if(url) CFRelease(url);
    unlink(path);
    return failures != 0;
}
