#import "LC32LegacyRotation.h"
#import "LC32ClassicPresentation.h"
#include "../../include/LC32UIKitCompatibilityConfig.h"
#if LC32_UIKIT_COMPATIBILITY
#import <objc/message.h>
#import <objc/runtime.h>
#include <pthread.h>
#include <stdlib.h>
#include <string.h>

// This unit deliberately restores UIKit's deprecated pre-iOS-8 contract.
#pragma clang diagnostic ignored "-Wdeprecated-declarations"

enum class InitialBacking { Unseen, Provisional, Ready };
@interface LC32LegacyRotationState : NSObject
@property(nonatomic, weak) UIViewController *initializedController;
@property(nonatomic) InitialBacking initialBacking;
@property(nonatomic) CFTimeInterval initialPresentationDeadline;
@property(nonatomic) BOOL sideResyncPending;
@property(nonatomic) BOOL classicLaunchTurnPending;
@property(nonatomic, weak) UIViewController *classicLaunchTurnController;
@property(nonatomic, weak) UIViewController *directBackingController;
@end
@implementation LC32LegacyRotationState
@end

@interface UIWindow (LC32LegacyRotationClient)
- (void)_setRotatableClient:(UIViewController *)client
    toOrientation:(UIInterfaceOrientation)orientation updateStatusBar:(BOOL)updateStatusBar
    duration:(NSTimeInterval)duration force:(BOOL)force isRotating:(BOOL)rotating;
@end

@interface NSObject (LC32LegacyRotationGuestClass)
- (BOOL)isGuestClass;
@end

@interface UIDevice (LC32LegacyInitialOrientation)
- (void)setOrientation:(UIDeviceOrientation)orientation animated:(BOOL)animated;
@end

struct LC32RotationBuildVersion { uint32_t platform, version; };
extern "C" bool LC32FullScreenRootlessHostingActive(void);
extern "C" bool LC32UIKitKeepsLegacyScenePortrait(void);
extern "C" bool LC32UIKitReportsLaunchTurnFromPortrait(UIViewController *controller);
extern "C" bool LC32UIKitClassicIPadWindowOwnsOrientation(UIWindow *window);
extern "C" bool LC32UIKitGuestGetsClassicIPadScreen(void);
extern "C" void LC32UIKitFitClassicIPadWindow(UIWindow *window);
extern "C" void LC32UIKitRestoreClassicIPadWindowSize(UIWindow *window);
extern "C" UIInterfaceOrientationMask LC32UIKitGuestDeclaredOrientations(void);
extern "C" UIInterfaceOrientationMask LC32UIKitLegacyControllerSupportedOrientations(
    UIViewController *controller);
extern "C" bool LC32UIKitModernIPadRootKeepsPortrait(
    UIWindow *window, UIViewController *controller,
    UIInterfaceOrientation orientation);
extern "C" void LC32UIKitKeepPresentedPhoneCanvasTurn(
    UIWindow *window, UIViewController *client, void (^rotate)(void));
extern "C" void LC32UIKitPortraitHostedSideChanged(UIInterfaceOrientation side);
extern "C" NSInteger LC32UIKitPortraitHostedStatusBarOrientation(void);
extern "C" bool LC32UIKitWindowIsPortraitHosted(UIWindow *window);
extern "C" void LC32RefitPortraitPhoneCanvasWindowNow(UIWindow *window);
extern "C" void LC32RefitPortraitPhoneCanvasWindowLater(UIWindow *window);
extern "C" bool LC32UIKitFixedPortraitPhoneCanvasSize(CGSize *size);
extern "C" bool LC32UIKitPortraitCanvasTurnsController(
    UIWindow *window, UIViewController *controller);
extern "C" void LC32UIKitWindowRootControllerChanged(UIWindow *window);
extern "C" void LC32UIKitSyncLegacyPortraitWindow(
    UIWindow *window, bool hasController);
extern "C" void LC32UIKitWindowLayersRebuilt(UIWindow *window);
extern "C" void LC32UIKitNoteRootlessControllerOrientation(
    UIViewController *controller, UIInterfaceOrientation orientation);
extern "C" bool LC32UIKitHoldsRendererLaunchRotation(
    UIWindow *window, UIViewController *controller);
extern "C" bool dyld_program_sdk_at_least(LC32RotationBuildVersion version);

namespace {
const void *RegisteredClassKey = &RegisteredClassKey;
// The side last announced by willRotate, so each turn is announced once.
const void *AnnouncedOrientationKey = &AnnouncedOrientationKey;
// The last declared side whose didRotate completed on this controller, used as
// fromOrientation when UIKit passes an undeclared intermediate side (e.g.
// portrait after a suppressed 3 -> 1 snap followed by 1 -> 4).
const void *CompletedOrientationKey = &CompletedOrientationKey;
// A side whose didRotate was delivered by AnnounceHostedLandscapeTurn, so a
// native didRotate UIKit might still send for that turn is not repeated.
const void *SyntheticDidRotateKey = &SyntheticDidRotateKey;
// Per-controller delivery state for the current native rotation turn:
// distinguishes a pending accepted willRotate from a rejected/redundant turn.
enum class TurnDelivery : NSInteger { None = 0, Pending = 1, Suppressed = 2 };
const void *TurnDeliveryKey = &TurnDeliveryKey;
// Source orientation of a native didRotate that arrived while guest callbacks
// were temporarily unavailable, so the pending turn can finish once callable.
const void *PendingFromOrientationKey = &PendingFromOrientationKey;
const void *WindowStateKey = &WindowStateKey;
bool startupFinished;
using NativeRotationQuery = BOOL (*)(id, SEL, UIInterfaceOrientation, BOOL, BOOL *);
NativeRotationQuery nativeRotationQuery;
thread_local __unsafe_unretained UIWindow *configuringLegacyWindow;

struct BackingGeometry {
    CGRect bounds;
    CGPoint position;
    CATransform3D transform;
    explicit BackingGeometry(CALayer *layer)
        : bounds(layer.bounds), position(layer.position), transform(layer.transform) {}
    void apply(CALayer *layer) const {
        layer.bounds = bounds;
        layer.position = position;
        layer.transform = transform;
    }
};

LC32LegacyRotationState *WindowState(UIWindow *window) {
    LC32LegacyRotationState *state = objc_getAssociatedObject(window, WindowStateKey);
    if(!state) {
        state = [LC32LegacyRotationState new];
        objc_setAssociatedObject(window, WindowStateKey, state, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    return state;
}

UIInterfaceOrientationMask DeclaredOrientations();
UIInterfaceOrientation PreferredOrientation();
UIInterfaceOrientationMask OrientationBit(UIInterfaceOrientation orientation);

UIInterfaceOrientationMask LegacySupportedOrientations(id self, SEL) {
    // This is a policy query, not a rotation request. In particular, old Unity
    // writes its pending orientation even when shouldAutorotate returns NO.
    // Probing all four directions here would leave an arbitrary pending turn.
    // A portrait-hosted full-screen game (UIKit.mm) keeps its scene portrait;
    // a landscape-only movie controller it presents would turn it back.
    UIInterfaceOrientationMask mask =
        LC32UIKitLegacyControllerSupportedOrientations(self);
    if(!mask) mask = DeclaredOrientations();
    return LC32FullScreenRootlessHostingActive()
        ? mask | UIInterfaceOrientationMaskPortrait
        : mask;
}

UIInterfaceOrientation LegacyPreferredOrientation(id self, SEL) {
    if(LC32FullScreenRootlessHostingActive())
        return UIInterfaceOrientationPortrait;
    const UIInterfaceOrientationMask overrideMask =
        LC32UIKitLegacyControllerSupportedOrientations(self);
    const UIInterfaceOrientation preferred = PreferredOrientation();
    if(!overrideMask || (OrientationBit(preferred) & overrideMask))
        return preferred;
    static const UIInterfaceOrientation order[] = {
        UIInterfaceOrientationPortrait,
        UIInterfaceOrientationLandscapeRight,
        UIInterfaceOrientationLandscapeLeft,
        UIInterfaceOrientationPortraitUpsideDown,
    };
    for(UIInterfaceOrientation candidate : order) {
        if(OrientationBit(candidate) & overrideMask) return candidate;
    }
    return preferred;
}

bool RegisteredClass(Class cls) {
    for(Class current = cls; current && current != UIViewController.class;
            current = class_getSuperclass(current)) {
        if(objc_getAssociatedObject((id)current, RegisteredClassKey)) return true;
    }
    return false;
}

bool UsesModernRotationPolicy(Class cls) {
    // Recheck the actual subclass: a guest can inherit the old callback but
    // deliberately replace its policy with the modern orientation API.
    IMP supported = class_getMethodImplementation(
        cls, @selector(supportedInterfaceOrientations));
    IMP should = class_getMethodImplementation(cls, @selector(shouldAutorotate));
    return (supported != (IMP)LegacySupportedOrientations &&
            supported != class_getMethodImplementation(UIViewController.class,
                @selector(supportedInterfaceOrientations))) ||
        should != class_getMethodImplementation(UIViewController.class,
            @selector(shouldAutorotate));
}

bool UsesLegacyRotationPolicy(Class cls) {
    // iOS 6 deprecated shouldAutorotateToInterfaceOrientation: and stopped
    // calling it on SDK 6+ binaries (Apple QA1688/TN2244). SDK 6-7 apps can
    // still carry a dead pre-iOS-6 stub that mutates engine orientation state
    // or refuses landscape when probed (e.g. The Impossible Game, SDK 7.0).
    return RegisteredClass(cls) &&
        !dyld_program_sdk_at_least({2, 0x00060000}) &&
        class_getMethodImplementation(cls, @selector(shouldAutorotateToInterfaceOrientation:)) !=
            class_getMethodImplementation(UIViewController.class,
                @selector(shouldAutorotateToInterfaceOrientation:)) &&
        !UsesModernRotationPolicy(cls);
}

NSHashTable<UIViewController *> *Controllers() {
    static NSHashTable<UIViewController *> *controllers;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ controllers = [NSHashTable weakObjectsHashTable]; });
    return controllers;
}

UIView *NativeView(UIViewController *controller) {
    using Getter = UIView *(*)(id, SEL);
    static Getter getter = (Getter)class_getMethodImplementation(
        UIViewController.class, @selector(viewIfLoaded));
    return getter(controller, @selector(viewIfLoaded));
}

UIView *NativeSuperview(UIView *view) {
    using Getter = UIView *(*)(id, SEL);
    static Getter getter = (Getter)class_getMethodImplementation(
        UIView.class, @selector(superview));
    return getter(view, @selector(superview));
}

NSArray<UIView *> *NativeSubviews(UIView *view) {
    using Getter = NSArray<UIView *> *(*)(id, SEL);
    static Getter getter = (Getter)class_getMethodImplementation(
        UIView.class, @selector(subviews));
    return getter(view, @selector(subviews));
}

UIResponder *NativeNextResponder(UIView *view) {
    using Getter = UIResponder *(*)(id, SEL);
    static Getter getter = (Getter)class_getMethodImplementation(
        UIView.class, @selector(nextResponder));
    return getter(view, @selector(nextResponder));
}

BOOL NativeHidden(UIView *view) {
    using Getter = BOOL (*)(id, SEL);
    static Getter getter = (Getter)class_getMethodImplementation(
        UIView.class, @selector(isHidden));
    return getter(view, @selector(isHidden));
}

UIWindow *NativeWindow(UIView *view) {
    using Getter = UIWindow *(*)(id, SEL);
    static Getter getter = (Getter)class_getMethodImplementation(
        UIView.class, @selector(window));
    return getter(view, @selector(window));
}

UIViewController *NativeRoot(UIWindow *window) {
    using Getter = UIViewController *(*)(id, SEL);
    static Getter getter = (Getter)class_getMethodImplementation(
        UIWindow.class, @selector(rootViewController));
    return getter(window, @selector(rootViewController));
}

UIViewController *NativeParent(UIViewController *controller) {
    using Getter = UIViewController *(*)(id, SEL);
    static Getter getter = (Getter)class_getMethodImplementation(
        UIViewController.class, @selector(parentViewController));
    return getter(controller, @selector(parentViewController));
}

UIViewController *NativePresenting(UIViewController *controller) {
    using Getter = UIViewController *(*)(id, SEL);
    static Getter getter = (Getter)class_getMethodImplementation(
        UIViewController.class, @selector(presentingViewController));
    return getter(controller, @selector(presentingViewController));
}

UIViewController *NativePresented(UIViewController *controller) {
    using Getter = UIViewController *(*)(id, SEL);
    static Getter getter = (Getter)class_getMethodImplementation(
        UIViewController.class, @selector(presentedViewController));
    return getter(controller, @selector(presentedViewController));
}

UIViewController *BackingContentController(UIViewController *controller) {
    // Native navigation/tab containers rotate their own root view on behalf
    // of the guest inside. They need the same portrait backing, but must keep
    // ownership of policy and lifecycle dispatch. Do not traverse guest
    // containers, inactive children, or arbitrary view-controller hierarchies.
    using Getter = UIViewController *(*)(id, SEL);
    while(controller && !RegisteredClass(object_getClass(controller))) {
        if([controller isKindOfClass:UINavigationController.class]) {
            static Getter getter = (Getter)class_getMethodImplementation(
                UINavigationController.class, @selector(topViewController));
            controller = getter(controller, @selector(topViewController));
        } else if([controller isKindOfClass:UITabBarController.class]) {
            static Getter getter = (Getter)class_getMethodImplementation(
                UITabBarController.class, @selector(selectedViewController));
            controller = getter(controller, @selector(selectedViewController));
        } else {
            return nil;
        }
    }
    return controller;
}

UIViewController *ControllerForWindow(UIWindow *window, bool forBacking = false) {
    if(!window) return nil;
    UIViewController *root = NativeRoot(window);
    if(root) {
        if(NativePresented(root) && !forBacking) return nil;
        root = LC32NativeLegacyRotationContentController(root);
        if(!root) return nil; // The native canvas is installed before its guest.
        // Low-SDK UIKit still rotates a modern-policy root's view in portrait
        // window coordinates. It needs the same inverse backing rotation, but
        // must retain its modern policy without deprecated policy queries.
        Class cls = object_getClass(root);
        return forBacking ? (BackingContentController(root) ? root : nil) :
            (!NativePresented(root) && UsesLegacyRotationPolicy(cls) ? root : nil);
    }
    // On iOS 3.2-5.x, a rootless UIWindow with sibling direct controller views
    // (e.g. ad controllers added alongside a game's primary controller in
    // Mirror's Edge for iPad) rotates its primary direct controller in
    // window.subviews order rather than failing ambiguously. Prefer the first
    // visible direct guest controller and fall back to the first hidden one.
    UIViewController *primary = nil;
    UIViewController *firstHidden = nil;
    for(UIView *subview in NativeSubviews(window)) {
        UIResponder *next = NativeNextResponder(subview);
        if(![next isKindOfClass:UIViewController.class]) continue;
        UIViewController *controller = (UIViewController *)next;
        Class cls = object_getClass(controller);
        if(!RegisteredClass(cls)) continue;
        if(NativeView(controller) != subview ||
                NativeParent(controller) ||
                NativePresenting(controller)) continue;
        if(!NativeHidden(subview)) {
            primary = controller;
            break;
        }
        if(!firstHidden) firstHidden = controller;
    }
    if(!primary) primary = firstHidden;
    if(!primary) return nil;
    if(!forBacking && (NativePresented(primary) ||
            !UsesLegacyRotationPolicy(object_getClass(primary)))) return nil;
    return primary;
}

// On iPad, UIWindowController temporarily moves a rootless guest controller's
// view out of the window during full-screen modal presentation (e.g. Air Mail's
// UnityViewController presenting MPMoviePlayerViewControllerAutorotate). If
// _configureRootLayer: runs while that modal occupies the window, keep the
// legacy backing coordinate system that the window already established for that
// controller so the +90° presented view stays counter-rotated by the window's
// transform layer instead of appearing sideways on one side of the screen.
UIViewController *RootlessPresentingBackingController(UIWindow *window) {
    if(!window || NativeRoot(window) ||
            UIDevice.currentDevice.userInterfaceIdiom !=
                UIUserInterfaceIdiomPad) {
        return nil;
    }
    UIViewController *controller = WindowState(window).directBackingController;
    if(!controller || !RegisteredClass(object_getClass(controller)) ||
            NativeParent(controller) || NativePresenting(controller)) {
        return nil;
    }
    UIViewController *presented = NativePresented(controller);
    if(!presented) return nil;
    UIView *ownView = NativeView(controller);
    if(ownView && NativeWindow(ownView) == window) return controller;
    unsigned depth = 0;
    for(UIViewController *cursor = presented; cursor && depth < 16;
            cursor = NativePresented(cursor), ++depth) {
        UIView *view = NativeView(cursor);
        if(view && NativeWindow(view) == window) return controller;
    }
    return nil;
}

UIInterfaceOrientation OrientationNamed(id name) {
    if([name isEqual:@"UIInterfaceOrientationPortrait"]) return UIInterfaceOrientationPortrait;
    if([name isEqual:@"UIInterfaceOrientationPortraitUpsideDown"]) return UIInterfaceOrientationPortraitUpsideDown;
    if([name isEqual:@"UIInterfaceOrientationLandscapeLeft"]) return UIInterfaceOrientationLandscapeLeft;
    if([name isEqual:@"UIInterfaceOrientationLandscapeRight"]) return UIInterfaceOrientationLandscapeRight;
    return UIInterfaceOrientationUnknown;
}

UIInterfaceOrientationMask OrientationBit(UIInterfaceOrientation orientation) {
    return orientation >= UIInterfaceOrientationPortrait &&
        orientation <= UIInterfaceOrientationLandscapeLeft
        ? (UIInterfaceOrientationMask)(1UL << orientation) : 0;
}

NSArray *DeclaredOrientationNames() {
    NSDictionary *info = NSBundle.mainBundle.infoDictionary;
    id names;
    if(UIDevice.currentDevice.userInterfaceIdiom == UIUserInterfaceIdiomPad)
        names = info[@"UISupportedInterfaceOrientations~ipad"];
    if(![names isKindOfClass:NSArray.class]) names = info[@"UISupportedInterfaceOrientations"];
    return [names isKindOfClass:NSArray.class] ? names : nil;
}

UIInterfaceOrientationMask DeclaredOrientations() {
    UIInterfaceOrientationMask mask = 0;
    for(id name in DeclaredOrientationNames()) mask |= OrientationBit(OrientationNamed(name));
    return mask ?: UIInterfaceOrientationMaskAllButUpsideDown;
}

bool SupportedScene(UIWindowScene *scene) {
    const UIInterfaceOrientation orientation = scene.interfaceOrientation;
    if(OrientationBit(orientation) & DeclaredOrientations()) return true;
    // UIKit.mm deliberately keeps some landscape phone games in a portrait
    // scene; that portrait scene is their settled launch geometry.
    return UIInterfaceOrientationIsPortrait(orientation) &&
        LC32UIKitKeepsLegacyScenePortrait();
}

void PresentInitialBacking(UIWindow *window, CALayer *backing) {
    if(startupFinished || !window.windowScene) return;
    LC32LegacyRotationState *state = WindowState(window);
    InitialBacking previous = state.initialBacking;
    if(previous == InitialBacking::Ready && !state.initialPresentationDeadline) return;
    bool ready = previous == InitialBacking::Ready || SupportedScene(window.windowScene);
    InitialBacking next = ready ? InitialBacking::Ready : InitialBacking::Provisional;
    CFTimeInterval now = CACurrentMediaTime();

    // A rotating rectangular backing can cut off an upright client's corners
    // until the scene turn settles. Hold only its presentation, not the guest
    // window's model opacity, layout, key status or display-link clock. CA
    // removes the hold even if no scene update arrives or the guest blocks.
    if(previous != next) {
        state.initialBacking = next;
        if(previous == InitialBacking::Unseen && ready) return;
        CFTimeInterval duration = [backing animationForKey:@"transform"].duration
            ?: UIView.inheritedAnimationDuration ?: UIApplication.sharedApplication.statusBarOrientationAnimationDuration;
        state.initialPresentationDeadline = isfinite(duration) ? now + duration : 0;
    }
    CFTimeInterval remaining = state.initialPresentationDeadline - now;
    if(remaining <= 0) {
        state.initialPresentationDeadline = 0;
        return;
    }
    NSString *key = @"lc32.initialPresentation";
    if(previous == next && [backing animationForKey:key]) return;
    // UIKit may replace or clear the provisional layer when ordering the
    // window front. Restore only the remaining interval, never restart it.
    CABasicAnimation *hold = [CABasicAnimation animationWithKeyPath:@"opacity"];
    hold.fromValue = hold.toValue = @0;
    hold.duration = remaining;
    [backing addAnimation:hold forKey:key];
}

UIInterfaceOrientation PreferredOrientation() {
    UIInterfaceOrientationMask mask = DeclaredOrientations();
    UIInterfaceOrientation current = UIApplication.sharedApplication.statusBarOrientation;
    if(OrientationBit(current) & mask) return current;
    // A rootless legacy window may still report portrait while its scene has
    // already launched landscape. Prefer that actual turn over plist order.
    current = UIApplication.sharedApplication.keyWindow.windowScene.interfaceOrientation;
    if(OrientationBit(current) & mask) return current;
    current = OrientationNamed(NSBundle.mainBundle.infoDictionary[@"UIInterfaceOrientation"]);
    if(OrientationBit(current) & mask) return current;
    for(id name in DeclaredOrientationNames()) {
        current = OrientationNamed(name);
        if(OrientationBit(current) & mask) return current;
    }
    return UIInterfaceOrientationPortrait;
}

struct RotationRequest {
    __unsafe_unretained UIWindow *window;
    __unsafe_unretained UIViewController *controller;
    UIInterfaceOrientation orientation;
    BOOL accepted;
    RotationRequest *previous;
};
thread_local RotationRequest *activeRequest;

BOOL QueryRotation(UIWindow *window, UIViewController *controller,
        UIInterfaceOrientation orientation) {
    if(!(OrientationBit(orientation) & DeclaredOrientations())) return NO;
    if(activeRequest && activeRequest->window == window && activeRequest->controller == controller &&
            activeRequest->orientation == orientation) return activeRequest->accepted;
    if(!startupFinished || !LC32NativeLegacyRotationCanCallGuest()) return NO;
    return ((BOOL (*)(id, SEL, UIInterfaceOrientation))objc_msgSend)(controller,
        @selector(shouldAutorotateToInterfaceOrientation:), orientation);
}

UIInterfaceOrientation WindowOrientation(UIWindow *window) {
    return ((UIInterfaceOrientation (*)(id, SEL))objc_msgSend)(window,
        sel_registerName("interfaceOrientation"));
}

bool KeepsModernIPadRootPortrait(UIWindow *window, UIViewController *controller,
        UIInterfaceOrientation orientation) {
    if(!window || !controller || NativeRoot(window) != controller ||
            NativePresented(controller)) return false;
    Class cls = object_getClass(controller);
    return RegisteredClass(cls) && UsesModernRotationPolicy(cls) &&
        LC32UIKitModernIPadRootKeepsPortrait(window, controller, orientation);
}

void UpdateWindow(UIWindow *window, UIInterfaceOrientation orientation,
        bool initialOnly) {
    if(!pthread_main_np() || !startupFinished) return;
    UIViewController *controller = ControllerForWindow(window, true);
    if(!controller || !(OrientationBit(orientation) & DeclaredOrientations())) return;
    if(KeepsModernIPadRootPortrait(window, controller, orientation)) {
        if(WindowOrientation(window) == UIInterfaceOrientationPortrait) return;
        orientation = UIInterfaceOrientationPortrait;
    }
    UIView *view = NativeView(controller);
    if(!view || NativeWindow(view) != window) return;
    LC32LegacyRotationState *state = WindowState(window);
    const bool initializing = state.initializedController != controller;
    const bool legacyPolicy = UsesLegacyRotationPolicy(object_getClass(controller));
    // Repeated device notifications for the window's current orientation are
    // not layout requests. Skip backing reconfiguration too when no legacy
    // policy callback needs to observe the sensor return (avoids stretching a
    // fixed portrait canvas window on portrait returns after landscape).
    if(!initialOnly && !initializing && !legacyPolicy &&
            WindowOrientation(window) == orientation) return;
    // A fixed portrait phone canvas turns a rootless landscape-only controller
    // itself (UIKit.mm). Once the window is already synced with its portrait
    // scene, skip the backing refreshes below so every sensor change does not
    // stretch and re-fit the canvas window for a turn UpdateWindow will skip.
    if(!initialOnly && !initializing && legacyPolicy && !NativeRoot(window) &&
            WindowOrientation(window) == UIInterfaceOrientationPortrait &&
            window.windowScene.interfaceOrientation ==
                UIInterfaceOrientationPortrait &&
            LC32NativeLegacyRotationCanCallGuest() &&
            LC32UIKitPortraitCanvasTurnsController(window, controller))
        return;
    // On a fixed portrait phone canvas, once the window and its scene are
    // already settled in the requested orientation, UpdateWindow performs no
    // rotation. Skip the pre/post _updateTransformLayer backing refreshes so
    // FaceUp/landscape -> portrait sensor returns (e.g. Fly2theMoon) do not
    // stretch the scaled 320x480/320x568 window to the full scene height and
    // snap it back, while still delivering legacy shouldAutorotate queries.
    const bool settledPortraitCanvasSameOrientation =
        !initialOnly && !initializing &&
        WindowOrientation(window) == orientation &&
        window.windowScene.interfaceOrientation == orientation &&
        LC32UIKitFixedPortraitPhoneCanvasSize(nullptr);
    // Synchronize the portrait window extent before a guest rotation callback
    // sizes its renderer from UIScreen. Resizing afterwards applies the same
    // scene-size delta a second time through the view's autoresizing mask.
    if(!settledPortraitCanvasSameOrientation)
        ((void (*)(id, SEL))objc_msgSend)(window, sel_registerName("_updateTransformLayer"));
    if(!LC32NativeLegacyRotationCanCallGuest()) return;
    if(NativePresented(controller)) return;
    if(initialOnly && !initializing) return;
    // A full-screen renderer turns after its first frame (UIKit.mm).
    if(!NativeRoot(window) &&
            LC32UIKitHoldsRendererLaunchRotation(window, controller)) return;
    // Rootless legacy windows have no native rotation client yet. Once one is
    // registered, respect UIKit's presentation and rotation-lock decisions.
    if(NativeRoot(window) && nativeRotationQuery) {
        BOOL disabled = NO;
        if(!nativeRotationQuery(window,
                sel_registerName("_shouldAutorotateToInterfaceOrientation:checkForDismissal:isRotationDisabled:"),
                orientation, YES, &disabled) || disabled) return;
    }

    BOOL accepted = !UsesLegacyRotationPolicy(object_getClass(controller)) ||
        QueryRotation(window, controller, orientation);
    if(ControllerForWindow(window, true) != controller) return;
    state.initializedController = controller;
    if(!NativeRoot(window)) {
        // A direct-window controller that accepts UIKit rotation still needs
        // the old rotatable-client path. The scene-era window updater ignores
        // it without a root controller. Keep the hierarchy intact, and leave
        // NO-returning/manual renderers in charge of their own transforms.
        // A fixed portrait phone canvas turns a landscape-only controller
        // itself (UIKit.mm); UIKit's turn would size its view to the scene,
        // past the canvas.
        if(accepted && UsesLegacyRotationPolicy(object_getClass(controller)) &&
                !LC32UIKitPortraitCanvasTurnsController(window, controller) &&
                [window respondsToSelector:@selector(_setRotatableClient:toOrientation:
                    updateStatusBar:duration:force:isRotating:)]) {
            RotationRequest request{window, controller, orientation, accepted, activeRequest};
            activeRequest = &request;
            @try {
                const bool sameOrientation =
                    ((UIInterfaceOrientation (*)(id, SEL))objc_msgSend)(window,
                        @selector(interfaceOrientation)) == orientation;
                // Repeated device notifications are not layout requests. A
                // forced same-orientation turn can restart UIKit's animation.
                if(sameOrientation && !initializing) return;
                const bool initialSync = initializing && sameOrientation;
                if(initialSync) [controller willRotateToInterfaceOrientation:orientation duration:0];
                NSTimeInterval duration = initializing ? 0 :
                    UIApplication.sharedApplication.statusBarOrientationAnimationDuration;
                [window _setRotatableClient:controller toOrientation:orientation
                    updateStatusBar:YES duration:duration force:sameOrientation isRotating:YES];
                if(initialSync) {
                    [controller didRotateFromInterfaceOrientation:orientation];
                    // UIKit.mm's missed-turn repair must not repeat it.
                    LC32UIKitNoteRootlessControllerOrientation(controller, orientation);
                }
            } @finally {
                activeRequest = request.previous;
            }
        }
        if(!(settledPortraitCanvasSameOrientation &&
                WindowOrientation(window) == orientation &&
                window.windowScene.interfaceOrientation == orientation))
            ((void (*)(id, SEL))objc_msgSend)(window, sel_registerName("_updateTransformLayer"));
        return;
    }
    // A NO may still have queued a renderer-owned turn. Do not rotate the
    // controller before giving the game that choice.
    if(!accepted) {
        if(!(settledPortraitCanvasSameOrientation &&
                WindowOrientation(window) == orientation &&
                window.windowScene.interfaceOrientation == orientation))
            ((void (*)(id, SEL))objc_msgSend)(window, sel_registerName("_updateTransformLayer"));
        return;
    }
    RotationRequest request{window, controller, orientation, accepted, activeRequest};
    activeRequest = &request;
    @try {
        // Synchronize the newly registered rotation client with the window.
        // Unlike the old force-rotation API this is also valid for a window
        // whose scene owns orientation. It leaves Classic Mode to UIKit.
        SEL rotate = sel_registerName("_updateToInterfaceOrientation:duration:force:");
        if([window respondsToSelector:rotate]) {
            // A window may already have the scene's orientation before the
            // game attaches its controller. UIKit then only lays out the new
            // client, without a will/did pair. Supply that initial lifecycle
            // before the next guest frame can perform a competing manual turn.
            // Native containers already dispatch their children's lifecycle.
            SEL current = sel_registerName("interfaceOrientation");
            const bool sameOrientation =
                ((UIInterfaceOrientation (*)(id, SEL))objc_msgSend)(window, current) == orientation;
            // Repeated device notifications are not layout requests; a forced
            // same-orientation update on an already-initialized root re-lays
            // out its client view unnecessarily.
            if(sameOrientation && !initializing) return;
            bool initialSync = initializing && RegisteredClass(object_getClass(controller)) &&
                sameOrientation;
            if(initialSync) {
                objc_setAssociatedObject(controller, AnnouncedOrientationKey, @(orientation),
                    OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                [controller willRotateToInterfaceOrientation:orientation duration:0];
            }
            // Force only a same-orientation layout refresh. For an actual turn,
            // UIKit's forced path skips the client's rotation lifecycle, leaving
            // renderer layout and touch coordinates in the previous orientation.
            ((void (*)(id, SEL, UIInterfaceOrientation, NSTimeInterval, BOOL))objc_msgSend)(
                window, rotate, orientation, 0, sameOrientation);
            if(initialSync) {
                objc_setAssociatedObject(controller, CompletedOrientationKey, @(orientation),
                    OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                // Unity 3 keeps its portrait surface unless the launch turn
                // came from portrait, as it did on iOS 5 (LC32GameProfile.h).
                [controller didRotateFromInterfaceOrientation:
                    UIInterfaceOrientationIsLandscape(orientation) &&
                            LC32UIKitReportsLaunchTurnFromPortrait(controller)
                        ? UIInterfaceOrientationPortrait : orientation];
            }
        } else {
            [UIViewController attemptRotationToDeviceOrientation];
        }
    } @finally {
        activeRequest = request.previous;
    }
}

// The classic iPad screen on an iPad held upright: a multitasking iPad keeps
// the scene portrait for a landscape-only game, so the legacy startup turned
// the window to the game's side inside that scene (UpdateWindow). Whenever
// UIKit recomputes the scene's metrics (leaving the app, for the app
// switcher's snapshots) it brings each window back to the scene's
// orientation: the root view stood upright, the game was told it was
// portrait and laid its picture out for that, and nothing turned it back on
// return. iPhone OS never showed a landscape-only app portrait; the window
// keeps its landscape side. Only a portrait side UIKit asks for is refused:
// a turn to a landscape side (the iPad turned sideways) and a turn
// LegacyRotation asks for itself, after the game accepted it, go through.
// LC32_CLASSIC_IPAD_KEEP_SIDE=0 turns this off.
bool KeepsClassicIPadLandscapeSide(UIWindow *window,
        UIInterfaceOrientation orientation) {
    static const bool disabled = [] {
        const char *value = getenv("LC32_CLASSIC_IPAD_KEEP_SIDE");
        return value && value[0] == '0';
    }();
    if(disabled || !startupFinished || !pthread_main_np() ||
            !UIInterfaceOrientationIsPortrait(orientation) ||
            !LC32UIKitGuestGetsClassicIPadScreen()) return false;
    if(activeRequest && activeRequest->window == window) return false;
    // UIKit.mm's reading of the plist: a lone UIInterfaceOrientation key
    // (Prince of Persia Classic HD) is that side only, where
    // DeclaredOrientations() allows every side but upside down. That key
    // named only the launch side; the game may have turned to the other
    // landscape side with the iPad since, and keeps that one.
    const UIInterfaceOrientationMask declared =
        LC32UIKitGuestDeclaredOrientations();
    if(!(declared & UIInterfaceOrientationMaskLandscape) ||
            (declared & (UIInterfaceOrientationMaskPortrait |
                         UIInterfaceOrientationMaskPortraitUpsideDown)) ||
            !UIInterfaceOrientationIsLandscape(WindowOrientation(window)))
        return false;
    return ControllerForWindow(window, true) != nil;
}

bool WindowIsRotating(UIWindow *window) {
    static SEL rotating = sel_registerName("isRotating");
    return [window respondsToSelector:rotating] &&
        ((BOOL (*)(id, SEL))objc_msgSend)(window, rotating);
}

// UIKit drops an orientation update that arrives while the window is still
// animating an earlier turn. If the scene flipped to the other landscape side
// meanwhile, a 180-degree turn changes no size and nothing updates the window
// again: the legacy root stays turned for the old side under the new scene
// transform, upside down (Alien Space Retro's first flip, where the device
// turn and the scene's own side change race a re-sync to the old side).
// Re-apply the scene's side once the running turn has finished.
void ResyncLandscapeSideWhenSettled(UIWindow *window, int attempts) {
    NSTimeInterval delay =
        UIApplication.sharedApplication.statusBarOrientationAnimationDuration / 2;
    if(!(delay > 0) || !isfinite(delay)) delay = 0.15;
    __weak UIWindow *weakWindow = window;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)),
        dispatch_get_main_queue(), ^{
            UIWindow *target = weakWindow;
            if(!target) return;
            const bool rotating = WindowIsRotating(target);
            if(rotating && attempts > 1) {
                ResyncLandscapeSideWhenSettled(target, attempts - 1);
                return;
            }
            WindowState(target).sideResyncPending = NO;
            // Never retry into a turn that is still running: it would be
            // dropped again. A later dropped update schedules a new pass.
            if(rotating) return;
            const UIInterfaceOrientation scene = target.windowScene.interfaceOrientation;
            const UIInterfaceOrientation current = WindowOrientation(target);
            if(UIInterfaceOrientationIsLandscape(scene) &&
                    UIInterfaceOrientationIsLandscape(current) && scene != current &&
                    !LC32UIKitKeepsLegacyScenePortrait())
                UpdateWindow(target, scene, false);
        });
}

void ResyncLandscapeSideAfterRotation(UIWindow *window) {
    LC32LegacyRotationState *state = WindowState(window);
    if(state.sideResyncPending) return;
    state.sideResyncPending = YES;
    ResyncLandscapeSideWhenSettled(window, 20);
}

bool AnnounceWillRotate(UIViewController *controller, UIInterfaceOrientation orientation,
        NSTimeInterval duration);
void AnnounceSyntheticTurn(UIViewController *content, UIInterfaceOrientation to,
        UIInterfaceOrientation from, NSTimeInterval duration);

// A portrait-hosted landscape game (launched with the phone upright; see
// LC32DecidePortraitHostedLandscape in UIKit.mm) keeps its scene portrait,
// yet the device handler still turns its legacy window between the two
// landscape sides. UIKit turns the root for that without the window-level
// will/did callbacks, and no scene turn announces it either (the canvas
// container's scene observer only sees a portrait scene). Alien Space Retro
// flips its GL picture from willRotateToInterfaceOrientation:, so its menu
// buttons turned while the picture kept the launch side. Tell the guest, and
// let its status-bar side follow (UIKit.mm reports the hosted side to it).
// The hosted window itself starts out portrait (the guest is only told its
// launch side), so compare against the side the guest was last given.
// The side is only recorded once the guest can be told; otherwise the next
// device event retries (FollowDeviceWhileHosted).
void AnnounceHostedLandscapeTurn(UIWindow *window, UIInterfaceOrientation to,
        NSTimeInterval duration) {
    if(!startupFinished || !LC32UIKitWindowIsPortraitHosted(window)) return;
    const UIInterfaceOrientation from =
        (UIInterfaceOrientation)LC32UIKitPortraitHostedStatusBarOrientation();
    if(!UIInterfaceOrientationIsLandscape(from) || from == to) return;
    UIViewController *root = NativeRoot(window);
    UIViewController *content = root ? LC32NativeLegacyRotationContentController(root) : nil;
    if(!content || !RegisteredClass(object_getClass(content)) ||
            !LC32NativeLegacyRotationCanCallGuest()) return;
    LC32UIKitPortraitHostedSideChanged(to);
    fprintf(stderr, "LC32: portrait-hosted window turned %ld -> %ld; "
        "announcing the landscape side to the guest\n", (long)from, (long)to);
    // One controller for both callbacks, even if willRotate replaces the
    // canvas content.
    AnnounceSyntheticTurn(content, to, from, duration);
}

void UpdateWindows(UIInterfaceOrientation orientation, bool initialOnly) {
    NSMutableSet<UIWindow *> *windows = [NSMutableSet set];
    for(UIViewController *controller in Controllers().allObjects) {
        UIView *view = NativeView(controller);
        UIWindow *window = view ? NativeWindow(view) : nil;
        if(window) [windows addObject:window];
    }
    for(UIWindow *window in windows) UpdateWindow(window, orientation, initialOnly);
}

// UpdateWindows only reaches windows that currently show a guest
// controller's view. Alien Space Retro takes its menu controller's view off
// the window for each level, so a portrait-hosted game turned to the other
// landscape side mid-level was never turned (and never told). The scene
// stays portrait while hosted, so nothing else turns it either: turn the
// hosted window to the device's side here when the guest accepts that side.
// lc32_updateToInterfaceOrientation then announces it to the guest.
void FollowDeviceWhileHosted(UIInterfaceOrientation orientation) {
    if(!startupFinished || !pthread_main_np() ||
            !UIInterfaceOrientationIsLandscape(orientation)) return;
    const UIInterfaceOrientation hosted =
        (UIInterfaceOrientation)LC32UIKitPortraitHostedStatusBarOrientation();
    if(!UIInterfaceOrientationIsLandscape(hosted) || hosted == orientation) return;
    static SEL update = sel_registerName("_updateToInterfaceOrientation:duration:force:");
    static SEL shouldAutorotate = sel_registerName(
        "_shouldAutorotateToInterfaceOrientation:checkForDismissal:isRotationDisabled:");
    for(UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if(![scene isKindOfClass:UIWindowScene.class] ||
                UIInterfaceOrientationIsLandscape(
                    ((UIWindowScene *)scene).interfaceOrientation)) continue;
        for(UIWindow *window in ((UIWindowScene *)scene).windows) {
            if(!LC32UIKitWindowIsPortraitHosted(window)) continue;
            UIViewController *root = NativeRoot(window);
            UIViewController *content =
                root ? LC32NativeLegacyRotationContentController(root) : nil;
            // A native presented controller (Modern Combat 4's leftover AVKit
            // movie) keeps the window as it is. One the game presented full
            // screen turns with it, as iPhone OS turned it: Battleship Craft's
            // landscape navigation screens stayed on the launch side, upside
            // down once the phone was turned over.
            // The topmost one is visible; any native one in the chain (a movie
            // the game presented over its own modal) keeps the window as is.
            UIViewController *presented = nil;
            bool nativePresented = false;
            unsigned depth = 0;
            for(UIViewController *next = root ? NativePresented(root) : nil; next;
                    next = NativePresented(next)) {
                if(++depth > 16 || !RegisteredClass(object_getClass(next))) {
                    nativePresented = true;
                    break;
                }
                presented = next;
            }
            if(!content || !RegisteredClass(object_getClass(content)) ||
                    nativePresented ||
                    (presented && !LC32NativeLegacyRotationCanCallGuest()) ||
                    ![window respondsToSelector:update]) continue;
            if(WindowOrientation(window) == orientation) {
                // Already turned (by UpdateWindows, or while the guest could
                // not be called): at most the announcement is missing.
                AnnounceHostedLandscapeTurn(window, orientation, 0);
                continue;
            }
            // UpdateWindows already asked a guest whose view is on the
            // window; its shouldAutorotate can have renderer side effects.
            UIView *view = NativeView(content);
            if(view && NativeWindow(view) == window) continue;
            if(nativeRotationQuery) {
                BOOL disabled = NO;
                if(!nativeRotationQuery(window, shouldAutorotate, orientation, YES,
                        &disabled) || disabled) continue;
            }
            // The visible controller decides, not the one it covers.
            UIViewController *policy = presented ? presented : content;
            if(UsesLegacyRotationPolicy(object_getClass(policy)) &&
                    !QueryRotation(window, policy, orientation)) continue;
            ((void (*)(id, SEL, UIInterfaceOrientation, NSTimeInterval, BOOL))objc_msgSend)(
                window, update, orientation, 0, NO);
        }
    }
}

// A game launched with the iPad upright and turned while it presents a
// full-screen controller (RAGE HD's intro movie). The presenter's view is off
// the rootless window then, so UpdateWindow finds no controller to turn, and
// the scene-era updater skips a window without a root: the portrait window
// stayed in the corner of the landscape scene until the movie ended. iPhone
// OS turned the presented controller. Follows the scene, not the sensor, so a
// rotation lock is respected; later side changes are UIKit.mm's
// (LC32FitClassicIPadSceneWindow).
void TurnClassicIPadPresentedController() {
    if(!startupFinished || !pthread_main_np() ||
            !LC32NativeLegacyRotationCanCallGuest()) return;
    for(UIViewController *controller in Controllers().allObjects) {
        if(!NativePresenting(controller) || NativePresented(controller) ||
                !UsesLegacyRotationPolicy(object_getClass(controller))) continue;
        UIView *view = NativeView(controller);
        UIWindow *window = view ? NativeWindow(view) : nil;
        if(!window || NativeSuperview(view) != window || NativeRoot(window) ||
                !LC32UIKitClassicIPadWindowOwnsOrientation(window) ||
                WindowIsRotating(window)) continue;
        const UIInterfaceOrientation side = window.windowScene.interfaceOrientation;
        if(!UIInterfaceOrientationIsLandscape(side) ||
                !UIInterfaceOrientationIsPortrait(WindowOrientation(window)) ||
                !QueryRotation(window, controller, side)) continue;
        RotationRequest request{window, controller, side, YES, activeRequest};
        activeRequest = &request;
        @try {
            [window _setRotatableClient:controller toOrientation:side
                updateStatusBar:YES duration:0 force:NO isRotating:YES];
        } @finally {
            activeRequest = request.previous;
        }
        ((void (*)(id, SEL))objc_msgSend)(window, sel_registerName("_updateTransformLayer"));
        fprintf(stderr, "LC32: presented %s turned to side %ld with the scene\n",
            object_getClassName(controller), (long)side);
        return;
    }
}

void InitializeDeviceOrientation() {
    // A scene can launch landscape while the sensor is flat (or portrait in
    // a landscape-only app). Old notification-driven renderers then never
    // receive an initial supported orientation. Bootstrap from the actual
    // scene after their deferred launch work and controller layout finish.
    UIWindow *window = UIApplication.sharedApplication.keyWindow;
    UIViewController *controller = ControllerForWindow(window, true);
    if(!controller || NativePresented(controller) || !LC32NativeLegacyRotationCanCallGuest()) return;
    UIInterfaceOrientation initial = window.windowScene.interfaceOrientation;
    UIInterfaceOrientationMask supported = DeclaredOrientations();
    UIDevice *device = UIDevice.currentDevice;
    UIDeviceOrientation physical = device.orientation;
    if(!(OrientationBit(initial) & supported) ||
            (OrientationBit((UIInterfaceOrientation)physical) & supported) ||
            !device.generatesDeviceOrientationNotifications ||
            ![device respondsToSelector:@selector(setOrientation:animated:)]) return;
    @try {
        // Native setter only updates the cached reading and posts the normal
        // notification. Device/interface enum values match, not their names.
        [device setOrientation:(UIDeviceOrientation)initial animated:NO];
    } @finally {
        // This is an initial presentation event, not a sensor override. Leave
        // face-up/down readings and all subsequent physical events intact.
        [device setOrientation:physical animated:NO];
    }
}

void Swizzle(Class cls, SEL original, SEL replacement) {
    Method method = class_getInstanceMethod(cls, original);
    if(!method) {
        NSLog(@"LC32: %s not found", sel_getName(original));
        return;
    }
    method_exchangeImplementations(method, class_getInstanceMethod(cls, replacement));
}

BOOL LegacyApplicationStatusBarPolicy(id, SEL) { return NO; }

// A rotation client that overrides the deprecated two-stage callbacks
// (willAnimateFirstHalfOfRotationToInterfaceOrientation:duration: without the
// one-part willAnimateRotation...) makes UIKit take its two-stage path. Its
// completion blocks still send -_finishedFirstHalfRotation:context: and then
// -_finishedFullRotation:context: (finished BOOL, rotation context array),
// which iOS 18 and 26 UIKit no longer implement: the guest dies with an
// unrecognized selector (Zuma's Revenge HD and PvZ iPad on an iPad host).
// Forward to the surviving forms. -_finishedFirstHalfRotation:finished:context:
// (animation-delegate form) reads only self and the context, then runs the
// second half; -_finishedFullRotation:finished:context: is itself only
// -_finishedFullRotation:context:skipNotification: with NO.
const char *const FirstHalfDoneName = "_finishedFirstHalfRotation:finished:context:";
const char *const FullDoneName = "_finishedFullRotation:context:skipNotification:";
void FinishedFirstHalfRotation(UIWindow *self, SEL, BOOL finished, id context) {
    static const SEL forward = sel_registerName(FirstHalfDoneName);
    // Encoded v@:@B@ (animation id, finished BOOL, context).
    ((void (*)(id, SEL, id, BOOL, id))objc_msgSend)(self, forward, nil, finished, context);
}
void FinishedFullRotation(UIWindow *self, SEL, BOOL finished, id context) {
    static const SEL forward = sel_registerName(FullDoneName);
    ((void (*)(id, SEL, BOOL, id, BOOL))objc_msgSend)(self, forward, finished, context, NO);
}
void RestoreRotationCompletion(Class window, const char *missing, const char *forward,
        IMP imp) {
    SEL selector = sel_registerName(missing);
    if(class_getInstanceMethod(window, selector) ||
            !class_getInstanceMethod(window, sel_registerName(forward))) return;
    class_addMethod(window, selector, imp, "v@:B@");
}
void InstallTwoStageRotationCompletion(Class window) {
    RestoreRotationCompletion(window, "_finishedFirstHalfRotation:context:",
        FirstHalfDoneName, (IMP)FinishedFirstHalfRotation);
    RestoreRotationCompletion(window, "_finishedFullRotation:context:",
        FullDoneName, (IMP)FinishedFullRotation);
}
} // namespace

extern "C" bool LC32NativeLegacyRotationEnabled(void) {
    static const bool enabled = [] {
        const char *disabled = getenv("LC32_DISABLE_UIKIT_COMPATIBILITY");
        return !(disabled && strcmp(disabled, "1") == 0) &&
            !dyld_program_sdk_at_least({2, 0x00080000});
    }();
    return enabled;
}

/* Whether a guest controller class keeps the pre-iOS-6 policy
 * (shouldAutorotateToInterfaceOrientation: only), whose
 * -supportedInterfaceOrientations here is LegacySupportedOrientations: the
 * plist's sides, not the controller's own. */
extern "C" bool LC32NativeLegacyRotationUsesLegacyPolicy(Class cls) {
    return cls && UsesLegacyRotationPolicy(cls);
}

extern "C" void LC32PrepareNativeLegacyRotationClass(Class cls) {
    if(!cls || !LC32NativeLegacyRotationEnabled()) return;
    // Modern rotation policy arrived in iOS 6, before the iOS 8 geometry
    // change. Those guest controllers still need portrait backing coordinates
    // and the deprecated will/did lifecycle, but not legacy policy queries.
    objc_setAssociatedObject((id)cls, RegisteredClassKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    if(!UsesLegacyRotationPolicy(cls)) return;
    class_addMethod(cls, @selector(supportedInterfaceOrientations),
        (IMP)LegacySupportedOrientations, method_getTypeEncoding(class_getInstanceMethod(
            UIViewController.class, @selector(supportedInterfaceOrientations))));
    SEL preferred = @selector(preferredInterfaceOrientationForPresentation);
    if(class_getMethodImplementation(cls, preferred) ==
            class_getMethodImplementation(UIViewController.class, preferred))
        class_addMethod(cls, preferred, (IMP)LegacyPreferredOrientation,
            method_getTypeEncoding(class_getInstanceMethod(UIViewController.class, preferred)));
}

namespace {
bool AllowedGuestRotationOrientation(UIViewController *controller,
        UIInterfaceOrientation orientation) {
    const UIInterfaceOrientationMask bit = OrientationBit(orientation);
    if(!(bit & DeclaredOrientations())) return false;
    if(UIInterfaceOrientationIsPortrait(orientation)) {
        // Legacy landscape-only plists (empty/missing UISupportedInterfaceOrientations
        // with a landscape UIInterfaceOrientation) and portrait-hosted landscape
        // windows snap the host scene to portrait without supporting portrait in the
        // guest; suppress those portrait callbacks while preserving legitimate
        // portrait callbacks on fixed-portrait apps that declare portrait support.
        UIView *view = controller ? NativeView(controller) : nil;
        UIWindow *window = view ? NativeWindow(view) : nil;
        const bool portraitHosted = window
            ? LC32UIKitWindowIsPortraitHosted(window)
            : (LC32UIKitPortraitHostedStatusBarOrientation() != 0);
        const UIInterfaceOrientationMask policyMask =
            LC32UIKitGuestDeclaredOrientations();
        if(portraitHosted ||
                (policyMask &&
                 !(policyMask &
                   (UIInterfaceOrientationMaskPortrait |
                    UIInterfaceOrientationMaskPortraitUpsideDown)))) {
            return false;
        }
    }
    return true;
}

bool AnnounceWillRotate(UIViewController *controller, UIInterfaceOrientation orientation,
        NSTimeInterval duration) {
    if(!controller || !RegisteredClass(object_getClass(controller)) || !startupFinished ||
            !LC32NativeLegacyRotationCanCallGuest()) return false;
    if(!AllowedGuestRotationOrientation(controller, orientation)) return false;
    NSNumber *announced = objc_getAssociatedObject(controller, AnnouncedOrientationKey);
    if(announced && announced.integerValue == orientation) return false;
    objc_setAssociatedObject(controller, AnnouncedOrientationKey, @(orientation),
        OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(controller, SyntheticDidRotateKey, nil,
        OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(controller, PendingFromOrientationKey, nil,
        OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(controller, TurnDeliveryKey,
        @((NSInteger)TurnDelivery::Pending), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [controller willRotateToInterfaceOrientation:orientation duration:duration];
    return true;
}

void FlushPendingDidRotate(UIViewController *content,
        UIInterfaceOrientation to) {
    // If a native willRotate(to) was delivered and its native didRotate arrived
    // while guest callbacks were temporarily blocked, finish that pending turn
    // now that callbacks are callable again.
    NSNumber *state = objc_getAssociatedObject(content, TurnDeliveryKey);
    NSNumber *announced = objc_getAssociatedObject(content, AnnouncedOrientationKey);
    NSNumber *pendingFrom = objc_getAssociatedObject(content, PendingFromOrientationKey);
    if(state && state.integerValue == (NSInteger)TurnDelivery::Pending &&
            announced && announced.integerValue == to && pendingFrom &&
            RegisteredClass(object_getClass(content)) && startupFinished &&
            LC32NativeLegacyRotationCanCallGuest()) {
        const UIInterfaceOrientation deferredFrom =
            (UIInterfaceOrientation)pendingFrom.integerValue;
        objc_setAssociatedObject(content, TurnDeliveryKey,
            @((NSInteger)TurnDelivery::None), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(content, PendingFromOrientationKey, nil,
            OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(content, CompletedOrientationKey, @(to),
            OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(content, SyntheticDidRotateKey, @(to),
            OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [content didRotateFromInterfaceOrientation:deferredFrom];
    }
}

void AnnounceSyntheticTurn(UIViewController *content,
        UIInterfaceOrientation to, UIInterfaceOrientation from,
        NSTimeInterval duration) {
    if(AnnounceWillRotate(content, to, duration)) {
        objc_setAssociatedObject(content, TurnDeliveryKey,
            @((NSInteger)TurnDelivery::None), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(content, PendingFromOrientationKey, nil,
            OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(content, CompletedOrientationKey, @(to),
            OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(content, SyntheticDidRotateKey, @(to),
            OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [content didRotateFromInterfaceOrientation:from];
        return;
    }
    FlushPendingDidRotate(content, to);
}

// UIKit's own didRotate for a turn AnnounceSyntheticTurn already completed
// (its willRotate was deduplicated above).
bool DidRotateAlreadyDelivered(UIViewController *controller) {
    NSNumber *synthetic = objc_getAssociatedObject(controller, SyntheticDidRotateKey);
    NSNumber *announced = objc_getAssociatedObject(controller, AnnouncedOrientationKey);
    if(!synthetic || ![synthetic isEqual:announced]) return false;
    objc_setAssociatedObject(controller, SyntheticDidRotateKey, nil,
        OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return true;
}
} // namespace

extern "C" void LC32NativeLegacyRotationWillRotate(UIViewController *root,
        UIInterfaceOrientation orientation, NSTimeInterval duration) {
    UIViewController *controller = LC32NativeLegacyRotationContentController(root);
    if(!controller) return;
    if(AnnounceWillRotate(controller, orientation, duration)) return;
    NSNumber *announced = objc_getAssociatedObject(controller, AnnouncedOrientationKey);
    NSNumber *state = objc_getAssociatedObject(controller, TurnDeliveryKey);
    const bool duplicatePending =
        state && state.integerValue == (NSInteger)TurnDelivery::Pending &&
        announced && announced.integerValue == orientation;
    if(!duplicatePending) {
        objc_setAssociatedObject(controller, PendingFromOrientationKey, nil,
            OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(controller, TurnDeliveryKey,
            @((NSInteger)TurnDelivery::Suppressed), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
}

extern "C" void LC32NativeLegacyRotationDidRotate(UIViewController *root,
        UIInterfaceOrientation fromOrientation) {
    UIViewController *controller = LC32NativeLegacyRotationContentController(root);
    if(!controller) return;
    NSNumber *state = objc_getAssociatedObject(controller, TurnDeliveryKey);
    const TurnDelivery delivery = state
        ? (TurnDelivery)state.integerValue : TurnDelivery::None;
    if(delivery == TurnDelivery::Suppressed) {
        objc_setAssociatedObject(controller, TurnDeliveryKey,
            @((NSInteger)TurnDelivery::None), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(controller, PendingFromOrientationKey, nil,
            OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        if(!objc_getAssociatedObject(controller, CompletedOrientationKey) &&
                AllowedGuestRotationOrientation(controller, fromOrientation)) {
            objc_setAssociatedObject(controller, CompletedOrientationKey,
                @(fromOrientation), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        return;
    }
    if(!RegisteredClass(object_getClass(controller)) ||
            DidRotateAlreadyDelivered(controller)) {
        objc_setAssociatedObject(controller, TurnDeliveryKey,
            @((NSInteger)TurnDelivery::None), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(controller, PendingFromOrientationKey, nil,
            OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        return;
    }
    UIInterfaceOrientation effectiveFrom = fromOrientation;
    if(!AllowedGuestRotationOrientation(controller, effectiveFrom)) {
        NSNumber *completed = objc_getAssociatedObject(
            controller, CompletedOrientationKey);
        if(completed &&
                AllowedGuestRotationOrientation(controller,
                    (UIInterfaceOrientation)completed.integerValue)) {
            effectiveFrom = (UIInterfaceOrientation)completed.integerValue;
        } else {
            const UIInterfaceOrientation hosted =
                (UIInterfaceOrientation)LC32UIKitPortraitHostedStatusBarOrientation();
            if(AllowedGuestRotationOrientation(controller, hosted)) {
                effectiveFrom = hosted;
            }
        }
    }
    if(!startupFinished || !LC32NativeLegacyRotationCanCallGuest()) {
        if(delivery == TurnDelivery::Pending) {
            objc_setAssociatedObject(controller, PendingFromOrientationKey,
                @(effectiveFrom), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        return;
    }
    objc_setAssociatedObject(controller, TurnDeliveryKey,
        @((NSInteger)TurnDelivery::None), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(controller, PendingFromOrientationKey, nil,
        OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    NSNumber *announced = objc_getAssociatedObject(
        controller, AnnouncedOrientationKey);
    if(announced) {
        objc_setAssociatedObject(controller, CompletedOrientationKey,
            announced, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    [controller didRotateFromInterfaceOrientation:effectiveFrom];
}

extern "C" void LC32NativeLegacyRotationAnnounceLandscapeSide(
        UIViewController *root, UIInterfaceOrientation to,
        UIInterfaceOrientation from) {
    UIViewController *content = LC32NativeLegacyRotationContentController(root);
    if(!content) return;
    if(from == UIInterfaceOrientationUnknown) {
        FlushPendingDidRotate(content, to);
        return;
    }
    AnnounceSyntheticTurn(content, to, from, 0);
}

extern "C" bool LC32NativeLegacyRotationStartupSceneReady(void) {
    if(!LC32NativeLegacyRotationEnabled() || startupFinished) return true;
    UIWindow *window = UIApplication.sharedApplication.keyWindow;
    if(!ControllerForWindow(window, true) || !window.windowScene) return true;
    // A scene can connect in an unsupported provisional orientation and
    // deliver its initial landscape update after the first idle boundary.
    // Do not initialize the renderer from plist order or consume its one-time
    // device notification until the host has supplied a supported orientation.
    if(SupportedScene(window.windowScene)) return true;
    // Never hold guest startup indefinitely: a refused geometry request or a
    // compatibility policy that keeps another orientation would otherwise
    // leave the renderer without its startup turn. The scene settles well
    // within this in normal launches.
    constexpr CFTimeInterval maximumWait = 2.0;
    static CFTimeInterval firstWait;
    const CFTimeInterval now = CACurrentMediaTime();
    if(!firstWait) {
        firstWait = now;
        // Wake the main run loop once the wait expires, so the idle startup
        // observer runs again even if nothing else is scheduled.
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                (int64_t)((maximumWait + 0.1) * NSEC_PER_SEC)),
            dispatch_get_main_queue(), ^{ CFRunLoopWakeUp(CFRunLoopGetMain()); });
    }
    if(now - firstWait < maximumWait) return false;
    static bool logged;
    if(!logged) {
        logged = true;
        fprintf(stderr, "LC32: legacy startup continues in scene orientation %ld "
            "(declared mask 0x%lx) after %.1fs\n",
            (long)window.windowScene.interfaceOrientation,
            (unsigned long)DeclaredOrientations(), now - firstWait);
    }
    return true;
}

// A guest can do synchronous loading in its first display-link callback. If
// the link was created against provisional geometry, let UIKit publish the
// supported scene before such a callback can monopolize the main thread.
@interface LC32StartupDisplayLinkTarget : NSObject {
@public
    id _target;
    SEL _action;
    CFTimeInterval _deadline;
}
@end
@implementation LC32StartupDisplayLinkTarget
- (void)tick:(CADisplayLink *)link {
    if(pthread_main_np() && _deadline) {
        bool waiting = link.timestamp < _deadline;
        if(waiting && !LC32NativeLegacyRotationStartupSceneReady()) return;
        _deadline = 0;
        // The orientation can change in this very update cycle; give its
        // transaction one refresh. A late or previously paused link runs now.
        if(waiting) return;
    }
    ((void (*)(id, SEL, CADisplayLink *))objc_msgSend)(_target, _action, link);
}
@end

extern "C" id LC32LegacyStartupDisplayLinkTarget(id target, SEL *action) {
    if(!target || !*action || !NSThread.isMainThread || LC32NativeLegacyRotationStartupSceneReady())
        return target;
    LC32StartupDisplayLinkTarget *relay = [LC32StartupDisplayLinkTarget new];
    relay->_target = target;
    relay->_action = *action;
    relay->_deadline = CACurrentMediaTime() + UIApplication.sharedApplication.statusBarOrientationAnimationDuration;
    *action = @selector(tick:);
    return relay;
}

extern "C" void LC32FinishNativeLegacyRotationStartup(void) {
    if(!LC32NativeLegacyRotationEnabled() || !LC32NativeLegacyRotationStartupSceneReady()) return;
    const bool initializing = !startupFinished;
    startupFinished = true;
    UpdateWindows(PreferredOrientation(), true);
    if(initializing) {
        InitializeDeviceOrientation();
        // Startup finishes at the last BeforeWaiting observer, after Core
        // Animation's normal commit. Publish the matching client/backing
        // geometry now: the next guest callback can block on loading while
        // the scene host is already displaying its new orientation.
        [CATransaction flush];
    }
}

// The classic iPad screen on an iPad held upright. The legacy startup gives
// a landscape-only game's window its launch side inside the portrait scene
// (UpdateWindow), but not while the game is presenting (Time Tangle's Unity
// logo movies), and not on the side the plist names when it lists no
// supported sides (Prince of Persia Classic HD and Alien Space Retro have
// only UIInterfaceOrientation; PreferredOrientation() then picked the
// portrait status bar, which a root controller refused and a rootless
// window's rotation client never got). No scene turn follows on an upright
// iPad, so the window stayed portrait and the game laid out its landscape
// screen on an upright 768x1024 view, cut off at the sides. UIKit.mm calls
// this whenever it fits such a window with its root view upright, or a
// rootless one; once nothing is presented, the window is turned to the side
// the game is shown on (LC32UIKitClassicIPadUprightSide), once per controller.
// LC32_CLASSIC_IPAD_KEEP_SIDE=0 turns this off too.
extern "C" long LC32UIKitClassicIPadUprightSide(UIWindow *guestKeyWindow,
                                                long guestSide);
extern "C" long LC32UIKitGuestRootlessStatusBarSide(void);
extern "C" void LC32NativeLegacyRotationFinishClassicIPadLaunchTurn(
        UIWindow *window) {
    static const bool disabled = [] {
        const char *value = getenv("LC32_CLASSIC_IPAD_KEEP_SIDE");
        return value && value[0] == '0';
    }();
    if(disabled || !window || !startupFinished || !pthread_main_np() ||
            !LC32NativeLegacyRotationEnabled() ||
            !LC32UIKitGuestGetsClassicIPadScreen())
        return;
    UIViewController *controller = ControllerForWindow(window, true);
    if(!controller || NativePresented(controller)) return;
    LC32LegacyRotationState *state = WindowState(window);
    if(state.classicLaunchTurnController == controller ||
            state.classicLaunchTurnPending) return;
    const UIInterfaceOrientationMask declared =
        LC32UIKitGuestDeclaredOrientations();
    if(!(declared & UIInterfaceOrientationMaskLandscape) ||
            (declared & (UIInterfaceOrientationMaskPortrait |
                         UIInterfaceOrientationMaskPortraitUpsideDown)) ||
            !UIInterfaceOrientationIsPortrait(
                window.windowScene.interfaceOrientation) ||
            UIInterfaceOrientationIsLandscape(WindowOrientation(window)))
        return;
    state.classicLaunchTurnPending = YES;
    __weak UIWindow *weakWindow = window;
    __weak UIViewController *weakController = controller;
    dispatch_async(dispatch_get_main_queue(), ^{
        UIWindow *target = weakWindow;
        if(!target) return;
        LC32LegacyRotationState *targetState = WindowState(target);
        targetState.classicLaunchTurnPending = NO;
        UIViewController *owner = weakController;
        if(!owner || ControllerForWindow(target, true) != owner ||
                NativePresented(owner) ||
                UIInterfaceOrientationIsLandscape(WindowOrientation(target)))
            return;
        const UIInterfaceOrientation side = (UIInterfaceOrientation)
            LC32UIKitClassicIPadUprightSide(target,
                LC32UIKitGuestRootlessStatusBarSide());
        if(!UIInterfaceOrientationIsLandscape(side)) return;
        targetState.classicLaunchTurnController = owner;
        fprintf(stderr, "LC32: classic iPad window turned to the game's "
            "side %ld held upright\n", (long)side);
        UpdateWindow(target, side, false);
    });
}

@interface UIViewController (LC32NativeLegacyRotation)
- (void)lc32_rotationViewDidMoveToWindow:(UIWindow *)window shouldAppearOrDisappear:(BOOL)appear;
- (void)lc32_rotationWindow:(UIWindow *)window willRotateToInterfaceOrientation:(UIInterfaceOrientation)orientation
    duration:(NSTimeInterval)duration newSize:(CGSize)size;
- (void)lc32_rotationWindow:(UIWindow *)window didRotateFromInterfaceOrientation:(UIInterfaceOrientation)orientation
    oldSize:(CGSize)size;
@end

@implementation UIViewController (LC32NativeLegacyRotation)
- (void)lc32_rotationViewDidMoveToWindow:(UIWindow *)window shouldAppearOrDisappear:(BOOL)appear {
    // A guest controller's -dealloc may remove its own view after
    // [super dealloc] (Modern Combat 4's MoviePlayer). iOS 7 UIKit sent no
    // callback there; modern UIKit forms a weak reference to the controller,
    // which _objc_fatal()s for an object that is deallocating.
    static SEL allowsWeak = sel_registerName("allowsWeakReference");
    if(!((BOOL (*)(id, SEL))objc_msgSend)(self, allowsWeak)) {
        static bool logged;
        if(!logged) {
            logged = true;
            fprintf(stderr, "LC32: skipped viewDidMoveToWindow for deallocating %s\n",
                object_getClassName(self));
        }
        return;
    }
    [self lc32_rotationViewDidMoveToWindow:window shouldAppearOrDisappear:appear];
    if(!window || !pthread_main_np() || !RegisteredClass(object_getClass(self))) return;
    [Controllers() addObject:self];
    if(!startupFinished) {
        // The window can configure its backing before this controller is
        // registered. Refresh that native geometry now, before the first
        // visible frame; only guest rotation callbacks need deferred startup.
        ((void (*)(id, SEL))objc_msgSend)(window, sel_registerName("_updateTransformLayer"));
        return;
    }
    // Revalidate deferred attachment work; a replaced or detached controller
    // must not initialize the next owner of its old window.
    __weak UIViewController *pendingController = self;
    __weak UIWindow *pendingWindow = window;
    dispatch_async(dispatch_get_main_queue(), ^{
        UIViewController *controller = pendingController;
        UIWindow *target = pendingWindow;
        if(controller && target &&
                BackingContentController(ControllerForWindow(target, true)) == controller)
            UpdateWindow(target, PreferredOrientation(), true);
    });
}

- (void)lc32_rotationWindow:(UIWindow *)window willRotateToInterfaceOrientation:(UIInterfaceOrientation)orientation
        duration:(NSTimeInterval)duration newSize:(CGSize)size {
    [self lc32_rotationWindow:window willRotateToInterfaceOrientation:orientation duration:duration newSize:size];
    LC32NativeLegacyRotationWillRotate(self, orientation, duration);
}

- (void)lc32_rotationWindow:(UIWindow *)window didRotateFromInterfaceOrientation:(UIInterfaceOrientation)orientation
        oldSize:(CGSize)size {
    [self lc32_rotationWindow:window didRotateFromInterfaceOrientation:orientation oldSize:size];
    LC32NativeLegacyRotationDidRotate(self, orientation);
}
@end

@interface UIScreen (LC32NativeLegacyRotation)
- (CGRect)lc32_applicationFrameForInterfaceOrientation:(UIInterfaceOrientation)orientation
    usingStatusbarHeight:(CGFloat)height ignoreStatusBar:(BOOL)ignore;
@end

@implementation UIScreen (LC32NativeLegacyRotation)
- (CGRect)lc32_applicationFrameForInterfaceOrientation:(UIInterfaceOrientation)orientation
        usingStatusbarHeight:(CGFloat)height ignoreStatusBar:(BOOL)ignore {
    // Legacy controller bounds/center still use the default status-bar height
    // when the bar is hidden. Keep that nonexistent inset out of both queries;
    // shrinking just the renderer desynchronizes its projection and touches.
    CGRect frame = [self lc32_applicationFrameForInterfaceOrientation:orientation
        usingStatusbarHeight:height ignoreStatusBar:ignore || UIApplication.sharedApplication.statusBarHidden];
    LC32ClassicScreenGeometry saved;
    CGSize portraitCanvas;
    if(LC32GetClassicScreenGeometry(self, &saved)) {
        // Legacy controller rotation derives its renderer size and center
        // from this screen query, not UIWindow.bounds. Retain UIKit's insets
        // but use the captured logical extent after the host leaves Classic.
        CGRect native = self.bounds;
        frame.size.width += saved.bounds.size.width - native.size.width;
        frame.size.height += saved.bounds.size.height - native.size.height;
    } else if(self == UIScreen.mainScreen &&
            LC32UIKitFixedPortraitPhoneCanvasSize(&portraitCanvas)) {
        // A fixed portrait phone canvas scales the guest window itself to the
        // scene (320x480 or 320x568). Size legacy rotation clients to that
        // logical canvas instead of the physical screen so a root EAGLView
        // never briefly allocates a full-screen renderbuffer during layout.
        const CGRect native = self.bounds;
        const CGFloat nativeShort = MIN(native.size.width, native.size.height);
        const CGFloat nativeLong = MAX(native.size.width, native.size.height);
        const bool landscapeFrame = frame.size.width > frame.size.height;
        const CGFloat targetWidth = landscapeFrame ? portraitCanvas.height : portraitCanvas.width;
        const CGFloat targetHeight = landscapeFrame ? portraitCanvas.width : portraitCanvas.height;
        const CGFloat nativeWidth = landscapeFrame ? nativeLong : nativeShort;
        const CGFloat nativeHeight = landscapeFrame ? nativeShort : nativeLong;
        const CGFloat adjustedWidth = frame.size.width + (targetWidth - nativeWidth);
        const CGFloat adjustedHeight = frame.size.height + (targetHeight - nativeHeight);
        if(adjustedWidth > 0 && adjustedHeight > 0) {
            frame.size.width = adjustedWidth;
            frame.size.height = adjustedHeight;
        }
    }
    return frame;
}
@end

@interface UIWindow (LC32NativeLegacyRotation)
- (void)lc32_rotationSetRootViewController:(UIViewController *)controller;
- (void)lc32_updateToInterfaceOrientation:(UIInterfaceOrientation)orientation
    duration:(NSTimeInterval)duration force:(BOOL)force;
- (void)lc32_setRotatableClient:(UIViewController *)client
    toOrientation:(UIInterfaceOrientation)orientation updateStatusBar:(BOOL)updateStatusBar
    duration:(NSTimeInterval)duration force:(BOOL)force isRotating:(BOOL)rotating;
- (void)lc32_configureRootLayer:(CALayer *)root sceneTransformLayer:(CALayer *)scene
    transformLayer:(CALayer *)transform;
- (BOOL)lc32_windowOwnsInterfaceOrientation;
- (BOOL)lc32_windowOwnsInterfaceOrientationTransform;
- (BOOL)lc32_shouldAutorotateToInterfaceOrientation:(UIInterfaceOrientation)orientation
    checkForDismissal:(BOOL)check isRotationDisabled:(BOOL *)disabled;
+ (void)lc32_nativeLegacyDeviceOrientationChanged:(NSNotification *)notification;
@end

namespace {
// DJMAX Ray's RootWindow overrides -addSubview: with an empty method (it
// adds its own views through super). -setRootViewController: installs the
// root's view through that override, so the view never arrives, and UIKit
// only makes a root its rotation client (_delegateViewController) when the
// view did arrive. The game then adds the view itself, but nothing adopts the
// controller afterwards any more: the window never turns it, and the game
// stays a portrait 320x568 view in a landscape scene. Install the view with
// UIKit's own -addSubview: and finish the adoption, as the guest expected.
// Only for a newly assigned root: a root that presents a full-screen
// controller has had its view taken off the window by UIKit on purpose.
void AdoptRootSwallowedByGuestWindow(UIWindow *window, UIViewController *root) {
    static bool adopting; // main thread only; addSubview: runs view callbacks
    if(adopting || !root || !pthread_main_np() || NativeRoot(window) != root ||
            NativePresented(root)) return;
    Class cls = object_getClass(window);
    static const IMP native = class_getMethodImplementation(UIWindow.class,
        @selector(addSubview:));
    const IMP own = class_getMethodImplementation(cls, @selector(addSubview:));
    if(own == native || ![(id)cls isGuestClass]) return;
    UIView *view = NativeView(root);
    if(!view) return;
    if(!NativeSuperview(view)) {
        adopting = true;
        ((void (*)(id, SEL, UIView *))native)(window, @selector(addSubview:), view);
        adopting = false;
        if(NativeRoot(window) != root) return;
        static bool logged;
        if(!logged) {
            logged = true;
            fprintf(stderr, "LC32: installed %s's root view past the guest "
                "-addSubview: of %s\n", object_getClassName(root),
                object_getClassName(window));
        }
    }
    if(NativeSuperview(view) != window) return;
    static const SEL getDelegate = sel_registerName("_delegateViewController");
    static const SEL setDelegate = sel_registerName("_setDelegateViewController:");
    if(![window respondsToSelector:getDelegate] ||
            ![window respondsToSelector:setDelegate] ||
            ((id (*)(id, SEL))objc_msgSend)(window, getDelegate)) return;
    ((void (*)(id, SEL, id))objc_msgSend)(window, setDelegate, root);
}
} // namespace

@implementation UIWindow (LC32NativeLegacyRotation)
- (void)lc32_rotationSetRootViewController:(UIViewController *)controller {
    UIViewController *previousRoot = NativeRoot(self);
    [self lc32_rotationSetRootViewController:controller];
    if(previousRoot != controller) {
        AdoptRootSwallowedByGuestWindow(self, controller);
        LC32UIKitWindowRootControllerChanged(self);
    }
    if(startupFinished || !pthread_main_np()) return;
    UIViewController *content = BackingContentController(controller);
    if(!content || !UsesModernRotationPolicy(object_getClass(content))) return;
    UIView *view = NativeView(controller);
    if(!view || NativeWindow(view) != self) return;
    // Modern-policy controllers already have the window's orientation, but
    // scene-era UIKit defers applying it to a newly installed legacy root's
    // view. Complete that same-orientation layout before the caller sizes a
    // fixed renderer from its bounds. Do not request a new orientation or
    // advance the deferred lifecycle of renderer-owned legacy controllers.
    SEL orientation = sel_registerName("interfaceOrientation");
    SEL update = sel_registerName("_updateToInterfaceOrientation:duration:force:");
    if([self respondsToSelector:update]) {
        UIInterfaceOrientation current =
            ((UIInterfaceOrientation (*)(id, SEL))objc_msgSend)(self, orientation);
        ((void (*)(id, SEL, UIInterfaceOrientation, NSTimeInterval, BOOL))objc_msgSend)(
            self, update, current, 0, YES);
    }
}
- (void)lc32_updateToInterfaceOrientation:(UIInterfaceOrientation)orientation
        duration:(NSTimeInterval)duration force:(BOOL)force {
    const bool keptPortrait = KeepsModernIPadRootPortrait(
        self, NativeRoot(self), orientation);
    if(keptPortrait) {
        static int remaining = 10;
        if(remaining > 0) {
            remaining--;
            fprintf(stderr, "LC32: modern iPad root %s keeps portrait "
                "(asked for %ld, scene %ld)\n",
                object_getClassName(NativeRoot(self)),
                (long)orientation, (long)self.windowScene.interfaceOrientation);
        }
        orientation = UIInterfaceOrientationPortrait;
        duration = 0;
        force = YES;
    }
    const bool keptSide = !keptPortrait &&
        KeepsClassicIPadLandscapeSide(self, orientation);
    if(keptSide) {
        static int remaining = 10;
        if(remaining > 0) {
            remaining--;
            fprintf(stderr, "LC32: classic iPad window keeps landscape side %ld "
                "(asked for %ld, scene %ld)\n", (long)WindowOrientation(self),
                (long)orientation, (long)self.windowScene.interfaceOrientation);
        }
        // Still the scene's update, which also sizes the window to the
        // scene (the app switcher shrinks it and gives the size back): lay
        // the window out again for the side it keeps. A forced update for
        // the current side sends the game no rotation callbacks.
        orientation = WindowOrientation(self);
        force = YES;
    }
    // Scene-owned windows do not run the old backing update as part of their
    // view rotation. Sync its extent before resizing the client and its root
    // transform afterwards, including a same-orientation scene-size change.
    // During startup, rootless windows also need the incoming scene geometry
    // before a deferred loader can block the main thread. This refresh does
    // not advance their guest rotation lifecycle. Afterwards, old-policy
    // rootless controllers retain their renderer-owned turn ordering.
    UIViewController *backingController = ControllerForWindow(self, true);
    BOOL legacy = backingController && (!startupFinished || NativeRoot(self) ||
        !UsesLegacyRotationPolicy(object_getClass(backingController)));
    SEL refresh = sel_registerName("_updateTransformLayer");
    if(legacy) ((void (*)(id, SEL))objc_msgSend)(self, refresh);
    const bool rotating = legacy && startupFinished && pthread_main_np() &&
        UIInterfaceOrientationIsLandscape(orientation) && WindowIsRotating(self);
    const UIInterfaceOrientation before = legacy ? WindowOrientation(self)
        : UIInterfaceOrientationUnknown;
    [self lc32_updateToInterfaceOrientation:orientation duration:duration force:force];
    if(legacy) ((void (*)(id, SEL))objc_msgSend)(self, refresh);
    // The forced update for the kept side does not size a rootless window to
    // the scene again after the app switcher shrank it (UIKit.mm).
    if(keptSide) LC32UIKitRestoreClassicIPadWindowSize(self);
    // Game threads read the guest status bar side from the last main-thread
    // answer (UIKit.mm): bring it up to date for the side the window keeps,
    // and to none once the scene is landscape.
    if(pthread_main_np() && LC32UIKitGuestGetsClassicIPadScreen() &&
            (keptSide || UIInterfaceOrientationIsLandscape(
                self.windowScene.interfaceOrientation)))
        LC32UIKitClassicIPadUprightSide(self,
            LC32UIKitGuestRootlessStatusBarSide());
    // Without a rotation client UIKit turned nothing, not even the window.
    LC32UIKitSyncLegacyPortraitWindow(self, backingController != nil);
    if(rotating && WindowOrientation(self) != orientation)
        ResyncLandscapeSideAfterRotation(self);
    if(legacy && startupFinished && pthread_main_np()) {
        const UIInterfaceOrientation after = WindowOrientation(self);
        if(UIInterfaceOrientationIsLandscape(after) && after != before &&
                !UIInterfaceOrientationIsLandscape(self.windowScene.interfaceOrientation))
            AnnounceHostedLandscapeTurn(self, after, duration);
    }
    // The scene host can present its new orientation while guest loading is
    // busy. Publish the matching backing in this native update, not at the
    // deferred guest-startup boundary or the next automatic CA commit.
    if(legacy && !startupFinished) [CATransaction flush];
}
// A full-screen view presented on a fixed phone canvas keeps its quarter turn
// and size through UIKit's client rotation (UIKit.mm,
// LC32UIKitKeepPresentedPhoneCanvasTurn).
- (void)lc32_setRotatableClient:(UIViewController *)client
        toOrientation:(UIInterfaceOrientation)orientation updateStatusBar:(BOOL)updateStatusBar
        duration:(NSTimeInterval)duration force:(BOOL)force isRotating:(BOOL)rotating {
    if(client && KeepsModernIPadRootPortrait(self, client, orientation)) {
        orientation = UIInterfaceOrientationPortrait;
        duration = 0;
        force = YES;
    } else if(client && client == ControllerForWindow(self, true) &&
            KeepsClassicIPadLandscapeSide(self, orientation)) {
        static int remaining = 10;
        if(remaining > 0) {
            remaining--;
            fprintf(stderr, "LC32: classic iPad root keeps landscape side %ld "
                "(asked for %ld)\n", (long)WindowOrientation(self),
                (long)orientation);
        }
        orientation = WindowOrientation(self);
    }
    LC32UIKitKeepPresentedPhoneCanvasTurn(self, client, ^{
        [self lc32_setRotatableClient:client toOrientation:orientation
            updateStatusBar:updateStatusBar duration:duration force:force isRotating:rotating];
    });
    /* UIKit just sized and turned the client's view for the native window;
     * a classic iPad screen holds it at 768x1024 (UIKit.mm). */
    LC32UIKitFitClassicIPadWindow(self);
}
- (void)lc32_configureRootLayer:(CALayer *)root sceneTransformLayer:(CALayer *)scene
        transformLayer:(CALayer *)transform {
    // A presented overlay suspends the renderer's rotation queries, not the
    // backing coordinate system of the window beneath it.
    // A fixed portrait phone canvas must keep its 320x480 window afterwards.
    LC32RefitPortraitPhoneCanvasWindowLater(self);
    UIViewController *backingController = ControllerForWindow(self, true);
    if(backingController && !NativeRoot(self)) {
        WindowState(self).directBackingController = backingController;
    }
    if(!backingController) {
        backingController = RootlessPresentingBackingController(self);
    }
    if(!backingController) {
        // A rootless classic-iPad window owns its orientation (UIKit.mm).
        UIWindow *previous = configuringLegacyWindow;
        if(LC32UIKitClassicIPadWindowOwnsOrientation(self))
            configuringLegacyWindow = self;
        const bool portraitCanvas = LC32UIKitFixedPortraitPhoneCanvasSize(nullptr);
        if(portraitCanvas) {
            [CATransaction begin];
            [CATransaction setDisableActions:YES];
        }
        @try {
            @try {
                [self lc32_configureRootLayer:root sceneTransformLayer:scene
                    transformLayer:transform];
            } @finally {
                configuringLegacyWindow = previous;
            }
            LC32RefitPortraitPhoneCanvasWindowNow(self);
        } @finally {
            if(portraitCanvas) [CATransaction commit];
        }
        LC32UIKitWindowLayersRebuilt(self);
        return;
    }
    // The pre-iOS-8 compositor rotates the client in portrait window space.
    // Scene-owned windows now skip its inverse root-layer rotation and retain
    // landscape backing bounds, leaving that client sideways and clipped.
    // Select UIKit's original backing-layer setup only inside this operation;
    // the scene must still own orientation requests and events everywhere else.
    const BackingGeometry oldRoot(root), oldScene(scene);
    BackingGeometry newRoot(root), newScene(scene);
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    @try {
        UIWindow *previous = configuringLegacyWindow;
        configuringLegacyWindow = self;
        @try {
            [self lc32_configureRootLayer:root sceneTransformLayer:scene transformLayer:transform];
        } @finally {
            configuringLegacyWindow = previous;
        }
        // A scene host may discard its CAContext root layer's transform.
        // Express the same mapping below that boundary instead: publish an
        // upright root extent and carry its transform on the existing child.
        // This preserves the legacy window/view coordinate system, including
        // hit testing, without depending on the host's root-transform policy.
        CGAffineTransform rotation = root.affineTransform;
        if(!CGAffineTransformIsIdentity(rotation)) {
            CGRect frame = root.frame;
            CGPoint position = [root convertPoint:scene.position toLayer:root.superlayer];
            scene.affineTransform = CGAffineTransformConcat(scene.affineTransform, rotation);
            root.affineTransform = CGAffineTransformIdentity;
            root.bounds = (CGRect){CGPointZero, frame.size};
            root.frame = frame;
            scene.position = CGPointMake(position.x - frame.origin.x,
                position.y - frame.origin.y);
        }
        newRoot = BackingGeometry(root);
        newScene = BackingGeometry(scene);
        oldRoot.apply(root);
        oldScene.apply(scene);
        // Re-fit a fixed portrait phone canvas inside this disabled-actions
        // transaction before it commits, so UIKit's intermediate scene-sized
        // window bounds (e.g. 320x694) are never published separately from
        // the 320x480/320x568 restore.
        LC32RefitPortraitPhoneCanvasWindowNow(self);
    } @finally {
        [CATransaction commit];
    }
    // UIKit's intermediate root rotation is only a coordinate-system
    // change. Animate from the previously published geometry to the final
    // rebased geometry, never from that temporary portrait-layer setup.
    // Keep the caller's animation timing and disabled-actions policy.
    newRoot.apply(root);
    newScene.apply(scene);
    PresentInitialBacking(self, scene);
}
- (BOOL)lc32_windowOwnsInterfaceOrientation {
    return configuringLegacyWindow == self || [self lc32_windowOwnsInterfaceOrientation];
}
- (BOOL)lc32_windowOwnsInterfaceOrientationTransform {
    return configuringLegacyWindow == self || [self lc32_windowOwnsInterfaceOrientationTransform];
}
+ (void)load {
    // Restores a method UIKit itself still calls; also for SDK 8+ guests.
    InstallTwoStageRotationCompletion(self);
    if(!LC32NativeLegacyRotationEnabled()) return;
    Swizzle(self, @selector(setRootViewController:),
        @selector(lc32_rotationSetRootViewController:));
    // Controller-managed status bars were introduced in iOS 7. Modern UIKit
    // defaults to them even for older guests, losing UIStatusBarHidden and
    // UIApplication's setters. Preserve an explicit opt-in/out in the bundle.
    if(!dyld_program_sdk_at_least({2, 0x00070000}) &&
            ![NSBundle.mainBundle objectForInfoDictionaryKey:
                @"UIViewControllerBasedStatusBarAppearance"]) {
        Method method = class_getInstanceMethod(objc_getClass("UIApplication"),
            sel_registerName("_viewControllerBasedStatusBarAppearance"));
        if(method) method_setImplementation(method, (IMP)LegacyApplicationStatusBarPolicy);
    }
    // Do not initialize UIScreen while the runtime itself is being dlopened.
    Swizzle(objc_getClass("UIScreen"),
        sel_registerName("_applicationFrameForInterfaceOrientation:usingStatusbarHeight:ignoreStatusBar:"),
        @selector(lc32_applicationFrameForInterfaceOrientation:usingStatusbarHeight:ignoreStatusBar:));
    Swizzle(self, sel_registerName("_updateToInterfaceOrientation:duration:force:"),
        @selector(lc32_updateToInterfaceOrientation:duration:force:));
    Swizzle(self, @selector(_setRotatableClient:toOrientation:updateStatusBar:duration:force:isRotating:),
        @selector(lc32_setRotatableClient:toOrientation:updateStatusBar:duration:force:isRotating:));
    Swizzle(self, sel_registerName("_configureRootLayer:sceneTransformLayer:transformLayer:"),
        @selector(lc32_configureRootLayer:sceneTransformLayer:transformLayer:));
    Swizzle(self, sel_registerName("_windowOwnsInterfaceOrientation"),
        @selector(lc32_windowOwnsInterfaceOrientation));
    Swizzle(self, sel_registerName("_windowOwnsInterfaceOrientationTransform"),
        @selector(lc32_windowOwnsInterfaceOrientationTransform));
    Swizzle(UIViewController.class,
        sel_registerName("viewDidMoveToWindow:shouldAppearOrDisappear:"),
        @selector(lc32_rotationViewDidMoveToWindow:shouldAppearOrDisappear:));
    // The scene-era callbacks retained native bookkeeping but dropped the
    // deprecated public callbacks expected by pre-iOS-6 guest controllers.
    Swizzle(UIViewController.class,
        sel_registerName("window:willRotateToInterfaceOrientation:duration:newSize:"),
        @selector(lc32_rotationWindow:willRotateToInterfaceOrientation:duration:newSize:));
    Swizzle(UIViewController.class,
        sel_registerName("window:didRotateFromInterfaceOrientation:oldSize:"),
        @selector(lc32_rotationWindow:didRotateFromInterfaceOrientation:oldSize:));
    nativeRotationQuery = (NativeRotationQuery)class_getMethodImplementation(self,
        sel_registerName("_shouldAutorotateToInterfaceOrientation:checkForDismissal:isRotationDisabled:"));
    Swizzle(self,
        sel_registerName("_shouldAutorotateToInterfaceOrientation:checkForDismissal:isRotationDisabled:"),
        @selector(lc32_shouldAutorotateToInterfaceOrientation:checkForDismissal:isRotationDisabled:));
    [NSNotificationCenter.defaultCenter addObserver:self
        selector:@selector(lc32_nativeLegacyDeviceOrientationChanged:)
        name:UIDeviceOrientationDidChangeNotification object:nil];
}

- (BOOL)lc32_shouldAutorotateToInterfaceOrientation:(UIInterfaceOrientation)orientation
        checkForDismissal:(BOOL)check isRotationDisabled:(BOOL *)disabled {
    BOOL allowed = [self lc32_shouldAutorotateToInterfaceOrientation:orientation
        checkForDismissal:check isRotationDisabled:disabled];
    if(!allowed) return NO;
    if(KeepsModernIPadRootPortrait(self, NativeRoot(self), orientation))
        return NO;
    UIViewController *controller = ControllerForWindow(self);
    if(!controller) return allowed;
    return QueryRotation(self, controller, orientation);
}

+ (void)lc32_nativeLegacyDeviceOrientationChanged:(NSNotification *)notification {
    (void)notification;
    LC32NativeLegacyRotationFollowDevice();
}
@end

extern "C" void LC32NativeLegacyRotationFollowDevice(void) {
    // The enums use the same values (the landscape *names* are opposite).
    UIInterfaceOrientation orientation = (UIInterfaceOrientation)UIDevice.currentDevice.orientation;
    if(!OrientationBit(orientation)) return;
    UpdateWindows(orientation, false);
    FollowDeviceWhileHosted(orientation);
    if(UIInterfaceOrientationIsLandscape(orientation)) {
        // The scene may turn just after the sensor reports.
        TurnClassicIPadPresentedController();
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC / 2),
            dispatch_get_main_queue(), ^{ TurnClassicIPadPresentedController(); });
    }
}
#else
extern "C" bool LC32NativeLegacyRotationEnabled(void) { return false; }
extern "C" bool LC32NativeLegacyRotationUsesLegacyPolicy(Class) { return false; }
extern "C" void LC32PrepareNativeLegacyRotationClass(Class) {}
extern "C" bool LC32NativeLegacyRotationStartupSceneReady(void) { return true; }
extern "C" id LC32LegacyStartupDisplayLinkTarget(id target, SEL *) { return target; }
extern "C" void LC32FinishNativeLegacyRotationStartup(void) {}
extern "C" void LC32NativeLegacyRotationWillRotate(UIViewController *,
    UIInterfaceOrientation, NSTimeInterval) {}
extern "C" void LC32NativeLegacyRotationDidRotate(UIViewController *,
    UIInterfaceOrientation) {}
extern "C" void LC32NativeLegacyRotationAnnounceLandscapeSide(UIViewController *,
    UIInterfaceOrientation, UIInterfaceOrientation) {}
extern "C" void LC32NativeLegacyRotationFollowDevice(void) {}
extern "C" void LC32NativeLegacyRotationFinishClassicIPadLaunchTurn(UIWindow *) {}
#endif // LC32_UIKIT_COMPATIBILITY
