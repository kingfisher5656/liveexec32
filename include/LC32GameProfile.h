#pragma once
/*
 * Per-game quality profile for ARM32 guests.
 *
 * Some legacy engines gate their best rendering path on hardware they could
 * recognise at the time (a PowerVR GL_VERSION, a Retina scale of at most 2,
 * a 60 Hz display). Every Apple-GPU device outperforms those, so for known
 * bundles the host reports the capabilities that unlock the high path.
 *
 * Each field has an environment override (see LC32GameProfile* helpers) so a
 * value can be tried on another game, or turned off, without a rebuild.
 */
#include <atomic>
#include <objc/message.h>
#include <objc/runtime.h>
#include <stdlib.h>
#include <string.h>

struct LC32GameProfile {
    const char *bundleIdentifier;
    /* Appended to GL_VERSION; Glitch-engine games look for "IMGSGX<n>" and
     * enable 2x MSAA and full-resolution post effects for n > 542. */
    const char *glVersionTag;
    /* Highest UIScreen.scale reported on a fixed phone canvas (default 2). */
    double canvasScale;
    /* Present-rate cap when LC32_MAX_FPS is unset (default 60). */
    double maxFramesPerSecond;
    /* Give a phone-only landscape bundle with 568-point launch art the fixed
     * 320x568 canvas under native legacy rotation (see
     * LC32BundleUsesNativeTallLandscapePhoneCanvas). */
    bool tallPhoneCanvas;
    /* The landscape-only root controller's view is the GL view itself and the
     * engine draws a landscape picture without turning it, relying on UIKit
     * to turn and resize that root (as iOS 6+ does for every such root; see
     * LC32LegacyPhoneCanvasGeometryMode). Gives it the landscape canvas. */
    bool landscapeGLRoot;
    /* The app's -[MPMoviePlayerController stop] must deliver
     * MPMoviePlayerPlaybackDidFinishNotification before it returns, as the
     * old framework did; current MediaPlayer posts nothing for it. */
    bool movieStopPostsFinish = false;
    /* Unity 3.4's UnityViewController, with landscapeGLRoot. It reallocates
     * its GL surface only for a turn didRotate reports from portrait, as
     * iOS 5 did at every launch. When no willRotate follows a side that
     * shouldAutorotate accepted, its next frame turns the GL view itself.
     * The landscape canvas is turned already, so report the launch turn from
     * portrait and drop that transform. */
    bool unityViewTurn = false;
};

inline const LC32GameProfile *LC32CurrentGameProfile() {
    static const LC32GameProfile profiles[] = {
        /* 9mm (Gameloft Glitch): uncapped render thread, variable timestep;
         * ran at scale 3 on device before the fixed canvas existed. */
        { "com.gameloft.9mm", " IMGSGX543", 3.0, 120.0, false, false },
        /* DJMAX Ray: lays out for 568 points only on a screen exactly 568
         * tall; elsewhere it draws a 480x320 picture into a corner. */
        { "com.neowizInternet.game.djmaxray", nullptr, 0, 0, true, false },
        /* RAGE HD (SDK 4.2): EAGLView root of a landscape-only controller,
         * drawn with a 480x320 projection; the portrait canvas showed its
         * menu sideways and squeezed. */
        { "com.idsoftware.ragehd", nullptr, 0, 0, false, true },
        /* Prince of Persia Classic (iPhone, SDK 5.0): cocos2d EAGLView root
         * of a landscape-only RootViewController, drawn unturned at 480x320;
         * the portrait canvas showed its menu sideways or cropped. Its
         * cutscene Skip only sends -stop and relies on the DidFinish that
         * -stop posted to go on (a black screen otherwise). */
        { "UBI-050-WW", nullptr, 0, 0, false, true, true },
        /* Prince of Persia Classic HD (iPad): the same cutscene Skip. Its
         * cocos2d-x always calls enableRetinaDisplay(true), but the bundle
         * has no -hd art, so at 2x every sprite drew at half size. */
        { "UBI-048-WW", nullptr, 1.0, 0, false, false, true },
        /* Robo5 (Unity 3.4.1, SDK 5.0): landscape-only EAGLView root. On the
         * portrait canvas its 960x640 picture was cropped or sideways. */
        { "com.yuguosoft.robo5", nullptr, 0, 0, false, true, false, true },
        /* Ancient War (Torque 2D, SDK 5.1): the GL view is the root of a
         * controller that accepts only landscape right, drawn unturned at
         * 480x320; the portrait canvas showed it upright and cut off. */
        { "com.trinitigame.ancientwar", nullptr, 0, 0, false, true },
        /* 1942: First Strike (Capcom, SDK 4.1): tap-to-skip in VideoControlsView
         * calls -[EAGLViewController stopMovie] -> -[MPMoviePlayerController stop]
         * on iOS 4+ (multiTaskingSupported) and waits for DidFinish to fade out
         * and remove the embedded movie/controls views and clear m_moviePlaying.
         * Without DidFinish from -stop, VideoControlsView stays over EAGLView
         * swallowing all menu touches and the stale AVPlayerViewController turns
         * black when system volume changes. */
        { "com.capcommobile.1942", nullptr, 0, 0, false, false, true },
        /* Ancient War 2 (Triniti, SDK 5.1): XAdVideoViewController's Skip/Buy
         * and foreground handlers only send -[_moviePlayer stop] and wait for
         * DidFinish (movieFinishedCallBack) to remove the ad view and resume
         * the paused game loop via RunGameWithFlag:YES. */
        { "com.trinitigame.ancientwar2", nullptr, 0, 0, false, false, true },
    };
    static const LC32GameProfile none = {};
    static std::atomic<const LC32GameProfile *> cached{nullptr};
    if(const LC32GameProfile *known = cached.load(std::memory_order_acquire))
        return known == &none ? nullptr : known;
    /* NSBundle.mainBundle is the guest .app under LiveContainer (and in the
     * simulator harness). Retry until it is available. */
    using Send = id (*)(id, SEL);
    using SendString = const char *(*)(id, SEL);
    id bundleClass = reinterpret_cast<id>(objc_getClass("NSBundle"));
    id bundle = bundleClass ? reinterpret_cast<Send>(objc_msgSend)(
        bundleClass, sel_registerName("mainBundle")) : nil;
    id identifier = bundle ? reinterpret_cast<Send>(objc_msgSend)(
        bundle, sel_registerName("bundleIdentifier")) : nil;
    const char *value = identifier ? reinterpret_cast<SendString>(
        objc_msgSend)(identifier, sel_registerName("UTF8String")) : nullptr;
    if(!value) return nullptr;
    const LC32GameProfile *found = &none;
    for(const auto &profile : profiles) {
        if(strcmp(value, profile.bundleIdentifier) == 0) {
            found = &profile;
            break;
        }
    }
    cached.store(found, std::memory_order_release);
    return found == &none ? nullptr : found;
}

/* Returns the parsed variable, or `fallback` when unset/unparsable. */
inline double LC32GameProfileNumberFromEnv(const char *name, double fallback) {
    const char *text = getenv(name);
    if(!text || !*text) return fallback;
    char *end = nullptr;
    const double parsed = strtod(text, &end);
    return end == text ? fallback : parsed;
}

/* LC32_GL_VERSION_TAG=<text> forces a tag; set but empty disables it. */
inline const char *LC32GameProfileGLVersionTag() {
    if(const char *forced = getenv("LC32_GL_VERSION_TAG"))
        return *forced ? forced : nullptr;
    const LC32GameProfile *profile = LC32CurrentGameProfile();
    return profile ? profile->glVersionTag : nullptr;
}

/* LC32_CANVAS_SCALE=<n> sets the render scale (see
 * LC32GameProfileRenderScaleOverride); this returns it with the old fixed
 * canvas default of 2 when nothing is set. */
inline double LC32GameProfileCanvasScale() {
    const LC32GameProfile *profile = LC32CurrentGameProfile();
    const double fallback = profile && profile->canvasScale > 0
        ? profile->canvasScale : 2.0;
    const double value = LC32GameProfileNumberFromEnv("LC32_CANVAS_SCALE",
        fallback);
    return value > 0 ? value : 2.0;
}

/* Render scale chosen for this game: LC32_CANVAS_SCALE (global, per-game
 * settings or the IPA's Info.plist), else the profile's canvasScale; 0 when
 * neither is set (fixed canvases then stay at 2x, pre-iOS-8 full-screen
 * games at 2x, SDK 8+ games at the panel's own scale). Callers clamp it to
 * [1, panel scale]. */
inline double LC32GameProfileRenderScaleOverride() {
    const double forced = LC32GameProfileNumberFromEnv("LC32_CANVAS_SCALE", 0);
    if(forced > 0) return forced;
    const LC32GameProfile *profile = LC32CurrentGameProfile();
    return profile && profile->canvasScale > 0 ? profile->canvasScale : 0;
}

/* Default present cap; LC32_MAX_FPS still overrides it. */
inline double LC32GameProfileMaxFramesPerSecond(double fallback) {
    const LC32GameProfile *profile = LC32CurrentGameProfile();
    return profile && profile->maxFramesPerSecond > 0
        ? profile->maxFramesPerSecond : fallback;
}

/* LC32_TALL_PHONE_CANVAS=1 tries the 320x568 canvas on another eligible
 * game; =0 turns it off. */
inline bool LC32GameProfileTallPhoneCanvas() {
    if(const char *forced = getenv("LC32_TALL_PHONE_CANVAS"))
        return forced[0] == '1';
    const LC32GameProfile *profile = LC32CurrentGameProfile();
    return profile && profile->tallPhoneCanvas;
}

/* LC32_LANDSCAPE_GL_ROOT=1 tries the landscape canvas for a pre-iOS-6 GL
 * root on another game; =0 turns it off, also where the game's controller
 * asks for it (below); =auto ignores this table and only asks. */
inline bool LC32GameProfileLandscapeGLRoot() {
    if(const char *forced = getenv("LC32_LANDSCAPE_GL_ROOT"))
        return forced[0] == '1';
    const LC32GameProfile *profile = LC32CurrentGameProfile();
    return profile && profile->landscapeGLRoot;
}

/* Games without a profile: ask the GL root's controller which sides it
 * accepts (LC32LegacyGLRootTurnsLandscape). */
inline bool LC32AsksLandscapeGLRoot() {
    const char *forced = getenv("LC32_LANDSCAPE_GL_ROOT");
    return !forced || strcmp(forced, "auto") == 0;
}

/* LC32_UNITY_VIEW_TURN=1 (with LC32_LANDSCAPE_GL_ROOT=1) tries the Unity 3.4
 * launch turn on another game; =0 turns it off, also for a Unity root turned
 * because its controller asked for it; =auto ignores this table. */
inline bool LC32GameProfileUnityViewTurn() {
    if(const char *forced = getenv("LC32_UNITY_VIEW_TURN"))
        return forced[0] == '1';
    const LC32GameProfile *profile = LC32CurrentGameProfile();
    return profile && profile->unityViewTurn;
}

inline bool LC32AllowsAutomaticUnityViewTurn() {
    const char *forced = getenv("LC32_UNITY_VIEW_TURN");
    return !forced || strcmp(forced, "auto") == 0;
}

/* LC32_MOVIE_STOP_FINISH=1 tries the synchronous DidFinish on another game;
 * =0 turns it off. */
inline bool LC32GameProfileMovieStopPostsFinish() {
    if(const char *forced = getenv("LC32_MOVIE_STOP_FINISH"))
        return forced[0] == '1';
    const LC32GameProfile *profile = LC32CurrentGameProfile();
    return profile && profile->movieStopPostsFinish;
}
