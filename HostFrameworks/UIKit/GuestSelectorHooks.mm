#import <UIKit/UIKit.h>
#import <objc/message.h>
#include <dlfcn.h>
#include <atomic>
#include <mutex>
#include <mach-o/dyld.h>
#import "../LC32/bridge.h"
#import "../LC32/host_selector_hooks.h"
#import "LegacyNibLoading.h"

@interface NSBundle (LC32GuestNibLoading)
- (NSArray *)lc32_guestLoadNibNamed:(NSString *)name owner:(id)owner
    options:(NSDictionary *)options;
@end

@implementation NSBundle (LC32GuestNibLoading)
+ (void)load {
    LC32RegisterHostSelectorHook(self, @selector(loadNibNamed:owner:options:),
        {@selector(lc32_guestLoadNibNamed:owner:options:), nullptr});
}

- (NSArray *)lc32_guestLoadNibNamed:(NSString *)name owner:(id)owner
        options:(NSDictionary *)options {
    if(![(id)object_getClass(self) isGuestClass])
        return LC32LoadGuestNib(self, name, owner, options);
    // Preserve the old guest-subclass/super dispatch and its exception policy.
    const SEL original = @selector(loadNibNamed:owner:options:);
    using LoadNib = NSArray *(*)(id, SEL, NSString *, id, NSDictionary *);
    return ((LoadNib)LC32NativeHostMethod(self, original))(self, original,
        name, owner, options);
}
@end

@interface UIViewController (LC32GuestViewLoading)
- (UIView *)lc32_guestView;
@end

@implementation UIViewController (LC32GuestViewLoading)
+ (void)load {
    LC32RegisterHostSelectorHook(self, @selector(view), {@selector(lc32_guestView), nullptr});
}

- (UIView *)lc32_guestView {
    id loadedView = nil;
    if(LC32UIKitGetViewDuringGuestLoad(self, &loadedView)) return loadedView;
    const SEL original = @selector(view);
    using GetView = UIView *(*)(id, SEL);
    return ((GetView)LC32NativeHostMethod(self, original))(self, original);
}
@end

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
extern "C" bool LC32TryShowLegacyCustomAlertView(
    UIAlertView *alert, UIWindow *preferredWindow);
extern "C" bool LC32TryDismissLegacyCustomAlertView(
    UIAlertView *alert, NSInteger buttonIndex, BOOL animated);
extern "C" bool LC32IsLegacyCustomAlertViewVisible(UIAlertView *alert);
#pragma clang diagnostic pop
static id LC32LoadGuestKeyWindow(void);

@interface UIAlertView (LC32GuestAlertPresentation)
- (void)lc32_guestShow;
- (void)lc32_guestDismissWithClickedButtonIndex:(NSInteger)buttonIndex
                                       animated:(BOOL)animated;
- (BOOL)lc32_guestIsVisible;
@end

@implementation UIAlertView (LC32GuestAlertPresentation)
+ (void)load {
    LC32RegisterHostSelectorHook(self, @selector(show),
        {@selector(lc32_guestShow), nullptr});
    LC32RegisterHostSelectorHook(self,
        @selector(dismissWithClickedButtonIndex:animated:),
        {@selector(lc32_guestDismissWithClickedButtonIndex:animated:), nullptr});
    LC32RegisterHostSelectorHook(self, @selector(isVisible),
        {@selector(lc32_guestIsVisible), nullptr});
}

- (void)lc32_guestShow {
    // Some legacy games report loading/network errors from a worker thread.
    // Modern alert windows must attach to their scene on the main thread.
    // Schedule only guest show requests; native UIKit calls remain untouched.
    void (^show)(void) = ^{
        id guestKey = LC32LoadGuestKeyWindow();
        UIWindow *preferred = [guestKey isKindOfClass:UIWindow.class]
            ? (UIWindow *)guestKey : nil;
        if(LC32TryShowLegacyCustomAlertView(self, preferred)) return;
        const SEL original = @selector(show);
        ((void (*)(id, SEL))LC32NativeHostMethod(self, original))(self, original);
    };
    if(NSThread.isMainThread) show();
    else dispatch_async(dispatch_get_main_queue(), show);
}

- (void)lc32_guestDismissWithClickedButtonIndex:(NSInteger)buttonIndex
                                       animated:(BOOL)animated {
    void (^dismiss)(void) = ^{
        if(LC32TryDismissLegacyCustomAlertView(self, buttonIndex, animated))
            return;
        const SEL original = @selector(dismissWithClickedButtonIndex:animated:);
        ((void (*)(id, SEL, NSInteger, BOOL))LC32NativeHostMethod(
            self, original))(self, original, buttonIndex, animated);
    };
    if(NSThread.isMainThread) dismiss();
    else dispatch_async(dispatch_get_main_queue(), dismiss);
}

- (BOOL)lc32_guestIsVisible {
    if(LC32IsLegacyCustomAlertViewVisible(self)) return YES;
    const SEL original = @selector(isVisible);
    return ((BOOL (*)(id, SEL))LC32NativeHostMethod(self, original))(
        self, original);
}
@end

extern "C" bool LC32UIKitGuestWindowPointFromHost(
    UIWindow *window, CGPoint *point);

@interface UITouch (LC32GuestCanvasLocation)
- (CGPoint)lc32_guestLocationInView:(UIView *)view;
- (CGPoint)lc32_guestPreviousLocationInView:(UIView *)view;
@end

@implementation UITouch (LC32GuestCanvasLocation)
+ (void)load {
    LC32RegisterHostSelectorHook(self, @selector(locationInView:),
        {@selector(lc32_guestLocationInView:), nullptr});
    LC32RegisterHostSelectorHook(self, @selector(previousLocationInView:),
        {@selector(lc32_guestPreviousLocationInView:), nullptr});
}

static CGPoint LC32GuestTouchPoint(UITouch *touch, SEL original,
        UIView *view) {
    using Location = CGPoint (*)(id, SEL, UIView *);
    CGPoint point = ((Location)LC32NativeHostMethod(touch, original))(
        touch, original, view);
    // Only window-space requests miss the canvas transform; a view request
    // is already converted through the transformed layer tree.
    UIWindow *window = touch.window;
    if(!view || view == window) {
        LC32UIKitGuestWindowPointFromHost(window, &point);
    }
    return point;
}

- (CGPoint)lc32_guestLocationInView:(UIView *)view {
    return LC32GuestTouchPoint(self, @selector(locationInView:), view);
}

- (CGPoint)lc32_guestPreviousLocationInView:(UIView *)view {
    return LC32GuestTouchPoint(self, @selector(previousLocationInView:),
        view);
}
@end

/*
 * Pre-iOS-8 games (Top Gear Stunt School) leave their own music off when the
 * iPod music player reports Playing, treating it as the user's music. Modern
 * systemMusicPlayer can report Playing while nothing is audible, so for the
 * game's own queries believe it only when iOS also reports other audio.
 */
static NSInteger LC32GuestMusicPlaybackState(id player, SEL _cmd) {
    const SEL original = @selector(playbackState);
    const NSInteger state = ((NSInteger (*)(id, SEL))LC32NativeHostMethod(
        player, original))(player, original);
    Class cls = NSClassFromString(@"MPMusicPlayerController");
    id systemPlayer = nil;
    if([cls respondsToSelector:@selector(systemMusicPlayer)]) {
        systemPlayer = ((id (*)(id, SEL))objc_msgSend)(
            cls, @selector(systemMusicPlayer));
    }
    static std::atomic<int> logged{0};
    if(logged.fetch_add(1) < 8 || getenv("LC32_TRACE_MUSIC_STATE")) {
        fprintf(stderr, "LC32: guest playbackState %p system=%d state=%ld\n",
            player, (int)(player == systemPlayer), (long)state);
    }
    if(player != systemPlayer || state != 1 /* Playing */) return state;
    Class sessionClass = NSClassFromString(@"AVAudioSession");
    id session = ((id (*)(id, SEL))objc_msgSend)(
        sessionClass, @selector(sharedInstance));
    const BOOL otherAudio = ((BOOL (*)(id, SEL))objc_msgSend)(
        session, @selector(isOtherAudioPlaying));
    static bool loggedPlaying;
    if(!loggedPlaying) {
        loggedPlaying = true;
        fprintf(stderr, "LC32: system music player reports Playing; "
            "other audio audible=%d\n", (int)otherAudio);
    }
    return otherAudio ? state : 2 /* Paused */;
}

/*
 * Apps that keep themselves alive with silent background audio (JIT and
 * sideload helpers such as StikDebug) leave AVAudioSession's other-audio
 * flags raised while nothing is audible. Games read those flags to defer to
 * the user's music and mute their own soundtrack: Galaxy on Fire 2 HD asks
 * -isOtherAudioPlaying (Top Gear Stunt School asks the C AudioSession
 * property, handled in AudioToolbox.mm). For the game's own queries, report
 * other audio only while the system Music player is playing.
 * MPMusicPlayerController is main-thread only; elsewhere assume no music.
 */
static BOOL LC32GuestOtherAudioFlag(id session, SEL original) {
    const BOOL host = ((BOOL (*)(id, SEL))LC32NativeHostMethod(
        session, original))(session, original);
    bool music = false;
    if(host && pthread_main_np()) {
        Class cls = NSClassFromString(@"MPMusicPlayerController");
        if([cls respondsToSelector:@selector(systemMusicPlayer)]) {
            id player = ((id (*)(id, SEL))objc_msgSend)(
                cls, @selector(systemMusicPlayer));
            const SEL state = @selector(playbackState);
            music = player && ((NSInteger (*)(id, SEL))LC32NativeHostMethod(
                player, state))(player, state) == 1 /* Playing */;
        }
    }
    static std::atomic<int> logged{0};
    if(logged.fetch_add(1) < 8) {
        fprintf(stderr, "LC32 audio: guest %s=%d (host=%d music=%d)\n",
            sel_getName(original), (int)(host && music), (int)host,
            (int)music);
    }
    return host && music;
}

// Hook replacements receive their own selector as _cmd.
static BOOL LC32GuestIsOtherAudioPlaying(id session, SEL) {
    return LC32GuestOtherAudioFlag(session, @selector(isOtherAudioPlaying));
}

static BOOL LC32GuestSecondaryAudioSilenced(id session, SEL) {
    return LC32GuestOtherAudioFlag(session,
        @selector(secondaryAudioShouldBeSilencedHint));
}

static void LC32LogGuestAudio(const char *what, id object) {
    static std::atomic<int> logged{0};
    if(logged.fetch_add(1) >= 60) return;
    Class sessionClass = NSClassFromString(@"AVAudioSession");
    id session = ((id (*)(id, SEL))objc_msgSend)(
        sessionClass, @selector(sharedInstance));
    NSString *category = ((id (*)(id, SEL))objc_msgSend)(
        session, @selector(category));
    const BOOL other = ((BOOL (*)(id, SEL))objc_msgSend)(
        session, @selector(isOtherAudioPlaying));
    const BOOL silenced = ((BOOL (*)(id, SEL))objc_msgSend)(
        session, @selector(secondaryAudioShouldBeSilencedHint));
    const float outputVolume = ((float (*)(id, SEL))objc_msgSend)(
        session, @selector(outputVolume));
    NSString *detail = @"";
    if([object respondsToSelector:@selector(url)]) {
        NSURL *url = ((id (*)(id, SEL))objc_msgSend)(object, @selector(url));
        const BOOL playing = ((BOOL (*)(id, SEL))LC32NativeHostMethod(
            object, @selector(isPlaying)))(object, @selector(isPlaying));
        const float volume = ((float (*)(id, SEL))objc_msgSend)(
            object, @selector(volume));
        detail = [NSString stringWithFormat:@" %@ playing=%d vol=%.2f",
            url.lastPathComponent, playing, volume];
    }
    fprintf(stderr, "LC32 audio: %s%s category=%s other=%d silenceHint=%d "
        "outVol=%.2f\n", what, detail.UTF8String, category.UTF8String,
        other, silenced, outputVolume);
}

/*
 * Legacy games (e.g. Dungeon Defenders 2 / UDKGame) deactivate AVAudioSession
 * in applicationWillResignActive: without pausing/stopping their AVAudioPlayer.
 * On modern iOS/iPadOS, setActive:NO with an active AVAudioPlayer blocks ~500ms,
 * forcibly stops the underlying AudioQueue, and fails with
 * AVAudioSessionErrorCodeIsBusy while leaving AVAudioPlayerCpp::mPlaying == 1;
 * subsequent -play calls on return then hit `if (mPlaying) return noErr` and
 * leave music permanently silent. Calling -[AVAudioPlayer stop] right before
 * session deactivation releases the AudioQueue while preserving currentTime
 * (without firing audioPlayerDidFinishPlaying:successfully:), so setActive:NO
 * succeeds cleanly and -play on return resumes from the same position.
 */
static std::mutex LC32GuestAudioPlayersMutex;
static NSHashTable *LC32GuestAudioPlayers = nil;

static BOOL LC32NativeAVAudioPlayerIsPlaying(id player) {
    const SEL sel = @selector(isPlaying);
    return ((BOOL (*)(id, SEL))LC32NativeHostMethod(player, sel))(player, sel);
}

static void LC32TrackGuestAudioPlayer(id player) {
    if(!player || !LC32NativeAVAudioPlayerIsPlaying(player)) return;
    std::lock_guard<std::mutex> lock(LC32GuestAudioPlayersMutex);
    if(!LC32GuestAudioPlayers) {
        LC32GuestAudioPlayers = [[NSHashTable alloc]
            initWithOptions:NSPointerFunctionsWeakMemory |
                            NSPointerFunctionsObjectPointerPersonality
                   capacity:4];
    }
    [LC32GuestAudioPlayers addObject:player];
}

static void LC32UntrackGuestAudioPlayer(id player) {
    if(!player) return;
    std::lock_guard<std::mutex> lock(LC32GuestAudioPlayersMutex);
    [LC32GuestAudioPlayers removeObject:player];
}

extern "C" void LC32StopPlayingGuestAVAudioPlayersBeforeDeactivation(void) {
    @autoreleasepool {
        NSArray *players = nil;
        {
            std::lock_guard<std::mutex> lock(LC32GuestAudioPlayersMutex);
            if(LC32GuestAudioPlayers) {
                players = LC32GuestAudioPlayers.allObjects;
                [LC32GuestAudioPlayers removeAllObjects];
            }
        }
        const SEL stopSel = @selector(stop);
        for(id player in players) {
            if(!LC32NativeAVAudioPlayerIsPlaying(player)) continue;
            LC32LogGuestAudio("stopping active player before setActive NO",
                player);
            ((void (*)(id, SEL))LC32NativeHostMethod(player, stopSel))(
                player, stopSel);
        }
    }
}

static void LC32LogGuestAudioSessionActive(BOOL active, BOOL ok, NSError *error,
        id session) {
    char label[64];
    if(ok) {
        snprintf(label, sizeof(label), "setActive %s ok=1",
            active ? "YES" : "NO");
    } else {
        snprintf(label, sizeof(label), "setActive %s ok=0 err=%ld",
            active ? "YES" : "NO", (long)(error ? error.code : 0));
    }
    LC32LogGuestAudio(label, session);
}

extern "C" bool LC32SuspendOpenALBeforeAudioSessionDeactivation(void);
extern "C" void LC32ResumeOpenALAfterAudioSessionActivation(void);
extern "C" bool LC32HasActiveLegacyMoviePlayback(void);

/* On iOS 8-25, AVAudioSessionErrorCodeIsBusy ('!act') still deactivates the
 * session even though setActive:NO returns NO; only roll back on other errors. */
static constexpr NSInteger kLC32AudioSessionErrorIsBusy = 0x21616374;
/* Both AVAudioSessionSetActiveOptionNotifyOthersOnDeactivation and legacy
 * AVAudioSessionSetActiveFlags_NotifyOthersOnDeactivation have bit 0 (1). */
static constexpr NSUInteger kLC32AudioSessionNotifyOthersOption = 1;

static void LC32FinishGuestAudioSessionActive(BOOL active, BOOL ok,
        NSError *error, bool suspendedOpenAL) {
    if(active && ok) {
        LC32ResumeOpenALAfterAudioSessionActivation();
    } else if(!active && !ok && suspendedOpenAL &&
              (!error || error.code != kLC32AudioSessionErrorIsBusy)) {
        LC32ResumeOpenALAfterAudioSessionActivation();
    }
}

static BOOL LC32GuestAudioSessionSetActive(id session, SEL, BOOL active,
        NSError * __autoreleasing *error) {
    if(!active && LC32HasActiveLegacyMoviePlayback()) {
        if(error) *error = nil;
        fprintf(stderr,
            "LC32 audio: skipping AVAudioSession deactivation while movie "
            "playback is active\n");
        return YES;
    }
    bool suspendedOpenAL = false;
    if(!active) {
        LC32StopPlayingGuestAVAudioPlayersBeforeDeactivation();
        suspendedOpenAL = LC32SuspendOpenALBeforeAudioSessionDeactivation();
    }
    const SEL original = @selector(setActive:error:);
    NSError * __autoreleasing localError = nil;
    const BOOL ok = ((BOOL (*)(id, SEL, BOOL, NSError * __autoreleasing *))
        LC32NativeHostMethod(session, original))(
            session, original, active, &localError);
    LC32FinishGuestAudioSessionActive(active, ok, localError, suspendedOpenAL);
    if(error) *error = localError;
    LC32LogGuestAudioSessionActive(active, ok, localError, session);
    return ok;
}

static BOOL LC32GuestAudioSessionSetActiveWithOptions(id session, SEL,
        BOOL active, NSUInteger options, NSError * __autoreleasing *error) {
    if(!active && !(options & kLC32AudioSessionNotifyOthersOption) &&
            LC32HasActiveLegacyMoviePlayback()) {
        if(error) *error = nil;
        fprintf(stderr,
            "LC32 audio: skipping AVAudioSession deactivation while movie "
            "playback is active\n");
        return YES;
    }
    bool suspendedOpenAL = false;
    if(!active) {
        LC32StopPlayingGuestAVAudioPlayersBeforeDeactivation();
        suspendedOpenAL = LC32SuspendOpenALBeforeAudioSessionDeactivation();
    }
    const SEL original = sel_registerName("setActive:withOptions:error:");
    NSError * __autoreleasing localError = nil;
    const BOOL ok = ((BOOL (*)(id, SEL, BOOL, NSUInteger,
        NSError * __autoreleasing *))LC32NativeHostMethod(session, original))(
            session, original, active, options, &localError);
    LC32FinishGuestAudioSessionActive(active, ok, localError, suspendedOpenAL);
    if(error) *error = localError;
    LC32LogGuestAudioSessionActive(active, ok, localError, session);
    return ok;
}

static BOOL LC32GuestAudioSessionSetActiveWithFlags(id session, SEL,
        BOOL active, NSInteger flags, NSError * __autoreleasing *error) {
    if(!active && !(static_cast<NSUInteger>(flags) &
            kLC32AudioSessionNotifyOthersOption) &&
            LC32HasActiveLegacyMoviePlayback()) {
        if(error) *error = nil;
        fprintf(stderr,
            "LC32 audio: skipping AVAudioSession deactivation while movie "
            "playback is active\n");
        return YES;
    }
    bool suspendedOpenAL = false;
    if(!active) {
        LC32StopPlayingGuestAVAudioPlayersBeforeDeactivation();
        suspendedOpenAL = LC32SuspendOpenALBeforeAudioSessionDeactivation();
    }
    const SEL original = sel_registerName("setActive:withFlags:error:");
    NSError * __autoreleasing localError = nil;
    const BOOL ok = ((BOOL (*)(id, SEL, BOOL, NSInteger,
        NSError * __autoreleasing *))LC32NativeHostMethod(session, original))(
            session, original, active, flags, &localError);
    LC32FinishGuestAudioSessionActive(active, ok, localError, suspendedOpenAL);
    if(error) *error = localError;
    LC32LogGuestAudioSessionActive(active, ok, localError, session);
    return ok;
}

extern "C" void LC32NoteHostTerminating(void);

@interface LC32HostTerminationObserver : NSObject
@end
@implementation LC32HostTerminationObserver
+ (void)load {
    /* _terminateWithStatus: runs before the delegate's
     * applicationWillTerminate:, where games tear themselves down; the
     * notification is the public fallback if UIKit changes the entry. */
    const SEL terminate = sel_registerName("_terminateWithStatus:");
    Method method = class_getInstanceMethod(UIApplication.class, terminate);
    if(method) {
        __block IMP original = method_getImplementation(method);
        method_setImplementation(method, imp_implementationWithBlock(
            ^(UIApplication *application, int status) {
                LC32NoteHostTerminating();
                ((void (*)(id, SEL, int))original)(
                    application, terminate, status);
            }));
    }
    [NSNotificationCenter.defaultCenter
        addObserverForName:UIApplicationWillTerminateNotification
                    object:nil queue:nil usingBlock:^(NSNotification *) {
            LC32NoteHostTerminating();
        }];
}
@end

static std::atomic<bool> LC32MediaPlayerHookInstalled{false};
static std::atomic<bool> LC32AVAudioPlayerHookInstalled{false};
static std::atomic<bool> LC32AVAudioSessionHookInstalled{false};
static std::once_flag LC32MediaPlayerHookOnce;
static std::once_flag LC32AVAudioPlayerHookOnce;
static std::once_flag LC32AVAudioSessionHookOnce;

static void LC32InstallGuestMusicPlayerHooks(const struct mach_header *, intptr_t) {
    if(!LC32MediaPlayerHookInstalled.load(std::memory_order_acquire)) {
        if(Class cls = objc_getClass("MPMusicPlayerController")) {
            std::call_once(LC32MediaPlayerHookOnce, [cls] {
                const SEL replacement = sel_registerName("lc32_guestPlaybackState");
                class_addMethod(cls, replacement, (IMP)LC32GuestMusicPlaybackState,
                    "q16@0:8");
                LC32RegisterHostSelectorHook(cls, @selector(playbackState),
                    {replacement, nullptr});
                LC32MediaPlayerHookInstalled.store(true, std::memory_order_release);
            });
        }
    }
    if(!LC32AVAudioPlayerHookInstalled.load(std::memory_order_acquire)) {
        if(Class p = objc_getClass("AVAudioPlayer")) {
            std::call_once(LC32AVAudioPlayerHookOnce, [p] {
                LC32RegisterHostSelectorHook(p, @selector(play), {nullptr,
                    [](id obj, const uint64_t *) {
                        LC32TrackGuestAudioPlayer(obj);
                        LC32LogGuestAudio("play", obj);
                    }});
                LC32RegisterHostSelectorHook(p, sel_registerName("playAtTime:"),
                    {nullptr, [](id obj, const uint64_t *) {
                        LC32TrackGuestAudioPlayer(obj);
                        LC32LogGuestAudio("playAtTime", obj);
                    }});
                LC32RegisterHostSelectorHook(p, @selector(stop), {nullptr,
                    [](id obj, const uint64_t *) {
                        LC32UntrackGuestAudioPlayer(obj);
                        LC32LogGuestAudio("stop", obj);
                    }});
                LC32RegisterHostSelectorHook(p, @selector(pause), {nullptr,
                    [](id obj, const uint64_t *) {
                        LC32UntrackGuestAudioPlayer(obj);
                        LC32LogGuestAudio("pause", obj);
                    }});
                LC32AVAudioPlayerHookInstalled.store(true, std::memory_order_release);
            });
        }
    }
    if(!LC32AVAudioSessionHookInstalled.load(std::memory_order_acquire)) {
        if(Class s = objc_getClass("AVAudioSession")) {
            std::call_once(LC32AVAudioSessionHookOnce, [s] {
                const struct { SEL original; const char *name; IMP imp; } flags[] = {
                    {@selector(isOtherAudioPlaying), "lc32_guestIsOtherAudioPlaying",
                        (IMP)LC32GuestIsOtherAudioPlaying},
                    {@selector(secondaryAudioShouldBeSilencedHint),
                        "lc32_guestSecondaryAudioSilenced",
                        (IMP)LC32GuestSecondaryAudioSilenced},
                };
                for(const auto &flag : flags) {
                    const SEL replacement = sel_registerName(flag.name);
                    class_addMethod(s, replacement, flag.imp, "B16@0:8");
                    LC32RegisterHostSelectorHook(s, flag.original,
                        {replacement, nullptr});
                }
                LC32RegisterHostSelectorHook(s, @selector(setCategory:error:),
                    {nullptr, [](id obj, const uint64_t *) {
                        LC32LogGuestAudio("setCategory", obj); }});
                const struct { SEL original; const char *name; IMP imp; } activeHooks[] = {
                    {@selector(setActive:error:), "lc32_guestSetActive:error:",
                        (IMP)LC32GuestAudioSessionSetActive},
                    {sel_registerName("setActive:withOptions:error:"),
                        "lc32_guestSetActive:withOptions:error:",
                        (IMP)LC32GuestAudioSessionSetActiveWithOptions},
                    {sel_registerName("setActive:withFlags:error:"),
                        "lc32_guestSetActive:withFlags:error:",
                        (IMP)LC32GuestAudioSessionSetActiveWithFlags},
                };
                for(const auto &hook : activeHooks) {
                    if(Method m = class_getInstanceMethod(s, hook.original)) {
                        const SEL replacement = sel_registerName(hook.name);
                        class_addMethod(s, replacement, hook.imp,
                            method_getTypeEncoding(m));
                        LC32RegisterHostSelectorHook(s, hook.original,
                            {replacement, nullptr});
                    }
                }
                LC32AVAudioSessionHookInstalled.store(true, std::memory_order_release);
            });
        }
    }
}

@interface LC32GuestMusicPlayerHooks : NSObject
@end
@implementation LC32GuestMusicPlayerHooks
+ (void)load {
    _dyld_register_func_for_add_image(LC32InstallGuestMusicPlayerHooks);
}
@end

extern "C" NSInteger LC32UIKitPortraitHostedStatusBarOrientation(void);
extern "C" bool LC32UIKitControllerIsInPortraitHostedCanvas(UIViewController *);
extern "C" uint32_t LC32GetGuestExecutableSDKVersion(void);
extern "C" bool LC32UIKitGuestKeepsStatusBarHidden(void);
extern "C" bool LC32UIKitGuestStatusBarOrientationIsCosmetic(UIWindow *);
extern "C" bool LC32UIKitRootlessStatusBarOrientationFollowsGuest(UIWindow *);
extern "C" bool LC32UIKitHostedStatusBarOrientationFollowsGuest(UIWindow *);
extern "C" void LC32UIKitPortraitHostedSideChanged(UIInterfaceOrientation);
extern "C" void LC32RefitPortraitPhoneCanvasWindowNow(UIWindow *);
extern "C" void LC32RefitPortraitPhoneCanvasWindowLater(UIWindow *);

// Weak reference. Production builds this file without ARC; the
// compatibility-switch test builds it with ARC.
#if __has_feature(objc_arc)
static __weak id LC32GuestKeyWindow;
static void LC32StoreGuestKeyWindow(id window) { LC32GuestKeyWindow = window; }
static id LC32LoadGuestKeyWindow(void) { return LC32GuestKeyWindow; }
#else
static id LC32GuestKeyWindow;
static void LC32StoreGuestKeyWindow(id window) {
    objc_storeWeak(&LC32GuestKeyWindow, window);
}
static id LC32LoadGuestKeyWindow(void) {
    return objc_loadWeak(&LC32GuestKeyWindow);
}
#endif
// See LC32UIKitGuestStatusBarOrientationIsCosmetic: the side the guest set
// without turning the scene (0 = none).
static std::atomic<long> LC32GuestCosmeticStatusBarOrientation{0};

extern "C" void LC32GuestNoteWindowRootControllerChanged(UIWindow *window) {
    if(!window || !LC32GuestCosmeticStatusBarOrientation.load()) return;
    UIWindow *guestKey = (UIWindow *)LC32LoadGuestKeyWindow();
    if(guestKey == window &&
            !LC32UIKitGuestStatusBarOrientationIsCosmetic(window)) {
        LC32GuestCosmeticStatusBarOrientation.store(0);
    }
}
// ModernPhoneCanvas.mm (the letterboxed screen of an SDK 8+ guest).
extern "C" void LC32UIKitModernCanvasGuestMadeKey(UIWindow *window);
extern "C" void LC32UIKitModernCanvasNoteStatusBarHidden(bool hidden);

// See LC32UIKitRootlessStatusBarOrientationFollowsGuest: the landscape side a
// rootless canvas game last set (0 = none).
static std::atomic<long> LC32GuestRootlessStatusBarOrientation{0};

@interface LC32GuestKeyWindowHooks : NSObject
@end
@implementation LC32GuestKeyWindowHooks
+ (void)load {
    // Only the game's own calls reach these, never the hosting app's.
    auto madeKey = [](id window, const uint64_t *) {
        LC32StoreGuestKeyWindow(window);
        if(LC32GuestCosmeticStatusBarOrientation.load() &&
                !LC32UIKitGuestStatusBarOrientationIsCosmetic(window)) {
            LC32GuestCosmeticStatusBarOrientation.store(0);
        }
        LC32UIKitModernCanvasGuestMadeKey(window);
    };
    LC32RegisterHostSelectorHook(UIWindow.class,
        @selector(makeKeyAndVisible), {nullptr, madeKey});
    LC32RegisterHostSelectorHook(UIWindow.class,
        @selector(makeKeyWindow), {nullptr, madeKey});
    for(Class cls : {UITextField.class, UITextView.class})
        LC32RegisterHostSelectorHook(cls, @selector(becomeFirstResponder),
            {@selector(lc32_guestBecomeFirstResponder), nullptr});
}
@end

@interface UIView (LC32GuestKeyWindowEditing)
- (BOOL)lc32_guestBecomeFirstResponder;
@end

@implementation UIView (LC32GuestKeyWindowEditing)
// Text input only reaches the key window. A game window that the hosting
// app's own window displaced would get no keyboard, so make it key first,
// as tapping the game would.
- (BOOL)lc32_guestBecomeFirstResponder {
    UIWindow *window = self.window;
    if(window && !window.isKeyWindow) [window makeKeyWindow];
    const SEL original = @selector(becomeFirstResponder);
    using Become = BOOL (*)(id, SEL);
    return ((Become)LC32NativeHostMethod(self, original))(self, original);
}
@end

extern "C" long LC32UIKitLandscapeLaunchStatusBarOrientation(void);
extern "C" long LC32UIKitClassicIPadUprightSide(UIWindow *guestKeyWindow,
                                                long guestSide);
// UIKit.mm: turn the game's window to a new side it set (see
// LC32UIKitRootlessStatusBarOrientationFollowsGuest).
extern "C" void LC32UIKitGuestStatusBarSideChanged(UIWindow *keyWindow);

@interface UIApplication (LC32GuestStatusBarOrientation)
- (UIInterfaceOrientation)lc32_guestStatusBarOrientation;
- (void)lc32_guestSetStatusBarOrientation:(UIInterfaceOrientation)orientation;
- (void)lc32_guestSetStatusBarOrientation:(UIInterfaceOrientation)orientation
                                 animated:(BOOL)animated;
- (void)lc32_guestSetStatusBarHidden:(BOOL)hidden animated:(BOOL)animated;
- (void)lc32_guestSetStatusBarHidden:(BOOL)hidden;
- (void)lc32_guestSetStatusBarHidden:(BOOL)hidden
                       withAnimation:(UIStatusBarAnimation)animation;
- (UIWindow *)lc32_guestKeyWindow;
@end

@implementation UIApplication (LC32GuestStatusBarOrientation)
+ (void)load {
    LC32RegisterHostSelectorHook(self, @selector(statusBarOrientation),
        {@selector(lc32_guestStatusBarOrientation), nullptr});
    LC32RegisterHostSelectorHook(self, @selector(setStatusBarOrientation:),
        {@selector(lc32_guestSetStatusBarOrientation:), nullptr});
    LC32RegisterHostSelectorHook(self,
        @selector(setStatusBarOrientation:animated:),
        {@selector(lc32_guestSetStatusBarOrientation:animated:), nullptr});
    LC32RegisterHostSelectorHook(self, @selector(setStatusBarHidden:animated:),
        {@selector(lc32_guestSetStatusBarHidden:animated:), nullptr});
    LC32RegisterHostSelectorHook(self, @selector(setStatusBarHidden:),
        {@selector(lc32_guestSetStatusBarHidden:), nullptr});
    LC32RegisterHostSelectorHook(self,
        @selector(setStatusBarHidden:withAnimation:),
        {@selector(lc32_guestSetStatusBarHidden:withAnimation:), nullptr});
    LC32RegisterHostSelectorHook(self, @selector(keyWindow),
        {@selector(lc32_guestKeyWindow), nullptr});
}

// iPhone OS games reach their UI through keyWindow (Zenonia 5 adds its
// nickname UITextField to keyWindow.rootViewController.view and messages
// that controller). In a hosting app the process-wide key window can be nil
// or one of the host's own windows, which leaves such views outside the game
// or sends game selectors to a host controller. Answer with the window the
// game itself last made key while it is still on screen.
- (UIWindow *)lc32_guestKeyWindow {
    const SEL original = @selector(keyWindow);
    using GetWindow = UIWindow *(*)(id, SEL);
    UIWindow *key =
        ((GetWindow)LC32NativeHostMethod(self, original))(self, original);
    UIWindow *guestKey = LC32LoadGuestKeyWindow();
    if(!guestKey || guestKey == key || guestKey.hidden || !guestKey.windowScene)
        return key;
    static BOOL logged;
    if(!logged) {
        logged = YES;
        fprintf(stderr, "LC32: guest keyWindow is %p, not %p\n", guestKey, key);
    }
    return guestKey;
}

// The game's landscape status bar would only appear as a portrait strip over
// its sideways canvas, and showing it re-lays out the scaled game window (pause
// menus toggle it). Keep it hidden while the game is shown that way, and for
// an iPhone game on an iPad's phone canvas (LC32UIKitGuestKeepsStatusBarHidden).
// A rootless portrait window whose game set a landscape side (H.A.W.X) draws
// sideways in a portrait scene too.
static bool LC32GuestStatusBarStaysHidden(void) {
    return LC32UIKitPortraitHostedStatusBarOrientation() ||
        LC32UIKitGuestKeepsStatusBarHidden() ||
        (UIInterfaceOrientationIsLandscape((UIInterfaceOrientation)
            LC32GuestCosmeticStatusBarOrientation.load()) &&
         LC32UIKitGuestStatusBarOrientationIsCosmetic(
            (UIWindow *)LC32LoadGuestKeyWindow()));
}

// iPhone OS left an app's window alone when its status bar came or went.
// UIKit now moves the window's top edge to the bar's bottom edge (or to the
// top of the screen once it is hidden) and keeps the bottom edge, which pulls
// the centered portrait phone canvas to that end of the screen until the next
// device turn. Center it again, now and after UIKit's own deferred layout.
static void LC32GuestStatusBarVisibilityChanged(void) {
    UIWindow *window = (UIWindow *)LC32LoadGuestKeyWindow();
    if(pthread_main_np()) LC32RefitPortraitPhoneCanvasWindowNow(window);
    LC32RefitPortraitPhoneCanvasWindowLater(window);
}

/* iPhone OS games may change the status bar from their own game thread:
 * Asphalt 4 shows it as its pause menu opens and sets its side, both from the
 * render loop. UIKit's update then animates and walks the scene's windows off
 * the main thread, and afterwards the scene dropped every touch (the pause
 * menu never answered). Run guest calls made on other threads on the main
 * queue, in the order made, as the UIAlertView -show hook does. */
/* Every guest request bumps its property's generation (any thread); a
 * queued one is dropped once a newer request for the same property was made,
 * so a call the game makes on the main thread meanwhile is not undone. */
static std::atomic<uint64_t> LC32GuestStatusBarHiddenGeneration{0};
static std::atomic<uint64_t> LC32GuestStatusBarOrientationGeneration{0};
static bool LC32GuestStatusBarCallOnMainQueue(
        std::atomic<uint64_t> &generation, void (^call)(void)) {
    const uint64_t mine = generation.fetch_add(1) + 1;
    if(pthread_main_np()) return false;
    dispatch_async(dispatch_get_main_queue(), ^{
        if(generation.load() == mine) call();
    });
    return true;
}

- (void)lc32_guestSetStatusBarHidden:(BOOL)hidden animated:(BOOL)animated {
    if(LC32GuestStatusBarCallOnMainQueue(LC32GuestStatusBarHiddenGeneration, ^{
            [self lc32_guestSetStatusBarHidden:hidden animated:animated];
        })) return;
    LC32UIKitModernCanvasNoteStatusBarHidden(hidden);
    if(LC32GuestStatusBarStaysHidden()) hidden = YES;
    const SEL original = @selector(setStatusBarHidden:animated:);
    using SetHidden = void (*)(id, SEL, BOOL, BOOL);
    ((SetHidden)LC32NativeHostMethod(self, original))(
        self, original, hidden, animated);
    LC32GuestStatusBarVisibilityChanged();
}

- (void)lc32_guestSetStatusBarHidden:(BOOL)hidden {
    if(LC32GuestStatusBarCallOnMainQueue(LC32GuestStatusBarHiddenGeneration, ^{
            [self lc32_guestSetStatusBarHidden:hidden];
        })) return;
    LC32UIKitModernCanvasNoteStatusBarHidden(hidden);
    if(LC32GuestStatusBarStaysHidden()) hidden = YES;
    const SEL original = @selector(setStatusBarHidden:);
    using SetHidden = void (*)(id, SEL, BOOL);
    ((SetHidden)LC32NativeHostMethod(self, original))(self, original, hidden);
    LC32GuestStatusBarVisibilityChanged();
}

- (void)lc32_guestSetStatusBarHidden:(BOOL)hidden
                       withAnimation:(UIStatusBarAnimation)animation {
    if(LC32GuestStatusBarCallOnMainQueue(LC32GuestStatusBarHiddenGeneration, ^{
            [self lc32_guestSetStatusBarHidden:hidden withAnimation:animation];
        })) return;
    LC32UIKitModernCanvasNoteStatusBarHidden(hidden);
    if(LC32GuestStatusBarStaysHidden()) hidden = YES;
    const SEL original = @selector(setStatusBarHidden:withAnimation:);
    using SetHidden = void (*)(id, SEL, BOOL, UIStatusBarAnimation);
    ((SetHidden)LC32NativeHostMethod(self, original))(
        self, original, hidden, animation);
    LC32GuestStatusBarVisibilityChanged();
}

static bool LC32GuestKeepStatusBarOrientationCosmetic(
        UIInterfaceOrientation orientation) {
    if(orientation < UIInterfaceOrientationPortrait ||
       orientation > UIInterfaceOrientationLandscapeLeft) return false;
    if(!LC32UIKitGuestStatusBarOrientationIsCosmetic(
            (UIWindow *)LC32LoadGuestKeyWindow())) return false;
    if(LC32GuestCosmeticStatusBarOrientation.exchange(orientation) !=
            orientation) {
        fprintf(stderr, "LC32: guest status bar orientation %ld kept "
            "guest-only (portrait rootless window)\n", (long)orientation);
    }
    return true;
}

// See LC32UIKitRootlessStatusBarOrientationFollowsGuest. The gate reads the
// window's root controller, so evaluate it on the main thread only; game
// threads (render loops) reuse the last main-thread answer.
static std::atomic<bool> LC32GuestRootlessStatusBarGateOpen{false};
static bool LC32GuestRootlessStatusBarGate(void) {
    if(!pthread_main_np()) return LC32GuestRootlessStatusBarGateOpen.load();
    const bool open = LC32UIKitRootlessStatusBarOrientationFollowsGuest(
        (UIWindow *)LC32LoadGuestKeyWindow());
    LC32GuestRootlessStatusBarGateOpen.store(open);
    return open;
}

// UIKit.mm (window placement): the landscape side the game last set.
extern "C" long LC32UIKitGuestRootlessStatusBarSide(void) {
    return LC32GuestRootlessStatusBarOrientation.load();
}

// Portrait-hosted, the same game turns its own sideways picture (9mm): make
// the latest side it set the hosted side. Main thread only (the gate reads
// the window's root); the getter retries there, e.g. after a movie root.
static void LC32GuestSyncHostedStatusBarOrientation(void) {
    if(!pthread_main_np()) return;
    const long side = LC32GuestRootlessStatusBarOrientation.load();
    const NSInteger hosted = LC32UIKitPortraitHostedStatusBarOrientation();
    if(!side || !hosted || hosted == side ||
            !LC32UIKitHostedStatusBarOrientationFollowsGuest(
                (UIWindow *)LC32LoadGuestKeyWindow())) return;
    LC32UIKitPortraitHostedSideChanged((UIInterfaceOrientation)side);
    fprintf(stderr, "LC32: guest status bar orientation %ld "
        "(portrait-hosted rootless window, hosted side follows)\n", side);
}

// Every landscape side the game sets is kept, also while the gate is closed
// (a movie root), so the side reported once it opens is the latest one. The
// native setter still runs; it only no longer decides what the game reads.
static void LC32GuestNoteRootlessStatusBarOrientation(
        UIInterfaceOrientation orientation) {
    if(!UIInterfaceOrientationIsLandscape(orientation)) return;
    const long previous =
        LC32GuestRootlessStatusBarOrientation.exchange(orientation);
    if(previous != orientation && LC32GuestRootlessStatusBarGate()) {
        fprintf(stderr, "LC32: guest status bar orientation %ld "
            "(rootless window, reported back to the game)\n",
            (long)orientation);
    }
    /* Off the main thread the gate may not be known yet; the refit asks it
     * again on the main thread. */
    if(previous != orientation)
        LC32UIKitGuestStatusBarSideChanged(
            (UIWindow *)LC32LoadGuestKeyWindow());
    LC32GuestSyncHostedStatusBarOrientation();
}

/* On modern scene-based iOS/iPadOS, -[UIApplication setStatusBarOrientation:]
 * cannot change the scene's statusBarOrientation when the host disagrees (e.g.
 * an iPad held upright or a scene whose statusBarOrientation differs from the
 * guest's landscape side), yet UIKit still delivers
 * application:didChangeStatusBarOrientation: every time it sees
 * native != requested. Apps whose didChangeStatusBarOrientation: re-applies
 * setStatusBarOrientation: (Starfront Collision HD's setOrientationHelper:)
 * then spin at ~10 kHz on the main thread. On iPhone OS 2-12, setting the
 * orientation that was already set was a no-op; suppress identical repeated
 * native forwards while native statusBarOrientation has not changed. */
static UIInterfaceOrientation LC32GuestLastForwardedStatusBarOrientation =
    UIInterfaceOrientationUnknown;
static UIInterfaceOrientation LC32GuestLastNativeStatusBarOrientation =
    UIInterfaceOrientationUnknown;

static bool LC32GuestShouldForwardStatusBarOrientation(
        UIApplication *application, UIInterfaceOrientation orientation,
        UIInterfaceOrientation *nativeOut) {
    const SEL getSel = @selector(statusBarOrientation);
    using GetOrientation = UIInterfaceOrientation (*)(id, SEL);
    const UIInterfaceOrientation native =
        ((GetOrientation)LC32NativeHostMethod(application, getSel))(
            application, getSel);
    if(nativeOut) *nativeOut = native;
    if(orientation < UIInterfaceOrientationPortrait ||
            orientation > UIInterfaceOrientationLandscapeLeft) {
        return true;
    }
    if(orientation == LC32GuestLastForwardedStatusBarOrientation &&
            native == LC32GuestLastNativeStatusBarOrientation) {
        return false;
    }
    LC32GuestLastForwardedStatusBarOrientation = orientation;
    LC32GuestLastNativeStatusBarOrientation = native;
    return true;
}

static void LC32GuestFinishForwardStatusBarOrientation(
        UIApplication *application) {
    const SEL getSel = @selector(statusBarOrientation);
    using GetOrientation = UIInterfaceOrientation (*)(id, SEL);
    LC32GuestLastNativeStatusBarOrientation =
        ((GetOrientation)LC32NativeHostMethod(application, getSel))(
            application, getSel);
}

- (void)lc32_guestSetStatusBarOrientation:(UIInterfaceOrientation)orientation {
    if(LC32GuestKeepStatusBarOrientationCosmetic(orientation)) return;
    LC32GuestNoteRootlessStatusBarOrientation(orientation);
    // The side the game reads back is recorded above; only UIKit's own
    // setter moves to the main queue.
    void (^set)(void) = ^{
        if(!LC32GuestShouldForwardStatusBarOrientation(
                self, orientation, nullptr)) return;
        const SEL original = @selector(setStatusBarOrientation:);
        using SetOrientation = void (*)(id, SEL, UIInterfaceOrientation);
        ((SetOrientation)LC32NativeHostMethod(self, original))(
            self, original, orientation);
        LC32GuestFinishForwardStatusBarOrientation(self);
    };
    if(!LC32GuestStatusBarCallOnMainQueue(
            LC32GuestStatusBarOrientationGeneration, set)) set();
}

- (void)lc32_guestSetStatusBarOrientation:(UIInterfaceOrientation)orientation
                                 animated:(BOOL)animated {
    if(LC32GuestKeepStatusBarOrientationCosmetic(orientation)) return;
    LC32GuestNoteRootlessStatusBarOrientation(orientation);
    void (^set)(void) = ^{
        if(!LC32GuestShouldForwardStatusBarOrientation(
                self, orientation, nullptr)) return;
        const SEL original = @selector(setStatusBarOrientation:animated:);
        using SetOrientation = void (*)(id, SEL, UIInterfaceOrientation, BOOL);
        ((SetOrientation)LC32NativeHostMethod(self, original))(
            self, original, orientation, animated);
        LC32GuestFinishForwardStatusBarOrientation(self);
    };
    if(!LC32GuestStatusBarCallOnMainQueue(
            LC32GuestStatusBarOrientationGeneration, set)) set();
}

- (UIInterfaceOrientation)lc32_guestStatusBarOrientation {
    // A landscape game shown sideways in a portrait scene converts its touches
    // with this; report its landscape side as iPhone OS did. UIKit's own reads
    // are unaffected.
    LC32GuestSyncHostedStatusBarOrientation();
    const NSInteger hosted = LC32UIKitPortraitHostedStatusBarOrientation();
    if(hosted) return (UIInterfaceOrientation)hosted;
    const long cosmetic = LC32GuestCosmeticStatusBarOrientation.load();
    if(cosmetic) {
        if(!pthread_main_np() ||
                LC32UIKitGuestStatusBarOrientationIsCosmetic(
                    (UIWindow *)LC32LoadGuestKeyWindow()))
            return (UIInterfaceOrientation)cosmetic;
        LC32GuestCosmeticStatusBarOrientation.store(0);
    }
    const long rootlessSide = LC32GuestRootlessStatusBarOrientation.load();
    if(rootlessSide && LC32GuestRootlessStatusBarGate())
        return (UIInterfaceOrientation)rootlessSide;
    if(const long upright = LC32UIKitClassicIPadUprightSide(
            (UIWindow *)LC32LoadGuestKeyWindow(), rootlessSide))
        return (UIInterfaceOrientation)upright;
    if(const long launchSide = LC32UIKitLandscapeLaunchStatusBarOrientation())
        return (UIInterfaceOrientation)launchSide;
    const SEL original = @selector(statusBarOrientation);
    using GetOrientation = UIInterfaceOrientation (*)(id, SEL);
    return ((GetOrientation)LC32NativeHostMethod(self, original))(self, original);
}
@end

/*
 * Before iOS 8 a controller whose view is in no window yet answered with the
 * application's orientation, and a root controller shown landscape answered
 * with that landscape side. Modern UIKit asks the scene, which stays portrait
 * for a landscape game started upright. Unity 4 sizes its surface from its
 * splash controller, in the window and landscape, and then from the in-game
 * one, not shown yet: told portrait, it went back to a portrait surface while
 * the first scene laid out its controls (Honkai Gakuen: zoomed and cut off).
 * Likewise, a GLKViewController inside a portrait-hosted canvas container
 * (Modern Command: leGLViewController) swaps its portrait view.frame size to
 * landscape only when interfaceOrientation is landscape; told portrait, it
 * ignored the resize and left the renderer stretched and zoomed at 320x480.
 */
@interface UIViewController (LC32GuestInterfaceOrientation)
- (UIInterfaceOrientation)lc32_guestInterfaceOrientation;
@end
@implementation UIViewController (LC32GuestInterfaceOrientation)
+ (void)load {
    LC32RegisterHostSelectorHook(self, @selector(interfaceOrientation),
        {@selector(lc32_guestInterfaceOrientation), nullptr});
}

- (UIInterfaceOrientation)lc32_guestInterfaceOrientation {
    const SEL original = @selector(interfaceOrientation);
    using GetOrientation = UIInterfaceOrientation (*)(id, SEL);
    const UIInterfaceOrientation native = ((GetOrientation)
        LC32NativeHostMethod(self, original))(self, original);
    const uint32_t sdk = LC32GetGuestExecutableSDKVersion();
    if(!pthread_main_np() || UIInterfaceOrientationIsLandscape(native) ||
            sdk < 0x60000 || sdk >= 0x80000) return native;
    const NSInteger hosted = LC32UIKitPortraitHostedStatusBarOrientation();
    if(!hosted) return native;
    // UIKit's own getters: nothing here may run guest overrides.
    using ObjectGetter = id (*)(id, SEL);
    const auto get = [](Class cls, id object, SEL selector) -> id {
        return ((ObjectGetter)class_getMethodImplementation(cls, selector))(
            object, selector);
    };
    if(get(UIViewController.class, self, @selector(presentingViewController)))
        return native;
    if(LC32UIKitControllerIsInPortraitHostedCanvas(self))
        return (UIInterfaceOrientation)hosted;
    if(get(UIViewController.class, self, @selector(parentViewController)))
        return native;
    UIView *view = get(UIViewController.class, self, @selector(viewIfLoaded));
    if(view && get(UIView.class, view, @selector(window))) return native;
    return (UIInterfaceOrientation)hosted;
}
@end

static CGAffineTransform LC32GuestNativeViewTransform(UIView *view) {
    using Getter = CGAffineTransform (*)(id, SEL);
    static Getter getter = reinterpret_cast<Getter>(
        class_getMethodImplementation(UIView.class, @selector(transform)));
    return view ? getter(view, @selector(transform))
                : CGAffineTransformIdentity;
}

extern "C" NSInteger LC32UIKitTurnedPhoneCanvasSide(UIWindow *window);

/*
 * iPhone OS autorotated a landscape game to the side the device was held in,
 * so games converted touches from UIDevice.orientation (Death Rally's
 * didRotate: picks its window-to-game touch mapping from it and ignores flat,
 * portrait and unknown readings). Here the picture is turned once, while the
 * device can be flat, rotation-locked or untracked, and that game keeps its
 * default mapping, which mirrors touches across the screen diagonal. For
 * pre-iOS-8 guests, answer a non-landscape reading with the landscape side
 * the game window is actually turned to; real landscape readings pass through.
 */
static UIDeviceOrientation LC32GuestDisplayedLandscapeDevice(void) {
    UIWindow *window = [UIApplication.sharedApplication
        lc32_guestKeyWindow];
    if(!window) return UIDeviceOrientationUnknown;
    // Interface LandscapeRight (3) is device LandscapeLeft (3), and 4 is 4.
    const NSInteger canvasSide = LC32UIKitTurnedPhoneCanvasSide(window);
    if(canvasSide) return (UIDeviceOrientation)canvasSide;
    UIView *root = window.rootViewController.view;
    if(!root || root.superview == nil) root = window.subviews.firstObject;
    if(root) {
        const CGAffineTransform turn = LC32GuestNativeViewTransform(root);
        // UIKit turns the root by +pi/2 for interface LandscapeRight (device
        // LandscapeLeft, both 3) and by -pi/2 for LandscapeLeft (both 4).
        if(turn.b > 0.5 && fabs(turn.a) < 0.5) return UIDeviceOrientationLandscapeLeft;
        if(turn.b < -0.5 && fabs(turn.a) < 0.5) return UIDeviceOrientationLandscapeRight;
    }
    const UIInterfaceOrientation side =
        [UIApplication.sharedApplication lc32_guestStatusBarOrientation];
    if(UIInterfaceOrientationIsLandscape(side)) return (UIDeviceOrientation)side;
    return UIDeviceOrientationUnknown;
}

static std::atomic<long> LC32GuestReportedDeviceOrientation{-1};
extern "C" bool LC32UIKitGuestFixedCanvasDeviceOrientation(UIDeviceOrientation *);
extern "C" bool LC32UIKitGuestDeclaresLandscapeOnly(void);
static std::atomic<bool> LC32GuestDeviceRecheckScheduled{false};

static void LC32ScheduleGuestDeviceOrientationRecheck(void);

/* The launch-side pin is for a rootless window iOS 6/7 never turned (Modern
 * Combat 4 flips its own picture). A root controller in the phone canvas
 * container was turned with the device, and the canvas follows the phone to
 * either landscape side: Death Rally picks its touch mapping from
 * UIDevice.orientation, so pinning it mirrored every touch once the phone
 * was turned to the other side. */
static bool LC32GuestKeyWindowShowsTurnedPhoneCanvas(void) {
    if(!NSThread.isMainThread) return false;
    UIWindow *window = [UIApplication.sharedApplication lc32_guestKeyWindow];
    return window && LC32UIKitTurnedPhoneCanvasSide(window) != 0;
}

static UIDeviceOrientation LC32GuestDeviceOrientation(id device, SEL) {
    const SEL original = @selector(orientation);
    const UIDeviceOrientation native = ((UIDeviceOrientation (*)(id, SEL))
        LC32NativeHostMethod(device, original))(device, original);
    UIDeviceOrientation pinned;
    if(LC32UIKitGuestFixedCanvasDeviceOrientation(&pinned) &&
            !LC32GuestKeyWindowShowsTurnedPhoneCanvas()) {
        if(LC32GuestReportedDeviceOrientation.exchange(pinned) != pinned) {
            fprintf(stderr, "LC32: guest UIDevice orientation %ld -> %ld "
                "(fixed canvas launch side)\n", (long)native, (long)pinned);
        }
        return pinned;
    }
    /* SDK 8+ guests keep native readings unless they are landscape-only.
     * Adobe AIR 16 (Airship 2iOs) stores the first orientation
     * notification as its launch side and then turns its own view from that
     * side to landscape inside our already-landscape canvas window; a
     * portrait reading at launch left the picture turned and clipped. */
    if((LC32GetGuestExecutableSDKVersion() >= 0x80000 &&
                !LC32UIKitGuestDeclaresLandscapeOnly()) ||
            UIDeviceOrientationIsLandscape(native) || !NSThread.isMainThread) {
        return native;
    }
    const UIDeviceOrientation displayed = LC32GuestDisplayedLandscapeDevice();
    if(!UIDeviceOrientationIsLandscape(displayed)) return native;
    if(LC32GuestReportedDeviceOrientation.exchange(displayed) != displayed) {
        fprintf(stderr, "LC32: guest UIDevice orientation %ld -> %ld "
            "(displayed landscape side)\n", (long)native, (long)displayed);
    }
    LC32ScheduleGuestDeviceOrientationRecheck();
    return displayed;
}

/* The game may read the orientation before UIKit turns its window. Check
 * again shortly afterwards and, if the side it was given is no longer the
 * displayed one, let it read the orientation again. */
static void LC32ScheduleGuestDeviceOrientationRecheck(void) {
    if(LC32GuestDeviceRecheckScheduled.exchange(true)) return;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC),
            dispatch_get_main_queue(), ^{
        LC32GuestDeviceRecheckScheduled = false;
        const UIDeviceOrientation native = ((UIDeviceOrientation (*)(id, SEL))
            LC32NativeHostMethod(UIDevice.currentDevice, @selector(orientation)))(
            UIDevice.currentDevice, @selector(orientation));
        if(UIDeviceOrientationIsLandscape(native)) return;
        const UIDeviceOrientation displayed =
            LC32GuestDisplayedLandscapeDevice();
        if(!UIDeviceOrientationIsLandscape(displayed) ||
                displayed == LC32GuestReportedDeviceOrientation.load()) return;
        [NSNotificationCenter.defaultCenter
            postNotificationName:UIDeviceOrientationDidChangeNotification
            object:UIDevice.currentDevice];
    });
}

@interface LC32GuestDeviceOrientationHooks : NSObject
@end
@implementation LC32GuestDeviceOrientationHooks
+ (void)load {
    LC32RegisterHostSelectorHook(UIDevice.class, @selector(orientation),
        {@selector(lc32_guestOrientation), nullptr});
    LC32RegisterHostSelectorHook(UIDevice.class,
        @selector(beginGeneratingDeviceOrientationNotifications),
        {@selector(lc32_guestBeginGeneratingDeviceOrientationNotifications),
         nullptr});
}
@end

@interface UIDevice (LC32GuestDeviceOrientation)
- (UIDeviceOrientation)lc32_guestOrientation;
- (void)lc32_guestBeginGeneratingDeviceOrientationNotifications;
@end
@implementation UIDevice (LC32GuestDeviceOrientation)
- (UIDeviceOrientation)lc32_guestOrientation {
    return LC32GuestDeviceOrientation(self, @selector(orientation));
}

/*
 * iPhone OS started a process with the device orientation unknown, so the
 * first reading after -beginGeneratingDeviceOrientationNotifications arrived
 * as a UIDeviceOrientationDidChangeNotification. Games took their landscape
 * side from it. Gangstar Rio's glf input turns gameplay and cutscene touches
 * only by the side such a notification gave it; current iOS already knows the
 * orientation when the game starts and posts nothing until the device turns,
 * so on the Retina iPad screen its cutscene Skip button never received a
 * turned touch. Post that first notification once for pre-iOS-8 guests.
 */
- (void)lc32_guestBeginGeneratingDeviceOrientationNotifications {
    const SEL original = @selector(beginGeneratingDeviceOrientationNotifications);
    ((void (*)(id, SEL))LC32NativeHostMethod(self, original))(self, original);
    if(LC32GetGuestExecutableSDKVersion() >= 0x80000) return;
    static std::atomic<bool> posted{false};
    if(posted.exchange(true)) return;
    /* After the caller has also registered its observer (usually next). */
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC / 2),
            dispatch_get_main_queue(), ^{
        fprintf(stderr, "LC32: first device orientation notification "
            "posted for the guest\n");
        [NSNotificationCenter.defaultCenter
            postNotificationName:UIDeviceOrientationDidChangeNotification
            object:UIDevice.currentDevice];
    });
}
@end

/*
 * iPadOS tells an iPhone-only application that it runs on a phone, and such
 * games ship iPhone art only. Cut the Rope 2.4.3 keeps its sister iPad
 * build's branches: given the iPad idiom on a 2x screen it drew its Korean
 * text at twice the size, over the edges of its buttons and the screen.
 */
extern "C" bool LC32UIKitGuestIsPhoneAppOnPad(void);

@interface UIDevice (LC32GuestInterfaceIdiom)
- (UIUserInterfaceIdiom)lc32_guestUserInterfaceIdiom;
@end
@implementation UIDevice (LC32GuestInterfaceIdiom)
- (UIUserInterfaceIdiom)lc32_guestUserInterfaceIdiom {
    const SEL original = @selector(userInterfaceIdiom);
    const UIUserInterfaceIdiom native = ((UIUserInterfaceIdiom (*)(id, SEL))
        LC32NativeHostMethod(self, original))(self, original);
    if(native != UIUserInterfaceIdiomPad || !LC32UIKitGuestIsPhoneAppOnPad())
        return native;
    static std::atomic<bool> logged{false};
    if(!logged.exchange(true)) {
        fprintf(stderr, "LC32: iPhone-only game on an iPad: reporting the "
            "iPhone interface idiom\n");
    }
    return UIUserInterfaceIdiomPhone;
}
@end

@interface LC32GuestInterfaceIdiomHook : NSObject
@end
@implementation LC32GuestInterfaceIdiomHook
+ (void)load {
    LC32RegisterHostSelectorHook(UIDevice.class, @selector(userInterfaceIdiom),
        {@selector(lc32_guestUserInterfaceIdiom), nullptr});
}
@end

#if LC32_UIKIT_COMPATIBILITY
#include <cmath>
#import "LC32LegacyRotation.h"

extern "C" bool LC32UIKitGuestScreenIsLandscapeOnly(void);
extern "C" bool LC32UIKitGuestViewFrameInPortraitWindow(
    UIView *view, CGRect nativeFrame, CGRect *outFrame);

@interface UIView (LC32LandscapeLaunchBounds)
- (CGRect)lc32_guestViewBounds;
- (CGRect)lc32_guestViewFrame;
@end

@implementation UIView (LC32LandscapeLaunchBounds)
/* On full-screen SDK 8+ landscape-only launch (LC32FitLandscapeLaunchWindow),
 * the window starts at the temporary portrait scene size until UIKit turns
 * the scene, while UIScreen.bounds already reports landscape. Keep a root
 * controller's view bounds consistent with UIScreen.bounds during that
 * pre-turn launch window so full-screen views sized from rootView.bounds in
 * didFinishLaunching (e.g. UE3 FMoviePlayerView) get landscape geometry. */
- (CGRect)lc32_guestViewBounds {
    using RectGetter = CGRect (*)(id, SEL);
    const CGRect bounds = ((RectGetter)LC32NativeHostMethod(self,
        @selector(bounds)))(self, @selector(bounds));
    static std::atomic<bool> sceneEnteredLandscape{false};
    if(sceneEnteredLandscape.load(std::memory_order_relaxed) ||
            bounds.size.width >= bounds.size.height ||
            !LC32UIKitGuestScreenIsLandscapeOnly()) {
        return bounds;
    }
    UIScreen *screen = UIScreen.mainScreen;
    const CGRect screenBounds = ((RectGetter)LC32NativeHostMethod(screen,
        @selector(bounds)))(screen, @selector(bounds));
    if(screenBounds.size.width >= screenBounds.size.height) {
        sceneEnteredLandscape.store(true, std::memory_order_relaxed);
        return bounds;
    }
    if(fabs(bounds.size.width - screenBounds.size.width) >= 0.5 ||
            fabs(bounds.size.height - screenBounds.size.height) >= 0.5) {
        return bounds;
    }
    using WindowGetter = UIWindow *(*)(id, SEL);
    UIWindow *window = ((WindowGetter)LC32NativeHostMethod(self,
        @selector(window)))(self, @selector(window));
    if(!window) {
        id keyWindow = LC32LoadGuestKeyWindow();
        if([keyWindow isKindOfClass:UIWindow.class]) {
            window = (UIWindow *)keyWindow;
        }
    }
    if(!window) return bounds;
    using RootGetter = UIViewController *(*)(id, SEL);
    UIViewController *root = ((RootGetter)LC32NativeHostMethod(window,
        @selector(rootViewController)))(window, @selector(rootViewController));
    if(!root) return bounds;
    using BoolGetter = BOOL (*)(id, SEL);
    if(!((BoolGetter)LC32NativeHostMethod(root,
            @selector(isViewLoaded)))(root, @selector(isViewLoaded))) {
        return bounds;
    }
    using ViewGetter = UIView *(*)(id, SEL);
    UIView *rootView = ((ViewGetter)LC32NativeHostMethod(root,
        @selector(view)))(root, @selector(view));
    if(self != rootView) return bounds;
    return CGRectMake(bounds.origin.x, bounds.origin.y,
        screenBounds.size.height, screenBounds.size.width);
}

- (CGRect)lc32_guestViewFrame {
    using RectGetter = CGRect (*)(id, SEL);
    const CGRect frame = ((RectGetter)LC32NativeHostMethod(self,
        @selector(frame)))(self, @selector(frame));
    CGRect guestFrame;
    if(LC32UIKitGuestViewFrameInPortraitWindow(self, frame, &guestFrame)) {
        return guestFrame;
    }
    return frame;
}
@end

@interface LC32GuestViewMutationHooks : NSObject
@end
@implementation LC32GuestViewMutationHooks
+ (void)load {
    LC32RegisterHostSelectorHook(UIView.class, @selector(bounds),
        {@selector(lc32_guestViewBounds), nullptr});
    LC32RegisterHostSelectorHook(UIView.class, @selector(frame),
        {@selector(lc32_guestViewFrame), nullptr});
    // Run after the complete guest setter (including native subclass overrides),
    // never for setters issued by UIKit's own layout or compatibility code.
    auto geometryChanged = [](id view, const uint64_t *) {
        LC32UIKitScheduleLegacyOverlayLayout(view, nil);
    };
    const SEL geometry[] = {@selector(setBounds:), @selector(setCenter:),
        @selector(setFrame:)};
    for(SEL selector : geometry)
        LC32RegisterHostSelectorHook(UIView.class, selector, {nullptr, geometryChanged});
    LC32RegisterHostSelectorHook(UIView.class, @selector(setTransform:),
        {nullptr, [](id view, const uint64_t *) {
            LC32UIKitDidSetGuestTransform(view);
            LC32UIKitScheduleLegacyOverlayLayout(view, nil);
        }});
    LC32RegisterHostSelectorHook(UIView.class, @selector(addSubview:),
        {nullptr, [](id view, const uint64_t *args) {
            LC32UIKitScheduleLegacyOverlayLayout(view, (__bridge id)(void *)(uintptr_t)args[0]);
        }});
    LC32RegisterHostSelectorHook(UIView.class, @selector(setAutoresizingMask:),
        {nullptr, [](id view, const uint64_t *) {
            LC32UIKitDidSetGuestAutoresizingMask(view);
        }});
}
@end
#endif
