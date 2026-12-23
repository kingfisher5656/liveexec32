/*
 * The letterboxed iPhone screen of an SDK 8+ guest (LC32_ASPECT, see
 * LC32BundleModernCanvasForHost in LC32LegacyCanvas.h).
 *
 * On a later iPhone, iOS ran a game that did not declare that phone's screen
 * in a smaller one (375x667, 320x568 or 320x480) and scaled the whole app to
 * fit. SDK 8+ guests run on the modern UIKit path, where iOS 8 geometry
 * applies: the guest's screen follows the interface orientation and its
 * windows are screen-sized. So the guest sees that smaller screen, and each
 * of the game's windows keeps its guest-space size as its native bounds and
 * is scaled and centred into its scene by its own view transform. Everything
 * inside a window (root and presented controllers, touches, GL drawables) is
 * then in the guest's coordinates, and UIKit's own window rotation (its
 * transform layers above the window) is unaffected. A black native window
 * below the game's covers the rest of the scene.
 */
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import "../LC32/bridge.h"
#import "../LC32/host_selector_hooks.h"
#import "LC32NativeViewGeometry.h"
#include "../../include/LC32UIKitCompatibilityConfig.h"
#if LC32_UIKIT_COMPATIBILITY
#include <atomic>
#include <cmath>

extern "C" CGSize LC32UIKitModernPhoneCanvasSize(void);
extern "C" UIInterfaceOrientationMask LC32UIKitGuestDeclaredOrientations(void);
extern "C" bool LC32UIKitSDK8GuestLaunchesLandscape(void);
extern "C" bool LC32UIKitGuestStatusBarHiddenByDefault(void);
extern "C" void LC32UIKitScheduleLegacyOverlayLayout(
    id object, id addedSubview);
extern "C" CGRect LC32UIKitNativeRectForLandscapeLaunchWindow(CGRect rect);

namespace {
/* Set once a window is known to be the game's (see IsCanvasWindow). */
const void *GuestWindowKey = &GuestWindowKey;
/* The guest-space frame of a game window that does not fill its screen (an
 * NSValue). Absent: the window fills the guest's screen. */
const void *GuestFrameKey = &GuestFrameKey;
/* A transform the game set on a window itself (an NSValue), applied inside
 * the canvas scale. */
const void *GuestTransformKey = &GuestTransformKey;
const void *FittingKey = &FittingKey;
const void *RefitKey = &RefitKey;
const void *ClippedKey = &ClippedKey;
const void *BackdropKey = &BackdropKey;      // on a scene: its backdrop
const void *IsBackdropKey = &IsBackdropKey;  // on a backdrop window
const void *ObservedSceneKey = &ObservedSceneKey;

/* The status bar state the game last asked for: -1 none (Info.plist). */
std::atomic<int> guestStatusBarHidden{-1};
bool creatingBackdrop;

bool CanvasActive() {
    return LC32UIKitModernPhoneCanvasSize().width > 0;
}

CGSize NativeScreenSize() {
    UIScreen *screen = UIScreen.mainScreen;
    using RectGetter = CGRect (*)(id, SEL);
    return ((RectGetter)LC32NativeHostMethod(screen, @selector(bounds)))(
        screen, @selector(bounds)).size;
}

bool HostIsPad() {
    static const bool pad = UIDevice.currentDevice.userInterfaceIdiom ==
        UIUserInterfaceIdiomPad;
    return pad;
}

/* Whether the guest's screen is landscape now: a single-axis game always
 * sees its own axis (even while our scene still has the launcher's
 * portrait, as iOS 8 launched it straight into landscape, unless
 * LC32_LANDSCAPE_LAUNCH_BOUNDS=0); others follow the scene. */
bool CanvasLandscape() {
    if(LC32UIKitSDK8GuestLaunchesLandscape()) return true;
    static const bool followsScene = [] {
        const char *value = getenv("LC32_LANDSCAPE_LAUNCH_BOUNDS");
        return value && value[0] == '0';
    }();
    const UIInterfaceOrientationMask declared =
        LC32UIKitGuestDeclaredOrientations();
    const bool landscape = declared & UIInterfaceOrientationMaskLandscape;
    const bool portrait = declared & (UIInterfaceOrientationMaskPortrait |
        UIInterfaceOrientationMaskPortraitUpsideDown);
    if(!landscape && portrait && !followsScene) return false;
    const CGSize screen = NativeScreenSize();
    return screen.width > screen.height;
}

CGSize OrientedCanvas(bool landscape) {
    const CGSize canvas = LC32UIKitModernPhoneCanvasSize();
    return landscape ? CGSizeMake(canvas.height, canvas.width) : canvas;
}

struct Placement {
    CGSize canvas;  // guest screen, oriented
    CGFloat scale;
    CGPoint origin; // canvas origin in the oriented scene
};

/* Where the canvas sits in the window's scene (the whole screen on a phone;
 * smaller in an iPad window). */
bool CanvasPlacement(UIWindow *window, Placement *placement) {
    if(!CanvasActive()) return false;
    const bool landscape = CanvasLandscape();
    const CGSize canvas = OrientedCanvas(landscape);
    CGSize area = NativeScreenSize();
    bool sceneKeepsItsShape = false;
    if(UIWindowScene *scene = window.windowScene) {
        const CGSize sceneSize = scene.coordinateSpace.bounds.size;
        if(sceneSize.width > 0 && sceneSize.height > 0) {
            area = sceneSize;
            sceneKeepsItsShape = HostIsPad();
        }
    }
    /* A phone's scene turns to the side the game supports; place the canvas
     * for that even before the turn. An iPad's scene follows the way the
     * iPad is held whatever the game supports, so fit the canvas into it as
     * it is: upright and centred. (Cut the Rope on an iPad in landscape was
     * placed for a portrait scene, its lower third below the screen.) The
     * scene observer fits it again when the iPad turns. */
    const CGFloat longEdge = MAX(area.width, area.height);
    const CGFloat shortEdge = MIN(area.width, area.height);
    const CGSize oriented = sceneKeepsItsShape ? area
        : landscape ? CGSizeMake(longEdge, shortEdge)
                    : CGSizeMake(shortEdge, longEdge);
    const CGFloat scale = MIN(oriented.width / canvas.width,
                              oriented.height / canvas.height);
    if(!(scale > 0) || !std::isfinite(scale)) return false;
    placement->canvas = canvas;
    placement->scale = scale;
    placement->origin = CGPointMake(
        (oriented.width - canvas.width * scale) * 0.5,
        (oriented.height - canvas.height * scale) * 0.5);
    return true;
}

bool NearlyEqual(CGFloat left, CGFloat right) {
    return fabs(left - right) < 0.5;
}

bool SizeMatches(CGSize size, CGSize target) {
    return (NearlyEqual(size.width, target.width) &&
            NearlyEqual(size.height, target.height)) ||
        (NearlyEqual(size.width, target.height) &&
         NearlyEqual(size.height, target.width));
}

/* A size the game means as "my whole screen": its canvas or, for a value
 * read before the canvas existed, the screen or the window's scene. */
bool SizeIsGuestScreen(UIWindow *window, CGSize size) {
    if(SizeMatches(size, LC32UIKitModernPhoneCanvasSize()) ||
            SizeMatches(size, NativeScreenSize())) {
        return true;
    }
    UIWindowScene *scene = window.windowScene;
    return scene && SizeMatches(size, scene.coordinateSpace.bounds.size);
}

bool IsBackdrop(id window) {
    return objc_getAssociatedObject(window, IsBackdropKey) != nil;
}

/* A plain UIWindow or one of the game's own subclasses, paired with a guest
 * object. UIKit's keyboard, text-effects and alert windows are private
 * subclasses and keep the scene even once the game has seen them in
 * UIApplication.windows; so do our backdrops. */
bool IsCandidateWindow(id window) {
    if(!CanvasActive() || !window || IsBackdrop(window)) return false;
    Class cls = object_getClass(window);
    return (cls == UIWindow.class ||
            ([(id)cls isGuestClass] && [window isKindOfClass:UIWindow.class])) &&
        [(UIWindow *)window guest_selfOrNull];
}

void SetGuestFrame(UIWindow *window, CGRect frame) {
    objc_setAssociatedObject(window, GuestFrameKey,
        SizeIsGuestScreen(window, frame.size) &&
            NearlyEqual(frame.origin.x, 0) &&
            NearlyEqual(frame.origin.y, 0)
        ? nil : [NSValue valueWithCGRect:frame],
        OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

/* Adopt a window as the game's. One we have not fitted yet still has its
 * own geometry: keep a frame that does not fill the screen (a partial
 * window from a nib, say). */
void MarkGuestWindow(UIWindow *window) {
    if(objc_getAssociatedObject(window, GuestWindowKey)) return;
    if(!objc_getAssociatedObject(window, GuestFrameKey) &&
            CGAffineTransformIsIdentity(LC32NativeViewTransform(window))) {
        const CGRect bounds = LC32NativeViewBounds(window);
        const CGPoint center = LC32NativeViewCenter(window);
        SetGuestFrame(window, CGRectMake(
            center.x - bounds.size.width * 0.5,
            center.y - bounds.size.height * 0.5,
            bounds.size.width, bounds.size.height));
    }
    objc_setAssociatedObject(window, GuestWindowKey, @YES,
        OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

/* A window the game made: one it created, made key or moved itself, or one
 * holding one of its controllers (UIKit makes a storyboard game's window). */
bool IsCanvasWindow(UIWindow *window) {
    if(!IsCandidateWindow(window)) return false;
    if(objc_getAssociatedObject(window, GuestWindowKey)) return true;
    using RootGetter = UIViewController *(*)(id, SEL);
    UIViewController *root = ((RootGetter)LC32NativeHostMethod(window,
        @selector(rootViewController)))(window, @selector(rootViewController));
    if(!root || ![(id)object_getClass(root) isGuestClass]) return false;
    MarkGuestWindow(window);
    return true;
}

CGRect GuestFrame(UIWindow *window, const Placement &placement) {
    NSValue *stored = objc_getAssociatedObject(window, GuestFrameKey);
    return stored ? stored.CGRectValue
                  : CGRect{CGPointZero, placement.canvas};
}

CGAffineTransform GuestTransform(UIWindow *window) {
    NSValue *stored = objc_getAssociatedObject(window, GuestTransformKey);
    return stored ? stored.CGAffineTransformValue
                  : CGAffineTransformIdentity;
}
} // namespace

@interface LC32ModernCanvasBackdropController : UIViewController
@end

@implementation LC32ModernCanvasBackdropController
- (void)loadView {
    UIView *view = [[UIView alloc] initWithFrame:CGRectZero];
    view.backgroundColor = UIColor.blackColor;
    view.userInteractionEnabled = NO;
    self.view = view;
}
// Never decide the scene's orientation or status bar for the game.
- (UIInterfaceOrientationMask)supportedInterfaceOrientations {
    return LC32UIKitGuestDeclaredOrientations();
}
- (BOOL)prefersStatusBarHidden {
    return LC32UIKitGuestStatusBarHiddenByDefault();
}
@end

@interface LC32ModernCanvasSceneObserver : NSObject
@end

extern "C" void LC32UIKitFitModernCanvasWindow(UIWindow *window);
extern "C" void LC32UIKitModernCanvasNoteStatusBarHidden(bool hidden);

@implementation LC32ModernCanvasSceneObserver
- (void)observeValueForKeyPath:(NSString *)keyPath ofObject:(id)object
                        change:(NSDictionary *)change context:(void *)context {
    UIWindowScene *scene = object;
    dispatch_async(dispatch_get_main_queue(), ^{
        for(UIWindow *window in scene.windows) {
            LC32UIKitFitModernCanvasWindow(window);
        }
    });
}

/* Leaving the app on iPad, iPadOS transiently shrinks the scene for the app
 * switcher snapshot (e.g. 678x1024 on a 12.9-inch iPad held sideways), scaling
 * the canvas window down. On return, scene.coordinateSpace.bounds is restored
 * without re-triggering effectiveGeometry KVO or layoutSubviews on an already
 * canvas-sized window, so refit all connected scenes when returning active. */
- (void)lc32_refitConnectedScenes:(NSNotification *)notification {
    (void)notification;
    if(!CanvasActive()) return;
    void (^refit)(void) = ^{
        for(UIScene *scene in
                UIApplication.sharedApplication.connectedScenes) {
            if(![scene isKindOfClass:UIWindowScene.class]) continue;
            for(UIWindow *window in ((UIWindowScene *)scene).windows) {
                LC32UIKitFitModernCanvasWindow(window);
            }
        }
    };
    if(NSThread.isMainThread) refit();
    dispatch_async(dispatch_get_main_queue(), refit);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 250 * NSEC_PER_MSEC),
        dispatch_get_main_queue(), refit);
}
@end

static void LC32ObserveModernCanvasScene(UIWindowScene *scene) {
    if(!scene || objc_getAssociatedObject(scene, ObservedSceneKey)) return;
    static LC32ModernCanvasSceneObserver *observer = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        observer = [LC32ModernCanvasSceneObserver new];
        NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
        [center addObserver:observer
                   selector:@selector(lc32_refitConnectedScenes:)
                       name:UIApplicationDidBecomeActiveNotification
                     object:nil];
        [center addObserver:observer
                   selector:@selector(lc32_refitConnectedScenes:)
                       name:UISceneWillEnterForegroundNotification
                     object:nil];
        [center addObserver:observer
                   selector:@selector(lc32_refitConnectedScenes:)
                       name:UISceneDidActivateNotification
                     object:nil];
    });
    objc_setAssociatedObject(scene, ObservedSceneKey, @YES,
        OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [scene addObserver:observer forKeyPath:@"effectiveGeometry" options:0
               context:nullptr];
}

/* One black window per scene, below the game's. Published before it is
 * shown: becoming visible posts a notification the game may observe. */
static void LC32EnsureModernCanvasBackdrop(UIWindowScene *scene) {
    if(!scene || creatingBackdrop ||
            objc_getAssociatedObject(scene, BackdropKey)) {
        return;
    }
    creatingBackdrop = true;
    UIWindow *window = [[UIWindow alloc] initWithWindowScene:scene];
    objc_setAssociatedObject(window, IsBackdropKey, @YES,
        OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(scene, BackdropKey, window,
        OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    window.windowLevel = UIWindowLevelNormal - 1;
    window.backgroundColor = UIColor.blackColor;
    window.userInteractionEnabled = NO;
    window.rootViewController = [LC32ModernCanvasBackdropController new];
    window.hidden = NO;
    creatingBackdrop = false;
}

/* Scale and centre a game window into its scene at its guest-space size. */
extern "C" void LC32UIKitFitModernCanvasWindow(UIWindow *window) {
    if(!IsCandidateWindow(window)) return;
    if(!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{
            LC32UIKitFitModernCanvasWindow(window);
        });
        return;
    }
    if(!IsCanvasWindow(window)) return;
    if(objc_getAssociatedObject(window, FittingKey)) {
        // A change made while this window was being fitted: fit again after.
        objc_setAssociatedObject(window, RefitKey, @YES,
            OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        return;
    }
    Placement placement;
    if(!CanvasPlacement(window, &placement)) return;
    LC32ObserveModernCanvasScene(window.windowScene);
    LC32EnsureModernCanvasBackdrop(window.windowScene);

    const CGRect guest = GuestFrame(window, placement);
    const CGAffineTransform transform = CGAffineTransformConcat(
        GuestTransform(window),
        CGAffineTransformMakeScale(placement.scale, placement.scale));
    const CGPoint center = CGPointMake(
        placement.origin.x + placement.scale * CGRectGetMidX(guest),
        placement.origin.y + placement.scale * CGRectGetMidY(guest));
    // A full-screen window is the guest's screen: nothing of it shows in the
    // bars. Leave a partial window's own clipping alone.
    const bool fullScreen =
        !objc_getAssociatedObject(window, GuestFrameKey);
    CALayer *layer = LC32NativeViewLayer(window);
    if(fullScreen && !layer.masksToBounds) {
        layer.masksToBounds = YES;
        objc_setAssociatedObject(window, ClippedKey, @YES,
            OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    } else if(!fullScreen && objc_getAssociatedObject(window, ClippedKey)) {
        layer.masksToBounds = NO;
        objc_setAssociatedObject(window, ClippedKey, nil,
            OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }

    const CGRect bounds = LC32NativeViewBounds(window);
    const CGPoint currentCenter = LC32NativeViewCenter(window);
    if(CGSizeEqualToSize(bounds.size, guest.size) &&
            CGAffineTransformEqualToTransform(
                LC32NativeViewTransform(window), transform) &&
            NearlyEqual(currentCenter.x, center.x) &&
            NearlyEqual(currentCenter.y, center.y)) {
        return;
    }
    objc_setAssociatedObject(window, FittingKey, @YES,
        OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    LC32NativeSetViewBounds(window, CGRectMake(
        bounds.origin.x, bounds.origin.y, guest.size.width,
        guest.size.height));
    LC32NativeSetViewTransform(window, transform);
    LC32NativeSetViewCenter(window, center);
    [CATransaction commit];
    objc_setAssociatedObject(window, FittingKey, nil,
        OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    static int remaining = 6;
    if(remaining > 0) {
        remaining--;
        fprintf(stderr, "LC32: SDK 8+ canvas window %p %.0fx%.0f x%.3f at "
            "(%.1f,%.1f) (was %.0fx%.0f)\n", (__bridge void *)window,
            guest.size.width, guest.size.height, placement.scale, center.x,
            center.y, bounds.size.width, bounds.size.height);
    }
    if(objc_getAssociatedObject(window, RefitKey)) {
        objc_setAssociatedObject(window, RefitKey, nil,
            OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        dispatch_async(dispatch_get_main_queue(), ^{
            LC32UIKitFitModernCanvasWindow(window);
        });
    }
}

static void LC32SyncModernCanvasRootView(UIWindow *window) {
    if(!IsCanvasWindow(window) || !NSThread.isMainThread) return;
    using RootGetter = UIViewController *(*)(id, SEL);
    UIViewController *root = ((RootGetter)LC32NativeHostMethod(window,
        @selector(rootViewController)))(window, @selector(rootViewController));
    if(!root) return;
    using BoolGetter = BOOL (*)(id, SEL);
    if(!((BoolGetter)LC32NativeHostMethod(root,
            @selector(isViewLoaded)))(root, @selector(isViewLoaded))) {
        return;
    }
    using ViewGetter = UIView *(*)(id, SEL);
    UIView *rootView = ((ViewGetter)LC32NativeHostMethod(root,
        @selector(view)))(root, @selector(view));
    if(!rootView) return;
    const CGRect windowBounds = LC32NativeViewBounds(window);
    const CGRect viewBounds = LC32NativeViewBounds(rootView);
    if(NearlyEqual(viewBounds.size.width, windowBounds.size.width) &&
            NearlyEqual(viewBounds.size.height, windowBounds.size.height)) {
        return;
    }
    if(!SizeMatches(viewBounds.size, windowBounds.size)) return;
    using FrameSetter = void (*)(id, SEL, CGRect);
    ((FrameSetter)LC32NativeHostMethod(rootView, @selector(setFrame:)))(
        rootView, @selector(setFrame:), windowBounds);
}

/* The game installed a root view controller (via
 * LC32_UIKit_SetWindowRootViewController): refit the canvas window and sync
 * an already-loaded root view whose dimensions were transposed from the
 * landscape canvas before UIKit's deferred layout pass. */
extern "C" void LC32UIKitModernCanvasWindowSetRootViewController(
        UIWindow *window) {
    if(!IsCandidateWindow(window)) return;
    LC32UIKitFitModernCanvasWindow(window);
    LC32SyncModernCanvasRootView(window);
}

static __weak UIWindow *LastGuestWindow = nil;

/* The game made a window key: it is the game's. */
extern "C" void LC32UIKitModernCanvasGuestMadeKey(UIWindow *window) {
    if([window isKindOfClass:UIWindow.class] && !IsBackdrop(window)) {
        LastGuestWindow = window;
    }
    if(!IsCandidateWindow(window)) return;
    MarkGuestWindow(window);
    LC32UIKitFitModernCanvasWindow(window);
    LC32SyncModernCanvasRootView(window);
}

extern "C" void LC32UIKitModernCanvasNoteStatusBarHidden(bool hidden) {
    guestStatusBarHidden.store(hidden ? 1 : 0, std::memory_order_relaxed);
}

/* The guest's UIScreen: the canvas in the current orientation. iOS 8 hid a
 * phone's status bar in landscape. */
extern "C" bool LC32UIKitModernPhoneScreen(
        CGRect *bounds, CGRect *applicationFrame) {
    if(!CanvasActive()) return false;
    const bool landscape = CanvasLandscape();
    const CGSize canvas = OrientedCanvas(landscape);
    if(bounds) *bounds = CGRect{CGPointZero, canvas};
    if(applicationFrame) {
        const int requested =
            guestStatusBarHidden.load(std::memory_order_relaxed);
        /* iPads kept the status bar in landscape. */
        const bool phoneCanvas = MIN(canvas.width, canvas.height) < 600;
        const bool hidden = (landscape && phoneCanvas) || (requested >= 0
            ? requested == 1 : LC32UIKitGuestStatusBarHiddenByDefault());
        *applicationFrame = hidden
            ? CGRect{CGPointZero, canvas}
            : CGRectMake(0, 20, canvas.width, canvas.height - 20);
    }
    return true;
}

/* A game window's frame in guest space, for the frame getter. */
extern "C" bool LC32UIKitModernCanvasWindowFrame(
        UIWindow *window, CGRect *frame) {
    if(!IsCandidateWindow(window) ||
            !objc_getAssociatedObject(window, GuestWindowKey)) {
        return false;
    }
    Placement placement;
    if(!CanvasPlacement(window, &placement)) return false;
    *frame = GuestFrame(window, placement);
    return true;
}

/* -initWithFrame: just ran for a guest window: it is the game's, at the
 * frame it asked for. */
extern "C" void LC32UIKitModernCanvasWindowInitialized(UIWindow *window) {
    if(!IsCandidateWindow(window)) return;
    using RectGetter = CGRect (*)(id, SEL);
    SetGuestFrame(window, ((RectGetter)LC32NativeHostMethod(window,
        @selector(frame)))(window, @selector(frame)));
    MarkGuestWindow(window);
    LC32UIKitFitModernCanvasWindow(window);
}

/* The backdrops are the lowest windows, so one would be the first entry of
 * UIApplication.windows, which engines and ad SDKs take as the app's window
 * to present from. Keep them out of the game's view.
 *
 * Also preserve the most recent live guest window if iOS 13+ disconnects the
 * UIWindowScene while closing or backgrounding the app. Pre-UIScene iOS kept
 * the app's window in UIApplication.windows until exit; legacy games with an
 * active display link or timer (e.g. Real Racing's -[EAGLView UpdateUI]) call
 * [[[UIApplication sharedApplication] windows] objectAtIndex:0] without a
 * count check and otherwise throw NSRangeException during app close. */
@interface UIApplication (LC32ModernPhoneCanvas)
- (NSArray<UIWindow *> *)lc32_modernCanvasWindows;
@end

@implementation UIApplication (LC32ModernPhoneCanvas)
+ (void)load {
    LC32RegisterHostSelectorHook(self, @selector(windows),
        {@selector(lc32_modernCanvasWindows), nullptr});
    // The status-bar setters are noted in GuestSelectorHooks.mm.
}

- (NSArray<UIWindow *> *)lc32_modernCanvasWindows {
    using Getter = NSArray *(*)(id, SEL);
    NSArray<UIWindow *> *windows = ((Getter)LC32NativeHostMethod(self,
        @selector(windows)))(self, @selector(windows));
    NSIndexSet *backdrops = [windows indexesOfObjectsPassingTest:
        ^BOOL(UIWindow *window, NSUInteger, BOOL *) {
            return IsBackdrop(window);
        }];
    NSArray<UIWindow *> *visible = windows;
    if(backdrops.count) {
        NSMutableArray<UIWindow *> *filtered = [windows mutableCopy];
        [filtered removeObjectsAtIndexes:backdrops];
        visible = filtered;
    }
    if(visible.count) {
        UIWindow *current = LastGuestWindow;
        if(!current || ![visible containsObject:current]) {
            for(UIWindow *window in visible) {
                if(window.guest_selfOrNull) {
                    LastGuestWindow = window;
                    break;
                }
            }
        }
        return visible;
    }
    UIWindow *fallback = LastGuestWindow;
    if(fallback) {
        UIWindowScene *scene = fallback.windowScene;
        if(!scene ||
                scene.activationState == UISceneActivationStateUnattached ||
                ![self.connectedScenes containsObject:scene]) {
            return @[fallback];
        }
    }
    return visible;
}
@end

/* A window the game's nib archives as "resizes to full screen" (its
 * MainWindow). -[UIWindow awakeFromNib] sizes it to the native screen, and
 * its autoresizing views follow, before the other objects of the nib wake;
 * iOS 8 sized it to the app's own screen. Tank Hero's controller reads its
 * EAGLView's first drawable in its -awakeFromNib and sets up its renderer
 * and touch space once from it: 2556x1179 on an iPhone 14 Pro instead of the
 * 2001x1125 canvas, so the picture came out squeezed and every touch landed
 * up and to the left of what was shown. Give such a window the guest's
 * screen when it is decoded (for an object that wakes before it) and again
 * once it has woken; the game making it key fits it into the scene as
 * usual. */
static const void *NibFullScreenKey = &NibFullScreenKey;

static void LC32GiveNibWindowGuestScreen(UIWindow *window, const char *when) {
    const CGRect before = LC32NativeViewBounds(window);
    const CGPoint center = LC32NativeViewCenter(window);
    const CGSize canvas = OrientedCanvas(CanvasLandscape());
    if(NearlyEqual(before.size.width, canvas.width) &&
            NearlyEqual(before.size.height, canvas.height) &&
            NearlyEqual(center.x, canvas.width * 0.5) &&
            NearlyEqual(center.y, canvas.height * 0.5)) {
        return;
    }
    LC32NativeSetViewBounds(window, CGRectMake(before.origin.x,
        before.origin.y, canvas.width, canvas.height));
    LC32NativeSetViewCenter(window,
        CGPointMake(canvas.width * 0.5, canvas.height * 0.5));
    fprintf(stderr, "LC32: SDK 8+ canvas: nib window %p %s %.0fx%.0f, given "
        "the guest screen %.0fx%.0f\n", (__bridge void *)window, when,
        before.size.width, before.size.height, canvas.width, canvas.height);
}

typedef id (*LC32WindowCoderInitializer)(id __attribute__((ns_consumed)),
    SEL, NSCoder *) __attribute__((ns_returns_retained));
static LC32WindowCoderInitializer LC32OriginalWindowInitWithCoder;

static id LC32ModernCanvasWindowInitWithCoder(
        id self __attribute__((ns_consumed)), SEL _cmd, NSCoder *coder)
    __attribute__((ns_returns_retained));
static id LC32ModernCanvasWindowInitWithCoder(
        id self __attribute__((ns_consumed)), SEL _cmd, NSCoder *coder) {
    const bool fullScreen = CanvasActive() && coder.allowsKeyedCoding &&
        [coder decodeBoolForKey:@"UIResizesToFullScreen"];
    UIWindow *window = LC32OriginalWindowInitWithCoder(self, _cmd, coder);
    if(!fullScreen || !window) return window;
    Class cls = object_getClass(window);
    if(cls != UIWindow.class && ![(id)cls isGuestClass]) return window;
    objc_setAssociatedObject(window, NibFullScreenKey, @YES,
        OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    LC32GiveNibWindowGuestScreen(window, "decoded");
    return window;
}

static void (*LC32OriginalWindowAwakeFromNib)(id, SEL);

static void LC32ModernCanvasWindowAwakeFromNib(id self, SEL _cmd) {
    LC32OriginalWindowAwakeFromNib(self, _cmd);
    UIWindow *window = self;
    if(!objc_getAssociatedObject(window, NibFullScreenKey)) return;
    objc_setAssociatedObject(window, NibFullScreenKey, nil,
        OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    // Still the guest's window and canvas: the game has not seen it yet.
    if(!CanvasActive() || objc_getAssociatedObject(window, GuestWindowKey))
        return;
    LC32GiveNibWindowGuestScreen(window, "woke at");
}

@interface UIWindow (LC32ModernPhoneCanvas)
- (void)lc32_modernCanvasSetFrame:(CGRect)frame;
- (void)lc32_modernCanvasSetBounds:(CGRect)bounds;
- (void)lc32_modernCanvasSetCenter:(CGPoint)center;
- (void)lc32_modernCanvasSetTransform:(CGAffineTransform)transform;
- (CGPoint)lc32_modernCanvasCenter;
- (CGAffineTransform)lc32_modernCanvasTransform;
@end

@implementation UIWindow (LC32ModernPhoneCanvas)
+ (void)load {
    LC32RegisterHostSelectorHook(self, @selector(setFrame:),
        {@selector(lc32_modernCanvasSetFrame:), nullptr});
    LC32RegisterHostSelectorHook(self, @selector(setBounds:),
        {@selector(lc32_modernCanvasSetBounds:), nullptr});
    LC32RegisterHostSelectorHook(self, @selector(setCenter:),
        {@selector(lc32_modernCanvasSetCenter:), nullptr});
    LC32RegisterHostSelectorHook(self, @selector(setTransform:),
        {@selector(lc32_modernCanvasSetTransform:), nullptr});
    LC32RegisterHostSelectorHook(self, @selector(center),
        {@selector(lc32_modernCanvasCenter), nullptr});
    LC32RegisterHostSelectorHook(self, @selector(transform),
        {@selector(lc32_modernCanvasTransform), nullptr});

    // The game's nib windows are decoded natively (UIApplication loads
    // NSMainNibFile), so this is a native hook, not a guest selector hook.
    const SEL decode = @selector(initWithCoder:);
    Method decodeMethod = class_getInstanceMethod(self, decode);
    if(decodeMethod) {
        IMP replacement = (IMP)LC32ModernCanvasWindowInitWithCoder;
        if(class_addMethod(self, decode, replacement,
                method_getTypeEncoding(decodeMethod))) {
            LC32OriginalWindowInitWithCoder = (LC32WindowCoderInitializer)
                method_getImplementation(decodeMethod);
        } else {
            LC32OriginalWindowInitWithCoder = (LC32WindowCoderInitializer)
                method_setImplementation(decodeMethod, replacement);
        }
    }
    const SEL awake = @selector(awakeFromNib);
    Method awakeMethod = class_getInstanceMethod(self, awake);
    if(awakeMethod) {
        IMP replacement = (IMP)LC32ModernCanvasWindowAwakeFromNib;
        if(class_addMethod(self, awake, replacement,
                method_getTypeEncoding(awakeMethod))) {
            LC32OriginalWindowAwakeFromNib = (void (*)(id, SEL))
                method_getImplementation(awakeMethod);
        } else {
            LC32OriginalWindowAwakeFromNib = (void (*)(id, SEL))
                method_setImplementation(awakeMethod, replacement);
        }
    }

    // UIKit's own geometry changes (scene attach, rotation) end in a window
    // layout pass; put a game window back into the canvas after it.
    const SEL selector = @selector(layoutSubviews);
    Method inherited = class_getInstanceMethod(self, selector);
    const IMP original = method_getImplementation(inherited);
    const char *types = method_getTypeEncoding(inherited);
    IMP replacement = imp_implementationWithBlock(^(UIWindow *window) {
        ((void (*)(id, SEL))original)(window, selector);
        if(IsCandidateWindow(window)) LC32UIKitFitModernCanvasWindow(window);
    });
    if(!class_addMethod(self, selector, replacement, types)) {
        method_setImplementation(class_getInstanceMethod(self, selector),
            replacement);
    }
}

/* Each setter records the game's guest-space intent, then gives the window
 * that size at once (as the native setter would, so a read on the game's
 * thread sees it) and refits it on the main thread. The generic view hooks
 * these shadow run afterwards. */
- (void)lc32_modernCanvasSetFrame:(CGRect)frame {
    if(IsCandidateWindow(self)) {
        MarkGuestWindow(self);
        SetGuestFrame(self, frame);
        const CGRect bounds = LC32NativeViewBounds(self);
        LC32NativeSetViewBounds(self, CGRectMake(bounds.origin.x,
            bounds.origin.y, frame.size.width, frame.size.height));
        LC32UIKitFitModernCanvasWindow(self);
    } else {
        using Setter = void (*)(id, SEL, CGRect);
        ((Setter)LC32NativeHostMethod(self, @selector(setFrame:)))(
            self, @selector(setFrame:),
            LC32UIKitNativeRectForLandscapeLaunchWindow(frame));
    }
    LC32UIKitScheduleLegacyOverlayLayout(self, nil);
}

- (void)lc32_modernCanvasSetBounds:(CGRect)bounds {
    Placement placement;
    if(IsCandidateWindow(self) && CanvasPlacement(self, &placement)) {
        MarkGuestWindow(self);
        const CGRect guest = GuestFrame(self, placement);
        SetGuestFrame(self, CGRectMake(
            CGRectGetMidX(guest) - bounds.size.width * 0.5,
            CGRectGetMidY(guest) - bounds.size.height * 0.5,
            bounds.size.width, bounds.size.height));
        LC32NativeSetViewBounds(self, bounds);
        LC32UIKitFitModernCanvasWindow(self);
    } else {
        using Setter = void (*)(id, SEL, CGRect);
        ((Setter)LC32NativeHostMethod(self, @selector(setBounds:)))(
            self, @selector(setBounds:),
            LC32UIKitNativeRectForLandscapeLaunchWindow(bounds));
    }
    LC32UIKitScheduleLegacyOverlayLayout(self, nil);
}

- (void)lc32_modernCanvasSetCenter:(CGPoint)center {
    Placement placement;
    if(IsCandidateWindow(self) && CanvasPlacement(self, &placement)) {
        MarkGuestWindow(self);
        const CGRect guest = GuestFrame(self, placement);
        SetGuestFrame(self, CGRectMake(
            center.x - guest.size.width * 0.5,
            center.y - guest.size.height * 0.5,
            guest.size.width, guest.size.height));
        LC32UIKitFitModernCanvasWindow(self);
    } else {
        // The classic iPad screen's guest centre back in the window's
        // superview (GuestScreenMetrics.mm).
        static const SEL classic =
            sel_registerName("lc32_nativeWindowCenterForGuestCenter:");
        if([self respondsToSelector:classic]) {
            center = ((CGPoint (*)(id, SEL, CGPoint))objc_msgSend)(
                self, classic, center);
        }
        using Setter = void (*)(id, SEL, CGPoint);
        ((Setter)LC32NativeHostMethod(self, @selector(setCenter:)))(
            self, @selector(setCenter:), center);
    }
    LC32UIKitScheduleLegacyOverlayLayout(self, nil);
}

- (void)lc32_modernCanvasSetTransform:(CGAffineTransform)transform {
    if(IsCandidateWindow(self)) {
        MarkGuestWindow(self);
        objc_setAssociatedObject(self, GuestTransformKey,
            CGAffineTransformIsIdentity(transform)
            ? nil : [NSValue valueWithCGAffineTransform:transform],
            OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        LC32UIKitFitModernCanvasWindow(self);
    } else {
        using Setter = void (*)(id, SEL, CGAffineTransform);
        ((Setter)LC32NativeHostMethod(self, @selector(setTransform:)))(
            self, @selector(setTransform:), transform);
    }
    LC32UIKitScheduleLegacyOverlayLayout(self, nil);
}

- (CGPoint)lc32_modernCanvasCenter {
    CGRect frame;
    if(LC32UIKitModernCanvasWindowFrame(self, &frame)) {
        return CGPointMake(CGRectGetMidX(frame), CGRectGetMidY(frame));
    }
    // The classic iPad screen's window centre (GuestScreenMetrics.mm).
    static const SEL classic = sel_registerName("lc32_guestWindowCenter");
    if([self respondsToSelector:classic]) {
        return ((CGPoint (*)(id, SEL))objc_msgSend)(self, classic);
    }
    using Getter = CGPoint (*)(id, SEL);
    return ((Getter)LC32NativeHostMethod(self, @selector(center)))(
        self, @selector(center));
}

- (CGAffineTransform)lc32_modernCanvasTransform {
    if(IsCandidateWindow(self) &&
            objc_getAssociatedObject(self, GuestWindowKey)) {
        return GuestTransform(self);
    }
    using Getter = CGAffineTransform (*)(id, SEL);
    return ((Getter)LC32NativeHostMethod(self, @selector(transform)))(
        self, @selector(transform));
}
@end
#else
extern "C" void LC32UIKitFitModernCanvasWindow(UIWindow *) {}
extern "C" void LC32UIKitModernCanvasWindowSetRootViewController(UIWindow *) {}
extern "C" void LC32UIKitModernCanvasGuestMadeKey(UIWindow *) {}
extern "C" void LC32UIKitModernCanvasNoteStatusBarHidden(bool) {}
extern "C" bool LC32UIKitModernPhoneScreen(CGRect *, CGRect *) {
    return false;
}
extern "C" bool LC32UIKitModernCanvasWindowFrame(UIWindow *, CGRect *) {
    return false;
}
extern "C" void LC32UIKitModernCanvasWindowInitialized(UIWindow *) {}
#endif
