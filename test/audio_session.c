#include <AudioToolbox/AudioToolbox.h>

#include <stdint.h>
#include <stdio.h>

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

    return !passed;
}
