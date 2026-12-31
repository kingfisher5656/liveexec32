#import <UIKit/UIKit.h>
#include <CoreMedia/CMTime.h>
#import <CoreVideo/CoreVideo.h>
#import <objc/message.h>
#import <objc/runtime.h>
#include <dispatch/dispatch.h>
#include <dlfcn.h>
#include <mach-o/dyld.h>
#include <atomic>
#include <cmath>
#include <mutex>
#include "LiveExec32Shared.h"
#include "../../include/LC32GameProfile.h"

/* UIKit.mm: a renderer straight in a turned full-screen rootless window. */
extern "C" bool LC32ViewIsInTurnedFullScreenRootlessWindow(UIView *view);
/* UIKit.mm: the fixed portrait canvas window of a landscape phone game. */
extern "C" bool LC32WindowIsLandscapeGamePortraitCanvas(UIWindow *window);
extern "C" UIView *LC32GuestLandscapeCanvasView(UIWindow *window);
extern "C" void LC32UIKitFitClassicIPadWindow(UIWindow *window);
extern "C" UIWindow *LC32UIKitTakePendingWindowAdd(UIView *subview);
extern "C" bool LC32UIKitSetSuppressPendingWindowAddCancel(bool suppress);
/* UIKit.mm: the guest's fixed 320x480 (or 320x568) phone screen, when the
 * game is letterboxed into one. */
extern "C" bool LC32UIKitFixedLandscapePhoneScreen(
    CGRect *bounds, CGRect *applicationFrame);
/* UIKit.mm: Pending while the canvas or the game cannot tell the side yet. */
enum LC32CanvasControllerTurn {
    LC32CanvasControllerTurnNone,
    LC32CanvasControllerTurnPending,
    LC32CanvasControllerTurnApplied,
};
extern "C" LC32CanvasControllerTurn LC32TurnControllerViewInGuestCanvas(
    UIView *view, CGSize contentSize);

/* Where an embedded movie presenter's view was when its movie's dismissal
 * started (see LC32NoteEmbeddedMoviePresenterDismissal). */
@interface LC32EmbeddedPresenterHome : NSObject
@property(nonatomic, weak) UIView *superview;
@property(nonatomic) NSUInteger index;
@property(nonatomic) bool attached;
@end
@implementation LC32EmbeddedPresenterHome
@end

/*
 * On iPhone OS 3.2/4.x, -[MPMoviePlayerViewController initWithContentURL:]
 * started loading the movie by itself. Games such as Gameloft's Starfront
 * wait for MPMoviePlayerLoadStateDidChangeNotification before they present
 * the controller (and never call -play or -prepareToPlay), so on current
 * MediaPlayer their logo/intro movie never starts and the screen stays black.
 *
 * Start loading (and honor shouldAutoplay) the way the old framework did:
 * asynchronously, after the guest has finished configuring the controller.
 *
 * The load-state notification can now arrive before the guest has put its
 * presenting view controller's view into the window (Starfront adds it from a
 * dispatch_async block), and current UIKit then refuses the presentation. Old
 * hosts were slow enough to hide this, so give such a presentation a short
 * grace period for the view to reach a window.
 *
 * Current MediaPlayer also posts MPMoviePlayerPlaybackDidFinishNotification
 * (reason UserExited) some time after the app calls -stop, even when the
 * movie already ended and posted its own DidFinish; iPhone OS 3.x/4.x did
 * not. Starfront observes that notification for every player (object:nil)
 * and stops whichever movie is current, so LOGO's late notification killed
 * the INTRO cinematic that had just been created. Drop DidFinish for a player
 * once the app's -stop has returned (until it is played again), and don't
 * auto-load or present a movie the app has already stopped.
 *
 * Current MediaPlayer also no longer posts PlaybackStateDidChange when an
 * autoplaying movie starts playing (only the paused/stopped transitions).
 * Starfront builds its subtitle overlay, including the intro's Skip button,
 * from that "playing" notification, so post it once per play session when the
 * player is seen playing without one.
 *
 * Starfront also embeds the presenting controller's view in its EAGLView, as
 * iPhone OS 3/4 apps did. Dismissing the movie runs current UIKit's legacy
 * window-controller transition, which gives that view the scene's bounds
 * before it goes back into EAGLView. The view is then a transparent sheet
 * over the game's 320x480 canvas. UIKit forwards one-finger touches from it to
 * EAGLView but not multi-touch, so the two-finger selection box never starts.
 * iPhone OS left an embedded presenter's geometry alone; restore it.
 * The same holds for a renderer placed straight in a rootless window (Unity
 * 3.x, see LC32FitFullScreenRootlessWindow): the transition hands it back
 * turned and landscape-sized, so Unity, which still turns its own content
 * for a portrait view, draws stretched and maps touches wrongly.
 *
 * Old MPMoviePlayerController defaulted shouldAutoplay to YES and started
 * playback by itself once the movie became playable; a presented
 * MPMoviePlayerViewController therefore played without any -play call.
 * Current MediaPlayer defaults it to NO and never autoplays (the property
 * only sets AVPlayer's stall policy). Unity 3.x's Handheld.PlayFullScreenMovie
 * presents such a controller, never calls -play, and holds its game loop until
 * DidFinish, so the app sat on a paused, black movie forever. Restore the old
 * default and play an autoplay movie once it is playable.
 *
 * A controller shown with presentMoviePlayerViewControllerAnimated: also
 * dismissed itself when its movie finished; Unity's movie code only stops and
 * releases it. Current MediaPlayer leaves the dead movie view over the game,
 * and the next movie (Air Mail's upsell) cannot be presented. Dismiss it after
 * DidFinish or the app's -stop unless the app already did.
 */

namespace {
IMP LC32OriginalMoviePlayerViewControllerInit;
IMP LC32OriginalPresentMoviePlayerViewController;
bool LC32LegacyMoviePlayerHookInstalled;
IMP LC32OriginalMoviePlayerStop;
IMP LC32OriginalMoviePlayerPause;
IMP LC32OriginalMoviePlayerPlay;
IMP LC32OriginalMoviePlayerPrepareToPlay;
IMP LC32OriginalMoviePlayerInitWithContentURL;
IMP LC32OriginalMoviePlayerSetContentURL;
IMP LC32OriginalMoviePlayerLoadState;
IMP LC32OriginalPostNotification;
IMP LC32OriginalPostNotificationNameObjectUserInfo;
NSString *LC32MoviePlayerDidFinishName;
const void *LC32MoviePlayerStoppedKey = &LC32MoviePlayerStoppedKey;
const void *LC32MoviePlayerLocalFileKey = &LC32MoviePlayerLocalFileKey;
const void *LC32MoviePlayerPreparedKey = &LC32MoviePlayerPreparedKey;
const void *LC32MoviePlayerOwnedByControllerKey =
    &LC32MoviePlayerOwnedByControllerKey;
const void *LC32MoviePlayerPlayingPostedKey = &LC32MoviePlayerPlayingPostedKey;
const void *LC32MoviePlayerStartedPlayingKey =
    &LC32MoviePlayerStartedPlayingKey;
// Set once a player's DidFinish was delivered (cleared by -play).
const void *LC32MoviePlayerFinishedKey = &LC32MoviePlayerFinishedKey;
const void *LC32MoviePlayerAutoplayedKey = &LC32MoviePlayerAutoplayedKey;
const void *LC32MoviePlayerAutoDismissKey = &LC32MoviePlayerAutoDismissKey;
NSString *LC32MoviePlayerStateChangeName;
std::mutex LC32ActiveMoviePlayersMutex;
NSHashTable *LC32ActiveMoviePlayers;
std::once_flag LC32MovieAppLifecycleObserverOnce;
std::atomic<bool> LC32MovieAppEverActive{false};
std::atomic<bool> LC32MovieAppResigningOrBackground{false};

void LC32TrackActiveMoviePlayer(id player) {
    if(!player) return;
    std::lock_guard<std::mutex> lock(LC32ActiveMoviePlayersMutex);
    if(!LC32ActiveMoviePlayers) {
        LC32ActiveMoviePlayers = [[NSHashTable alloc]
            initWithOptions:NSPointerFunctionsWeakMemory |
                            NSPointerFunctionsObjectPointerPersonality
                   capacity:4];
    }
    [LC32ActiveMoviePlayers addObject:player];
}

void LC32UntrackActiveMoviePlayer(id player) {
    if(!player) return;
    std::lock_guard<std::mutex> lock(LC32ActiveMoviePlayersMutex);
    [LC32ActiveMoviePlayers removeObject:player];
}

void LC32InstallMovieAppLifecycleObservers() {
    std::call_once(LC32MovieAppLifecycleObserverOnce, [] {
        NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
        [center addObserverForName:UIApplicationWillResignActiveNotification
                            object:nil
                             queue:nil
                        usingBlock:^(NSNotification *) {
            LC32MovieAppResigningOrBackground.store(true,
                std::memory_order_release);
        }];
        [center addObserverForName:UIApplicationDidEnterBackgroundNotification
                            object:nil
                             queue:nil
                        usingBlock:^(NSNotification *) {
            LC32MovieAppResigningOrBackground.store(true,
                std::memory_order_release);
        }];
        [center addObserverForName:UIApplicationWillEnterForegroundNotification
                            object:nil
                             queue:nil
                        usingBlock:^(NSNotification *) {
            LC32MovieAppResigningOrBackground.store(false,
                std::memory_order_release);
        }];
        [center addObserverForName:UIApplicationDidBecomeActiveNotification
                            object:nil
                             queue:nil
                        usingBlock:^(NSNotification *) {
            LC32MovieAppEverActive.store(true, std::memory_order_release);
            LC32MovieAppResigningOrBackground.store(false,
                std::memory_order_release);
        }];
    });
}
constexpr int LC32PlayingPollLimit = 50;              // 50 x 100 ms = 5 s
constexpr int64_t LC32PlayingPollDelay = 100 * NSEC_PER_MSEC;
constexpr int LC32PresentRetryLimit = 40;            // 40 x 50 ms = 2 s
constexpr int64_t LC32PresentRetryDelay = 50 * NSEC_PER_MSEC;
const void *LC32EmbeddedPresenterGeometryKey =
    &LC32EmbeddedPresenterGeometryKey;
const void *LC32EmbeddedPresenterHomeKey = &LC32EmbeddedPresenterHomeKey;

struct LC32EmbeddedPresenterGeometry {
    CGRect bounds;
    CGPoint center;
    CGAffineTransform transform;
    // Straight in a turned full-screen window: finish after the transition.
    bool fullScreenWindow;
    // The movie's dismissal has started; an earlier transition back to the
    // presenter (while the movie's presentation waited) must not use it up.
    bool dismissing;
};

/* UIView's and UIViewController's own IMPs: the guest may subclass both, and
 * these run from native UIKit transitions. */
template<typename Result, typename... Arguments>
Result LC32NativeCall(Class owner, id object, SEL selector,
                      Arguments... arguments) {
    using Function = Result (*)(id, SEL, Arguments...);
    return reinterpret_cast<Function>(class_getMethodImplementation(
        owner, selector))(object, selector, arguments...);
}

UIView *LC32NativeViewIfLoaded(UIViewController *controller) {
    return controller ? LC32NativeCall<UIView *>(UIViewController.class,
        controller, @selector(viewIfLoaded)) : nil;
}

UIView *LC32NativeSuperview(UIView *view) {
    return LC32NativeCall<UIView *>(UIView.class, view, @selector(superview));
}

void LC32RecordEmbeddedPresenterGeometry(UIViewController *presenter) {
    UIView *view = LC32NativeViewIfLoaded(presenter);
    if(!view) return;
    UIView *superview = LC32NativeSuperview(view);
    if(!superview || ([superview isKindOfClass:UIWindow.class] &&
            !LC32ViewIsInTurnedFullScreenRootlessWindow(view))) {
        objc_setAssociatedObject(view, LC32EmbeddedPresenterGeometryKey, nil,
            OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(view, LC32EmbeddedPresenterHomeKey, nil,
            OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        return;
    }
    const LC32EmbeddedPresenterGeometry geometry = {
        LC32NativeCall<CGRect>(UIView.class, view, @selector(bounds)),
        LC32NativeCall<CGPoint>(UIView.class, view, @selector(center)),
        LC32NativeCall<CGAffineTransform>(UIView.class, view,
                                          @selector(transform)),
        LC32ViewIsInTurnedFullScreenRootlessWindow(view),
        false,
    };
    objc_setAssociatedObject(view, LC32EmbeddedPresenterGeometryKey,
        [NSValue valueWithBytes:&geometry
                       objCType:@encode(LC32EmbeddedPresenterGeometry)],
        OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(view, LC32EmbeddedPresenterHomeKey, nil,
        OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

/* The dismissal's -[UIWindowController transitionViewDidComplete:...]
 * transplants the presenter's view into the transition view's superview.
 * Starfront's presenter views sit in its EAGLView; on an iPad host that
 * superview is the window, so after each movie a plain view landed above
 * the EAGLView, turned for the scene, and took every touch: its next
 * responder is the window, so nothing reached the game. iPhone OS's
 * dismissal left an embedded presenter's view where it was when the
 * dismissal started: put it back there. A view that was detached then is
 * left to UIKit: its presentation takes some presenters' views out (Modern
 * Combat 4's leaves its GameView) and the dismissal's transplant is what
 * returns them. Returns whether the view is still attached. */
bool LC32ReturnEmbeddedPresenterHome(UIView *view,
                                     LC32EmbeddedPresenterHome *home) {
    UIView *current = LC32NativeSuperview(view);
    UIView *target = home.superview;
    if(!home.attached || !target || current == target) return current != nil;
    NSArray<UIView *> *subviews = LC32NativeCall<NSArray<UIView *> *>(
        UIView.class, target, @selector(subviews));
    const NSInteger index = (NSInteger)MIN(home.index, subviews.count);
    LC32NativeCall<void>(UIView.class, target,
                         @selector(insertSubview:atIndex:), view, index);
    fprintf(stderr, "LC32: movie presenter view put back into %s after the "
        "dismissal moved it to %s\n", object_getClassName(target),
        current ? object_getClassName(current) : "nothing");
    return true;
}

// An animated legacy transition still holds the view.
bool LC32ViewIsInTransitionView(UIView *view) {
    static Class transitionView = NSClassFromString(@"UITransitionView");
    if(!transitionView) return false;
    for(UIView *superview = LC32NativeSuperview(view); superview;
            superview = LC32NativeSuperview(superview)) {
        if([superview isKindOfClass:transitionView]) return true;
    }
    return false;
}

void LC32RestoreEmbeddedPresenterGeometry(UIView *view, bool finished);

/* A record kept for a detached presenter view (see below) waits for UIKit's
 * transplant. If none comes within 2 s (the view stays out, or the
 * transition completed for a container of it), finish then: put a view
 * moved somewhere else back, or drop the records of a view still out, so a
 * later unrelated transition cannot apply them. One check per record, and
 * only while that record is still the view's (the next movie's is not). */
const void *LC32DetachedPresenterExpiryKey = &LC32DetachedPresenterExpiryKey;
void LC32ExpireDetachedPresenterRecord(UIView *view) {
    NSValue *record = objc_getAssociatedObject(
        view, LC32EmbeddedPresenterGeometryKey);
    if(!record || objc_getAssociatedObject(
            view, LC32DetachedPresenterExpiryKey) == record) return;
    objc_setAssociatedObject(view, LC32DetachedPresenterExpiryKey, record,
        OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    __weak UIView *weakView = view;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC),
            dispatch_get_main_queue(), ^{
        UIView *view = weakView;
        if(!view) return;
        if(objc_getAssociatedObject(view, LC32DetachedPresenterExpiryKey) ==
                record) {
            objc_setAssociatedObject(view, LC32DetachedPresenterExpiryKey,
                nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        if(objc_getAssociatedObject(view, LC32EmbeddedPresenterGeometryKey) !=
                record) return;
        if(LC32NativeSuperview(view) && !LC32ViewIsInTransitionView(view)) {
            LC32RestoreEmbeddedPresenterGeometry(view, true);
            return;
        }
        objc_setAssociatedObject(view, LC32EmbeddedPresenterGeometryKey, nil,
            OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(view, LC32EmbeddedPresenterHomeKey, nil,
            OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    });
}

void LC32RestoreEmbeddedPresenterGeometry(UIView *view, bool finished) {
    NSValue *saved = objc_getAssociatedObject(
        view, LC32EmbeddedPresenterGeometryKey);
    if(!saved) return;
    LC32EmbeddedPresenterGeometry geometry;
    [saved getValue:&geometry size:sizeof(geometry)];
    if(finished) {
        LC32EmbeddedPresenterHome *home = objc_getAssociatedObject(
            view, LC32EmbeddedPresenterHomeKey);
        /* Attached when the dismissal started, detached now and in no
         * transition view: the app took the view out (Starfront's DidFinish
         * handler) before UIKit's transition moved it. That transition
         * still transplants it into the window later; keep the record for
         * transitionViewDidComplete (LC32RestoreMoviePresenterAfterTransition)
         * instead of putting the view back now and losing it then. */
        if(home && home.attached && geometry.dismissing &&
                !geometry.fullScreenWindow && !LC32NativeSuperview(view) &&
                !LC32ViewIsInTransitionView(view)) {
            LC32ExpireDetachedPresenterRecord(view);
            return;
        }
        objc_setAssociatedObject(view, LC32EmbeddedPresenterGeometryKey, nil,
            OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(view, LC32EmbeddedPresenterHomeKey, nil,
            OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        // A full-screen renderer leaves the window under the movie itself.
        if(home && geometry.dismissing && !geometry.fullScreenWindow &&
                !LC32ViewIsInTransitionView(view) &&
                !LC32ReturnEmbeddedPresenterHome(view, home)) return;
    }
    // The app may have made it a window root since; leave that to UIKit.
    if([LC32NativeSuperview(view) isKindOfClass:UIWindow.class] &&
            !LC32ViewIsInTurnedFullScreenRootlessWindow(view)) return;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    LC32NativeCall<void>(UIView.class, view, @selector(setTransform:),
                         geometry.transform);
    LC32NativeCall<void>(UIView.class, view, @selector(setBounds:),
                         geometry.bounds);
    LC32NativeCall<void>(UIView.class, view, @selector(setCenter:),
                         geometry.center);
    [CATransaction commit];
}

bool LC32MoviePlayerWasStopped(id player) {
    return player &&
        objc_getAssociatedObject(player, LC32MoviePlayerStoppedKey) != nil;
}

void LC32SetMoviePlayerStopped(id player, bool stopped) {
    objc_setAssociatedObject(player, LC32MoviePlayerStoppedKey,
        stopped ? @YES : nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

id LC32MoviePlayerOfController(id controller) {
    if(![controller respondsToSelector:@selector(moviePlayer)]) return nil;
    return ((id (*)(id, SEL))objc_msgSend)(controller, @selector(moviePlayer));
}

void LC32RunMovieAutoDismiss(id player) {
    void (^dismiss)(void) = player
        ? objc_getAssociatedObject(player, LC32MoviePlayerAutoDismissKey) : nil;
    if(dismiss) dismiss();
}

void LC32RemoveMovieOverlay(id player);
// The timer of LC32KeepMovieContainerTurned; it ends once this is cleared.
const void *LC32MovieContainerTurnTimerKey = &LC32MovieContainerTurnTimerKey;

/*
 * iPhone OS's -stop stopped playback. Current MediaPlayer's only detaches its
 * AVPlayer (playerViewController.player = nil) and leaves it playing, which
 * is silent only once nothing else keeps that AVPlayer alive. RAGE HD sends
 * its movie controller -dealloc directly when the intro is skipped, so that
 * controller's native peer is deliberately leaked with its movie view
 * (LC32ForgetDirectlyDeallocatedGuest), and the intro's sound went on under
 * the menu. Pause the detached AVPlayer after the native -stop (before it,
 * MediaPlayer would still report the pause as a state change). One the
 * controller holds again (a replay started from a DidFinish observer inside
 * -stop) is MediaPlayer's to run.
 */
id LC32MoviePlayerAVPlayer(id player) {
    id playback = [player respondsToSelector:@selector(playerViewController)]
        ? ((id (*)(id, SEL))objc_msgSend)(player,
            @selector(playerViewController)) : nil;
    return [playback respondsToSelector:@selector(player)]
        ? ((id (*)(id, SEL))objc_msgSend)(playback, @selector(player)) : nil;
}

void LC32StopMoviePlayerNatively(id player) {
    id avPlayer = LC32MoviePlayerAVPlayer(player);
    // A DidFinish posted from inside -stop is delivered as before.
    ((void (*)(id, SEL))LC32OriginalMoviePlayerStop)(player, @selector(stop));
    if(avPlayer && LC32MoviePlayerAVPlayer(player) != avPlayer &&
            [avPlayer respondsToSelector:@selector(rate)] &&
            [avPlayer respondsToSelector:@selector(pause)] &&
            ((float (*)(id, SEL))objc_msgSend)(avPlayer, @selector(rate)) != 0)
        ((void (*)(id, SEL))objc_msgSend)(avPlayer, @selector(pause));
}

void LC32PostMovieDidFinish(id player, NSInteger reason);

void LC32LegacyMoviePlayerPause(id self, SEL cmd) {
    LC32UntrackActiveMoviePlayer(self);
    ((void (*)(id, SEL))LC32OriginalMoviePlayerPause)(self, cmd);
}

void LC32LegacyMoviePlayerStop(id self, SEL cmd) {
    /* The old framework's -stop posted DidFinish before returning. Prince of
     * Persia Classic's cutscene Skip sends only -stop, unregisters its
     * observer right after it and goes on from that DidFinish. A movie that
     * already finished (or a nested -stop from a DidFinish observer) posts
     * nothing again. Per-game (LC32GameProfile), since other games are
     * tuned to current MediaPlayer's silent -stop. */
    const bool postFinish = LC32GameProfileMovieStopPostsFinish() &&
        !objc_getAssociatedObject(self, LC32MoviePlayerFinishedKey);
    LC32UntrackActiveMoviePlayer(self);
    LC32RemoveMovieOverlay(self);
    objc_setAssociatedObject(self, LC32MovieContainerTurnTimerKey, nil,
        OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    LC32StopMoviePlayerNatively(self);
    bool replayed = false;
    if(postFinish &&
            !objc_getAssociatedObject(self, LC32MoviePlayerFinishedKey)) {
        fprintf(stderr, "LC32: movie -stop posts DidFinish (old framework)\n");
        /* Finished before any observer runs: one that stops the movie again
         * must not get a second DidFinish. -play clears it for a replay. */
        objc_setAssociatedObject(self, LC32MoviePlayerFinishedKey, @YES,
            OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        LC32PostMovieDidFinish(self, 0 /* MPMovieFinishReasonPlaybackEnded */);
        /* An observer that started the movie again owns a new playback;
         * keep its own DidFinish (the helper marks old-SDK players stopped). */
        replayed = !objc_getAssociatedObject(self, LC32MoviePlayerFinishedKey);
        if(replayed) LC32SetMoviePlayerStopped(self, false);
    }
    // iOS 5 MediaPlayer started posting DidFinish after -stop; keep that for
    // guests built against it. (The guest SDK is not known yet when the hooks
    // are installed.)
    if(!replayed && LC32GetGuestExecutableSDKVersion() < 0x50000) {
        LC32SetMoviePlayerStopped(self, true);
    }
    /* Current MediaPlayer posts nothing for an app's -stop, so a movie
     * presented with presentMoviePlayerViewControllerAnimated: stays up
     * (Unity's tap-to-skip); iOS 5's DidFinish dismissed it. Not gated on
     * the SDK: these old binaries often record none (Air Mail, Starfront),
     * and an app that dismisses the movie itself leaves nothing to do. */
    LC32RunMovieAutoDismiss(self);
}

void LC32RecordMoviePlayerLocalFile(id player, NSURL *url) {
    if(!player) return;
    const BOOL isFile = [url isKindOfClass:NSURL.class] && url.isFileURL;
    objc_setAssociatedObject(player, LC32MoviePlayerLocalFileKey,
        isFile ? @YES : @NO, OBJC_ASSOCIATION_RETAIN);
}

/*
 * Like MPMoviePlayerViewController, a stand-alone MPMoviePlayerController on
 * iPhone OS 3.2-4.x began preloading from -initWithContentURL:. Games such as
 * Spore Origins (Core_MovieController, SDK 4.3) observe
 * MPMoviePlayerLoadStateDidChangeNotification and never call -prepareToPlay or
 * -play until that notification arrives; on current MediaPlayer the player
 * stays at MPMovieLoadStateUnknown forever and the game hangs on a black
 * screen. Start preloading asynchronously once the guest finishes configuring
 * the player, unless it belongs to an MPMoviePlayerViewController (which runs
 * its own loader) or the guest already called -prepareToPlay / -play / -stop.
 */
void LC32ScheduleLegacyMoviePlayerAutoPrepare(id player, NSURL *url) {
    if(!player || !url || LC32GetGuestExecutableSDKVersion() >= 0x50000)
        return;
    __weak id weakPlayer = player;
    dispatch_async(dispatch_get_main_queue(), ^{
        id strongPlayer = weakPlayer;
        if(!strongPlayer || LC32MoviePlayerWasStopped(strongPlayer) ||
                objc_getAssociatedObject(
                    strongPlayer, LC32MoviePlayerOwnedByControllerKey) ||
                objc_getAssociatedObject(
                    strongPlayer, LC32MoviePlayerPreparedKey) ||
                ![strongPlayer respondsToSelector:@selector(prepareToPlay)] ||
                ![strongPlayer respondsToSelector:@selector(loadState)])
            return;
        const NSUInteger loadState =
            ((NSUInteger (*)(id, SEL))objc_msgSend)(
                strongPlayer, @selector(loadState));
        if(loadState != 0) return;
        ((void (*)(id, SEL))objc_msgSend)(
            strongPlayer, @selector(prepareToPlay));
    });
}

id LC32LegacyMoviePlayerInitWithContentURL(id self, SEL cmd, NSURL *url) {
    id player = ((id (*)(id, SEL, NSURL *))
        LC32OriginalMoviePlayerInitWithContentURL)(self, cmd, url);
    LC32RecordMoviePlayerLocalFile(player, url);
    if([player respondsToSelector:@selector(setShouldAutoplay:)]) {
        ((void (*)(id, SEL, BOOL))objc_msgSend)(
            player, @selector(setShouldAutoplay:), YES);
    }
    LC32ScheduleLegacyMoviePlayerAutoPrepare(player, url);
    return player;
}

void LC32LegacyMoviePlayerSetContentURL(id self, SEL cmd, NSURL *url) {
    LC32RecordMoviePlayerLocalFile(self, url);
    ((void (*)(id, SEL, NSURL *))LC32OriginalMoviePlayerSetContentURL)(
        self, cmd, url);
}

/*
 * On iOS 3.2-8, MPMoviePlayerController reported both
 * MPMovieLoadStatePlayable (1 << 0) and MPMovieLoadStatePlaythroughOK (1 << 1)
 * once a local movie (or buffered stream) could play through without stalling.
 * Current MediaPlayer's AVPlayerViewController shim only sets Playable and
 * never sets PlaythroughOK. Games that poll loadState & PlaythroughOK (Need
 * for Speed: Hot Pursuit's -[ViewVideo preloaded]) never saw preloading finish
 * until cleanup cleared mMoviePlayer, and then pushed their dead ViewVideo
 * back onto the window above ViewGLES (blocking touches on the left half of
 * the screen).
 */
NSUInteger LC32LegacyMoviePlayerLoadState(id self, SEL cmd) {
    NSUInteger state = ((NSUInteger (*)(id, SEL))
        LC32OriginalMoviePlayerLoadState)(self, cmd);
    constexpr NSUInteger playable = 1u << 0;
    constexpr NSUInteger playthroughOK = 1u << 1;
    constexpr NSUInteger stalled = 1u << 2;
    if(!(state & playable) || (state & playthroughOK) || (state & stalled))
        return state;
    NSNumber *localFile = objc_getAssociatedObject(
        self, LC32MoviePlayerLocalFileKey);
    if(localFile.boolValue) {
        return state | playthroughOK;
    }
    if(NSThread.isMainThread) {
        if(!localFile && [self respondsToSelector:@selector(contentURL)]) {
            NSURL *url = ((NSURL *(*)(id, SEL))objc_msgSend)(
                self, @selector(contentURL));
            if([url isKindOfClass:NSURL.class] && url.isFileURL) {
                return state | playthroughOK;
            }
        }
        id avPlayer = LC32MoviePlayerAVPlayer(self);
        id item = [avPlayer respondsToSelector:@selector(currentItem)]
            ? ((id (*)(id, SEL))objc_msgSend)(avPlayer, @selector(currentItem))
            : nil;
        if([item respondsToSelector:@selector(isPlaybackLikelyToKeepUp)] &&
                ((BOOL (*)(id, SEL))objc_msgSend)(
                    item, @selector(isPlaybackLikelyToKeepUp))) {
            return state | playthroughOK;
        }
    }
    return state;
}

/*
 * iPhone OS 2.x/3.1 MPMoviePlayerController had no view: -play showed the
 * movie full screen in its own landscape window, over the app. H.A.W.X.
 * creates one, sets movieControlMode/scalingMode and calls -play, nothing
 * else. Current MediaPlayer only plays such a player's audio, since its view
 * is never put on screen, and leaves nothing to tap. When a stand-alone
 * player (not an MPMoviePlayerViewController's) is still off-screen shortly
 * after -play, show its view in an overlay window the way the old framework
 * did, turned to the landscape side the app uses, and let a tap skip it.
 */
const void *LC32MoviePlayerOverlayKey = &LC32MoviePlayerOverlayKey;
constexpr int64_t LC32StandaloneMovieDelay = 300 * NSEC_PER_MSEC;

void LC32PostMovieDidFinish(id player, NSInteger reason);
}  // namespace

@interface LC32LegacyMovieOverlayWindow : UIWindow
@property(nonatomic, weak) id lc32_player;
@property(nonatomic, strong) UIView *lc32_movieView;
@property(nonatomic, weak) UIView *lc32_originalSuperview;
@end

/* MediaPlayer's view is a proxy that installs the real playback view only
 * under a view controller, so the overlay needs a root. It must not turn the
 * scene: answer only the scene's current orientation. */
@interface LC32LegacyMovieOverlayController : UIViewController
@property(nonatomic) UIInterfaceOrientationMask lc32_mask;
@end

@implementation LC32LegacyMovieOverlayController
- (UIInterfaceOrientationMask)supportedInterfaceOrientations {
    return self.lc32_mask ?: UIInterfaceOrientationMaskAll;
}
- (BOOL)shouldAutorotate { return NO; }
- (BOOL)prefersStatusBarHidden { return YES; }
- (BOOL)prefersHomeIndicatorAutoHidden { return YES; }
@end

/* Stand-in container controller for an MPMoviePlayerController.view embedded
 * inside a rootless UIWindow (no UIViewController anywhere in the window).
 * Kept off the window's rootViewController so legacy rootless layout stays
 * untouched, while giving MediaPlayer a parent for AVPlayerViewController. */
@interface LC32EmbeddedMovieHostController : UIViewController
@end

@implementation LC32EmbeddedMovieHostController
@end

@implementation LC32LegacyMovieOverlayWindow
- (void)lc32_skip:(UITapGestureRecognizer *)recognizer {
    if(recognizer.state != UIGestureRecognizerStateEnded) return;
    id player = self.lc32_player;
    if(!player) return;
    fprintf(stderr, "LC32: legacy movie skipped by tap\n");
    // The app's own -stop path is not involved: stop natively, then post the
    // DidFinish the old player sent when the user ended a movie.
    LC32StopMoviePlayerNatively(player);
    LC32PostMovieDidFinish(player, 2 /* MPMovieFinishReasonUserExited */);
}
@end

/* Tap target for a movie turned in the game canvas whose app asked for
 * user controls: a tap ends it the way the old Done button did. */
@interface LC32LegacyMovieSkipTarget : NSObject <UIGestureRecognizerDelegate>
@property(nonatomic, weak) id lc32_player;
@end

@implementation LC32LegacyMovieSkipTarget
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)recognizer
        shouldRecognizeSimultaneouslyWithGestureRecognizer:
            (UIGestureRecognizer *)other {
    return YES;
}
- (void)lc32_skip:(UITapGestureRecognizer *)recognizer {
    if(recognizer.state != UIGestureRecognizerStateEnded) return;
    id player = self.lc32_player;
    /* One finish per playback: not after the movie ended by itself, and not
     * twice. -play clears the flag, so a replay can be skipped again. */
    if(!player || LC32MoviePlayerWasStopped(player) ||
            objc_getAssociatedObject(player, LC32MoviePlayerFinishedKey))
        return;
    objc_setAssociatedObject(player, LC32MoviePlayerFinishedKey, @YES,
        OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    fprintf(stderr, "LC32: legacy movie skipped by tap\n");
    LC32StopMoviePlayerNatively(player);
    LC32PostMovieDidFinish(player, 2 /* MPMovieFinishReasonUserExited */);
}
@end

namespace {
const void *LC32MovieSkipTargetKey = &LC32MovieSkipTargetKey;
}  // namespace

namespace {
void LC32RemoveMovieOverlay(id player) {
    LC32LegacyMovieOverlayWindow *overlay = player
        ? objc_getAssociatedObject(player, LC32MoviePlayerOverlayKey) : nil;
    if(!overlay) return;
    objc_setAssociatedObject(player, LC32MoviePlayerOverlayKey, nil,
        OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    UIView *movieView = overlay.lc32_movieView;
    if(movieView.window == overlay) {
        [movieView removeFromSuperview];
        movieView.transform = CGAffineTransformIdentity;
    }
    overlay.hidden = YES;
    overlay.lc32_movieView = nil;
}

void LC32PostMovieDidFinish(id player, NSInteger reason) {
    if(!player || !LC32MoviePlayerDidFinishName) return;
    LC32UntrackActiveMoviePlayer(player);
    LC32RemoveMovieOverlay(player);
    if(LC32MoviePlayerWasStopped(player)) return;
    NSString *__strong *reasonKey = (NSString *__strong *)dlsym(RTLD_DEFAULT,
        "MPMoviePlayerPlaybackDidFinishReasonUserInfoKey");
    ((void (*)(id, SEL, id, id, id))
        LC32OriginalPostNotificationNameObjectUserInfo)(
            NSNotificationCenter.defaultCenter,
            @selector(postNotificationName:object:userInfo:),
            LC32MoviePlayerDidFinishName, player,
            reasonKey && *reasonKey ? @{*reasonKey: @(reason)} : nil);
    // Old players finished once; drop a later native DidFinish.
    if(LC32GetGuestExecutableSDKVersion() < 0x50000)
        LC32SetMoviePlayerStopped(player, true);
}

UIWindowScene *LC32MovieOverlayScene(void) {
    UIApplication *application = UIApplication.sharedApplication;
    UIWindow *key = nil;
    if([application respondsToSelector:@selector(lc32_guestKeyWindow)])
        key = ((UIWindow *(*)(id, SEL))objc_msgSend)(
            application, @selector(lc32_guestKeyWindow));
    if(key.windowScene) return key.windowScene;
    for(UIScene *scene in application.connectedScenes) {
        if([scene isKindOfClass:UIWindowScene.class] &&
                scene.activationState == UISceneActivationStateForegroundActive)
            return (UIWindowScene *)scene;
    }
    return nil;
}

void LC32ShowStandaloneMovie(id player) {
    if(!player || LC32MoviePlayerWasStopped(player) ||
            objc_getAssociatedObject(player, LC32MoviePlayerOwnedByControllerKey) ||
            objc_getAssociatedObject(player, LC32MoviePlayerOverlayKey) ||
            ![player respondsToSelector:@selector(view)]) return;
    const NSInteger state = [player respondsToSelector:@selector(playbackState)]
        ? ((NSInteger (*)(id, SEL))objc_msgSend)(player, @selector(playbackState))
        : 0;
    if(state == 0 /* Stopped */) return;
    UIView *movieView = ((UIView *(*)(id, SEL))objc_msgSend)(
        player, @selector(view));
    if(!movieView || movieView.window) return;   // The app shows it itself.
    UIWindowScene *scene = LC32MovieOverlayScene();
    if(!scene) return;

    const CGRect bounds = scene.coordinateSpace.bounds;
    LC32LegacyMovieOverlayWindow *overlay =
        [[LC32LegacyMovieOverlayWindow alloc] initWithWindowScene:scene];
    overlay.frame = bounds;
    overlay.windowLevel = UIWindowLevelNormal + 10;
    overlay.backgroundColor = UIColor.blackColor;
    overlay.lc32_player = player;
    overlay.lc32_movieView = movieView;
    overlay.lc32_originalSuperview = movieView.superview;
    LC32LegacyMovieOverlayController *root =
        [LC32LegacyMovieOverlayController new];
    root.lc32_mask = (UIInterfaceOrientationMask)(1 << scene.interfaceOrientation);
    root.view.backgroundColor = UIColor.blackColor;
    overlay.rootViewController = root;

    // The old movie window was landscape. In a portrait scene, turn the view
    // to the side the app set with setStatusBarOrientation: (the guest-only
    // value), else iPhone OS's default LandscapeRight.
    CGAffineTransform turn = CGAffineTransformIdentity;
    CGSize size = bounds.size;
    if(bounds.size.height > bounds.size.width) {
        UIInterfaceOrientation side = UIInterfaceOrientationLandscapeRight;
        UIApplication *application = UIApplication.sharedApplication;
        if([application respondsToSelector:
                @selector(lc32_guestStatusBarOrientation)]) {
            const UIInterfaceOrientation guest =
                ((UIInterfaceOrientation (*)(id, SEL))objc_msgSend)(
                    application, @selector(lc32_guestStatusBarOrientation));
            if(guest == UIInterfaceOrientationLandscapeLeft) side = guest;
        }
        turn = CGAffineTransformMakeRotation(
            side == UIInterfaceOrientationLandscapeLeft ? -M_PI_2 : M_PI_2);
        size = CGSizeMake(bounds.size.height, bounds.size.width);
    }
    /* On a fixed phone canvas the old movie window was the game's 480x320
     * screen, which is now the canvas aspect-fitted and centred in the scene
     * (UIKit.mm). Give the movie that box, not the whole scene: Asphalt 4
     * (iPhone OS 2.1) asks for a Fill scaling mode, which stretched its
     * 480x320 intro over 852x393. */
    CGRect canvasScreen = CGRectZero;
    bool inCanvas = false;
    if(LC32UIKitFixedLandscapePhoneScreen(&canvasScreen, nullptr)) {
        const CGFloat longEdge = MAX(canvasScreen.size.width,
                                     canvasScreen.size.height);
        const CGFloat shortEdge = MIN(canvasScreen.size.width,
                                      canvasScreen.size.height);
        const CGFloat scale = shortEdge > 0
            ? MIN(size.width / longEdge, size.height / shortEdge) : 0;
        if(scale > 0 && std::isfinite(scale)) {
            size = CGSizeMake(longEdge * scale, shortEdge * scale);
            inCanvas = true;
        }
    }
    if([player respondsToSelector:@selector(setControlStyle:)]) {
        // Taps skip; old VolumeOnly/Hidden modes had no transport controls.
        ((void (*)(id, SEL, NSInteger))objc_msgSend)(
            player, @selector(setControlStyle:), 0 /* None */);
    }
    [movieView removeFromSuperview];
    movieView.transform = CGAffineTransformIdentity;
    movieView.autoresizingMask = UIViewAutoresizingNone;
    movieView.bounds = CGRectMake(0, 0, size.width, size.height);
    movieView.center = CGPointMake(CGRectGetMidX(bounds), CGRectGetMidY(bounds));
    movieView.transform = turn;
    movieView.userInteractionEnabled = NO;
    [root.view addSubview:movieView];
    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc]
        initWithTarget:overlay action:@selector(lc32_skip:)];
    [overlay addGestureRecognizer:tap];
    overlay.hidden = NO;
    objc_setAssociatedObject(player, LC32MoviePlayerOverlayKey, overlay,
        OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    fprintf(stderr, "LC32: legacy movie shown %s (%.0fx%.0f, %s)\n",
        inCanvas ? "in the phone canvas" : "full screen",
        size.width, size.height,
        CGAffineTransformIsIdentity(turn) ? "unturned" : "turned");

    /* MediaPlayer attaches its AVPlayerView to the proxy later, at the
     * proxy's old 320x480 size, and autoresizing never catches up. Keep the
     * proxy's children filling it while the overlay is up. */
    __weak LC32LegacyMovieOverlayWindow *weakOverlay = overlay;
    __weak UIView *weakMovieView = movieView;
    [NSTimer scheduledTimerWithTimeInterval:0.1 repeats:YES
        block:^(NSTimer *timer) {
            LC32LegacyMovieOverlayWindow *shown = weakOverlay;
            UIView *view = weakMovieView;
            if(!shown || shown.hidden || !view || view.window != shown) {
                [timer invalidate];
                return;
            }
            for(UIView *child in view.subviews) {
                if(!CGRectEqualToRect(child.frame, view.bounds))
                    child.frame = view.bounds;
            }
        }];

    if(LC32MoviePlayerDidFinishName) {
        __weak id weakPlayer = player;
        __block id observer = [NSNotificationCenter.defaultCenter
            addObserverForName:LC32MoviePlayerDidFinishName object:player
            queue:nil usingBlock:^(NSNotification *) {
                LC32RemoveMovieOverlay(weakPlayer);
                [NSNotificationCenter.defaultCenter removeObserver:observer];
                observer = nil;
            }];
    }
}

/*
 * iPhone OS 3.2-4.x showed a full-screen movie (MPMoviePlayerController's
 * fullscreen mode) turned to the app's status-bar side. Gameloft's N.O.V.A. 2
 * puts an MPMoviePlayerViewController's view straight into its rootless
 * 320x480 game window and sets moviePlayer.fullscreen. Current MediaPlayer
 * then presents the movie in its own full-screen controller, which follows
 * the scene and not the game: its landscape logo and intro played upright and
 * letterboxed, sideways to the player, whether the game was hosted upright in
 * a portrait scene or its window was turned for a landscape one. The game
 * draws its landscape picture sideways into that portrait canvas, so keep the
 * movie in the view the app placed in its window (its Skip/subtitle overlay
 * stays above it, as on iPhone OS) and turn that view the same way.
 */
IMP LC32OriginalMoviePlayerSetFullscreen;
IMP LC32OriginalMoviePlayerSetFullscreenAnimated;
const void *LC32MovieFullscreenRequestedKey = &LC32MovieFullscreenRequestedKey;
const void *LC32MovieTurnedInGameCanvasKey =
    &LC32MovieTurnedInGameCanvasKey;
// Per full-screen request: waits used so far, and whether one is scheduled.
const void *LC32MovieFullscreenWaitsKey = &LC32MovieFullscreenWaitsKey;
const void *LC32MovieFullscreenWaitPendingKey =
    &LC32MovieFullscreenWaitPendingKey;
bool LC32ControllerChainInTransition(UIViewController *controller);

NSInteger LC32GameCanvasMovieSide(UIWindow *window) {
    if(LC32GetGuestExecutableSDKVersion() >= 0x80000) return 0;
    UIApplication *application = UIApplication.sharedApplication;
    if(!window && [application respondsToSelector:@selector(lc32_guestKeyWindow)])
        window = ((UIWindow *(*)(id, SEL))objc_msgSend)(
            application, @selector(lc32_guestKeyWindow));
    if(!window || !LC32WindowIsLandscapeGamePortraitCanvas(window) ||
            ![application respondsToSelector:
                @selector(lc32_guestStatusBarOrientation)]) return 0;
    // The side the game draws for (portrait-hosted or the scene's side).
    const UIInterfaceOrientation side =
        ((UIInterfaceOrientation (*)(id, SEL))objc_msgSend)(
            application, @selector(lc32_guestStatusBarOrientation));
    return UIInterfaceOrientationIsLandscape(side) ? side : 0;
}

/*
 * Gameloft's MoviePlayer (Asphalt 7, SDK 6.1) puts its own controller's view
 * inside the full-window EAGL view and presents an MPMoviePlayerViewController
 * from it; the legacy presentation swaps the movie in at the same place. The
 * game sets control style None and fullscreen = YES, and turns the movie view
 * itself (-[MoviePlayer rotateSubView:]). Forwarding that full-screen request
 * makes current MediaPlayer on an iOS 27 device move the video into AVKit's
 * full-screen presentation, which the legacy window presentation puts at the
 * bottom of the game window, under the EAGL view: the intro played black.
 * A movie already filling the game window from inside the app's own view
 * needs no full-screen presentation; leave it where the app put it.
 */
bool LC32MovieFillsGameWindowInline(id player, UIView *movieView,
                                    UIView *child) {
    UIWindow *window = movieView.window;
    if(!window || child == movieView || child.superview != window ||
            [child.nextResponder respondsToSelector:@selector(moviePlayer)])
        return false;
    if(![player respondsToSelector:@selector(controlStyle)] ||
            ((NSInteger (*)(id, SEL))objc_msgSend)(
                player, @selector(controlStyle)) != 0 /* None */) return false;
    const CGRect bounds = window.bounds;
    CGRect covered = CGRectIntersection(bounds,
        [movieView convertRect:movieView.bounds toView:window]);
    // What a clipping ancestor cuts off is not on screen.
    for(UIView *v = movieView.superview; v && v != window && !CGRectIsNull(covered);
            v = v.superview) {
        if(v.clipsToBounds)
            covered = CGRectIntersection(covered,
                [v convertRect:v.bounds toView:window]);
    }
    return !CGRectIsNull(covered) &&
        covered.size.width * covered.size.height >=
            0.9 * bounds.size.width * bounds.size.height;
}

/*
 * A landscape game hosted through a canvas container (root controller in a
 * fixed 480x320 phone canvas, e.g. Dungeon Defenders, SDK 4.2) draws upright
 * into that canvas. Dungeon Defenders sizes its movie view from its EAGLView
 * with width and height swapped (its EAGLView was the portrait 320x480 window
 * on iPhone OS 4), adds it to that view and asks for full screen, which then
 * showed it over the whole landscape screen. Current MediaPlayer leaves a
 * view placed in the app's own hierarchy inline, so the movie played in a
 * 320x480 box on one side of the 480x320 canvas. Only that exact shape is
 * changed: a full-screen-requested movie, upright in the canvas, whose size
 * is the canvas turned a quarter, inside a parent covering the canvas, gets
 * the canvas (the guest's whole screen). The full-screen request itself still
 * goes to MediaPlayer unchanged.
 */
const void *LC32MovieFullscreenAskedKey = &LC32MovieFullscreenAskedKey;
// The app's own frame and the one given, to put back when it leaves.
const void *LC32MovieCanvasFillKey = &LC32MovieCanvasFillKey;

void LC32NoteMovieFullscreenRequest(id player, BOOL fullscreen) {
    objc_setAssociatedObject(player, LC32MovieFullscreenAskedKey,
        fullscreen ? @YES : nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    if(fullscreen) return;
    NSArray<NSValue *> *fill = objc_getAssociatedObject(player,
        LC32MovieCanvasFillKey);
    if(!fill) return;
    objc_setAssociatedObject(player, LC32MovieCanvasFillKey, nil,
        OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    UIView *movieView = [player respondsToSelector:@selector(view)]
        ? ((UIView *(*)(id, SEL))objc_msgSend)(player, @selector(view)) : nil;
    if(movieView && CGRectEqualToRect(movieView.frame, fill[1].CGRectValue))
        movieView.frame = fill[0].CGRectValue;
}

bool LC32ViewChainIsUpright(UIView *view, UIView *ancestor) {
    for(UIView *v = view; v && v != ancestor; v = v.superview) {
        const CGAffineTransform t = v.transform;
        if(fabs(t.b) > 0.001 || fabs(t.c) > 0.001 || t.a <= 0 || t.d <= 0 ||
                !CATransform3DIsIdentity(v.layer.sublayerTransform))
            return false;
    }
    return true;
}

void LC32FillGuestCanvasWithMovie(id player) {
    if(!player || LC32GetGuestExecutableSDKVersion() >= 0x80000 ||
            LC32MoviePlayerWasStopped(player) ||
            !objc_getAssociatedObject(player, LC32MovieFullscreenAskedKey) ||
            ![player respondsToSelector:@selector(view)]) return;
    UIView *movieView = ((UIView *(*)(id, SEL))objc_msgSend)(
        player, @selector(view));
    UIWindow *window = movieView.window;
    UIView *superview = movieView.superview;
    UIView *canvas = window && !LC32GameCanvasMovieSide(window)
        ? LC32GuestLandscapeCanvasView(window) : nil;
    if(!canvas || !superview || ![movieView isDescendantOfView:canvas] ||
            !LC32ViewChainIsUpright(movieView, canvas)) return;
    const CGRect screen = canvas.bounds;
    const CGRect shown = [movieView convertRect:movieView.bounds toView:canvas];
    if(fabs(shown.size.width - screen.size.height) > 0.5 ||
            fabs(shown.size.height - screen.size.width) > 0.5) return;
    // Every view it sits in must cover the canvas, or a clip would remain.
    for(UIView *v = superview; v && v != canvas; v = v.superview) {
        const CGRect area = [v convertRect:v.bounds toView:canvas];
        if(!CGRectContainsRect(CGRectInset(area, -0.5, -0.5), screen)) return;
    }
    const CGRect original = movieView.frame;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    movieView.frame = [canvas convertRect:screen toView:superview];
    [CATransaction commit];
    objc_setAssociatedObject(player, LC32MovieCanvasFillKey,
        @[[NSValue valueWithCGRect:original],
          [NSValue valueWithCGRect:movieView.frame]],
        OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    fprintf(stderr, "LC32: full-screen movie fills the game canvas "
        "(%.0fx%.0f, was %.0fx%.0f)\n", screen.size.width, screen.size.height,
        shown.size.width, shown.size.height);
}

void LC32TurnMovieInGameCanvas(id player) {
    if(!player || LC32MoviePlayerWasStopped(player) ||
            !objc_getAssociatedObject(player, LC32MovieFullscreenRequestedKey) ||
            ![player respondsToSelector:@selector(view)]) return;
    UIView *movieView = ((UIView *(*)(id, SEL))objc_msgSend)(
        player, @selector(view));
    UIWindow *window = movieView.window;
    // The overlay window of a stand-alone movie is already turned.
    if(!window || [window isKindOfClass:LC32LegacyMovieOverlayWindow.class])
        return;
    /* Settle the request only once a presentation carrying the movie has
     * finished: during it the movie sits in UIKit's transition view, and a
     * legacy presentation from an embedded presenter then swaps it into the
     * app's own view (Asphalt 7). */
    UIViewController *movieController = nil;
    for(UIResponder *r = movieView; r && ![r isKindOfClass:UIWindow.class];
            r = r.nextResponder) {
        if([r isKindOfClass:UIViewController.class]) {
            movieController = (UIViewController *)r;
            break;
        }
    }
    if(movieController && LC32ControllerChainInTransition(movieController)) {
        // One retry chain per request, whichever callback found it busy.
        if(objc_getAssociatedObject(player, LC32MovieFullscreenWaitPendingKey))
            return;
        NSNumber *waits = objc_getAssociatedObject(player,
            LC32MovieFullscreenWaitsKey);
        if(waits.intValue < 50) {  // 5 s
            objc_setAssociatedObject(player, LC32MovieFullscreenWaitsKey,
                @(waits.intValue + 1), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            objc_setAssociatedObject(player, LC32MovieFullscreenWaitPendingKey,
                @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            __weak id weakPlayer = player;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                    100 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
                id retryPlayer = weakPlayer;
                if(!retryPlayer) return;
                objc_setAssociatedObject(retryPlayer,
                    LC32MovieFullscreenWaitPendingKey, nil,
                    OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                LC32TurnMovieInGameCanvas(retryPlayer);
            });
            return;
        }
    }
    UIView *child = movieView;
    while(child.superview && child.superview != window) child = child.superview;
    if(objc_getAssociatedObject(child, LC32MovieTurnedInGameCanvasKey)) return;
    /* Only the movie's own view (or its controller's, not presented) placed
     * straight in the game window. A presented movie controller (Starfront)
     * or one embedded elsewhere gets the full-screen request it asked for. */
    UIResponder *owner = child.nextResponder;
    const bool placedByApp = child.superview == window &&
        child != window.subviews.firstObject &&
        (child == movieView ||
         ([owner isKindOfClass:UIViewController.class] &&
          !((UIViewController *)owner).presentingViewController));
    const NSInteger side = LC32GameCanvasMovieSide(window);
    const CGRect bounds = window.bounds;
    if(!placedByApp || !side || bounds.size.height <= bounds.size.width) {
        objc_setAssociatedObject(player, LC32MovieFullscreenRequestedKey, nil,
            OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        if(!placedByApp &&
                LC32MovieFillsGameWindowInline(player, movieView, child)) {
            fprintf(stderr, "LC32: full-screen movie kept inline in %s\n",
                object_getClassName(child));
            return;
        }
        ((void (*)(id, SEL, BOOL, BOOL))
            LC32OriginalMoviePlayerSetFullscreenAnimated)(
                player, @selector(setFullscreen:animated:), YES, NO);
        return;
    }
    objc_setAssociatedObject(child, LC32MovieTurnedInGameCanvasKey, @YES,
        OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    /* An app that asked for controls (N.O.V.A.'s intro: Fullscreen; its logo
     * asks for None) let the player leave the movie with the Done button.
     * Current controls would be laid out for the unturned view, so drop them
     * and let a tap end the movie instead. */
    const bool userCanExit =
        [player respondsToSelector:@selector(controlStyle)] &&
        ((NSInteger (*)(id, SEL))objc_msgSend)(
            player, @selector(controlStyle)) != 0 /* None */;
    if([player respondsToSelector:@selector(setControlStyle:)]) {
        ((void (*)(id, SEL, NSInteger))objc_msgSend)(
            player, @selector(setControlStyle:), 0 /* None */);
    }
    if(userCanExit) {
        LC32LegacyMovieSkipTarget *target = [LC32LegacyMovieSkipTarget new];
        target.lc32_player = player;
        UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc]
            initWithTarget:target action:@selector(lc32_skip:)];
        tap.delegate = target;
        tap.cancelsTouchesInView = NO;
        child.userInteractionEnabled = YES;
        [child addGestureRecognizer:tap];
        // The recognizer holds its target weakly.
        objc_setAssociatedObject(child, LC32MovieSkipTargetKey, target,
            OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    child.autoresizingMask = UIViewAutoresizingNone;
    child.transform = CGAffineTransformIdentity;
    child.bounds = CGRectMake(0, 0, bounds.size.height, bounds.size.width);
    child.center = CGPointMake(CGRectGetMidX(bounds), CGRectGetMidY(bounds));
    child.transform = CGAffineTransformMakeRotation(
        side == UIInterfaceOrientationLandscapeLeft ? -M_PI_2 : M_PI_2);
    if(child.backgroundColor == nil) child.backgroundColor = UIColor.blackColor;
    [CATransaction commit];
    fprintf(stderr, "LC32: full-screen movie turned in the game canvas "
        "(%.0fx%.0f, side %ld%s)\n", bounds.size.height,
        bounds.size.width, (long)side, userCanExit ? ", tap skips" : "");

    /* MediaPlayer attaches its playback view to the proxy later, at the
     * proxy's old size; keep the proxy's children filling it. */
    __weak UIView *weakChild = child;
    __weak UIView *weakMovieView = movieView;
    __weak id weakPlayer = player;
    [NSTimer scheduledTimerWithTimeInterval:0.1 repeats:YES
        block:^(NSTimer *timer) {
            UIView *turned = weakChild;
            UIView *view = weakMovieView;
            if(!turned || !view || !turned.window) {
                [timer invalidate];
                return;
            }
            if(view != turned && !CGRectEqualToRect(view.frame, turned.bounds))
                view.frame = turned.bounds;
            for(UIView *grandchild in view.subviews) {
                if(!CGRectEqualToRect(grandchild.frame, view.bounds))
                    grandchild.frame = view.bounds;
            }
            if(!userCanExit) return;
            /* AVKit's player view would take the skip tap; it shows no
             * controls here anyway. Leave the app's own overlays alone. */
            id current = weakPlayer;
            UIViewController *playback =
                [current respondsToSelector:@selector(playerViewController)]
                ? ((UIViewController *(*)(id, SEL))objc_msgSend)(
                    current, @selector(playerViewController)) : nil;
            UIView *playbackView = playback.viewIfLoaded;
            if(playbackView && [playbackView isDescendantOfView:turned] &&
                    playbackView.userInteractionEnabled)
                playbackView.userInteractionEnabled = NO;
        }];
}

/*
 * Prince of Persia: Warrior Within (Gameloft, SDK 4.0) adds its
 * MPMoviePlayerViewController's view straight to its rootless 320x480 game
 * window and plays, without sizing that view or asking for full screen. The
 * old controller's -loadView made a full-screen view; the current
 * controller's view is the player's proxy view, which starts at 0x0. The
 * Gameloft logo and the cutscenes then played as audio over a black screen
 * (with the game's Skip button above it). Give such a never-sized view the
 * game window, and in a landscape game's portrait canvas turn it like the
 * full-screen movie the old framework showed (LC32TurnMovieInGameCanvas).
 */
const void *LC32MovieUnsizedFitKey = &LC32MovieUnsizedFitKey;

void LC32FitUnsizedControllerMovie(id player, bool delayed) {
    if(!player || LC32GetGuestExecutableSDKVersion() >= 0x80000 ||
            LC32MoviePlayerWasStopped(player) ||
            objc_getAssociatedObject(player, LC32MoviePlayerFinishedKey) ||
            !objc_getAssociatedObject(player,
                LC32MoviePlayerOwnedByControllerKey) ||
            objc_getAssociatedObject(player, LC32MovieFullscreenRequestedKey) ||
            objc_getAssociatedObject(player, LC32MovieUnsizedFitKey) ||
            ![player respondsToSelector:@selector(view)]) return;
    // Later, a movie the app has stopped (any SDK) stays as it is.
    if(delayed && (![player respondsToSelector:@selector(playbackState)] ||
            ((NSInteger (*)(id, SEL))objc_msgSend)(
                player, @selector(playbackState)) == 0 /* Stopped */)) return;
    UIView *movieView = ((UIView *(*)(id, SEL))objc_msgSend)(
        player, @selector(view));
    UIWindow *window = movieView.window;
    if(!window || [window isKindOfClass:LC32LegacyMovieOverlayWindow.class] ||
            movieView.superview != window ||
            window.subviews.firstObject == movieView) return;
    // The app sized it itself.
    const CGRect bounds = movieView.bounds;
    if(bounds.size.width > 0.5 || bounds.size.height > 0.5) return;
    // Only the view of a movie controller the app did not present.
    UIResponder *owner = movieView.nextResponder;
    if(![owner isKindOfClass:UIViewController.class] ||
            ((UIViewController *)owner).presentingViewController) return;
    objc_setAssociatedObject(player, LC32MovieUnsizedFitKey, @YES,
        OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    const CGRect screen = window.bounds;
    /* Turn only a movie without controls: the turn path drops controls and
     * makes a tap end the movie, which the app did not ask for here. */
    const bool noControls =
        [player respondsToSelector:@selector(controlStyle)] &&
        ((NSInteger (*)(id, SEL))objc_msgSend)(
            player, @selector(controlStyle)) == 0 /* None */;
    if(noControls && LC32GameCanvasMovieSide(window) &&
            screen.size.height > screen.size.width) {
        fprintf(stderr, "LC32: unsized movie controller view in the game "
            "window; showing it full screen\n");
        objc_setAssociatedObject(player, LC32MovieFullscreenRequestedKey, @YES,
            OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(player, LC32MovieFullscreenWaitsKey, nil,
            OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        LC32TurnMovieInGameCanvas(player);
        /* The app never asked for full screen: don't let a later relayout
         * (proxy containment hook, the delayed -play callback) forward one. */
        objc_setAssociatedObject(player, LC32MovieFullscreenRequestedKey, nil,
            OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        return;
    }
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    movieView.frame = screen;
    movieView.autoresizingMask = UIViewAutoresizingFlexibleWidth |
        UIViewAutoresizingFlexibleHeight;
    if(movieView.backgroundColor == nil)
        movieView.backgroundColor = UIColor.blackColor;
    [CATransaction commit];
    /* A scaled classic iPad screen holds it at 768x1024 instead. */
    LC32UIKitFitClassicIPadWindow(window);
    const CGSize given = movieView.bounds.size;
    fprintf(stderr, "LC32: unsized movie controller view given the game "
        "window (%.0fx%.0f)\n", given.width, given.height);
}

/*
 * A movie the size of the landscape screen inside the view of a controller the
 * app put straight in its window (Top Gear Stunt School's BBC and Resolution
 * logos): turn that view as iPhone OS 3-5 did, and keep it turned to the
 * player's side while the movie is up (LC32TurnControllerViewInGuestCanvas).
 */
LC32CanvasControllerTurn LC32TurnMovieContainer(id player) {
    if(!player || LC32MoviePlayerWasStopped(player) ||
            objc_getAssociatedObject(player, LC32MoviePlayerFinishedKey) ||
            ![player respondsToSelector:@selector(view)])
        return LC32CanvasControllerTurnNone;
    UIView *movieView = ((UIView *(*)(id, SEL))objc_msgSend)(
        player, @selector(view));
    if(!movieView.superview ||
            !CGAffineTransformIsIdentity(movieView.transform) ||
            !CGPointEqualToPoint(movieView.frame.origin, CGPointZero))
        return LC32CanvasControllerTurnNone;
    return LC32TurnControllerViewInGuestCanvas(
        movieView.superview, movieView.bounds.size);
}

void LC32KeepMovieContainerTurned(id player) {
    if(!player ||
            objc_getAssociatedObject(player, LC32MovieContainerTurnTimerKey) ||
            LC32TurnMovieContainer(player) == LC32CanvasControllerTurnNone)
        return;
    __weak id weakPlayer = player;
    __block int pending = 0;
    NSTimer *timer = [NSTimer scheduledTimerWithTimeInterval:0.1 repeats:YES
        block:^(NSTimer *timer) {
            id current = weakPlayer;
            // -stop (or a newer timer) has taken this one's place.
            if(!current || objc_getAssociatedObject(current,
                    LC32MovieContainerTurnTimerKey) != timer) {
                [timer invalidate];
                return;
            }
            const LC32CanvasControllerTurn turn =
                LC32TurnMovieContainer(current);
            if(turn == LC32CanvasControllerTurnApplied) {
                pending = 0;
                return;
            }
            if(turn == LC32CanvasControllerTurnPending && ++pending < 50)
                return;  // 5 s
            [timer invalidate];
            if(objc_getAssociatedObject(current,
                    LC32MovieContainerTurnTimerKey) == timer)
                objc_setAssociatedObject(current,
                    LC32MovieContainerTurnTimerKey, nil,
                    OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }];
    objc_setAssociatedObject(player, LC32MovieContainerTurnTimerKey, timer,
        OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

bool LC32KeepMovieInGameWindow(id player, BOOL fullscreen) {
    if(!player) return false;
    if(!fullscreen) {
        objc_setAssociatedObject(player, LC32MovieFullscreenRequestedKey, nil,
            OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        return false;
    }
    if(!LC32GameCanvasMovieSide(nil)) return false;
    objc_setAssociatedObject(player, LC32MovieFullscreenRequestedKey, @YES,
        OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    // A new request gets its own wait budget (LC32TurnMovieInGameCanvas).
    objc_setAssociatedObject(player, LC32MovieFullscreenWaitsKey, nil,
        OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    // The app adds the movie's view to its window right after this.
    __weak id weakPlayer = player;
    dispatch_async(dispatch_get_main_queue(), ^{
        LC32TurnMovieInGameCanvas(weakPlayer);
    });
    return true;
}

void LC32LegacyMoviePlayerSetFullscreen(id self, SEL cmd, BOOL fullscreen) {
    LC32NoteMovieFullscreenRequest(self, fullscreen);
    if(LC32KeepMovieInGameWindow(self, fullscreen)) return;
    ((void (*)(id, SEL, BOOL))LC32OriginalMoviePlayerSetFullscreen)(
        self, cmd, fullscreen);
}

void LC32LegacyMoviePlayerSetFullscreenAnimated(id self, SEL cmd,
                                                BOOL fullscreen, BOOL animated) {
    LC32NoteMovieFullscreenRequest(self, fullscreen);
    if(LC32KeepMovieInGameWindow(self, fullscreen)) return;
    ((void (*)(id, SEL, BOOL, BOOL))LC32OriginalMoviePlayerSetFullscreenAnimated)(
        self, cmd, fullscreen, animated);
}

void LC32AttachRootlessIPadDirectMovieTapSkip(UIView *view);

void LC32LegacyMoviePlayerPlay(id self, SEL cmd) {
    LC32SetMoviePlayerStopped(self, false);
    objc_setAssociatedObject(self, LC32MoviePlayerPreparedKey, @YES,
        OBJC_ASSOCIATION_RETAIN);
    // An explicit -play replaces the one-shot autoplay.
    objc_setAssociatedObject(self, LC32MoviePlayerAutoplayedKey, @YES,
        OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(self, LC32MoviePlayerPlayingPostedKey, nil,
        OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(self, LC32MoviePlayerStartedPlayingKey, nil,
        OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(self, LC32MoviePlayerFinishedKey, nil,
        OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    LC32TrackActiveMoviePlayer(self);
    ((void (*)(id, SEL))LC32OriginalMoviePlayerPlay)(self, cmd);
    const bool startedOffMain = !NSThread.isMainThread;
    if(!startedOffMain) {
        LC32FitUnsizedControllerMovie(self, false);
        LC32TurnMovieInGameCanvas(self);
        if([self respondsToSelector:@selector(view)]) {
            LC32AttachRootlessIPadDirectMovieTapSkip(
                ((UIView *(*)(id, SEL))objc_msgSend)(self, @selector(view)));
        }
        // Once, as the app starts it: never over a later stop or relayout.
        LC32FillGuestCanvasWithMovie(self);
        LC32KeepMovieContainerTurned(self);
    }
    __weak id weakPlayer = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, LC32StandaloneMovieDelay),
        dispatch_get_main_queue(), ^{
            LC32FitUnsizedControllerMovie(weakPlayer, true);
            LC32TurnMovieInGameCanvas(weakPlayer);
            if(weakPlayer && [weakPlayer respondsToSelector:@selector(view)]) {
                LC32AttachRootlessIPadDirectMovieTapSkip(
                    ((UIView *(*)(id, SEL))objc_msgSend)(
                        weakPlayer, @selector(view)));
            }
            if(startedOffMain) LC32KeepMovieContainerTurned(weakPlayer);
            LC32ShowStandaloneMovie(weakPlayer);
        });
}

/*
 * initialPlaybackTime and endPlaybackTime bounded the part of the file a movie
 * player played; negative (the default) meant the file's own start and end.
 * Current MediaPlayer hands both to AVKit's player controller, which drops
 * them while there is no AVPlayerItem. -prepareToPlay creates that item, so
 * times set before it, the usual order, are lost. A start time never seeks
 * either; it only bounds reverse playback. Asphalt 5 HD queues its trailer
 * file twice: up to 7.5 s with touches off, then from 8 s where a tap skips
 * it. The first part ran through the whole file, and no tap did anything.
 *
 * Remember the times on the player and apply them to each new item.
 */
const void *LC32MovieInitialTimeKey = &LC32MovieInitialTimeKey;
const void *LC32MovieEndTimeKey = &LC32MovieEndTimeKey;

// 0 when the app set none (or a negative or undefined one).
double LC32MovieTimeBound(id player, const void *key) {
    return [(NSNumber *)objc_getAssociatedObject(player, key) doubleValue];
}

void LC32SetMovieTimeBound(id player, const void *key, double seconds) {
    objc_setAssociatedObject(player, key,
        std::isfinite(seconds) && seconds > 0 ? @(seconds) : nil,
        OBJC_ASSOCIATION_RETAIN);
}

// Invalid (no bound) for 0. Built by hand: CoreMedia is not linked here.
CMTime LC32MovieTime(double seconds) {
    CMTime time = {};
    if(seconds <= 0 || seconds > 1e9) return time;
    time.timescale = 600;
    time.value = (CMTimeValue)std::llround(seconds * time.timescale);
    time.flags = kCMTimeFlags_Valid;
    return time;
}

id LC32MoviePlayerCurrentItem(id player) {
    id avPlayer = LC32MoviePlayerAVPlayer(player);
    return [avPlayer respondsToSelector:@selector(currentItem)]
        ? ((id (*)(id, SEL))objc_msgSend)(avPlayer, @selector(currentItem))
        : nil;
}

void LC32ApplyMovieEndTime(id player, id item) {
    SEL setEnd = @selector(setForwardPlaybackEndTime:);
    if(![item respondsToSelector:setEnd]) return;
    double end = LC32MovieTimeBound(player, LC32MovieEndTimeKey);
    if(end <= LC32MovieTimeBound(player, LC32MovieInitialTimeKey)) end = 0;
    ((void (*)(id, SEL, CMTime))objc_msgSend)(item, setEnd,
        LC32MovieTime(end));
    if(end > 0) fprintf(stderr, "LC32: movie ends at %.2f s\n", end);
}

void LC32ApplyMovieInitialTime(id player, id item, bool seek) {
    // AVKit takes the reverse end as the beginning (replay, repeat).
    SEL setStart = @selector(setReversePlaybackEndTime:);
    SEL seekTo = @selector(seekToTime:toleranceBefore:toleranceAfter:);
    if(![item respondsToSelector:setStart] ||
            ![item respondsToSelector:seekTo]) return;
    const double start = LC32MovieTimeBound(player, LC32MovieInitialTimeKey);
    const CMTime bound = LC32MovieTime(start);
    ((void (*)(id, SEL, CMTime))objc_msgSend)(item, setStart, bound);
    if(!seek) return;
    CMTime zero = {};
    zero.timescale = 1;
    zero.flags = kCMTimeFlags_Valid;
    ((void (*)(id, SEL, CMTime, CMTime, CMTime))objc_msgSend)(item, seekTo,
        (bound.flags & kCMTimeFlags_Valid) ? bound : zero, zero, zero);
    if(start > 0) fprintf(stderr, "LC32: movie starts at %.2f s\n", start);
}

void LC32LegacyMoviePlayerSetInitialPlaybackTime(id self, SEL cmd,
                                                 NSTimeInterval time) {
    const double previous = LC32MovieTimeBound(self, LC32MovieInitialTimeKey);
    LC32SetMovieTimeBound(self, LC32MovieInitialTimeKey, time);
    const double start = LC32MovieTimeBound(self, LC32MovieInitialTimeKey);
    id item = LC32MoviePlayerCurrentItem(self);
    if(!item || start == previous) return;
    /* It says where playback starts: move a movie still at its old start (or
     * not loaded yet, NaN), but leave one under way where it is. */
    const double current = ((double (*)(id, SEL))objc_msgSend)(
        self, @selector(currentPlaybackTime));
    const bool underWay = current > 0.05 &&
        std::fabs(current - previous) > 0.05;
    LC32ApplyMovieInitialTime(self, item, !underWay);
    // An end counts only when it is past the start.
    if(LC32MovieTimeBound(self, LC32MovieEndTimeKey) > 0)
        LC32ApplyMovieEndTime(self, item);
}

void LC32LegacyMoviePlayerSetEndPlaybackTime(id self, SEL cmd,
                                             NSTimeInterval time) {
    LC32SetMovieTimeBound(self, LC32MovieEndTimeKey, time);
    if(id item = LC32MoviePlayerCurrentItem(self))
        LC32ApplyMovieEndTime(self, item);
}

// Also reached from the native -play, which prepares the player first.
void LC32LegacyMoviePlayerPrepareToPlay(id self, SEL cmd) {
    LC32SetMoviePlayerStopped(self, false);
    objc_setAssociatedObject(self, LC32MoviePlayerPreparedKey, @YES,
        OBJC_ASSOCIATION_RETAIN);
    objc_setAssociatedObject(self, LC32MoviePlayerPlayingPostedKey, nil,
        OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    id previousItem = LC32MoviePlayerCurrentItem(self);
    ((void (*)(id, SEL))LC32OriginalMoviePlayerPrepareToPlay)(self, cmd);
    id item = LC32MoviePlayerCurrentItem(self);
    if(!item || item == previousItem) return;
    if(LC32MovieTimeBound(self, LC32MovieInitialTimeKey) > 0)
        LC32ApplyMovieInitialTime(self, item, true);
    if(LC32MovieTimeBound(self, LC32MovieEndTimeKey) > 0)
        LC32ApplyMovieEndTime(self, item);
}

/*
 * A movie whose repeatMode is One never finished by itself on iPhone OS 3-8.
 * Current MediaPlayer maps repeatMode to its player controller's looping and
 * keeps the movie going, but -_avPlayerItemDidPlayToEndNotification: still
 * posts DidFinish (PlaybackEnded) at the end of every pass. BioShock embeds
 * its main-menu buttons in a looping background movie's view and removes that
 * view on DidFinish, so the menu vanished after 23 s and left a black screen.
 */
bool LC32IsRepeatingMovieLoopEnd(id object, NSDictionary *userInfo) {
    if(![object respondsToSelector:@selector(repeatMode)] ||
       ((NSInteger (*)(id, SEL))objc_msgSend)(
           object, @selector(repeatMode)) != 1)    // MPMovieRepeatModeOne
        return false;
    static NSString *reasonKey = ^NSString * {
        NSString *__strong *key = (NSString *__strong *)dlsym(RTLD_DEFAULT,
            "MPMoviePlayerPlaybackDidFinishReasonUserInfoKey");
        return key && *key ? *key
            : @"MPMoviePlayerPlaybackDidFinishReasonUserInfoKey";
    }();
    id reason = [userInfo isKindOfClass:NSDictionary.class]
        ? userInfo[reasonKey] : nil;
    return [reason respondsToSelector:@selector(integerValue)] &&
        [reason integerValue] == 0;                 // PlaybackEnded
}

bool LC32ShouldDropMovieNotification(NSString *name, id object,
                                     NSDictionary *userInfo) {
    if(!name || !(name == LC32MoviePlayerDidFinishName ||
                  [name isEqualToString:LC32MoviePlayerDidFinishName]))
        return false;
    return LC32MoviePlayerWasStopped(object) ||
        LC32IsRepeatingMovieLoopEnd(object, userInfo);
}

/*
 * iPhone OS posted PlaybackStateDidChange when a movie played to its end,
 * before PlaybackDidFinish; current MediaPlayer goes to Paused without one.
 * Gameloft's MoviePlayer (Asphalt 7) keeps an "is playing" flag from the
 * state notifications and leaves its intro only when that flag is clear and
 * DidFinish has set its "ended" flag, so a movie watched to the end left the
 * game on a black screen with only its Skip button. (Its Paused handler also
 * clears "ended", so the state change has to come first.) Remember the last
 * state each player announced and post the missing change before DidFinish.
 */
const void *LC32MoviePlayerAnnouncedStateKey =
    &LC32MoviePlayerAnnouncedStateKey;

NSInteger LC32MoviePlayerState(id player) {
    return [player respondsToSelector:@selector(playbackState)]
        ? ((NSInteger (*)(id, SEL))objc_msgSend)(player,
            @selector(playbackState)) : -1;
}

void LC32BeforeMovieNotification(NSNotificationCenter *center,
                                 NSString *name, id object,
                                 NSDictionary *userInfo) {
    if(!name || !object) return;
    if(LC32MoviePlayerStateChangeName &&
            [name isEqualToString:LC32MoviePlayerStateChangeName]) {
        const NSInteger state = LC32MoviePlayerState(object);
        if(state == 1 /* Playing */) {
            objc_setAssociatedObject(object, LC32MoviePlayerStartedPlayingKey,
                @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        objc_setAssociatedObject(object, LC32MoviePlayerAnnouncedStateKey,
            @(state), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        return;
    }
    if(LC32MoviePlayerDidFinishName &&
            [name isEqualToString:LC32MoviePlayerDidFinishName]) {
        LC32UntrackActiveMoviePlayer(object);
    }
    if(!LC32MoviePlayerStateChangeName || !LC32MoviePlayerDidFinishName ||
            ![name isEqualToString:LC32MoviePlayerDidFinishName]) return;
    static NSString *reasonKey = ^NSString * {
        NSString *__strong *key = (NSString *__strong *)dlsym(RTLD_DEFAULT,
            "MPMoviePlayerPlaybackDidFinishReasonUserInfoKey");
        return key && *key ? *key
            : @"MPMoviePlayerPlaybackDidFinishReasonUserInfoKey";
    }();
    id reason = [userInfo isKindOfClass:NSDictionary.class]
        ? userInfo[reasonKey] : nil;
    NSNumber *announced = objc_getAssociatedObject(object,
        LC32MoviePlayerAnnouncedStateKey);
    const NSInteger state = LC32MoviePlayerState(object);
    if(![reason respondsToSelector:@selector(integerValue)] ||
            [reason integerValue] != 0 /* PlaybackEnded */ ||
            announced.integerValue != 1 /* Playing */ || state < 0 ||
            state == 1) return;
    objc_setAssociatedObject(object, LC32MoviePlayerAnnouncedStateKey, @(state),
        OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    /* The movie is finishing now: a dismissal from the app's state handler
     * must not post a second DidFinish (UserExited) of its own. */
    objc_setAssociatedObject(object, LC32MoviePlayerFinishedKey, @YES,
        OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    ((void (*)(id, SEL, id, id, id))
        LC32OriginalPostNotificationNameObjectUserInfo)(center,
            @selector(postNotificationName:object:userInfo:),
            LC32MoviePlayerStateChangeName, object, nil);
}

void LC32LegacyPostNotification(NSNotificationCenter *self, SEL cmd,
                                NSNotification *note) {
    if(LC32ShouldDropMovieNotification(note.name, note.object, note.userInfo))
        return;
    LC32BeforeMovieNotification(self, note.name, note.object, note.userInfo);
    ((void (*)(id, SEL, id))LC32OriginalPostNotification)(self, cmd, note);
}

void LC32LegacyPostNotificationNameObjectUserInfo(NSNotificationCenter *self,
        SEL cmd, NSNotificationName name, id object, NSDictionary *userInfo) {
    if(LC32ShouldDropMovieNotification(name, object, userInfo)) return;
    LC32BeforeMovieNotification(self, name, object, userInfo);
    ((void (*)(id, SEL, id, id, id))
        LC32OriginalPostNotificationNameObjectUserInfo)(
            self, cmd, name, object, userInfo);
}

bool LC32MoviePlayerIsPlaying(id player) {
    return [player respondsToSelector:@selector(playbackState)] &&
        ((NSInteger (*)(id, SEL))objc_msgSend)(
            player, @selector(playbackState)) == 1;   // Playing
}

void LC32PostPlayingWhenStarted(__weak id weakPlayer, int attempt) {
    id player = weakPlayer;
    if(!player || LC32MoviePlayerWasStopped(player) ||
            objc_getAssociatedObject(player, LC32MoviePlayerPlayingPostedKey))
        return;
    if(LC32MoviePlayerIsPlaying(player)) {
        objc_setAssociatedObject(player, LC32MoviePlayerPlayingPostedKey, @YES,
            OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(player, LC32MoviePlayerAnnouncedStateKey, @1,
            OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [NSNotificationCenter.defaultCenter
            postNotificationName:LC32MoviePlayerStateChangeName object:player];
        return;
    }
    if(attempt >= LC32PlayingPollLimit) return;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, LC32PlayingPollDelay),
        dispatch_get_main_queue(), ^{
            LC32PostPlayingWhenStarted(weakPlayer, attempt + 1);
        });
}

void LC32AutoplayWhenPlayable(id player) {
    if(!player || LC32MoviePlayerWasStopped(player) ||
            objc_getAssociatedObject(player, LC32MoviePlayerAutoplayedKey) ||
            ![player respondsToSelector:@selector(shouldAutoplay)] ||
            ![player respondsToSelector:@selector(loadState)] ||
            !((BOOL (*)(id, SEL))objc_msgSend)(
                player, @selector(shouldAutoplay)))
        return;
    const NSUInteger loadState = ((NSUInteger (*)(id, SEL))objc_msgSend)(
        player, @selector(loadState));
    if(!(loadState & 1)) return;   // MPMovieLoadStatePlayable
    objc_setAssociatedObject(player, LC32MoviePlayerAutoplayedKey, @YES,
        OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    if(!LC32MoviePlayerIsPlaying(player)) {
        ((void (*)(id, SEL))objc_msgSend)(player, @selector(play));
    }
}

/* iPhone OS 3.x-5 still posted MPMoviePlayerContentPreloadDidFinishNotification
 * once a movie had preloaded (deprecated since 3.2, no longer posted now).
 * Gameloft's Asphalt 6 HD builds its intro overlay (the Skip button and
 * subtitles, -[MoviePlayer substView_init]) only from that notification, so
 * the intro could not be skipped. Post it once per player when it becomes
 * playable, as the old framework did. */
const void *LC32MoviePlayerPreloadPostedKey = &LC32MoviePlayerPreloadPostedKey;

void LC32PostPreloadFinishedWhenPlayable(id player) {
    if(!player || LC32MoviePlayerWasStopped(player) ||
            objc_getAssociatedObject(player, LC32MoviePlayerPreloadPostedKey) ||
            ![player respondsToSelector:@selector(loadState)])
        return;
    const NSUInteger loadState = ((NSUInteger (*)(id, SEL))objc_msgSend)(
        player, @selector(loadState));
    if(!(loadState & 1)) return;   // MPMovieLoadStatePlayable
    objc_setAssociatedObject(player, LC32MoviePlayerPreloadPostedKey, @YES,
        OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [NSNotificationCenter.defaultCenter
        postNotificationName:@"MPMoviePlayerContentPreloadDidFinishNotification"
                      object:player];
}

void LC32InstallLegacyMoviePlayerPlayingNotification() {
    NSString *__strong *stateName = (NSString *__strong *)dlsym(
        RTLD_DEFAULT, "MPMoviePlayerPlaybackStateDidChangeNotification");
    NSString *__strong *loadName = (NSString *__strong *)dlsym(
        RTLD_DEFAULT, "MPMoviePlayerLoadStateDidChangeNotification");
    if(!stateName || !*stateName || !loadName || !*loadName) return;
    LC32MoviePlayerStateChangeName = *stateName;
    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    if(LC32MoviePlayerDidFinishName) {
        [center addObserverForName:LC32MoviePlayerDidFinishName object:nil
            queue:nil usingBlock:^(NSNotification *note) {
                if(note.object) objc_setAssociatedObject(note.object,
                    LC32MoviePlayerFinishedKey, @YES,
                    OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            }];
    }
    // A real "playing" notification makes the synthesized one unnecessary.
    [center addObserverForName:*stateName object:nil queue:nil
        usingBlock:^(NSNotification *note) {
            if(LC32MoviePlayerIsPlaying(note.object)) {
                objc_setAssociatedObject(note.object,
                    LC32MoviePlayerPlayingPostedKey, @YES,
                    OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            }
        }];
    [center addObserverForName:*loadName object:nil queue:nil
        usingBlock:^(NSNotification *note) {
            __weak id weakPlayer = note.object;
            dispatch_async(dispatch_get_main_queue(), ^{
                LC32TurnMovieInGameCanvas(weakPlayer);
                LC32AutoplayWhenPlayable(weakPlayer);
                LC32PostPreloadFinishedWhenPlayable(weakPlayer);
                LC32PostPlayingWhenStarted(weakPlayer, 0);
            });
        }];
}

/*
 * iPhone OS drew a movie inside MPMoviePlayerController.view wherever the app
 * put that view, under any subviews the app layered on it. Current
 * MediaPlayer attaches its AVPlayerViewController to that view only when the
 * view's superview is a controller's root view (or hostingViewController is
 * set); anywhere else the movie plays unseen. BioShock adds its looping
 * main-menu movie, which carries the menu buttons, to its EAGLView, so the
 * menu showed over black. Host such a player in the nearest controller up
 * the responder chain, and keep the movie under the app's own subviews.
 *
 * Current MediaPlayer's _MPMoviePlayerProxyView also forwards its own frame
 * (including a non-zero origin) to its child AVPlayerView, which shifts the
 * video inside the proxy view whenever an app positions moviePlayer.view at a
 * non-zero origin (e.g. Ace Combat Xi sets frame (-80, 80, 480, 320) before
 * rotating it 90 degrees into a 320x480 window). Keep AVPlayerView aligned to
 * the proxy view's bounds.
 */
Class LC32MovieProxyClass;
IMP LC32OriginalMovieProxyUpdateContainment;
IMP LC32OriginalMovieProxyLayoutSubviews;
IMP LC32OriginalMovieProxyRemoveFromSuperview;
IMP LC32OriginalMoviePlayerView;
const void *LC32MovieBackgroundAttachedKey = &LC32MovieBackgroundAttachedKey;
const void *LC32MovieFallbackHostControllerKey =
    &LC32MovieFallbackHostControllerKey;

bool LC32ViewIsControllerRootView(UIView *view) {
    UIResponder *next = view.nextResponder;
    return [next isKindOfClass:UIViewController.class] &&
        [(UIViewController *)next viewIfLoaded] == view;
}

/*
 * On iOS 3.2-12, MPMoviePlayerController.view already contained its internal
 * subviews (including backgroundView) immediately upon initialization, even
 * before the view was added to a window. Legacy apps (e.g. Cycloramic's
 * TutorialViewController) reach into moviePlayer.view.subviews[0] in
 * viewWillAppear: to clear the background color. Current MediaPlayer's
 * _MPMoviePlayerProxyView starts empty until containment attaches
 * AVPlayerViewController, while backgroundView stays unattached
 * (superview == nil), causing an NSRangeException on __NSArray0.
 *
 * Attach the controller's real backgroundView at index 0 on first -view
 * access when the proxy is empty, and keep AVPlayerView immediately above it
 * (still behind any overlay subviews the app adds).
 */
void LC32AttachMovieBackgroundView(id player, UIView *view) {
    if(!player || !view || !LC32MovieProxyClass ||
            ![view isKindOfClass:LC32MovieProxyClass] ||
            !NSThread.isMainThread ||
            objc_getAssociatedObject(view, LC32MovieBackgroundAttachedKey))
        return;
    if(view.subviews.count != 0 ||
            ![player respondsToSelector:@selector(backgroundView)])
        return;
    static thread_local bool inAttach = false;
    if(inAttach) return;
    struct Guard {
        bool &flag;
        explicit Guard(bool &f) : flag(f) { flag = true; }
        ~Guard() { flag = false; }
    } guard(inAttach);
    UIView *backgroundView = ((UIView *(*)(id, SEL))objc_msgSend)(
        player, @selector(backgroundView));
    if(!backgroundView || backgroundView == view || backgroundView.superview ||
            view.subviews.count != 0)
        return;
    backgroundView.frame = view.bounds;
    backgroundView.autoresizingMask =
        UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [view insertSubview:backgroundView atIndex:0];
    objc_setAssociatedObject(view, LC32MovieBackgroundAttachedKey, @YES,
        OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

UIView *LC32LegacyMoviePlayerView(id self, SEL cmd) {
    UIView *view = ((UIView *(*)(id, SEL))LC32OriginalMoviePlayerView)(
        self, cmd);
    LC32AttachMovieBackgroundView(self, view);
    return view;
}

void LC32FitMovieProxyPlaybackView(UIView *self, id player) {
    if(!player && [self respondsToSelector:@selector(controller)]) {
        player = ((id (*)(id, SEL))objc_msgSend)(self, @selector(controller));
    }
    UIView *backgroundView = nil;
    if(objc_getAssociatedObject(self, LC32MovieBackgroundAttachedKey) &&
            [player respondsToSelector:@selector(backgroundView)]) {
        UIView *candidate = ((UIView *(*)(id, SEL))objc_msgSend)(
            player, @selector(backgroundView));
        if(candidate && candidate.superview == self) {
            backgroundView = candidate;
            if(!CGRectEqualToRect(backgroundView.frame, self.bounds))
                backgroundView.frame = self.bounds;
            if(self.subviews.firstObject != backgroundView)
                [self sendSubviewToBack:backgroundView];
        }
    }
    UIViewController *playback =
        [player respondsToSelector:@selector(playerViewController)]
        ? ((UIViewController *(*)(id, SEL))objc_msgSend)(
            player, @selector(playerViewController)) : nil;
    UIView *playbackView = playback.viewIfLoaded;
    if(playbackView && playbackView.superview == self) {
        if(!CGRectEqualToRect(playbackView.frame, self.bounds))
            playbackView.frame = self.bounds;
        if(backgroundView && backgroundView != playbackView) {
            NSArray<UIView *> *subviews = self.subviews;
            if(subviews.count < 2 || subviews[1] != playbackView)
                [self insertSubview:playbackView aboveSubview:backgroundView];
        } else if(self.subviews.firstObject != playbackView) {
            [self sendSubviewToBack:playbackView];
        }
        if(objc_getAssociatedObject(self, LC32MovieSkipTargetKey) &&
                playbackView.userInteractionEnabled) {
            playbackView.userInteractionEnabled = NO;
        }
    }
}

void LC32UpdateMovieProxyContainmentOnMain(UIView *self, SEL cmd,
                                           UIWindow *window,
                                           UIView *superview, id player,
                                           bool leaving) {
    UIWindow *effectiveWindow = window
        ?: ([superview isKindOfClass:UIWindow.class]
            ? (UIWindow *)superview : superview.window);
    if(!leaving && superview && player &&
            [player respondsToSelector:@selector(hostingViewController)] &&
            [player respondsToSelector:@selector(setHostingViewController:)] &&
            !((id (*)(id, SEL))objc_msgSend)(
                player, @selector(hostingViewController)) &&
            !LC32ViewIsControllerRootView(superview)) {
        UIResponder *responder = superview.nextResponder;
        while(responder && ![responder isKindOfClass:UIViewController.class])
            responder = responder.nextResponder;
        /* A movie view added straight to a window (Prince of Persia Classic
         * HD's main-menu loop, under its EAGLView) or to a subview inside a
         * rooted window has no controller in its own responder chain. */
        if(!responder && effectiveWindow)
            responder = effectiveWindow.rootViewController;
        /* A movie view embedded inside a rootless UIWindow (Hero of Sparta HD
         * adds MPMoviePlayerController.view to its EAGLView with no root VC)
         * still needs a hosting controller for current MediaPlayer to attach
         * its AVPlayerViewController.view. */
        if(!responder && effectiveWindow) {
            LC32EmbeddedMovieHostController *fallback =
                [LC32EmbeddedMovieHostController new];
            objc_setAssociatedObject(self, LC32MovieFallbackHostControllerKey,
                fallback, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            responder = fallback;
        }
        if(responder) {
            ((void (*)(id, SEL, id))objc_msgSend)(player,
                @selector(setHostingViewController:), responder);
            fprintf(stderr, "LC32: embedded movie view in %s hosted by %s\n",
                class_getName(object_getClass(superview)),
                class_getName(object_getClass(responder)));
        }
    }
    ((void (*)(id, SEL, id, id))LC32OriginalMovieProxyUpdateContainment)(
        self, cmd, window, superview);
    if(leaving && player) {
        UIViewController *fallback = objc_getAssociatedObject(
            self, LC32MovieFallbackHostControllerKey);
        if(fallback) {
            if([player respondsToSelector:@selector(hostingViewController)] &&
                    [player respondsToSelector:@selector(setHostingViewController:)] &&
                    ((id (*)(id, SEL))objc_msgSend)(
                        player, @selector(hostingViewController)) == fallback) {
                ((void (*)(id, SEL, id))objc_msgSend)(player,
                    @selector(setHostingViewController:), nil);
            }
            objc_setAssociatedObject(self, LC32MovieFallbackHostControllerKey,
                nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
    }
    LC32FitMovieProxyPlaybackView(self, player);
    /* A swallowed full-screen request (LC32KeepMovieInGameWindow) is settled
     * once the movie's view is in a window. The app may attach it only when
     * it presents the movie, after every other check ran (Asphalt 7). */
    if(!leaving && effectiveWindow && player &&
            objc_getAssociatedObject(player, LC32MovieFullscreenRequestedKey)) {
        __weak id weakPlayer = player;
        dispatch_async(dispatch_get_main_queue(), ^{
            LC32TurnMovieInGameCanvas(weakPlayer);
        });
    }
    /* An MPMoviePlayerViewController's view added straight to a rootless iPad
     * UIWindow (e.g. Brothers in Arms 2 HD) runs AVPlayerViewController inline
     * without showing Done/playback controls even when controlStyle != None.
     * Defer to the next run-loop turn so any synchronous setControlStyle:0 or
     * setFullscreen:YES right after addSubview: settles first. */
    if(!leaving && effectiveWindow && superview == effectiveWindow &&
            UIDevice.currentDevice.userInterfaceIdiom ==
                UIUserInterfaceIdiomPad) {
        __weak UIView *weakView = self;
        dispatch_async(dispatch_get_main_queue(), ^{
            LC32AttachRootlessIPadDirectMovieTapSkip(weakView);
        });
    }
}

void LC32LegacyMovieProxyUpdateContainment(UIView *self, SEL cmd,
                                           UIWindow *window,
                                           UIView *superview) {
    id player = [self respondsToSelector:@selector(controller)]
        ? ((id (*)(id, SEL))objc_msgSend)(self, @selector(controller)) : nil;
    const bool leaving = (self.superview && !superview) ||
        (self.window && !window);
    if(!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if(leaving ? (self.superview && self.window)
                       : ((superview && self.superview != superview) ||
                          (window && self.window != window)))
                return;
            LC32UpdateMovieProxyContainmentOnMain(
                self, cmd, window, superview, player, leaving);
        });
        return;
    }
    LC32UpdateMovieProxyContainmentOnMain(
        self, cmd, window, superview, player, leaving);
}

/* Legacy games that drive their render loop on a worker thread (Hero of Sparta
 * HD's -[MoviePlayer freeMovie]) tear down MPMoviePlayerController.view with
 * -removeFromSuperview off-main. Once AVPlayerViewController is attached,
 * MediaPlayer's containment teardown asserts main thread and throws
 * NSInternalInconsistencyException. Hop off-main removals to the main queue
 * while retaining the controller until removal completes. */
static void LC32InvokeOriginalMovieProxyRemoveFromSuperview(
        UIView *self, SEL cmd) {
    if(LC32OriginalMovieProxyRemoveFromSuperview) {
        ((void (*)(id, SEL))LC32OriginalMovieProxyRemoveFromSuperview)(
            self, cmd);
    } else if(LC32MovieProxyClass) {
        struct objc_super sup = {self, class_getSuperclass(LC32MovieProxyClass)};
        ((void (*)(struct objc_super *, SEL))objc_msgSendSuper)(&sup, cmd);
    }
}

void LC32LegacyMovieProxyRemoveFromSuperview(UIView *self, SEL cmd) {
    UIWindow *pendingWindow = LC32UIKitTakePendingWindowAdd(self);
    if(!NSThread.isMainThread) {
        UIView *expectedSuperview = self.superview ?: pendingWindow;
        if(!expectedSuperview) return;
        id player = [self respondsToSelector:@selector(controller)]
            ? ((id (*)(id, SEL))objc_msgSend)(self, @selector(controller)) : nil;
        UIResponder *next = self.nextResponder;
        static SEL allowsWeak = sel_registerName("allowsWeakReference");
        UIViewController *owner =
            [next isKindOfClass:UIViewController.class] &&
            ((BOOL (*)(id, SEL))objc_msgSend)(next, allowsWeak)
                ? (UIViewController *)next : nil;
        dispatch_async(dispatch_get_main_queue(), ^{
            (void)player;
            (void)owner;
            if(self.superview == expectedSuperview ||
                    (pendingWindow && self.window == pendingWindow)) {
                struct SuppressGuard {
                    bool prev;
                    SuppressGuard()
                        : prev(LC32UIKitSetSuppressPendingWindowAddCancel(
                              true)) {}
                    ~SuppressGuard() {
                        LC32UIKitSetSuppressPendingWindowAddCancel(prev);
                    }
                } guard;
                LC32InvokeOriginalMovieProxyRemoveFromSuperview(self, cmd);
            }
        });
        return;
    }
    LC32InvokeOriginalMovieProxyRemoveFromSuperview(self, cmd);
}

void LC32LegacyMovieProxyLayoutSubviews(UIView *self, SEL cmd) {
    if(LC32OriginalMovieProxyLayoutSubviews) {
        ((void (*)(id, SEL))LC32OriginalMovieProxyLayoutSubviews)(self, cmd);
    } else if(LC32MovieProxyClass) {
        struct objc_super sup = {self, class_getSuperclass(LC32MovieProxyClass)};
        ((void (*)(struct objc_super *, SEL))objc_msgSendSuper)(&sup, cmd);
    }
    LC32FitMovieProxyPlaybackView(self, nil);
}

void LC32InstallLegacyMovieProxyHook() {
    Class proxyClass = NSClassFromString(@"_MPMoviePlayerProxyView");
    Method update = class_getInstanceMethod(
        proxyClass,
        NSSelectorFromString(@"_updateContainmentInWindow:superview:"));
    if(!proxyClass || !update || LC32OriginalMovieProxyUpdateContainment) return;
    LC32MovieProxyClass = proxyClass;
    LC32OriginalMovieProxyUpdateContainment = method_setImplementation(
        update, (IMP)LC32LegacyMovieProxyUpdateContainment);
    Method layout = class_getInstanceMethod(proxyClass, @selector(layoutSubviews));
    if(layout) {
        if(!class_addMethod(proxyClass, @selector(layoutSubviews),
                (IMP)LC32LegacyMovieProxyLayoutSubviews,
                method_getTypeEncoding(layout))) {
            LC32OriginalMovieProxyLayoutSubviews = method_setImplementation(
                layout, (IMP)LC32LegacyMovieProxyLayoutSubviews);
        }
    }
    Method remove = class_getInstanceMethod(
        proxyClass, @selector(removeFromSuperview));
    if(remove) {
        if(!class_addMethod(proxyClass, @selector(removeFromSuperview),
                (IMP)LC32LegacyMovieProxyRemoveFromSuperview,
                method_getTypeEncoding(remove))) {
            LC32OriginalMovieProxyRemoveFromSuperview = method_setImplementation(
                remove, (IMP)LC32LegacyMovieProxyRemoveFromSuperview);
        }
    }
}

void LC32InstallLegacyMoviePlayerStopHooks() {
    LC32InstallLegacyMovieProxyHook();
    Class playerClass = NSClassFromString(@"MPMoviePlayerController");
    NSString *__strong *finishName = (NSString *__strong *)dlsym(
        RTLD_DEFAULT, "MPMoviePlayerPlaybackDidFinishNotification");
    Method stop = class_getInstanceMethod(playerClass, @selector(stop));
    Method play = class_getInstanceMethod(playerClass, @selector(play));
    Method prepare = class_getInstanceMethod(playerClass,
                                             @selector(prepareToPlay));
    Method init = class_getInstanceMethod(playerClass,
                                          @selector(initWithContentURL:));
    Method post = class_getInstanceMethod(NSNotificationCenter.class,
                                          @selector(postNotification:));
    Method postName = class_getInstanceMethod(NSNotificationCenter.class,
        @selector(postNotificationName:object:userInfo:));
    if(!finishName || !*finishName || !stop || !play || !prepare || !init ||
       !post || !postName) return;
    LC32MoviePlayerDidFinishName = *finishName;
    LC32InstallMovieAppLifecycleObservers();
    LC32OriginalMoviePlayerStop = method_setImplementation(
        stop, (IMP)LC32LegacyMoviePlayerStop);
    Method pauseMethod = class_getInstanceMethod(playerClass, @selector(pause));
    if(pauseMethod && !LC32OriginalMoviePlayerPause) {
        LC32OriginalMoviePlayerPause = method_setImplementation(
            pauseMethod, (IMP)LC32LegacyMoviePlayerPause);
    }
    LC32OriginalMoviePlayerPlay = method_setImplementation(
        play, (IMP)LC32LegacyMoviePlayerPlay);
    LC32OriginalMoviePlayerPrepareToPlay = method_setImplementation(
        prepare, (IMP)LC32LegacyMoviePlayerPrepareToPlay);
    LC32OriginalMoviePlayerInitWithContentURL = method_setImplementation(
        init, (IMP)LC32LegacyMoviePlayerInitWithContentURL);
    LC32OriginalPostNotification = method_setImplementation(
        post, (IMP)LC32LegacyPostNotification);
    LC32OriginalPostNotificationNameObjectUserInfo = method_setImplementation(
        postName, (IMP)LC32LegacyPostNotificationNameObjectUserInfo);
    Method fullscreen = class_getInstanceMethod(playerClass,
        @selector(setFullscreen:));
    Method fullscreenAnimated = class_getInstanceMethod(playerClass,
        @selector(setFullscreen:animated:));
    if(fullscreen && fullscreenAnimated) {
        LC32OriginalMoviePlayerSetFullscreen = method_setImplementation(
            fullscreen, (IMP)LC32LegacyMoviePlayerSetFullscreen);
        LC32OriginalMoviePlayerSetFullscreenAnimated = method_setImplementation(
            fullscreenAnimated, (IMP)LC32LegacyMoviePlayerSetFullscreenAnimated);
    }
    Method initialTime = class_getInstanceMethod(playerClass,
        @selector(setInitialPlaybackTime:));
    Method endTime = class_getInstanceMethod(playerClass,
        @selector(setEndPlaybackTime:));
    if(initialTime && endTime) {
        method_setImplementation(initialTime,
            (IMP)LC32LegacyMoviePlayerSetInitialPlaybackTime);
        method_setImplementation(endTime,
            (IMP)LC32LegacyMoviePlayerSetEndPlaybackTime);
    }
    Method viewMethod = class_getInstanceMethod(playerClass, @selector(view));
    if(viewMethod && !LC32OriginalMoviePlayerView) {
        LC32OriginalMoviePlayerView = method_setImplementation(
            viewMethod, (IMP)LC32LegacyMoviePlayerView);
    }
    Method setContentURL = class_getInstanceMethod(
        playerClass, @selector(setContentURL:));
    if(setContentURL && !LC32OriginalMoviePlayerSetContentURL) {
        LC32OriginalMoviePlayerSetContentURL = method_setImplementation(
            setContentURL, (IMP)LC32LegacyMoviePlayerSetContentURL);
    }
    Method loadState = class_getInstanceMethod(
        playerClass, @selector(loadState));
    if(loadState && !LC32OriginalMoviePlayerLoadState) {
        LC32OriginalMoviePlayerLoadState = method_setImplementation(
            loadState, (IMP)LC32LegacyMoviePlayerLoadState);
    }
}

// The app's own DidFinish handlers run first (they were registered before the
// presentation); an app that dismisses the movie itself leaves nothing to do.
extern "C" void LC32RefitFullScreenRootlessWindowAfterMovie(UIWindow *window);
const void *LC32MovieHelperPresenterKey = &LC32MovieHelperPresenterKey;
// Set around our own auto-dismiss (main thread only).
bool LC32DismissMovieWithoutAnimation;

void LC32DismissMoviePlayerWhenFinished(UIViewController *presenter,
                                        UIViewController *controller) {
    id player = LC32MoviePlayerOfController(controller);
    if(!player || !LC32MoviePlayerDidFinishName) return;
    __block id observer = nil;
    __weak id weakPlayer = player;
    void (^dismiss)(void) = ^{
        objc_setAssociatedObject(weakPlayer, LC32MoviePlayerAutoDismissKey,
            nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        if(observer) {
            [NSNotificationCenter.defaultCenter removeObserver:observer];
            observer = nil;
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            /* Usually presenter.presentedViewController; above a previous
             * movie that never went away (LC32PresentMoviePlayerWhenAttached)
             * dismissing from the presenter takes both down. */
            if(!controller.presentingViewController ||
                    controller.isBeingDismissed) return;
            UIViewController *top = presenter.presentedViewController;
            if(top != controller) {
                fprintf(stderr, "LC32: dismissing movie together with "
                    "the %s under it\n", class_getName(object_getClass(top)));
            }
            /* Without animation: on an iOS 27 device the scene can turn
             * (and the game view with it) during the dismiss animation,
             * which cancels it. UIKit then still lists the movie as
             * presented while its view has left the window, and drops
             * every later presentation from this presenter (Air Mail's
             * upsell: audio over black). */
            // The presenter's view leaves the window under a full-screen movie.
            UIWindow *window = controller.viewIfLoaded.window ?:
                presenter.viewIfLoaded.window;
            UIViewController *helper = objc_getAssociatedObject(
                presenter, LC32MovieHelperPresenterKey) ? presenter : nil;
            LC32DismissMovieWithoutAnimation = true;
            ((void (*)(id, SEL))objc_msgSend)(presenter,
                @selector(dismissMoviePlayerViewControllerAnimated));
            LC32DismissMovieWithoutAnimation = false;
            if(helper) [helper.viewIfLoaded removeFromSuperview];
            LC32RefitFullScreenRootlessWindowAfterMovie(window);
        });
    };
    objc_setAssociatedObject(player, LC32MoviePlayerAutoDismissKey, dismiss,
        OBJC_ASSOCIATION_COPY_NONATOMIC);
    observer = [NSNotificationCenter.defaultCenter
        addObserverForName:LC32MoviePlayerDidFinishName object:player queue:nil
        usingBlock:^(NSNotification *) {
            LC32RunMovieAutoDismiss(weakPlayer);
        }];
}

void LC32PresentMoviePlayerWhenAttached(UIViewController *presenter,
                                        UIViewController *controller,
                                        int attempt);

/* UIKit can drop a presentation and only log it (busy presenter, presenter
 * view out of the window). The autoplaying movie is then heard over a black
 * screen, which iOS 5 never did. Present again if the movie is still not up
 * once everything has been quiet for a while: a presentation UIKit merely
 * deferred behind a running transition still goes up by itself (Starfront),
 * and presenting it a second time throws "present modally an active
 * controller". Only the latest movie the app asked for is retried. */
constexpr int LC32PresentVerifyRetries = 2;
constexpr int LC32PresentVerifyQuietChecks = 6;     // 6 x 250 ms
constexpr int LC32PresentVerifyChecks = 60;         // 15 s
constexpr int64_t LC32PresentVerifyDelay = 250 * NSEC_PER_MSEC;
const void *LC32PresentVerifyRetriesKey = &LC32PresentVerifyRetriesKey;
const void *LC32MovieDismissedByAppKey = &LC32MovieDismissedByAppKey;
__weak UIViewController *LC32LatestPresentedMovieController;
__weak UIViewController *LC32DismissingMovieController;
__weak UIViewController *LC32DismissingMoviePresenter;
constexpr int LC32AutoLoadRetryLimit = 60;           // 60 x 50 ms = 3 s
constexpr int64_t LC32AutoLoadRetryDelay = 50 * NSEC_PER_MSEC;

/* Whether a previous MPMoviePlayerViewController dismissal is still running.
 * While UIKit's legacy dismissal transition is in flight, UIWindowController
 * retains the previous presenting controller (e.g. Starfront Collision HD's
 * old MoviePlayer, which only unregisters from NSNotificationCenter in
 * -dealloc). Auto-loading or presenting the next movie before that dismissal
 * completes delivers PlaybackStateDidChange to the still-alive old MoviePlayer
 * (which sees its own stopped player and marks the new movie finished) and
 * collides with the active window transition. */
bool LC32MovieDismissalInProgress(UIViewController *exclude) {
    UIViewController *dismissing = LC32DismissingMovieController;
    UIViewController *presenter = LC32DismissingMoviePresenter;
    if(dismissing && dismissing != exclude &&
            (dismissing.isBeingDismissed ||
             dismissing.presentingViewController ||
             dismissing.transitionCoordinator)) {
        return true;
    }
    if(presenter && presenter != exclude &&
            (presenter.transitionCoordinator ||
             (dismissing && dismissing != exclude &&
              presenter.presentedViewController == dismissing))) {
        return true;
    }
    return false;
}

/* Whether the latest movie controller is still being presented (its
 * presentation animation has not completed). */
extern "C" bool LC32UIKitMoviePresentationInProgress(void) {
    UIViewController *controller = LC32LatestPresentedMovieController;
    return controller && controller.isBeingPresented;
}

bool LC32ControllerChainInTransition(UIViewController *controller) {
    for(UIViewController *c = controller; c; c = c.presentingViewController) {
        if(c.transitionCoordinator || c.isBeingPresented ||
                c.isBeingDismissed) return true;
    }
    return false;
}

void LC32VerifyMoviePresented(UIViewController *presenter,
                              UIViewController *controller, int checks,
                              int quiet) {
    __weak UIViewController *weakPresenter = presenter;
    __weak UIViewController *weakController = controller;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, LC32PresentVerifyDelay),
            dispatch_get_main_queue(), ^{
        UIViewController *presenter = weakPresenter;
        UIViewController *controller = weakController;
        if(!presenter || !controller ||
                controller != LC32LatestPresentedMovieController) return;
        if(controller.presentingViewController || controller.isBeingPresented ||
                controller.isBeingDismissed ||
                objc_getAssociatedObject(controller, LC32MovieDismissedByAppKey))
            return;
        id player = LC32MoviePlayerOfController(controller);
        if(!player || LC32MoviePlayerWasStopped(player) ||
                objc_getAssociatedObject(player, LC32MoviePlayerFinishedKey))
            return;
        UIWindow *window = presenter.viewIfLoaded.window;
        const bool settled = window && !presenter.presentedViewController &&
            !LC32ControllerChainInTransition(presenter) &&
            !LC32ControllerChainInTransition(window.rootViewController);
        const int nowQuiet = settled ? quiet + 1 : 0;
        if(nowQuiet < LC32PresentVerifyQuietChecks) {
            if(checks + 1 < LC32PresentVerifyChecks) {
                LC32VerifyMoviePresented(presenter, controller, checks + 1,
                                         nowQuiet);
            }
            return;
        }
        NSNumber *retries = objc_getAssociatedObject(controller,
                                                     LC32PresentVerifyRetriesKey);
        fprintf(stderr, "LC32: movie presentation was dropped (retry %d): "
            "presenter=%s %p controller=%p\n", retries.intValue,
            class_getName(object_getClass(presenter)), (__bridge void *)presenter,
            (__bridge void *)controller);
        if(retries.intValue >= LC32PresentVerifyRetries) return;
        objc_setAssociatedObject(controller, LC32PresentVerifyRetriesKey,
            @(retries.intValue + 1), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        LC32PresentMoviePlayerWhenAttached(presenter, controller, 0);
    });
}

/* Present from a plain controller whose (empty) view sits in the game's
 * window: Unity's own controller can be left unable to present (see
 * LC32DismissMoviePlayerWhenFinished). The helper's view is removed once the
 * movie is dismissed. */
void LC32PresentMovieFromHelper(UIViewController *presenter,
                                UIViewController *controller) {
    UIWindow *window = presenter.viewIfLoaded.window;
    UIViewController *helper = [UIViewController new];
    objc_setAssociatedObject(helper, LC32MovieHelperPresenterKey, @YES,
        OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    // Keep it alive with the movie.
    objc_setAssociatedObject(controller, LC32MovieHelperPresenterKey, helper,
        OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    UIView *view = helper.view;
    view.frame = CGRectZero;
    view.userInteractionEnabled = NO;
    [window addSubview:view];
    ((void (*)(id, SEL, id))LC32OriginalPresentMoviePlayerViewController)(
        helper, @selector(presentMoviePlayerViewControllerAnimated:),
        controller);
    id player = LC32MoviePlayerOfController(controller);
    LC32DismissMoviePlayerWhenFinished(helper, controller);
    (void)player;
    LC32LatestPresentedMovieController = controller;
    fprintf(stderr, "LC32: movie from helper: presenting=%d being=%d\n",
        controller.presentingViewController != nil,
        (int)controller.isBeingPresented);
}

void LC32PresentMoviePlayerWhenAttached(UIViewController *presenter,
                                        UIViewController *controller,
                                        int attempt) {
    // The app stopped (and dismissed) this movie while it was still loading.
    if(LC32MoviePlayerWasStopped(LC32MoviePlayerOfController(controller))) {
        return;
    }
    /* Already up (Asphalt 6 presents its intro from both its resume path
     * and the preload notification): old UIKit ignored the second request,
     * current UIKit throws "present modally an active controller". */
    if(controller.presentingViewController || controller.isBeingPresented) {
        return;
    }
    /* The previous movie is still up or still animating away. Unity presents
     * Air Mail's upsell from the logo's DidFinish, while the logo's dismissal
     * (above) is still running; iOS 5 queued that, current UIKit drops the
     * request ("while a presentation or dismiss is in progress") and the
     * autoplaying upsell is only heard, over a black screen. Wait for the
     * transition, and take down a dead movie nobody dismissed. */
    UIViewController *previous = presenter.presentedViewController;
    if(previous && previous != controller) {
        UIViewController *top = previous;
        while(top.presentedViewController) top = top.presentedViewController;
        /* UIKit lists a movie whose view already left the window and that is
         * in no transition: its dismissal was cancelled. Nothing can be
         * presented from this presenter any more; use a fresh one. */
        const bool orphaned = LC32MoviePlayerOfController(top) &&
            !top.viewIfLoaded.window && !top.isBeingDismissed &&
            !top.isBeingPresented && !top.transitionCoordinator &&
            !previous.isBeingDismissed && presenter.viewIfLoaded.window;
        if(orphaned) {
            fprintf(stderr, "LC32: %s is still listed as presented but has "
                "left the window; presenting from a helper\n",
                class_getName(object_getClass(top)));
            [presenter dismissViewControllerAnimated:NO completion:nil];
            LC32PresentMovieFromHelper(presenter, controller);
            return;
        }
        if(attempt < LC32PresentRetryLimit) {
            if(attempt == 0) {
                fprintf(stderr, "LC32: movie present waits for %s%s\n",
                    class_getName(object_getClass(previous)),
                    previous.isBeingDismissed ? " (dismissing)" : "");
            }
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                    LC32PresentRetryDelay), dispatch_get_main_queue(), ^{
                LC32PresentMoviePlayerWhenAttached(presenter, controller,
                                                   attempt + 1);
            });
            return;
        }
        /* A finished movie that is still up (its dismissal never completed
         * on an iOS 27 device; a non-animated dismiss did not take it down
         * either): show the next one above it. Dismissing the new movie from
         * the presenter later removes both. */
        if(LC32MoviePlayerOfController(top) && top != controller &&
                !top.isBeingDismissed && !top.isBeingPresented &&
                !top.transitionCoordinator) {
            fprintf(stderr, "LC32: previous movie %s still up after %d ms "
                "(dismissing=%d, window=%p); presenting above it\n",
                class_getName(object_getClass(top)), attempt * 50,
                (int)previous.isBeingDismissed,
                (__bridge void *)top.viewIfLoaded.window);
            ((void (*)(id, SEL, id))LC32OriginalPresentMoviePlayerViewController)(
                top, @selector(presentMoviePlayerViewControllerAnimated:),
                controller);
            id player = LC32MoviePlayerOfController(controller);
            if(!objc_getAssociatedObject(player, LC32MoviePlayerAutoDismissKey)) {
                LC32DismissMoviePlayerWhenFinished(presenter, controller);
            }
            LC32LatestPresentedMovieController = controller;
            fprintf(stderr, "LC32: movie above previous: presenting=%s "
                "being=%d\n", controller.presentingViewController
                    ? class_getName(object_getClass(
                        controller.presentingViewController)) : "nil",
                (int)controller.isBeingPresented);
            return;
        }
        fprintf(stderr, "LC32: presenter still busy after %d ms with %s "
            "(dismissing=%d presenting=%d coordinator=%d); presenting anyway\n",
            attempt * 50, class_getName(object_getClass(top)),
            (int)top.isBeingDismissed, (int)top.isBeingPresented,
            top.transitionCoordinator != nil);
    }
    if(!previous &&
            (LC32MovieDismissalInProgress(controller) ||
             presenter.transitionCoordinator) &&
            attempt < LC32PresentRetryLimit) {
        if(attempt == 0) {
            fprintf(stderr, "LC32: movie present waits for previous movie "
                "dismissal\n");
        }
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, LC32PresentRetryDelay),
            dispatch_get_main_queue(), ^{
                LC32PresentMoviePlayerWhenAttached(presenter, controller,
                                                   attempt + 1);
            });
        return;
    }
    if(!previous && attempt > 0) {
        fprintf(stderr, "LC32: movie presented after %d ms wait\n",
                attempt * 50);
    }
    if(presenter.viewIfLoaded.window || attempt >= LC32PresentRetryLimit) {
        LC32RecordEmbeddedPresenterGeometry(presenter);
        ((void (*)(id, SEL, id))LC32OriginalPresentMoviePlayerViewController)(
            presenter, @selector(presentMoviePlayerViewControllerAnimated:),
            controller);
        id player = LC32MoviePlayerOfController(controller);
        if(!objc_getAssociatedObject(player, LC32MoviePlayerAutoDismissKey)) {
            LC32DismissMoviePlayerWhenFinished(presenter, controller);
        }
        LC32LatestPresentedMovieController = controller;
        LC32VerifyMoviePresented(presenter, controller, 0, 0);
        LC32RefitFullScreenRootlessWindowAfterMovie(
            presenter.viewIfLoaded.window ?: controller.viewIfLoaded.window);
        return;
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, LC32PresentRetryDelay),
        dispatch_get_main_queue(), ^{
            LC32PresentMoviePlayerWhenAttached(presenter, controller,
                                               attempt + 1);
        });
}

void LC32LegacyPresentMoviePlayerViewController(UIViewController *self,
                                                SEL, UIViewController *controller) {
    LC32PresentMoviePlayerWhenAttached(self, controller, 0);
}

void LC32AutoLoadMoviePlayerController(__weak id weakController, int attempt) {
    id strongController = weakController;
    if(!strongController) return;
    id player = LC32MoviePlayerOfController(strongController);
    // The app may already have stopped it (e.g. the previous movie's
    // DidFinish handler); loading it now would present a dead movie.
    if(!player || LC32MoviePlayerWasStopped(player) ||
            objc_getAssociatedObject(player, LC32MoviePlayerPreparedKey)) return;
    if(![player respondsToSelector:@selector(prepareToPlay)] ||
       ![player respondsToSelector:@selector(loadState)]) return;
    // MPMovieLoadStateUnknown: nobody has started loading it yet.
    const NSUInteger loadState =
        ((NSUInteger (*)(id, SEL))objc_msgSend)(player, @selector(loadState));
    if(loadState != 0) return;
    UIViewController *vc = [strongController isKindOfClass:UIViewController.class]
        ? (UIViewController *)strongController : nil;
    if(LC32MovieDismissalInProgress(vc) && attempt < LC32AutoLoadRetryLimit) {
        if(attempt == 0) {
            fprintf(stderr, "LC32: movie autoload waits for previous movie "
                "dismissal\n");
        }
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, LC32AutoLoadRetryDelay),
            dispatch_get_main_queue(), ^{
                LC32AutoLoadMoviePlayerController(weakController, attempt + 1);
            });
        return;
    }
    if(attempt > 0) {
        fprintf(stderr, "LC32: movie autoload starts after %d ms wait\n",
            attempt * 50);
    }
    // The old shouldAutoplay began playback as soon as the movie loaded;
    // current players only honor it once something asks them to load.
    const BOOL autoplay =
        [player respondsToSelector:@selector(shouldAutoplay)] &&
        ((BOOL (*)(id, SEL))objc_msgSend)(
            player, @selector(shouldAutoplay));
    ((void (*)(id, SEL))objc_msgSend)(player,
        autoplay ? @selector(play) : @selector(prepareToPlay));
}

id LC32LegacyMoviePlayerViewControllerInit(id self, SEL cmd, NSURL *url) {
    id controller = ((id (*)(id, SEL, NSURL *))
        LC32OriginalMoviePlayerViewControllerInit)(self, cmd, url);
    if(!controller) return controller;

    // Presented by the app; never give its player the stand-alone overlay.
    if(id player = LC32MoviePlayerOfController(controller)) {
        objc_setAssociatedObject(player, LC32MoviePlayerOwnedByControllerKey,
            @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    __weak id weakController = controller;
    dispatch_async(dispatch_get_main_queue(), ^{
        LC32AutoLoadMoviePlayerController(weakController, 0);
    });
    return controller;
}

/* iOS 4.3-5 posted DidFinish (UserExited) when an app dismissed a playing
 * MPMoviePlayerViewController. Asphalt 6's Skip button only pauses the movie
 * and dismisses it on 4.3+, then waits for that DidFinish to load its title;
 * current MediaPlayer posts nothing, so the game sat on a black screen. Post
 * it (and stop the player) once, unless the movie already finished. */
IMP LC32OriginalDismissMoviePlayerViewController;

/* The old player stopped, and posted DidFinish, once the dismissal had
 * completed (the movie view had left the screen). Posting while the
 * animated dismissal is still running lets Asphalt 6 start loading its title;
 * the transition's completion then puts the presenter view back into the
 * EAGLView, whose -layoutSubviews redraws the game re-entrantly from inside
 * its loading run-loop pump, and GameSWF asserts (drop_ref). Wait for it. */
constexpr int LC32DismissFinishPollLimit = 60;              // 3 s
constexpr int64_t LC32DismissFinishPollDelay = 50 * NSEC_PER_MSEC;

void LC32ReportDismissedMovieFinished(UIViewController *presenter,
                                      UIViewController *presented,
                                      id player, int attempt) {
    const bool dismissing = presented && (presented.isBeingDismissed ||
        presented.presentingViewController ||
        presenter.presentedViewController == presented ||
        presented.transitionCoordinator);
    if(dismissing && attempt < LC32DismissFinishPollLimit) {
        __weak UIViewController *weakPresenter = presenter;
        __weak UIViewController *weakPresented = presented;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                LC32DismissFinishPollDelay), dispatch_get_main_queue(), ^{
            LC32ReportDismissedMovieFinished(weakPresenter, weakPresented,
                                             player, attempt + 1);
        });
        return;
    }
    // One more turn so the transition's completion work has run too.
    dispatch_async(dispatch_get_main_queue(), ^{
        fprintf(stderr, "LC32: dismissed movie reports DidFinish "
            "(user exited, after %d ms)\n", attempt * 50);
        LC32StopMoviePlayerNatively(player);
        LC32PostMovieDidFinish(player, 2 /* MPMovieFinishReasonUserExited */);
        // Drop the late native DidFinish this -stop may still post.
        LC32SetMoviePlayerStopped(player, true);
    });
}

void LC32LegacyDismissMoviePlayerViewController(UIViewController *self,
                                                SEL cmd) {
    UIViewController *presented = self.presentedViewController;
    id player = LC32MoviePlayerOfController(presented);
    // The app took it down; never present it again (LC32VerifyMoviePresented).
    if(presented) {
        LC32DismissingMovieController = presented;
        LC32DismissingMoviePresenter = self;
        objc_setAssociatedObject(presented, LC32MovieDismissedByAppKey, @YES,
            OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    if(LC32DismissMovieWithoutAnimation) {
        [self dismissViewControllerAnimated:NO completion:nil];
    } else {
        ((void (*)(id, SEL))LC32OriginalDismissMoviePlayerViewController)(
            self, cmd);
    }
    if(player) LC32UntrackActiveMoviePlayer(player);
    if(!player || LC32MoviePlayerWasStopped(player) ||
            objc_getAssociatedObject(player, LC32MoviePlayerFinishedKey))
        return;
    objc_setAssociatedObject(player, LC32MoviePlayerFinishedKey, @YES,
        OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    LC32ReportDismissedMovieFinished(self, presented, player, 0);
}

/*
 * BioShock's cutscenes (PlaneSequence.m4v, WouldYouKindly.m4v, ...) hold a
 * 1280x720 H.264 stream in a track that says 1279x720, so the decoder hands
 * out 1279-pixel-wide 4:2:0 frames. The iPhone's video display (not the
 * Mac's, so the simulator never shows it) draws such an odd-width YUV frame
 * with a green column along its right edge: the last chroma sample is read
 * past the plane. The decoder's own conversion to BGRA handles the odd width
 * correctly, so ask for BGRA frames wherever a movie with an odd width or
 * height is shown. (A video composition cropping to an even size is no
 * fix: its renderer leaves the same green column at the new edge.)
 */
const void *const LC32OddSizeMovieKey = &LC32OddSizeMovieKey;
IMP LC32OriginalPlayerItemInitWithAssetKeys;
IMP LC32OriginalPlayerLayerSetPlayer;
NSHashTable *LC32MoviePlayerLayers;    // main thread only

id LC32CurrentItemOfLayer(CALayer *layer) {
    id player = ((id (*)(id, SEL))objc_msgSend)(layer, @selector(player));
    return [player respondsToSelector:@selector(currentItem)]
        ? ((id (*)(id, SEL))objc_msgSend)(player, @selector(currentItem)) : nil;
}

void LC32ShowMovieLayerAsRGB(CALayer *layer) {
    static SEL attributes = NSSelectorFromString(@"pixelBufferAttributes");
    static SEL setAttributes = NSSelectorFromString(@"setPixelBufferAttributes:");
    static NSDictionary *rgb = @{
        (NSString *)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA)};
    if(![layer respondsToSelector:setAttributes]) return;
    id item = LC32CurrentItemOfLayer(layer);
    if(!item || !objc_getAssociatedObject(item, LC32OddSizeMovieKey)) return;
    // AVKit hands its controller's attributes to the layers it makes; set
    // them there too so a layer it builds later gets them as well.
    UIResponder *responder = [layer.delegate isKindOfClass:UIView.class]
        ? (UIView *)layer.delegate : nil;
    while(responder && ![responder respondsToSelector:setAttributes])
        responder = responder.nextResponder;
    for(id target in @[layer, responder ?: layer]) {
        if(((id (*)(id, SEL))objc_msgSend)(target, attributes)) continue;
        ((void (*)(id, SEL, id))objc_msgSend)(target, setAttributes, rgb);
        fprintf(stderr, "LC32: odd-size movie shown as BGRA frames by %s\n",
            class_getName(object_getClass(target)));
    }
}

void LC32PlayerLayerSetPlayer(CALayer *self, SEL cmd, id player) {
    ((void (*)(id, SEL, id))LC32OriginalPlayerLayerSetPlayer)(self, cmd, player);
    if(!player) return;
    __weak CALayer *weakLayer = self;
    dispatch_block_t remember = ^{
        CALayer *layer = weakLayer;
        if(!layer) return;
        if(!LC32MoviePlayerLayers)
            LC32MoviePlayerLayers = [NSHashTable weakObjectsHashTable];
        [LC32MoviePlayerLayers addObject:layer];
        LC32ShowMovieLayerAsRGB(layer);
    };
    if(NSThread.isMainThread) remember();
    else dispatch_async(dispatch_get_main_queue(), remember);
}

void LC32MarkOddSizeMovie(id item, id asset) {
    static SEL loadValues =
        NSSelectorFromString(@"loadValuesAsynchronouslyForKeys:completionHandler:");
    if(![asset respondsToSelector:loadValues]) return;
    __weak id weakItem = item;
    ((void (*)(id, SEL, NSArray *, dispatch_block_t))objc_msgSend)(
            asset, loadValues, @[@"tracks"], ^{
        NSArray *tracks = ((NSArray *(*)(id, SEL, NSString *))objc_msgSend)(
            asset, NSSelectorFromString(@"tracksWithMediaType:"), @"vide");
        id track = tracks.firstObject;
        if(!track) return;
        ((void (*)(id, SEL, NSArray *, dispatch_block_t))objc_msgSend)(
                track, loadValues, @[@"naturalSize", @"preferredTransform"], ^{
            CGSize size = ((CGSize (*)(id, SEL))objc_msgSend)(
                track, NSSelectorFromString(@"naturalSize"));
            CGAffineTransform transform =
                ((CGAffineTransform (*)(id, SEL))objc_msgSend)(
                    track, NSSelectorFromString(@"preferredTransform"));
            CGSize shown = CGSizeApplyAffineTransform(size, transform);
            long width = lround(fabs(shown.width));
            long height = lround(fabs(shown.height));
            if(width <= 0 || height <= 0 || (!(width & 1) && !(height & 1)))
                return;
            dispatch_async(dispatch_get_main_queue(), ^{
                id strongItem = weakItem;
                if(!strongItem) return;
                objc_setAssociatedObject(strongItem, LC32OddSizeMovieKey, @YES,
                    OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                fprintf(stderr, "LC32: movie frames are %ldx%ld\n",
                    width, height);
                for(CALayer *layer in LC32MoviePlayerLayers.allObjects)
                    if(LC32CurrentItemOfLayer(layer) == strongItem)
                        LC32ShowMovieLayerAsRGB(layer);
            });
        });
    });
}

id LC32PlayerItemInitWithAssetKeys(id self, SEL cmd, id asset, id keys) {
    id item = ((id (*)(id, SEL, id, id))LC32OriginalPlayerItemInitWithAssetKeys)(
        self, cmd, asset, keys);
    if(item && asset) LC32MarkOddSizeMovie(item, asset);
    return item;
}

void LC32InstallOddSizeMovieHooks() {
    if(LC32OriginalPlayerItemInitWithAssetKeys) return;
    static const bool disabled = [] {
        const char *enabled = getenv("LC32_ODD_MOVIE_RGB");
        return enabled && !strcmp(enabled, "0");
    }();
    if(disabled) return;
    Class itemClass = objc_getClass("AVPlayerItem");
    Class layerClass = objc_getClass("AVPlayerLayer");
    if(!itemClass || !layerClass) return;
    Method init = class_getInstanceMethod(itemClass,
        sel_registerName("initWithAsset:automaticallyLoadedAssetKeys:"));
    Method setPlayer = class_getInstanceMethod(layerClass, @selector(setPlayer:));
    if(!init || !setPlayer) return;
    LC32OriginalPlayerLayerSetPlayer = method_setImplementation(
        setPlayer, (IMP)LC32PlayerLayerSetPlayer);
    LC32OriginalPlayerItemInitWithAssetKeys = method_setImplementation(
        init, (IMP)LC32PlayerItemInitWithAssetKeys);
}

void LC32InstallLegacyMoviePlayerHook(const struct mach_header *, intptr_t) {
    // AVFoundation can arrive without MediaPlayer (guests using AVPlayer).
    LC32InstallOddSizeMovieHooks();
    if(LC32LegacyMoviePlayerHookInstalled) return;
    Class controllerClass = objc_getClass("MPMoviePlayerViewController");
    if(!controllerClass) return;
    Method method = class_getInstanceMethod(
        controllerClass, @selector(initWithContentURL:));
    Method present = class_getInstanceMethod(UIViewController.class,
        @selector(presentMoviePlayerViewControllerAnimated:));
    if(!method || !present) return;
    LC32LegacyMoviePlayerHookInstalled = true;
    LC32InstallLegacyMoviePlayerStopHooks();
    LC32InstallLegacyMoviePlayerPlayingNotification();
    LC32OriginalMoviePlayerViewControllerInit = method_setImplementation(
        method, (IMP)LC32LegacyMoviePlayerViewControllerInit);
    LC32OriginalPresentMoviePlayerViewController = method_setImplementation(
        present, (IMP)LC32LegacyPresentMoviePlayerViewController);
    if(Method dismiss = class_getInstanceMethod(UIViewController.class,
            @selector(dismissMoviePlayerViewControllerAnimated))) {
        LC32OriginalDismissMoviePlayerViewController = method_setImplementation(
            dismiss, (IMP)LC32LegacyDismissMoviePlayerViewController);
    }
}
} // namespace

/* Called by the legacy dismissal hook (LegacyAlerts.mm) once UIKit's dismiss
 * transition has run, with the controller that presented the movie. */
namespace {
constexpr int LC32PresenterTransitionPollLimit = 40;      // 40 x 50 ms = 2 s
constexpr int64_t LC32PresenterTransitionPollDelay = 50 * NSEC_PER_MSEC;

/* Finish an embedded presenter's restore once UIKit's dismissal has let go
 * of the view. LC32RestoreMoviePresenterAfterTransition normally finishes
 * first; this bounds the record's life if that hook sees another view (a
 * transition around a container of the presenter). */
void LC32FinishEmbeddedPresenterRestore(UIView *view, int remaining) {
    if(!objc_getAssociatedObject(view, LC32EmbeddedPresenterGeometryKey))
        return;
    if(LC32ViewIsInTransitionView(view) && remaining > 0) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                     LC32PresenterTransitionPollDelay),
                       dispatch_get_main_queue(), ^{
            LC32FinishEmbeddedPresenterRestore(view, remaining - 1);
        });
        return;
    }
    LC32RestoreEmbeddedPresenterGeometry(view, true);
}

void LC32InstallRootlessIPadMovieTapSkip(UIView *view, id player,
                                         UIViewController *controller,
                                         const char *placement) {
    if([player respondsToSelector:@selector(setControlStyle:)]) {
        ((void (*)(id, SEL, NSInteger))objc_msgSend)(
            player, @selector(setControlStyle:), 0 /* None */);
    }
    LC32LegacyMovieSkipTarget *target = [LC32LegacyMovieSkipTarget new];
    target.lc32_player = player;
    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc]
        initWithTarget:target action:@selector(lc32_skip:)];
    tap.delegate = target;
    tap.cancelsTouchesInView = NO;
    view.userInteractionEnabled = YES;
    [view addGestureRecognizer:tap];
    objc_setAssociatedObject(view, LC32MovieSkipTargetKey, target,
        OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    UIViewController *playback =
        [player respondsToSelector:@selector(playerViewController)]
        ? ((UIViewController *(*)(id, SEL))objc_msgSend)(
            player, @selector(playerViewController)) : nil;
    UIView *playbackView = playback.viewIfLoaded;
    if(playbackView && [playbackView isDescendantOfView:view] &&
            playbackView.userInteractionEnabled) {
        playbackView.userInteractionEnabled = NO;
    }
    fprintf(stderr, "LC32: %s %s in rootless iPad window, tap skips\n",
        placement, object_getClassName(controller));
}

/* An MPMoviePlayerViewController whose view is added straight to a rootless
 * iPad UIWindow (e.g. Brothers in Arms 2 HD, SDK 4.0: sets controlStyle =
 * Fullscreen and fullscreen = YES before addSubview:, with no custom Skip
 * button) runs AVPlayerViewController inline inside _MPMoviePlayerProxyView.
 * AVKit never displays a Done button or playback controls in that inline
 * container, yet still intercepts taps. When the app left user interaction and
 * controls enabled without entering AVKit fullscreen, drop the hidden controls
 * and let a tap skip the movie. */
void LC32AttachRootlessIPadDirectMovieTapSkip(UIView *view) {
    if(!view || LC32GetGuestExecutableSDKVersion() >= 0x80000 ||
            UIDevice.currentDevice.userInterfaceIdiom !=
                UIUserInterfaceIdiomPad ||
            !view.userInteractionEnabled ||
            objc_getAssociatedObject(view, LC32MovieSkipTargetKey) ||
            objc_getAssociatedObject(view, LC32MovieTurnedInGameCanvasKey))
        return;
    UIWindow *window = view.window;
    if(!window || view.superview != window ||
            [window isKindOfClass:LC32LegacyMovieOverlayWindow.class] ||
            LC32WindowIsLandscapeGamePortraitCanvas(window))
        return;
    UIViewController *root = window.rootViewController;
    Class syntheticRoot = NSClassFromString(@"LC32LegacyWindowRootController");
    if(root && (!syntheticRoot || ![root isKindOfClass:syntheticRoot])) return;
    UIResponder *next = view.nextResponder;
    Class movieController = NSClassFromString(@"MPMoviePlayerViewController");
    if(!movieController || ![next isKindOfClass:movieController]) return;
    UIViewController *controller = (UIViewController *)next;
    if(controller.presentingViewController) return;
    id player = LC32MoviePlayerOfController(controller);
    if(!player || LC32MoviePlayerWasStopped(player) ||
            objc_getAssociatedObject(player, LC32MoviePlayerFinishedKey))
        return;
    if([player respondsToSelector:@selector(isFullscreen)] &&
            ((BOOL (*)(id, SEL))objc_msgSend)(player, @selector(isFullscreen)))
        return;
    const bool userCanExit =
        [player respondsToSelector:@selector(controlStyle)] &&
        ((NSInteger (*)(id, SEL))objc_msgSend)(
            player, @selector(controlStyle)) != 0 /* None */;
    if(!userCanExit) return;
    LC32InstallRootlessIPadMovieTapSkip(view, player, controller, "direct");
}
} // namespace

/* LegacyAlerts.mm, before UIKit starts a dismissal: remember where the app
 * keeps the embedded presenter's view now (see
 * LC32ReturnEmbeddedPresenterHome). */
extern "C" void LC32NoteEmbeddedMoviePresenterDismissal(
        UIViewController *presenter) {
    UIView *view = LC32NativeViewIfLoaded(presenter);
    if(!view || !objc_getAssociatedObject(view,
                LC32EmbeddedPresenterGeometryKey) ||
            objc_getAssociatedObject(view, LC32EmbeddedPresenterHomeKey) ||
            LC32ViewIsInTransitionView(view)) return;
    LC32EmbeddedPresenterHome *home = [LC32EmbeddedPresenterHome new];
    UIView *superview = LC32NativeSuperview(view);
    home.attached = superview != nil;
    home.superview = superview;
    if(superview) {
        NSArray<UIView *> *subviews = LC32NativeCall<NSArray<UIView *> *>(
            UIView.class, superview, @selector(subviews));
        const NSUInteger index = [subviews indexOfObjectIdenticalTo:view];
        home.index = index == NSNotFound ? subviews.count : index;
    }
    objc_setAssociatedObject(view, LC32EmbeddedPresenterHomeKey, home,
        OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

extern "C" void LC32RestoreEmbeddedMoviePresenter(
        UIViewController *presenter) {
    UIView *view = LC32NativeViewIfLoaded(presenter);
    NSValue *saved = view ? objc_getAssociatedObject(
        view, LC32EmbeddedPresenterGeometryKey) : nil;
    if(!saved) return;
    LC32EmbeddedPresenterGeometry geometry;
    [saved getValue:&geometry size:sizeof(geometry)];
    geometry.dismissing = true;
    objc_setAssociatedObject(view, LC32EmbeddedPresenterGeometryKey,
        [NSValue valueWithBytes:&geometry
                       objCType:@encode(LC32EmbeddedPresenterGeometry)],
        OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    LC32RestoreEmbeddedPresenterGeometry(view, false);
    // The transition can apply scene geometry again when it completes. In a
    // turned full-screen window, or while an animated dismissal is still in
    // its UITransitionView, that happens later;
    // LC32RestoreMoviePresenterAfterTransition finishes there.
    dispatch_async(dispatch_get_main_queue(), ^{
        NSValue *pending = objc_getAssociatedObject(
            view, LC32EmbeddedPresenterGeometryKey);
        if(!pending) return;
        LC32EmbeddedPresenterGeometry current = {};
        [pending getValue:&current size:sizeof(current)];
        if(current.fullScreenWindow) {
            LC32RestoreEmbeddedPresenterGeometry(view, false);
            return;
        }
        if(!LC32ViewIsInTransitionView(view)) {
            LC32RestoreEmbeddedPresenterGeometry(view, true);
            return;
        }
        LC32RestoreEmbeddedPresenterGeometry(view, false);
        LC32FinishEmbeddedPresenterRestore(view,
                                           LC32PresenterTransitionPollLimit);
    });
}

/* Called by UIKit.mm once the legacy transition that brought a presenter's
 * view back has completed. -[UIWindowController transitionViewDidComplete:...]
 * turns that view for the scene's orientation: in a landscape scene
 * Starfront's presenter, embedded in its EAGLView, got a quarter turn and
 * left a third of the canvas uncovered. A second finger there landed on the
 * exclusiveTouch EAGLView itself, so UIKit dropped both touches and large
 * two-finger selection boxes never started. */
extern "C" bool LC32RestoreMoviePresenterAfterTransition(UIView *view) {
    NSValue *saved = view ? objc_getAssociatedObject(
        view, LC32EmbeddedPresenterGeometryKey) : nil;
    if(!saved) return false;
    LC32EmbeddedPresenterGeometry geometry;
    [saved getValue:&geometry size:sizeof(geometry)];
    // Outside a turned full-screen window, act only on the movie's dismissal.
    if(!geometry.fullScreenWindow && !geometry.dismissing) return false;
    if(!CGAffineTransformEqualToTransform(geometry.transform,
            LC32NativeCall<CGAffineTransform>(UIView.class, view,
                                              @selector(transform)))) {
        fprintf(stderr, "LC32: movie presenter view in %s was turned by its "
            "dismissal; restored\n",
            object_getClassName(LC32NativeSuperview(view)));
    }
    LC32RestoreEmbeddedPresenterGeometry(view, true);
    return true;
}

/* A presented MPMoviePlayerViewController fitted onto a rootless classic iPad
 * window (e.g. N.O.V.A. HD, SDK 5.0) runs AVPlayerViewController inline inside
 * a counter-rotated proxy view, where AVKit shows no Done button or playback
 * controls yet still pauses the player on center tap
 * (_togglePlaybackForCenterTapGesture:). When the app left user controls
 * enabled (controlStyle != None), drop AVKit's hidden controls and let a tap
 * skip the movie the same way LC32TurnMovieInGameCanvas does. */
extern "C" void LC32UIKitAttachRootlessIPadMovieTapSkip(UIView *view) {
    if(!view || LC32GetGuestExecutableSDKVersion() >= 0x80000 ||
            objc_getAssociatedObject(view, LC32MovieSkipTargetKey)) return;
    UIResponder *next = view.nextResponder;
    Class movieController = NSClassFromString(@"MPMoviePlayerViewController");
    if(!movieController || ![next isKindOfClass:movieController]) return;
    UIViewController *controller = (UIViewController *)next;
    if(!controller.presentingViewController) return;
    id player = LC32MoviePlayerOfController(controller);
    if(!player || LC32MoviePlayerWasStopped(player)) return;
    const bool userCanExit =
        [player respondsToSelector:@selector(controlStyle)] &&
        ((NSInteger (*)(id, SEL))objc_msgSend)(
            player, @selector(controlStyle)) != 0 /* None */;
    if(!userCanExit) return;
    LC32InstallRootlessIPadMovieTapSkip(view, player, controller, "presented");
}

/*
 * Legacy games such as Real Racing 2 1.13.03 restart their audio engine
 * (calling AudioSessionSetActive(false) -> AudioSessionSetActive(true) from
 * applicationDidBecomeActive:'s deferred AudioResumer) while their intro
 * MPMoviePlayerViewController is already starting or playing via AVPlayer.
 * On modern iOS hardware, deactivating the shared AVAudioSession with an
 * active in-process AVPlayer stalls ~550-1000 ms in mediaserverd, returns
 * AVAudioSessionErrorCodeIsBusy ('!act'), and interrupts/pauses the AVPlayer
 * so the intro stays black until skipped. Report whether a guest movie player
 * is actively playing (or starting to play) in the foreground so audio session
 * deactivation can be skipped without disrupting playback.
 */
extern "C" bool LC32HasActiveLegacyMoviePlayback(void) {
    const bool onMain = NSThread.isMainThread;
    if(onMain) {
        /* UIKit updates applicationState before invoking app delegate methods
         * (applicationWillResignActive: / applicationDidBecomeActive:), which
         * run before the matching NSNotifications are posted. Treat Inactive
         * after the first activation as resigning, while still allowing
         * launch-time playback during didFinishLaunchingWithOptions:. */
        const UIApplicationState appState =
            UIApplication.sharedApplication.applicationState;
        if(appState == UIApplicationStateActive) {
            LC32MovieAppEverActive.store(true, std::memory_order_release);
            LC32MovieAppResigningOrBackground.store(false,
                std::memory_order_release);
        } else if(appState == UIApplicationStateBackground) {
            LC32MovieAppResigningOrBackground.store(true,
                std::memory_order_release);
            return false;
        } else if(LC32MovieAppEverActive.load(std::memory_order_acquire)) {
            return false;
        }
    } else if(LC32MovieAppResigningOrBackground.load(
                  std::memory_order_acquire)) {
        return false;
    }
    @autoreleasepool {
        NSArray *players = nil;
        {
            std::lock_guard<std::mutex> lock(LC32ActiveMoviePlayersMutex);
            if(!LC32ActiveMoviePlayers || !LC32ActiveMoviePlayers.count)
                return false;
            players = LC32ActiveMoviePlayers.allObjects;
        }
        for(id player in players) {
            if(!onMain) return true;
            if(LC32MoviePlayerWasStopped(player) ||
                    objc_getAssociatedObject(
                        player, LC32MoviePlayerFinishedKey)) {
                LC32UntrackActiveMoviePlayer(player);
                continue;
            }
            const NSInteger state = LC32MoviePlayerState(player);
            if(state == 0 /* MPMoviePlaybackStateStopped */) {
                LC32UntrackActiveMoviePlayer(player);
                continue;
            }
            if(state == 2 /* MPMoviePlaybackStatePaused */) {
                id avPlayer = LC32MoviePlayerAVPlayer(player);
                const float rate =
                    [avPlayer respondsToSelector:@selector(rate)]
                    ? ((float (*)(id, SEL))objc_msgSend)(
                          avPlayer, @selector(rate))
                    : 0.0f;
                const NSInteger timeControlStatus =
                    [avPlayer respondsToSelector:@selector(timeControlStatus)]
                    ? ((NSInteger (*)(id, SEL))objc_msgSend)(
                          avPlayer, @selector(timeControlStatus))
                    : 0;
                const bool startedPlaying =
                    objc_getAssociatedObject(
                        player, LC32MoviePlayerStartedPlayingKey) != nil ||
                    objc_getAssociatedObject(
                        player, LC32MoviePlayerPlayingPostedKey) != nil;
                if(startedPlaying && rate == 0.0f &&
                        timeControlStatus == 0 /* Paused */) {
                    LC32UntrackActiveMoviePlayer(player);
                    continue;
                }
            }
            return true;
        }
        return false;
    }
}

__attribute__((constructor)) static void LC32RegisterLegacyMoviePlayerHook() {
    // MediaPlayer is loaded only when a guest links it; this callback also
    // runs for every image that is already loaded.
    _dyld_register_func_for_add_image(LC32InstallLegacyMoviePlayerHook);
}
