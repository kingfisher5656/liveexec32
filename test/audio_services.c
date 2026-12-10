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

    SystemSoundID soundID = 0xdeadbeefu;
    passed &= check_status("create-system-sound-id",
        AudioServicesCreateSystemSoundID(NULL, &soundID), noErr);
    if(soundID != 0) {
        printf("create-system-sound-id-zeroed: FAIL (id=0x%08x)\n",
            (unsigned)soundID);
        passed = 0;
    }

    AudioServicesPlaySystemSound(kSystemSoundID_Vibrate);
    AudioServicesPlayAlertSound(kSystemSoundID_Vibrate);
    AudioServicesPlayAlertSound(0);

    UInt32 propSize = 0;
    Boolean writable = false;
    passed &= check_status("get-property-info-is-ui-sound",
        AudioServicesGetPropertyInfo(kAudioServicesPropertyIsUISound,
            0, NULL, &propSize, &writable),
        noErr);
    if(propSize != sizeof(UInt32) || !writable) {
        printf("get-property-info-values: FAIL (size=%u writable=%u)\n",
            (unsigned)propSize, (unsigned)writable);
        passed = 0;
    }

    UInt32 isUISound = 0;
    UInt32 dataSize = sizeof(isUISound);
    passed &= check_status("get-property-is-ui-sound",
        AudioServicesGetProperty(kAudioServicesPropertyIsUISound,
            0, NULL, &dataSize, &isUISound),
        noErr);
    if(dataSize != sizeof(UInt32) || isUISound != 1) {
        printf("get-property-is-ui-sound-value: FAIL (size=%u val=%u)\n",
            (unsigned)dataSize, (unsigned)isUISound);
        passed = 0;
    }

    UInt32 smallSize = sizeof(UInt32) - 1;
    passed &= check_status("get-property-bad-size",
        AudioServicesGetProperty(kAudioServicesPropertyIsUISound,
            0, NULL, &smallSize, &isUISound),
        kAudioServicesBadPropertySizeError);

    UInt32 sizeOnly = 0;
    passed &= check_status("get-property-unknown",
        AudioServicesGetProperty(kSystemSoundID_Vibrate,
            0, NULL, &sizeOnly, NULL),
        kAudioServicesUnsupportedPropertyError);

    passed &= check_status("get-property-null-size",
        AudioServicesGetProperty(kAudioServicesPropertyIsUISound,
            0, NULL, NULL, NULL),
        kAudio_ParamError);

    passed &= check_status("dispose-system-sound-id",
        AudioServicesDisposeSystemSoundID(soundID), noErr);

    printf("audio-services: %s\n", passed ? "PASS" : "FAIL");
    return !passed;
}
