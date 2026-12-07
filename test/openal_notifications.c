/* AL_EXT_SOURCE_NOTIFICATIONS: state, processed-buffer and loop callbacks. */
#include <OpenAL/OpenAL.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <time.h>

static unsigned failures;
#define CHECK(value, name) do { const int ok = (value); if(!ok) ++failures; \
    printf("%s %s\n", ok ? "PASS" : "FAIL", name); } while(0)

static void wait_ms(unsigned ms) {
    struct timespec duration = {ms / 1000, (ms % 1000) * 1000000L};
    while(nanosleep(&duration, &duration)) {}
}

typedef struct {
    volatile unsigned state, processed, looped, stopped;
    unsigned unqueue;
} Counts;

static void notify(ALuint sid, ALuint identifier, ALvoid *userData) {
    Counts *counts = userData;
    if(identifier == AL_SOURCE_STATE) {
        ALint state = 0;
        alGetSourcei(sid, AL_SOURCE_STATE, &state);
        ++counts->state;
        if(state == AL_STOPPED) ++counts->stopped;
    } else if(identifier == AL_BUFFERS_PROCESSED) {
        ++counts->processed;
        if(counts->unqueue) {
            /* What a game with an intro and a repeating part does. */
            ALuint buffer = 0;
            counts->unqueue = 0;
            alSourceUnqueueBuffers(sid, 1, &buffer);
            alSourcei(sid, AL_LOOPING, AL_TRUE);
        }
    } else if(identifier == AL_QUEUE_HAS_LOOPED) {
        ++counts->looped;
    }
}

int main(void) {
    ALCdevice *device = alcOpenDevice(NULL);
    ALCcontext *context = device ? alcCreateContext(device, NULL) : NULL;
    if(!context || !alcMakeContextCurrent(context)) return 2;
    alSourceAddNotificationProcPtr add = (alSourceAddNotificationProcPtr)
        alcGetProcAddress(NULL, (const ALCchar *)"alSourceAddNotification");
    alSourceRemoveNotificationProcPtr removeProc =
        (alSourceRemoveNotificationProcPtr)alcGetProcAddress(NULL,
            (const ALCchar *)"alSourceRemoveNotification");
    CHECK(add && removeProc, "procs");
    CHECK(alIsExtensionPresent("AL_EXT_SOURCE_NOTIFICATIONS") &&
        strstr(alGetString(AL_EXTENSIONS), "AL_EXT_SOURCE_NOTIFICATIONS"),
        "extension-advertised");
    if(!add || !removeProc) return 1;

    static int16_t pcm[800]; /* 100 ms at 8 kHz */
    ALuint source = 0, buffers[2] = {0};
    alGenSources(1, &source);
    alGenBuffers(2, buffers);
    alBufferData(buffers[0], AL_FORMAT_MONO16, pcm, sizeof(pcm), 8000);
    alBufferData(buffers[1], AL_FORMAT_MONO16, pcm, sizeof(pcm), 8000);

    Counts counts = {0};
    CHECK(add(UINT32_MAX, AL_SOURCE_STATE, notify, &counts) != AL_NO_ERROR,
        "reject-unknown-source");
    CHECK(add(source, AL_GAIN, notify, &counts) != AL_NO_ERROR,
        "reject-unknown-id");
    CHECK(add(source, AL_SOURCE_STATE, notify, &counts) == AL_NO_ERROR &&
        add(source, AL_BUFFERS_PROCESSED, notify, &counts) == AL_NO_ERROR &&
        add(source, AL_QUEUE_HAS_LOOPED, notify, &counts) == AL_NO_ERROR,
        "add");
    wait_ms(50);
    CHECK(!counts.state && !counts.processed && !counts.looped,
        "quiet-before-play");

    alSourcei(source, AL_BUFFER, (ALint)buffers[0]);
    alSourcePlay(source);
    wait_ms(50);
    CHECK(!counts.stopped, "not-stopped-while-playing");
    wait_ms(250);
    CHECK(counts.stopped == 1, "stopped-once-at-the-end");
    CHECK(counts.looped == 0, "no-loop-for-a-one-shot");

    /* Shorter than the watcher's interval. */
    ALuint blip = 0;
    alGenBuffers(1, &blip);
    alBufferData(blip, AL_FORMAT_MONO16, pcm, 16, 8000);
    alSourcei(source, AL_BUFFER, (ALint)blip);
    counts = (Counts){0};
    alSourcePlay(source);
    wait_ms(200);
    CHECK(counts.stopped >= 1, "very-short-sound-reports-its-end");

    counts = (Counts){0};
    alSourcei(source, AL_BUFFER, (ALint)buffers[0]);
    alSourcePlay(source);
    wait_ms(20);
    alSourceStop(source);
    wait_ms(60);
    CHECK(counts.stopped == 1, "explicit-stop");

    /* Games drop the context for an interruption and restore it later. */
    counts = (Counts){0};
    alSourcePlay(source);
    wait_ms(20);
    alcMakeContextCurrent(NULL);
    wait_ms(60);
    CHECK(!counts.stopped, "quiet-without-a-context");
    alcMakeContextCurrent(context);
    wait_ms(250);
    CHECK(counts.stopped == 1, "end-after-the-context-returns");

    /* A second, identical registration is the same registration. */
    add(source, AL_SOURCE_STATE, notify, &counts);
    counts = (Counts){0};
    alSourcePlay(source);
    wait_ms(250);
    CHECK(counts.stopped == 1, "repeated-registration-counts-once");

    /* Intro buffer once, then the second buffer for ever. */
    alSourcei(source, AL_BUFFER, 0);
    wait_ms(30);
    counts = (Counts){.unqueue = 1};
    alSourceQueueBuffers(source, 2, buffers);
    alSourcePlay(source);
    wait_ms(600);
    ALint state = 0, queued = 0;
    alGetSourcei(source, AL_SOURCE_STATE, &state);
    alGetSourcei(source, AL_BUFFERS_QUEUED, &queued);
    CHECK(counts.processed >= 1 && queued == 1, "processed-buffer");
    CHECK(state == AL_PLAYING && !counts.stopped, "loop-keeps-playing");
    CHECK(counts.looped >= 2, "loop-notification");

    removeProc(source, AL_SOURCE_STATE, notify, &counts);
    removeProc(source, AL_BUFFERS_PROCESSED, notify, &counts);
    removeProc(source, AL_QUEUE_HAS_LOOPED, notify, &counts);
    wait_ms(30);
    counts = (Counts){0};
    alSourceStop(source);
    wait_ms(60);
    CHECK(!counts.state && !counts.looped, "removed");

    add(source, AL_SOURCE_STATE, notify, &counts);
    alSourcePlay(source);
    while(alGetError() != AL_NO_ERROR) {}
    alDeleteSources(1, &source);
    wait_ms(60);
    CHECK(alGetError() == AL_NO_ERROR, "delete-while-watched-leaves-no-error");
    alDeleteBuffers(2, buffers);
    alDeleteBuffers(1, &blip);
    alcMakeContextCurrent(NULL);
    alcDestroyContext(context);
    alcCloseDevice(device);
    printf("%u failures\n", failures);
    return failures != 0;
}
