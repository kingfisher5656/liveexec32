#include <AudioToolbox/AudioToolbox.h>
#include <OpenAL/OpenAL.h>

#include <stdint.h>
#include <stdio.h>
#include <time.h>

static void wait_ms(unsigned ms) {
    struct timespec duration = {ms / 1000, (ms % 1000) * 1000000L};
    while(nanosleep(&duration, &duration)) {}
}

static void on_source_state(ALuint sid, ALuint identifier, ALvoid *userData) {
    if(identifier != AL_SOURCE_STATE) return;
    ALint state = 0;
    alGetSourcei(sid, AL_SOURCE_STATE, &state);
    if(state == AL_STOPPED) ++(*(volatile unsigned *)userData);
}

static int check_status(const char *name, OSStatus actual,
                        OSStatus expected) {
    const int passed = actual == expected;
    printf("%s: %s (actual=%d expected=%d)\n", name,
        passed ? "PASS" : "FAIL", (int)actual, (int)expected);
    return passed;
}

int main(void) {
    setvbuf(stdout, NULL, _IONBF, 0);
    int passed = 1;

    passed &= check_status("audio-session-initialize",
        AudioSessionInitialize(NULL, NULL, NULL, NULL), noErr);

    UInt32 category = kAudioSessionCategory_PlayAndRecord;
    OSStatus categoryStatus = AudioSessionSetProperty(
        kAudioSessionProperty_AudioCategory,
        sizeof(category), &category);
    passed &= check_status("audio-session-set-category",
        categoryStatus, noErr);

    if(categoryStatus == noErr) {
        UInt32 returnedCategory = 0;
        UInt32 returnedSize = sizeof(returnedCategory);
        OSStatus getStatus = AudioSessionGetProperty(
            kAudioSessionProperty_AudioCategory,
            &returnedSize, &returnedCategory);
        const int roundTrip = getStatus == noErr &&
            returnedSize == sizeof(returnedCategory) &&
            returnedCategory == category;
        passed &= roundTrip;
        printf("audio-session-category-roundtrip: %s "
               "(status=%d size=%u value=0x%08x)\n",
            roundTrip ? "PASS" : "FAIL", (int)getStatus,
            (unsigned)returnedSize, (unsigned)returnedCategory);

        UInt32 catSize = 0;
        OSStatus catSizeStatus = AudioSessionGetPropertySize(
            kAudioSessionProperty_AudioCategory, &catSize);
        const int catSizeOk = catSizeStatus == noErr &&
            catSize == sizeof(UInt32);
        passed &= catSizeOk;
        printf("audio-session-get-property-size-category: %s "
               "(status=%d size=%u)\n",
            catSizeOk ? "PASS" : "FAIL", (int)catSizeStatus,
            (unsigned)catSize);
    }

    UInt32 propSize = 0;
    OSStatus sizeStatus = AudioSessionGetPropertySize(
        kAudioSessionProperty_OtherAudioIsPlaying, &propSize);
    const int otherSizeOk = sizeStatus == noErr && propSize == sizeof(UInt32);
    passed &= otherSizeOk;
    printf("audio-session-get-property-size-other-audio: %s "
           "(status=%d size=%u)\n",
        otherSizeOk ? "PASS" : "FAIL", (int)sizeStatus, (unsigned)propSize);
    if(otherSizeOk) {
        UInt32 otherAudio = 0xdeadbeefu;
        OSStatus otherStatus = AudioSessionGetProperty(
            kAudioSessionProperty_OtherAudioIsPlaying, &propSize, &otherAudio);
        const int otherGetOk = otherStatus == noErr &&
            propSize == sizeof(UInt32) &&
            (otherAudio == 0 || otherAudio == 1);
        passed &= otherGetOk;
        printf("audio-session-get-other-audio: %s "
               "(status=%d size=%u value=%u)\n",
            otherGetOk ? "PASS" : "FAIL", (int)otherStatus,
            (unsigned)propSize, (unsigned)otherAudio);
    }

    UInt32 routeSize = 0;
    OSStatus routeSizeStatus = AudioSessionGetPropertySize(
        kAudioSessionProperty_AudioRoute, &routeSize);
    if(routeSizeStatus == noErr) {
        const int routeSizeOk = routeSize == sizeof(CFStringRef);
        passed &= routeSizeOk;
        printf("audio-session-get-property-size-route: %s (size=%u)\n",
            routeSizeOk ? "PASS" : "FAIL", (unsigned)routeSize);
    }

    passed &= check_status("audio-session-get-property-size-null",
        AudioSessionGetPropertySize(
            kAudioSessionProperty_OtherAudioIsPlaying, NULL),
        kAudio_ParamError);

    OSStatus invalidSizeStatus = AudioSessionSetProperty(
        kAudioSessionProperty_AudioCategory,
        sizeof(category) - 1, &category);
    passed &= check_status("audio-session-invalid-category-size",
        invalidSizeStatus, kAudioSessionBadPropertySizeError);

    passed &= check_status("audio-session-null-data",
        AudioSessionSetProperty(kAudioSessionProperty_AudioCategory,
            sizeof(category), NULL),
        kAudio_ParamError);

    CFNumberRef inputSource = NULL;
    passed &= check_status("audio-session-object-setter-safe",
        AudioSessionSetProperty(kAudioSessionProperty_InputSource,
            sizeof(inputSource), &inputSource),
        kAudioSessionUnsupportedPropertyError);

    OSStatus activeStatus = AudioSessionSetActive(true);
    passed &= check_status("audio-session-set-active",
        activeStatus, noErr);
    if(activeStatus == noErr) {
        passed &= check_status("audio-session-set-inactive",
            AudioSessionSetActive(false), noErr);
    }

    OSStatus flaggedActiveStatus = AudioSessionSetActiveWithFlags(true, 0);
    passed &= check_status("audio-session-set-active-with-flags",
        flaggedActiveStatus, noErr);
    if(flaggedActiveStatus == noErr) {
        passed &= check_status("audio-session-set-inactive-notify-others",
            AudioSessionSetActiveWithFlags(false,
                kAudioSessionSetActiveFlag_NotifyOthersOnDeactivation),
            noErr);
    }

    /* Final Fantasy I initializes OpenAL before cycling AudioSessionSetActive
     * off/on to switch category. OpenAL must suspend before deactivation and
     * resume after reactivation so its render graph stays alive. */
    ALCdevice *alDevice = alcOpenDevice(NULL);
    ALCcontext *alContext = alDevice ? alcCreateContext(alDevice, NULL) : NULL;
    if(alContext && alcMakeContextCurrent(alContext) == ALC_TRUE) {
        passed &= check_status("audio-session-openal-initial-active",
            AudioSessionSetActive(true), noErr);
        passed &= check_status("audio-session-openal-deactivate",
            AudioSessionSetActive(false), noErr);

        UInt32 soloCategory = kAudioSessionCategory_SoloAmbientSound;
        passed &= check_status("audio-session-openal-solo-category",
            AudioSessionSetProperty(kAudioSessionProperty_AudioCategory,
                sizeof(soloCategory), &soloCategory),
            noErr);
        passed &= check_status("audio-session-openal-reactivate",
            AudioSessionSetActive(true), noErr);
        const int restored = (alcGetCurrentContext() == alContext);
        passed &= restored;
        printf("audio-session-openal-context-restored: %s\n",
            restored ? "PASS" : "FAIL");

        ALuint source = 0, buffer = 0;
        int16_t pcm[800] = {0}; /* 100 ms at 8 kHz */
        alGenSources(1, &source);
        alGenBuffers(1, &buffer);
        alBufferData(buffer, AL_FORMAT_MONO16, pcm, sizeof(pcm), 8000);
        alSourceQueueBuffers(source, 1, &buffer);
        alSourcePlay(source);
        wait_ms(300);
        ALint processed = 0, state = 0;
        alGetSourcei(source, AL_BUFFERS_PROCESSED, &processed);
        alGetSourcei(source, AL_SOURCE_STATE, &state);
        const int played = (alGetError() == AL_NO_ERROR &&
            processed == 1 && state == AL_STOPPED);
        passed &= played;
        printf("audio-session-openal-playback-after-cycle: %s "
               "(processed=%d state=0x%x)\n",
            played ? "PASS" : "FAIL", (int)processed, (unsigned)state);

        /* Source notifications registered before deactivation must stay awake
         * across host-side OpenAL suspension and still deliver AL_STOPPED
         * after reactivation without any extra guest OpenAL call. */
        alSourceAddNotificationProcPtr addNotification =
            (alSourceAddNotificationProcPtr)alcGetProcAddress(
                NULL, (const ALCchar *)"alSourceAddNotification");
        alSourceRemoveNotificationProcPtr removeNotification =
            (alSourceRemoveNotificationProcPtr)alcGetProcAddress(
                NULL, (const ALCchar *)"alSourceRemoveNotification");
        if(addNotification && removeNotification) {
            volatile unsigned stoppedCount = 0;
            alSourceStop(source);
            alSourcei(source, AL_BUFFER, 0);
            alSourcei(source, AL_BUFFER, (ALint)buffer);
            addNotification(source, AL_SOURCE_STATE, on_source_state,
                (ALvoid *)&stoppedCount);
            alSourcePlay(source);
            wait_ms(20);
            passed &= check_status("audio-session-openal-notify-deactivate",
                AudioSessionSetActive(false), noErr);
            wait_ms(60);
            const int quietWhileSuspended = (stoppedCount == 0);
            passed &= quietWhileSuspended;
            printf("audio-session-openal-notify-quiet-suspended: %s\n",
                quietWhileSuspended ? "PASS" : "FAIL");
            passed &= check_status("audio-session-openal-notify-reactivate",
                AudioSessionSetActive(true), noErr);
            wait_ms(300);
            const int notifiedAfterResume = (stoppedCount == 1);
            passed &= notifiedAfterResume;
            printf("audio-session-openal-notify-after-resume: %s (stopped=%u)\n",
                notifiedAfterResume ? "PASS" : "FAIL", (unsigned)stoppedCount);
            removeNotification(source, AL_SOURCE_STATE, on_source_state,
                (ALvoid *)&stoppedCount);
        }

        alDeleteSources(1, &source);
        alDeleteBuffers(1, &buffer);

        /* Explicit guest alcMakeContextCurrent(NULL) while deactivated must
         * not be overwritten by the subsequent reactivation. */
        passed &= check_status("audio-session-openal-deactivate-override",
            AudioSessionSetActive(false), noErr);
        alcMakeContextCurrent(NULL);
        passed &= check_status("audio-session-openal-reactivate-override",
            AudioSessionSetActive(true), noErr);
        const int overrideKept = (alcGetCurrentContext() == NULL);
        passed &= overrideKept;
        printf("audio-session-openal-explicit-clear-kept: %s\n",
            overrideKept ? "PASS" : "FAIL");

        alcDestroyContext(alContext);
        alcCloseDevice(alDevice);
    } else {
        if(alContext) alcDestroyContext(alContext);
        if(alDevice) alcCloseDevice(alDevice);
        passed = 0;
        printf("audio-session-openal-setup: FAIL\n");
    }

    return !passed;
}
