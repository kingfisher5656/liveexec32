#ifndef LC32_BUILTIN_GAME_SETTINGS_H
#define LC32_BUILTIN_GAME_SETTINGS_H

/*
 * LC32_ settings LiveExec32 itself applies to known games. Shared by the
 * runtime (LiveExec32Shared.cpp) and the settings screen (LC32HelpUI), which
 * shows them as what a game inherits.
 *
 * Order of precedence when a guest starts, first match wins:
 *   real environment > LiveExec32-Games/<app>.env > Info.plist
 *   LC32Environment > this table > LiveExec32.env
 */
#include <string.h>

typedef struct {
    const char *bundleIdentifier;
    const char *key;
    const char *value;
} LC32BuiltinGameSetting;

static const LC32BuiltinGameSetting LC32BuiltinGameSettings[] = {
    /* Dead Space 1.3.34: full-screen 3D, and its widescreen UI patch is laid
     * out for the full screen. Users can still pick Original/3:2/4:3 in
     * per-game settings. */
    {"com.ea.deadspace.bv", "LC32_ASPECT", "auto"},
    /* Air Mail (Unity): full-screen 3D with the 3:2 menu patch. It scales to
     * any iPad screen; forcing the classic 768x1024 iPad screen crops the
     * title and drops START touches. */
    {"com.chillingo.airmail", "LC32_ASPECT", "auto"},
    {"com.chillingo.airmail", "LC32_IPAD_CLASSIC_SCREEN", "0"},
    /* Galaxy on Fire 2 HD: full screen, with its phone UI patch keeping the
     * HUD in a centred 16:9 box. */
    {"www.fishlabs.net.gof2hd", "LC32_ASPECT", "auto"},
    /* Cut the Rope 2.6 (SDK 8.3) ships only 480 and 568 launch art, so iOS
     * runs it in a 320x568 compatibility window on newer iPhones. Full
     * screen, its menus keep a 320x480 box while the HUD and back button
     * follow the screen edges, and levels draw in the top-left corner.
     * On an iPad this is 320x480 (LC32BundleUsesShortPhoneCanvasOnPad). */
    {"com.chillingo.cuttherope", "LC32_ASPECT", "original"},
    /* Doodle Fit 1.1.1 (SDK 6.1, 568h) lays out its background and buttons
     * for a 320x568 phone screen (or classic 768x1024 iPad screen). On a
     * modern full-screen phone canvas its background draws in the top-left
     * corner over black and stretched bands. */
    {"com.gamelion.doodlefit", "LC32_ASPECT", "original"},
    /* Monster Hunter Freedom Unite 1.00.11 draws its UI at a fixed 2 pixels
     * per unit. At 3x on a full-screen iPhone the text is tiny and so much of
     * the Terms of Use fits on a page that its glyphs overflow the game's
     * 64K-word display list (assert in setPacketBufferPtr, ge.cpp:813). */
    {"jp.co.capcom.mhp2gwd", "LC32_CANVAS_SCALE", "2"},
    /* N.O.V.A. 2 HD 1.4.9 (SDK 5.0, iPad-only) draws at fixed 768x1024 pixel
     * coordinates even when its EAGL layer allocates a 2x (1536x2048) backing
     * store, leaving menus and gameplay in the bottom-left quarter. */
    {"com.gameloft.nova2ipad", "LC32_CANVAS_SCALE", "1"},
    /* Epic Zen Garden (Unreal Engine 4, 30 MB executable): startup code
     * alone overflows the default 32 MiB JIT cache several times. */
    {"com.epicgames.ZenGarden", "LC32_JIT_CACHE_MB", "64"},
    /* Its renderer is Metal only (see LC32GuestMayUseMetal). */
    {"com.epicgames.ZenGarden", "LC32_METAL", "1"},
    /* Cycloramic 4.9.2 (DMD panorama engine): struct pano copies
     * Documents/DMDData/tmp into a fixed 128-byte buffer via memcpy(..., 128).
     * LiveContainer's nested container path (~162 bytes) overflows it and
     * truncates mid-UUID, crashing in fwrite/flockfile(NULL) when DMD spills
     * frames to disk on the 3rd-4th shot. */
    {"com.cycloramic", "LC32_SHORT_HOME", "1"},
    /* N.O.V.A. 3 (Gameloft VOX): 512-frame RemoteIO quanta starve on the
     * default fixed 3-buffer (32 ms) host queue on device (pops/crackles).
     * Opt in to the adaptive RemoteIO queue (starts at 3, grows up to ~80 ms
     * on underruns) while keeping other games at low fixed 3-buffer latency. */
    {"com.gameloft.nova3", "LC32_REMOTEIO_LATENCY_MS", "auto"},
    /* Super Hexagon 1.3.0 (Adobe AIR 13.0.0.83): calls
     * AudioQueueEnqueueBufferWithParameters(..., &actualStart) inside its
     * 2-buffer (46.4 ms) AudioQueue callback while holding CorePlayer+472
     * soundLock. On iOS 27 hardware, requesting outActualStartTime causes
     * AudioQueueEnqueueBufferWithParameters to stall 50-82 ms every ~0.53 s,
     * draining the 2-buffer ring (audio hitches) and blocking the main thread
     * on soundLock for 60-80 ms (~53 fps). AIR explicitly checks
     * (actualStart.mFlags & kAudioTimeStampHostTimeValid) and falls back
     * cleanly to 0 ms delay when mFlags == 0, restoring locked 60 fps. */
    {"com.distractionware.superhexagon", "LC32_AUDIOQUEUE_SKIP_ACTUAL_START_TIME", "1"},
    /* i-Gun 1.44 (SDK 6.0) ships Default-568h@2x.png, but ArmoryView places
     * its closed ArmoryMenuView drawer at y=430 (320x480 layout), leaving the
     * closed drawer protruding into the bottom of a 320x568 canvas. */
    {"com.vanillabreeze.IGun", "LC32_ASPECT", "3:2"},
};

static inline const char *LC32BuiltinGameSettingValue(
        const char *bundleIdentifier, const char *key) {
    if(!bundleIdentifier || !key) return 0;
    for(unsigned i = 0; i < sizeof(LC32BuiltinGameSettings) /
            sizeof(LC32BuiltinGameSettings[0]); i++) {
        if(strcmp(LC32BuiltinGameSettings[i].bundleIdentifier,
                  bundleIdentifier) == 0 &&
                strcmp(LC32BuiltinGameSettings[i].key, key) == 0) {
            return LC32BuiltinGameSettings[i].value;
        }
    }
    return 0;
}

#endif
