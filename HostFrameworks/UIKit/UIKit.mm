@import Darwin;
@import QuartzCore;
@import UIKit;
#import <objc/runtime.h>
#include "bridge.h"
#include "crash_exception.h"
#include "LiveExec32Shared.h"
#include "../LC32/jit_launch.h"
#include "LC32LegacyCanvas.h"
#include "LC32GameProfile.h"
#include "LC32LegacyRotation.h"
#include "LC32NativeViewGeometry.h"
#include "LC32ClassicPresentation.h"
#include "../CoreGraphics/LC32CoreGraphicsHost.h"

#include <atomic>
#include <dispatch/dispatch.h>
#include <mutex>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

// dynarmic_memory.cpp (LC32GuestMethodReturnsConstant).
bool read_guest_memory_with_permissions(u64 address, void *destination,
    size_t size, int requiredPermissions);

void LC32FlushHostThreadTransactions() {
    [CATransaction flush];
}

typedef NS_ENUM(NSUInteger, LC32LegacyIPadGeometryMode) {
    /* Pre-root-controller applications and some early fixed-surface engines
     * keep a portrait iPad drawable and rely on UIKit's compositor turn. */
    LC32LegacyIPadGeometryModePreservePortraitCanvas,
    /* Applications using UIWindow.rootViewController expect UIKit to resize
     * the controller hierarchy into the requested interface orientation. */
    LC32LegacyIPadGeometryModeReflowRootController,
    /* Some legacy landscape phone applications deliberately render through
     * a portrait 320x480 surface and rotate in their projection matrix. Keep
     * that drawable contract and turn only the native wrapper. */
    LC32LegacyIPadGeometryModePreservePhonePortraitCanvas,
    /* Some 568-point phone applications advertise tall launch art but retain
     * a 480x320 game view. Keep that already-landscape drawable centered at
     * 1x inside the modern scene. */
    LC32LegacyIPadGeometryModePreservePhoneLandscapeCanvas,
};

@interface LC32LegacyIPadContainerController : UIViewController {
@private
    UIViewController *_guestContentController;
    UIView *_guestContentView;
    UIView *_canvasView;
    CGRect _canonicalGuestBounds;
    LC32LegacyIPadGeometryMode _geometryMode;
    BOOL _fittingGuestContent;
    BOOL _guestLayoutPending;
    NSUInteger _guestContentGeneration;
    UIInterfaceOrientation _layoutLandscapeSide;
    UIWindowScene *_observedScene;
    /* Landscape bounds/center the guest asked for through a portrait
     * root frame (see -applyGuestRootFrame:); zero size when unset. */
    CGRect _guestRootLayout;
    BOOL _updatingGuestContent;
}
@property(nonatomic, readonly) UIViewController *guestContentController;
@property(nonatomic, readonly) LC32LegacyIPadGeometryMode geometryMode;
- (instancetype)initWithGuestContentController:
    (UIViewController *)controller
                          geometryMode:(LC32LegacyIPadGeometryMode)mode;
- (void)setGuestContentController:(UIViewController *)controller
                      geometryMode:(LC32LegacyIPadGeometryMode)mode;
- (void)fitGuestContentForViewport:(CGRect)viewport
                   hostOrientation:(UIInterfaceOrientation)orientation;
- (void)scheduleGuestLayout;
- (void)fitGuestCanvasSiblings;
- (BOOL)applyGuestRootFrame:(CGRect)frame;
- (BOOL)guestRootFrameFromNativeFrame:(CGRect)frame
                             outFrame:(CGRect *)outFrame;
- (BOOL)isGuestContentView:(UIView *)view;
- (void)dropGuestRootQuarterTurn;
- (UIView *)guestCanvasView;
- (void)canvasView:(UIView *)canvasView willRemoveSubview:(UIView *)subview;
- (BOOL)restoreGuestContentView:(UIView *)view;
- (void)refitAfterLockedPortraitGLRootProbe;
@end

/*
 * UIWindow.rootViewController did not exist before iOS 4.  Main-nib games
 * from that era commonly archive their drawable view directly under the
 * window and leave the root controller nil.  Modern UIKit rejects such a
 * window at the end of application launch, so give the host a controller
 * whose inert view sits behind the untouched guest hierarchy.  The guest
 * rootViewController accessor deliberately hides this implementation detail.
 */
@interface LC32LegacyWindowRootController : UIViewController
@end

@interface LC32LegacyRendererAutoresizingState : NSObject
@property(nonatomic) UIViewAutoresizing originalMask;
@property(nonatomic) BOOL yielded;
@end

@implementation LC32LegacyRendererAutoresizingState
@end

/* Refits a portrait-hosted window when its scene settles portrait; the
 * window itself keeps its 320x480 size, so no layout pass notices. */
@interface LC32PortraitHostGeometryObserver : NSObject
@property(nonatomic, assign) UIWindow *window;
@end

/* Refits a full-screen rootless window (LC32FitFullScreenRootlessWindow) when
 * its scene turns; the window keeps its portrait size, so no layout pass
 * notices. */
@interface LC32FullScreenRootlessGeometryObserver : NSObject
@property(nonatomic, assign) UIWindow *window;
@end

static void LC32RestoreLegacyCanvasSiblingViews(UIWindow *window);

/*
symbol = r0 + r1 << 32
r0 = r2
r1 = r3
r2 = sp
r3 = sp+4
...
*/

namespace {

const void *LC32LegacyOrientationMaskKey =
    &LC32LegacyOrientationMaskKey;
const void *LC32GuestSupportedOrientationsIMPKey =
    &LC32GuestSupportedOrientationsIMPKey;
const void *LC32GuestPreferredOrientationIMPKey =
    &LC32GuestPreferredOrientationIMPKey;
const void *LC32SettledLegacyOrientationKey =
    &LC32SettledLegacyOrientationKey;
const void *LC32HideLegacyDirectGuestWindowRootKey =
    &LC32HideLegacyDirectGuestWindowRootKey;
const void *LC32LegacyDirectWindowSublayerTransformKey =
    &LC32LegacyDirectWindowSublayerTransformKey;
const void *LC32LegacyDirectWindowAppliedSublayerTransformKey =
    &LC32LegacyDirectWindowAppliedSublayerTransformKey;
const void *LC32LegacyWindowLayersLayoutPendingKey =
    &LC32LegacyWindowLayersLayoutPendingKey;
const void *LC32LegacyRootlessWindowPlacementKey =
    &LC32LegacyRootlessWindowPlacementKey;
const void *LC32LegacyRootlessRendererAutoresizingKey =
    &LC32LegacyRootlessRendererAutoresizingKey;
const void *LC32LegacyRootlessRendererAutoresizingStateKey =
    &LC32LegacyRootlessRendererAutoresizingStateKey;
const void *LC32LegacyOverlayLayoutPendingKey =
    &LC32LegacyOverlayLayoutPendingKey;
const void *LC32LegacyRootWindowGeometryKey =
    &LC32LegacyRootWindowGeometryKey;

struct LC32GuestUIKitPolicy {
    UIInterfaceOrientationMask declaredOrientations;
    UIInterfaceOrientation preferredOrientation;
    bool statusBarHidden;
    bool constrainsControllerOrientations;
    bool usesLegacyInitialOrientation;
    bool hasExplicitIPadOrientations;
};

const LC32GuestUIKitPolicy& LC32GuestInterfacePolicy(void);
UIInterfaceOrientation LC32FirstOrientationInMask(
    UIInterfaceOrientationMask mask);
id LC32ObjectProperty(id object, const char *name);

std::atomic<NSInteger> LC32LegacyRequestedOrientation{
    UIInterfaceOrientationUnknown};
std::atomic<bool> LC32LegacyRootAdoptionPending{false};
// See LC32WidenLegacyLandscapeSides.
std::atomic<bool> LC32LegacyLandscapeSidesWidened{false};
thread_local bool LC32SuppressGuestOrientationQuery = false;
thread_local bool LC32AllowGuestOrientationQuery = false;
// A registered guest thread is not necessarily ready for renderer callbacks.
// Legacy engines can show their window before initializing the screen manager,
// sometimes in a zero-delay selector scheduled by the launch delegate.
std::atomic<bool> LC32GuestOrientationStartupComplete{true};
u32 LC32GuestOrientationStartupCallbackDepth = 0;

bool LC32CanQueryGuestOrientation(void) {
    return LC32GuestOrientationStartupComplete.load(std::memory_order_acquire) &&
        !LC32SuppressGuestOrientationQuery &&
        Dynarmic_guest_thread_is_registered();
}

class LC32GuestOrientationQueryScope {
public:
    LC32GuestOrientationQueryScope()
        : previous_(LC32AllowGuestOrientationQuery) {
        LC32AllowGuestOrientationQuery = true;
    }

    ~LC32GuestOrientationQueryScope() {
        LC32AllowGuestOrientationQuery = previous_;
    }

private:
    bool previous_;
};

} // namespace

/*
 * Do not replace these calls with ordinary Objective-C messages. A view can
 * be an instance of a synthesized guest subclass whose override is backed by
 * LC32InvokeGuestSelector. UIKit invokes the compatibility layout code from
 * native scene callbacks, where dynamically dispatching into ARM32 guest code
 * is unsafe (and may run on a host thread that is not registered for guest
 * execution). Calling UIView's typed IMP directly deliberately applies only
 * the native base implementation while preserving the arm64 aggregate ABI.
 */
CGRect LC32NativeViewBounds(UIView *view) {
    using Getter = CGRect (*)(id, SEL);
    static Getter getter = reinterpret_cast<Getter>(
        class_getMethodImplementation(UIView.class, @selector(bounds)));
    return view ? getter(view, @selector(bounds)) : CGRectZero;
}

static UIView *LC32NativeViewSuperview(UIView *view) {
    using Getter = UIView *(*)(id, SEL);
    static Getter getter = reinterpret_cast<Getter>(
        class_getMethodImplementation(UIView.class, @selector(superview)));
    return view ? getter(view, @selector(superview)) : nil;
}

static NSArray<UIView *> *LC32NativeViewSubviews(UIView *view) {
    using Getter = NSArray<UIView *> *(*)(id, SEL);
    static Getter getter = reinterpret_cast<Getter>(
        class_getMethodImplementation(UIView.class, @selector(subviews)));
    return view ? getter(view, @selector(subviews)) : nil;
}

static UIWindow *LC32NativeViewWindow(UIView *view) {
    using Getter = UIWindow *(*)(id, SEL);
    static Getter getter = reinterpret_cast<Getter>(
        class_getMethodImplementation(UIView.class, @selector(window)));
    return view ? getter(view, @selector(window)) : nil;
}

static BOOL LC32NativeViewHidden(UIView *view) {
    using Getter = BOOL (*)(id, SEL);
    static Getter getter = reinterpret_cast<Getter>(
        class_getMethodImplementation(UIView.class, @selector(isHidden)));
    return view ? getter(view, @selector(isHidden)) : NO;
}

CALayer *LC32NativeViewLayer(UIView *view) {
    using Getter = CALayer *(*)(id, SEL);
    static Getter getter = reinterpret_cast<Getter>(
        class_getMethodImplementation(UIView.class, @selector(layer)));
    return view ? getter(view, @selector(layer)) : nil;
}

static UIApplicationState LC32NativeApplicationState(void) {
    UIApplication *application = UIApplication.sharedApplication;
    using Getter = UIApplicationState (*)(id, SEL);
    static Getter getter = reinterpret_cast<Getter>(
        class_getMethodImplementation(
            UIApplication.class, @selector(applicationState)));
    return application
        ? getter(application, @selector(applicationState))
        : UIApplicationStateInactive;
}

CGAffineTransform LC32NativeViewTransform(UIView *view) {
    using Getter = CGAffineTransform (*)(id, SEL);
    static Getter getter = reinterpret_cast<Getter>(
        class_getMethodImplementation(UIView.class,
                                      @selector(transform)));
    return view ? getter(view, @selector(transform))
                : CGAffineTransformIdentity;
}

CGPoint LC32NativeViewCenter(UIView *view) {
    using Getter = CGPoint (*)(id, SEL);
    static Getter getter = reinterpret_cast<Getter>(
        class_getMethodImplementation(UIView.class, @selector(center)));
    return view ? getter(view, @selector(center)) : CGPointZero;
}

void LC32NativeSetViewBounds(UIView *view, CGRect bounds) {
    using Setter = void (*)(id, SEL, CGRect);
    static Setter setter = reinterpret_cast<Setter>(
        class_getMethodImplementation(UIView.class, @selector(setBounds:)));
    if(view) setter(view, @selector(setBounds:), bounds);
}

void LC32NativeSetViewCenter(UIView *view, CGPoint center) {
    using Setter = void (*)(id, SEL, CGPoint);
    static Setter setter = reinterpret_cast<Setter>(
        class_getMethodImplementation(UIView.class, @selector(setCenter:)));
    if(view) setter(view, @selector(setCenter:), center);
}

void LC32NativeSetViewTransform(
        UIView *view, CGAffineTransform transform) {
    using Setter = void (*)(id, SEL, CGAffineTransform);
    static Setter setter = reinterpret_cast<Setter>(
        class_getMethodImplementation(UIView.class,
                                      @selector(setTransform:)));
    if(view) setter(view, @selector(setTransform:), transform);
}

namespace {

void LC32NativeSetViewAutoresizingMask(
        UIView *view, UIViewAutoresizing mask) {
    using Setter = void (*)(id, SEL, UIViewAutoresizing);
    static Setter setter = reinterpret_cast<Setter>(
        class_getMethodImplementation(
            UIView.class, @selector(setAutoresizingMask:)));
    if(view) setter(view, @selector(setAutoresizingMask:), mask);
}

UIViewAutoresizing LC32NativeViewAutoresizingMask(UIView *view) {
    using Getter = UIViewAutoresizing (*)(id, SEL);
    static Getter getter = reinterpret_cast<Getter>(
        class_getMethodImplementation(UIView.class,
            @selector(autoresizingMask)));
    return view ? getter(view, @selector(autoresizingMask))
                : UIViewAutoresizingNone;
}

void LC32NativeSetViewNeedsLayout(UIView *view) {
    using Setter = void (*)(id, SEL);
    static Setter setter = reinterpret_cast<Setter>(
        class_getMethodImplementation(UIView.class,
                                      @selector(setNeedsLayout)));
    if(view) setter(view, @selector(setNeedsLayout));
}

void LC32NativeLayoutViewIfNeeded(UIView *view) {
    using Layout = void (*)(id, SEL);
    static Layout layout = reinterpret_cast<Layout>(
        class_getMethodImplementation(UIView.class,
                                      @selector(layoutIfNeeded)));
    if(view) layout(view, @selector(layoutIfNeeded));
}

void LC32NativeSendSubviewToBack(UIView *view, UIView *subview) {
    using SendSubviewToBack = void (*)(id, SEL, UIView *);
    static SendSubviewToBack sendSubviewToBack =
        reinterpret_cast<SendSubviewToBack>(
            class_getMethodImplementation(
                UIView.class, @selector(sendSubviewToBack:)));
    if(view && subview) {
        sendSubviewToBack(view, @selector(sendSubviewToBack:), subview);
    }
}

UIInterfaceOrientationMask LC32CachedGuestOrientationMask(
        UIViewController *controller) {
    NSNumber *cached = controller ? objc_getAssociatedObject(
        controller, LC32LegacyOrientationMaskKey) : nil;
    return cached ? (UIInterfaceOrientationMask)cached.unsignedLongLongValue
                  : LC32GuestInterfacePolicy().declaredOrientations;
}

UIInterfaceOrientation LC32InterfaceOrientationFromName(NSString *name) {
    if([name isEqualToString:@"UIInterfaceOrientationPortrait"]) {
        return UIInterfaceOrientationPortrait;
    }
    if([name isEqualToString:@"UIInterfaceOrientationPortraitUpsideDown"]) {
        return UIInterfaceOrientationPortraitUpsideDown;
    }
    if([name isEqualToString:@"UIInterfaceOrientationLandscapeLeft"]) {
        return UIInterfaceOrientationLandscapeLeft;
    }
    if([name isEqualToString:@"UIInterfaceOrientationLandscapeRight"]) {
        return UIInterfaceOrientationLandscapeRight;
    }
    return UIInterfaceOrientationUnknown;
}

UIInterfaceOrientationMask LC32MaskForInterfaceOrientation(
        UIInterfaceOrientation orientation) {
    switch(orientation) {
        case UIInterfaceOrientationPortrait:
        case UIInterfaceOrientationPortraitUpsideDown:
        case UIInterfaceOrientationLandscapeLeft:
        case UIInterfaceOrientationLandscapeRight:
            return (UIInterfaceOrientationMask)1 << orientation;
        default:
            return 0;
    }
}

UIInterfaceOrientationMask LC32ConstrainGuestOrientationMask(
        UIInterfaceOrientationMask mask) {
    const LC32GuestUIKitPolicy &policy = LC32GuestInterfacePolicy();
    if(!mask) return policy.declaredOrientations;
    if(!policy.constrainsControllerOrientations) return mask;

    /* A real supported-orientations array is an outer constraint on every
     * controller. UIInterfaceOrientation is only an initial-side hint and is
     * handled later, where the active window scene is known. */
    const UIInterfaceOrientationMask constrained =
        mask & policy.declaredOrientations;
    return constrained ? constrained : policy.declaredOrientations;
}

const LC32GuestUIKitPolicy& LC32GuestInterfacePolicy(void) {
    static LC32GuestUIKitPolicy policy = {
        UIInterfaceOrientationMaskPortrait,
        UIInterfaceOrientationPortrait,
        false,
        false,
        false,
        false,
    };
    /* UIKit can query native controller policy while the shim dylib is
     * loading. Do not permanently cache the fallback until LC32RunGuest has
     * published the selected guest executable. */
    const char *guestExecutable = getenv("LC32_GUEST_EXECUTABLE");
    if(!guestExecutable || !guestExecutable[0]) return policy;

    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSString *path = [NSString stringWithUTF8String:
            getenv("LC32_GUEST_EXECUTABLE")];
        NSBundle *bundle = [NSBundle bundleWithPath:
            path.stringByDeletingLastPathComponent];
        NSDictionary *info = bundle.infoDictionary;
        if(!info) return;

        const bool usesIPadPolicy = LC32BundleNeedsLegacyIPadCanvas(
            bundle, LC32GetGuestExecutableSDKVersion());
        NSArray *orientationNames = usesIPadPolicy
            ? info[@"UISupportedInterfaceOrientations~ipad"] : nil;
        if(![orientationNames isKindOfClass:NSArray.class]) {
            orientationNames = info[@"UISupportedInterfaceOrientations"];
        }
        /* An empty array (Zenonia 5) declares nothing; iOS then used the
         * legacy UIInterfaceOrientation key, as for a missing one. */
        const bool hasSupportedOrientationArray =
            [orientationNames isKindOfClass:NSArray.class] &&
            [orientationNames count] != 0;

        UIInterfaceOrientationMask declared = 0;
        for(id value in orientationNames) {
            if(![value isKindOfClass:NSString.class]) continue;
            declared |= LC32MaskForInterfaceOrientation(
                LC32InterfaceOrientationFromName(value));
        }

        const UIInterfaceOrientation preferred =
            LC32InterfaceOrientationFromName(info[@"UIInterfaceOrientation"]);
        const UIInterfaceOrientationMask preferredMask =
            LC32MaskForInterfaceOrientation(preferred);
        const bool usesLegacyInitialOrientation =
            !hasSupportedOrientationArray && preferredMask;
        if(!declared && usesLegacyInitialOrientation) {
            declared = preferredMask;
        }
        if(!declared) declared = UIInterfaceOrientationMaskPortrait;

        UIInterfaceOrientationMask explicitIPadOrientations = 0;
        id ipadOrientationNames = info[@"UISupportedInterfaceOrientations~ipad"];
        if([ipadOrientationNames isKindOfClass:NSArray.class]) {
            for(id value in (NSArray *)ipadOrientationNames) {
                if(![value isKindOfClass:NSString.class]) continue;
                explicitIPadOrientations |= LC32MaskForInterfaceOrientation(
                    LC32InterfaceOrientationFromName(value));
            }
        }

        policy.declaredOrientations = declared;
        policy.preferredOrientation =
            preferredMask & declared
            ? preferred
            : UIInterfaceOrientationUnknown;
        policy.statusBarHidden = [info[@"UIStatusBarHidden"] boolValue];
        policy.constrainsControllerOrientations =
            hasSupportedOrientationArray;
        policy.usesLegacyInitialOrientation =
            usesLegacyInitialOrientation;
        policy.hasExplicitIPadOrientations =
            explicitIPadOrientations != 0;
    });
    return policy;
}

void LC32CacheSettledLegacyOrientation(
        id object, UIInterfaceOrientation orientation) {
    if(!object || !LC32GuestInterfacePolicy().usesLegacyInitialOrientation ||
            !LC32MaskForInterfaceOrientation(orientation)) {
        return;
    }
    objc_setAssociatedObject(object, LC32SettledLegacyOrientationKey,
        @((NSInteger)orientation), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

UIInterfaceOrientation LC32SettledLegacyOrientation(
        id object, UIInterfaceOrientationMask mask) {
    if(!LC32GuestInterfacePolicy().usesLegacyInitialOrientation) {
        return UIInterfaceOrientationUnknown;
    }
    NSNumber *cached = object ? objc_getAssociatedObject(
        object, LC32SettledLegacyOrientationKey) : nil;
    const UIInterfaceOrientation settled = cached
        ? (UIInterfaceOrientation)cached.integerValue
        : UIInterfaceOrientationUnknown;
    return LC32MaskForInterfaceOrientation(settled) & mask
        ? settled : UIInterfaceOrientationUnknown;
}

IMP LC32GuestOrientationImplementation(id object, const void *key) {
    for(Class cls = object_getClass(object); cls;
            cls = class_getSuperclass(cls)) {
        NSNumber *value = objc_getAssociatedObject((id)cls, key);
        if(value) return reinterpret_cast<IMP>(
            static_cast<uintptr_t>(value.unsignedLongLongValue));
        if(cls == UIViewController.class) break;
    }
    return nullptr;
}

UIInterfaceOrientationMask LC32GuestSupportedInterfaceOrientations(
        UIViewController *controller, SEL selector) {
    NSNumber *cached = objc_getAssociatedObject(
        controller, LC32LegacyOrientationMaskKey);
    if(!LC32AllowGuestOrientationQuery || !LC32CanQueryGuestOrientation()) {
        return cached
            ? (UIInterfaceOrientationMask)cached.unsignedLongLongValue
            : LC32GuestInterfacePolicy().declaredOrientations;
    }

    using SupportedOrientations =
        UIInterfaceOrientationMask (*)(id, SEL);
    SupportedOrientations original =
        reinterpret_cast<SupportedOrientations>(
            LC32GuestOrientationImplementation(
                controller, LC32GuestSupportedOrientationsIMPKey));
    UIInterfaceOrientationMask mask = original
        ? original(controller, selector) : 0;
    mask = LC32ConstrainGuestOrientationMask(mask);
    objc_setAssociatedObject(controller, LC32LegacyOrientationMaskKey,
        @(mask), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return mask;
}

UIInterfaceOrientationMask LC32ControllerSupportedInterfaceOrientations(
        UIViewController *controller) {
    using SupportedOrientations =
        UIInterfaceOrientationMask (*)(id, SEL);
    UIInterfaceOrientationMask mask = controller
        ? reinterpret_cast<SupportedOrientations>(objc_msgSend)(
            controller, @selector(supportedInterfaceOrientations))
        : 0;
    mask = LC32ConstrainGuestOrientationMask(mask);
    if(controller) {
        objc_setAssociatedObject(controller, LC32LegacyOrientationMaskKey,
            @(mask), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    return mask;
}

UIInterfaceOrientation LC32GuestPreferredInterfaceOrientation(
        UIViewController *controller, SEL selector) {
    using PreferredOrientation = UIInterfaceOrientation (*)(id, SEL);
    PreferredOrientation original =
        reinterpret_cast<PreferredOrientation>(
            LC32GuestOrientationImplementation(
                controller, LC32GuestPreferredOrientationIMPKey));
    const UIInterfaceOrientation guestPreferred =
        original && LC32AllowGuestOrientationQuery &&
                LC32CanQueryGuestOrientation()
            ? original(controller, selector)
            : UIInterfaceOrientationUnknown;

    const UIInterfaceOrientationMask mask =
        LC32ControllerSupportedInterfaceOrientations(controller);
    const UIInterfaceOrientation requested = (UIInterfaceOrientation)
        LC32LegacyRequestedOrientation.load(std::memory_order_relaxed);
    if(LC32MaskForInterfaceOrientation(requested) & mask) {
        return requested;
    }
    const UIInterfaceOrientation settled =
        LC32SettledLegacyOrientation(controller, mask);
    if(settled != UIInterfaceOrientationUnknown) {
        return settled;
    }
    if(LC32MaskForInterfaceOrientation(guestPreferred) & mask) {
        return guestPreferred;
    }
    const UIInterfaceOrientation bundlePreferred =
        LC32GuestInterfacePolicy().preferredOrientation;
    if(LC32MaskForInterfaceOrientation(bundlePreferred) & mask) {
        return bundlePreferred;
    }
    return LC32FirstOrientationInMask(mask);
}

Method LC32ClassOwnMethod(Class cls, SEL selector) {
    unsigned int count = 0;
    Method *methods = class_copyMethodList(cls, &count);
    Method result = nullptr;
    for(unsigned int index = 0; index < count; index++) {
        if(method_getName(methods[index]) == selector) {
            result = methods[index];
            break;
        }
    }
    free(methods);
    return result;
}

struct LC32GuestLoadViewFrame {
    __unsafe_unretained UIViewController *controller;
    LC32GuestLoadViewFrame *previous;
};

thread_local LC32GuestLoadViewFrame *LC32GuestLoadViewFrames = nullptr;

bool LC32GuestLoadViewIsActive(UIViewController *controller) {
    for(LC32GuestLoadViewFrame *frame = LC32GuestLoadViewFrames;
            frame; frame = frame->previous) {
        if(frame->controller == controller) return true;
    }
    return false;
}

class LC32GuestLoadViewScope {
public:
    explicit LC32GuestLoadViewScope(UIViewController *controller)
        : frame{controller, LC32GuestLoadViewFrames} {
        LC32GuestLoadViewFrames = &frame;
    }

    ~LC32GuestLoadViewScope() {
        LC32GuestLoadViewFrames = frame.previous;
    }

private:
    LC32GuestLoadViewFrame frame;
};

void LC32GuestLoadView(UIViewController *controller, SEL selector) {
    if(LC32GuestLoadViewIsActive(controller)) {
        /* LC32InvokeHostSelector normally intercepts the reentrant -view read
         * before native UIKit reaches this callback. Keep a no-op backstop for
         * any other same-controller native load path; installing a generic
         * UIView here would make the legacy override believe loading finished. */
        return;
    }

    LC32GuestLoadViewScope scope(controller);
    (void)LC32InvokeGuestSelector(
        controller, selector, 0, 0, 0, 0, 0, 0);
}

void LC32GuestWillRotate(UIViewController *controller, SEL selector,
        UIInterfaceOrientation orientation, NSTimeInterval duration) {
    if(!LC32CanQueryGuestOrientation()) return;

    // A typed native IMP receives duration in d0. Darwin ARMv7 uses four-byte
    // argument alignment here: self/cmd/orientation occupy r0-r2, the double's
    // low word is r3, and its high word is the first stack argument. Do not
    // insert the eight-byte alignment padding used by generic AAPCS examples.
    // Verified with Clang's armv7-apple-ios Objective-C caller and callee.
    static_assert(sizeof(duration) == sizeof(u64));
    u64 durationBits;
    memcpy(&durationBits, &duration, sizeof(durationBits));
    u32 arguments[] = {
        [controller guest_self],
        guest_sel_registerName(sel_getName(selector)),
        static_cast<u32>(orientation),
        static_cast<u32>(durationBits),
        static_cast<u32>(durationBits >> 32),
    };
    (void)guest_objc_msgSend(sizeof(arguments) / sizeof(*arguments), arguments);
}

bool LC32NativeViewIfLoaded(UIViewController *controller, UIView **view) {
    if(!view) return false;
    using Getter = UIView *(*)(id, SEL);
    static Getter getter = reinterpret_cast<Getter>(
        class_getMethodImplementation(
            UIViewController.class, @selector(viewIfLoaded)));
    *view = controller ? getter(controller, @selector(viewIfLoaded)) : nil;
    return true;
}

bool LC32ClassIsUIViewController(Class cls) {
    const Class viewControllerClass = UIViewController.class;
    for(Class current = cls; current;
            current = class_getSuperclass(current)) {
        if(current == viewControllerClass) return true;
    }
    return false;
}

bool LC32GuestClassHierarchyDefinesSelector(Class cls, SEL selector) {
    for(Class current = cls; current && current != UIViewController.class;
            current = class_getSuperclass(current)) {
        if(LC32ClassOwnMethod(current, selector)) return true;
        /* The class currently being registered is not marked until after
         * objc_registerClassPair. Registered guest superclasses are marked,
         * while the first native superclass terminates this search. */
        if(current != cls && ![(id)current isGuestClass]) break;
    }
    return false;
}

UIInterfaceOrientation LC32FirstOrientationInMask(
        UIInterfaceOrientationMask mask) {
    static const UIInterfaceOrientation order[] = {
        UIInterfaceOrientationPortrait,
        UIInterfaceOrientationLandscapeLeft,
        UIInterfaceOrientationLandscapeRight,
        UIInterfaceOrientationPortraitUpsideDown,
    };
    for(UIInterfaceOrientation orientation : order) {
        if(mask & LC32MaskForInterfaceOrientation(orientation)) {
            return orientation;
        }
    }
    return UIInterfaceOrientationPortrait;
}

UIInterfaceOrientationMask LC32LegacySupportedInterfaceOrientations(
        UIViewController *controller, SEL) {
    if(!LC32AllowGuestOrientationQuery || !LC32CanQueryGuestOrientation()) {
        NSNumber *cached = objc_getAssociatedObject(
            controller, LC32LegacyOrientationMaskKey);
        return cached ? (UIInterfaceOrientationMask)cached.unsignedLongLongValue
                      : LC32GuestInterfacePolicy().declaredOrientations;
    }

    UIInterfaceOrientationMask mask = 0;
    const SEL legacySelector =
        @selector(shouldAutorotateToInterfaceOrientation:);
    using LegacyAutorotation = BOOL (*)(id, SEL, UIInterfaceOrientation);
    LegacyAutorotation shouldAutorotate =
        reinterpret_cast<LegacyAutorotation>(objc_msgSend);
    static const UIInterfaceOrientation orientations[] = {
        UIInterfaceOrientationPortrait,
        UIInterfaceOrientationPortraitUpsideDown,
        UIInterfaceOrientationLandscapeLeft,
        UIInterfaceOrientationLandscapeRight,
    };
    for(UIInterfaceOrientation orientation : orientations) {
        if(shouldAutorotate(controller, legacySelector, orientation)) {
            mask |= LC32MaskForInterfaceOrientation(orientation);
        }
    }
    mask = LC32ConstrainGuestOrientationMask(mask);
    objc_setAssociatedObject(controller, LC32LegacyOrientationMaskKey,
        @(mask), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return mask;
}

UIInterfaceOrientation LC32LegacyPreferredInterfaceOrientation(
        UIViewController *controller, SEL) {
    const UIInterfaceOrientationMask mask =
        LC32ControllerSupportedInterfaceOrientations(controller);
    const UIInterfaceOrientation requested = (UIInterfaceOrientation)
        LC32LegacyRequestedOrientation.load(std::memory_order_relaxed);
    if(LC32MaskForInterfaceOrientation(requested) & mask) return requested;
    const UIInterfaceOrientation settled =
        LC32SettledLegacyOrientation(controller, mask);
    if(settled != UIInterfaceOrientationUnknown) return settled;
    const UIInterfaceOrientation declared =
        LC32GuestInterfacePolicy().preferredOrientation;
    if(LC32MaskForInterfaceOrientation(declared) & mask) return declared;
    return LC32FirstOrientationInMask(mask);
}

BOOL LC32LegacyPrefersStatusBarHidden(UIViewController *, SEL) {
    return LC32GuestInterfacePolicy().statusBarHidden;
}

void LC32ScaleLegacyIPadWindow(UIWindow *window);
void LC32ApplyLegacyWindowPolicy(UIWindow *window);
bool LC32InstallLegacyDirectSubviewRoot(UIWindow *window);
CGRect LC32WindowSceneBounds(UIWindow *window);
bool LC32UsesClassicFullScreenViewport(UIWindow *window);
CGRect LC32LegacyViewportInView(UIWindow *window, UIView *view);
UIInterfaceOrientation LC32WindowSceneOrientation(
    UIWindow *window, CGRect sceneBounds);
UIInterfaceOrientationMask LC32SupportedOrientationsForController(
    UIViewController *controller);
bool LC32ObjectUsesGuestClass(id object);
UIViewController *LC32NativeWindowRootViewController(UIWindow *window);
void LC32NativeSetWindowRootViewController(
    UIWindow *window, UIViewController *controller);
void LC32NativeSetWindowFrame(UIWindow *window, CGRect frame);
UIViewController *LC32GuestWindowRootViewController(UIWindow *window);
extern "C" void LC32UIKitWindowRootControllerChanged(UIWindow *window);

void LC32InstallGuestWindowRootViewController(
    UIWindow *window, UIViewController *controller,
    LC32LegacyIPadGeometryMode geometryMode);
UIInterfaceOrientation LC32LegacyTargetOrientation(
    UIViewController *controller);
bool LC32WindowNeedsLegacyPhoneCanvas(
    UIWindow *window, UIViewController *controller);
bool LC32WindowNeedsImmediateLegacyPhoneCanvas(
    UIWindow *window, UIViewController *controller);
bool LC32FitLegacyDirectWindowLayers(UIWindow *window);
void LC32RestoreRootlessRendererAutoresizing(UIWindow *window);
bool LC32TransformNearlyEquals(
    CGAffineTransform left, CGAffineTransform right);
UIInterfaceOrientation LC32LegacyRootWindowGeometry(
    UIView *view, bool requireGuestLandscapeBounds,
    UIWindow *installingWindow = nil, UIViewController *installingRoot = nil);
void LC32FitLegacyControllerRoot(UIView *view);

bool LC32GeometryModePreservesPhoneCanvas(
        LC32LegacyIPadGeometryMode geometryMode) {
    return geometryMode ==
            LC32LegacyIPadGeometryModePreservePhonePortraitCanvas ||
        geometryMode ==
            LC32LegacyIPadGeometryModePreservePhoneLandscapeCanvas;
}

LC32LegacyIPadContainerController *LC32LegacyContainerForWindow(
        UIWindow *window) {
    UIViewController *root = LC32NativeWindowRootViewController(window);
    return [root isKindOfClass:LC32LegacyIPadContainerController.class]
        ? (LC32LegacyIPadContainerController *)root : nil;
}

struct LC32LegacyCanvasPolicy {
    LC32LegacyIPadCanvasKind kind;
    bool usesFixedLandscapeIPadCanvas;
    bool usesFixedLandscapePhoneCanvas;
    bool mayRetainLegacyLandscapePhoneCanvas;
    bool usesFixedPortraitPhoneCanvas;
    /* Long edge of the fixed phone canvas: 480, or 568 for tall-art apps. */
    CGFloat phoneCanvasLongEdge;
    /* Its short edge: 320, or 360 for the 4:3 shape (LC32_ASPECT=4:3). */
    CGFloat phoneCanvasShortEdge;
    /* The host may composite a fixed phone canvas: always on an iPhone, and
     * on an iPad for phone-only guests, which iOS ran in a phone-sized
     * compatibility screen there (Tapsonic). Universal guests keep their
     * native iPad layout. */
    bool phoneCanvasHost;
    /* SDK 8+ guests under LC32_ASPECT: the portrait-ordered iPhone screen
     * iOS gave the game (375x667, 320x568 or 320x480); zero when the game
     * fills the scene. See ModernPhoneCanvas.mm. */
    CGSize modernPhoneCanvas;
    /* Pre-iOS-8 iPad-capable guests on an iPad: the 768x1024 screen iOS 9+
     * gave applications built before the iPad Pro (no launch storyboard),
     * scaled to the iPad's screen. See LC32GuestUsesClassicIPadScreen. */
    bool classicIPadScreen;
    /* The host is an iPad (its idiom, read once with the rest). */
    bool padHost;
};

/* An iPad whose landscape screen is 1024 points tall (12.9- and 13-inch):
 * the old iPad screen's height, at a wider 1366 or 1376 points. */
extern "C" bool LC32UIKitIPadScreenIsClassicHeight(void) {
    /* Read once (the JIT's code-fix check asks on game threads); the idiom
     * and the panel's orientation-independent size never change. */
    static bool result;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        if(UIDevice.currentDevice.userInterfaceIdiom !=
                UIUserInterfaceIdiomPad) return;
        UIScreen *screen = UIScreen.mainScreen;
        const CGFloat nativeScale = screen.nativeScale;
        if(!(nativeScale > 0)) return;
        const CGFloat shortEdge = MIN(screen.nativeBounds.size.width,
                                      screen.nativeBounds.size.height) /
            nativeScale;
        result = fabs(shortEdge - 1024) < 0.5;
    });
    return result;
}

const LC32LegacyCanvasPolicy& LC32GuestLegacyCanvasPolicy(void) {
    static LC32LegacyCanvasPolicy result = {
        LC32LegacyIPadCanvasNone,
        false,
        false,
        false,
        false,
        480,
        320,
        false,
        CGSizeZero,
        false,
    };
    const char *guestExecutable = getenv("LC32_GUEST_EXECUTABLE");
    /* UIKit can create internal windows while the shim dylib is loading.
     * Do not consume the cache until LC32RunGuest has published the guest. */
    if(!guestExecutable || !guestExecutable[0]) return result;

    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSString *path = [NSString stringWithUTF8String:
            getenv("LC32_GUEST_EXECUTABLE")];
        NSBundle *bundle = [NSBundle bundleWithPath:
            path.stringByDeletingLastPathComponent];
        result.kind = LC32BundleLegacyIPadCanvasKind(
            bundle, LC32GetGuestExecutableSDKVersion());
        result.usesFixedLandscapeIPadCanvas =
            LC32BundleUsesFixedLandscapeIPadCanvas(bundle, result.kind);
        const LC32SupportedDeviceFamilies families =
            LC32BundleSupportedDeviceFamilies(bundle);
        const bool phoneHost =
            UIDevice.currentDevice.userInterfaceIdiom ==
                UIUserInterfaceIdiomPhone ||
            (families.supportsPhone && !families.supportsPad);
        result.phoneCanvasHost = phoneHost;
        result.padHost = UIDevice.currentDevice.userInterfaceIdiom ==
            UIUserInterfaceIdiomPad;
        result.usesFixedLandscapePhoneCanvas =
            LC32BundleUsesFixedLandscapePhoneCanvasForHost(
                bundle, LC32GetGuestExecutableSDKVersion(), phoneHost);
        result.mayRetainLegacyLandscapePhoneCanvas =
            LC32BundleMayRetainLegacyLandscapePhoneCanvas(
                bundle, LC32GetGuestExecutableSDKVersion());
        if(!result.usesFixedLandscapePhoneCanvas &&
                (LC32BundleUsesFixedLandscapeTallPhoneCanvasForHost(
                    bundle, LC32GetGuestExecutableSDKVersion(), phoneHost) ||
                 (LC32NativeLegacyRotationEnabled() &&
                  LC32GameProfileTallPhoneCanvas() &&
                  LC32BundleUsesNativeTallLandscapePhoneCanvas(bundle,
                      LC32GetGuestExecutableSDKVersion(), phoneHost)))) {
            result.usesFixedLandscapePhoneCanvas = true;
            result.phoneCanvasLongEdge = 568;
        }
        result.usesFixedPortraitPhoneCanvas =
            result.kind == LC32LegacyIPadCanvasNone &&
            !result.usesFixedLandscapePhoneCanvas &&
            LC32BundleUsesFixedPortraitPhoneCanvasForHost(
                bundle, LC32GetGuestExecutableSDKVersion(), phoneHost);

        /* LC32_ASPECT (LiveExec32.env, per-game settings or the IPA's
         * Info.plist) replaces the per-case rules above with one shape for
         * every pre-iOS-8 phone game; see LC32BundleAspectCanvasForHost. */
        const char *aspectValue = getenv("LC32_ASPECT");
        const LC32AspectMode aspect = LC32AspectModeFromString(aspectValue);
        /* Only where this policy alone decides the guest's screen: on an
         * SDK-clamped host the guest UIKit shim keeps its own 320x480 rule
         * and the portrait canvas is never installed. */
        const bool aspectHost = LC32NativeLegacyRotationEnabled() &&
            !LC32UIKitLegacyCompatibilityEnabled();
        const LC32AspectCanvas canvas = LC32BundleAspectCanvasForHost(
            bundle, LC32GetGuestExecutableSDKVersion(),
            phoneHost && aspectHost, aspect);
        if(canvas.applies) {
            result.usesFixedLandscapePhoneCanvas =
                canvas.letterboxed && canvas.landscape;
            result.usesFixedPortraitPhoneCanvas =
                canvas.letterboxed && !canvas.landscape;
            result.mayRetainLegacyLandscapePhoneCanvas = false;
            result.phoneCanvasLongEdge = canvas.longEdge;
            result.phoneCanvasShortEdge = canvas.shortEdge;
            if(canvas.letterboxed) {
                fprintf(stderr, "LC32: LC32_ASPECT=%s: %s %.0fx%.0f canvas\n",
                    aspectValue, canvas.landscape ? "landscape" : "portrait",
                    canvas.shortEdge, canvas.longEdge);
            } else {
                fprintf(stderr, "LC32: LC32_ASPECT=%s: full screen\n",
                    aspectValue);
            }
        }

        /* SDK 8+ guests run on the modern UIKit path (the host reports
         * their SDK), where iOS 8 screen geometry applies: the canvas is
         * the whole guest screen and turns with the interface. */
        const bool modernHost = LC32UIKitLegacyCompatibilityEnabled() &&
            !LC32NativeLegacyRotationEnabled() &&
            LC32GetGuestExecutableSDKVersion() >= 0x80000;
        /* iPadOS runs an iPhone-only application in an iPhone-sized
         * compatibility screen, never on the iPad's own. On an iPad,
         * Automatic gives such an SDK 8+ game the iPhone screen the
         * "original" shape picks from its launch art: on the 1366x1024
         * iPad screen Paladog 3.60's cocos2d drew nothing at all. */
        const bool phoneAppOnPad = aspect == LC32AspectModeAuto &&
            result.padHost && families.supportsPhone &&
            !families.supportsPad;
        const LC32AspectMode modernAspect =
            phoneAppOnPad ? LC32AspectModeOriginal : aspect;
        const char *modernAspectName =
            phoneAppOnPad ? "auto (iPhone game on an iPad)" : aspectValue;
        CGFloat hostShortEdge = 0;
        if(modernHost && modernAspect != LC32AspectModeAuto) {
            // Orientation-independent, safe off the main thread.
            UIScreen *screen = UIScreen.mainScreen;
            const CGFloat nativeScale = screen.nativeScale;
            if(nativeScale > 0) {
                hostShortEdge = screen.nativeBounds.size.width / nativeScale;
            }
        }
        /* iOS 9+ ran iPad applications without iPad Pro support (no
         * launch storyboard; every pre-iOS-8 build) on a 768x1024 screen
         * scaled up to the iPad Pro's, and later iPads letterboxed that
         * 4:3 screen. Pre-iOS-8 iPad games size their layouts from the
         * exact iPad screen (9mm picks its 4:3 UI only at 1024x768) and
         * keep 768x1024 nib windows (Asphalt 6 HD). fill keeps the iPad's
         * own screen. */
        const LC32SupportedDeviceFamilies ipadFamilies =
            LC32BundleSupportedDeviceFamilies(bundle);
        /* Which iPad games get it: Screen Shape 4:3 always, fill never;
         * otherwise LC32_IPAD_CLASSIC_SCREEN=1 for every iPad game, =0 for
         * none, and by default iPad-only games plus universal ones known to
         * size themselves from the exact iPad screen. Universal games that
         * scale to any screen (Air Mail's Unity) are left full screen. */
        const char *classicValue = getenv("LC32_IPAD_CLASSIC_SCREEN");
        NSString *identifier = bundle.bundleIdentifier ?: @"";
        /* Zen Garden picks its launch image by the exact screen height and
         * its quality by the device model. On a 1024-point-tall iPad a code
         * fix (dynarmic_callbacks.cpp) makes its splash right on the iPad's
         * own screen, keeping the iPhone 6 model's full resolution. */
        /* Zuma's Revenge HD lays out its 1024x768 iPad screen only. Modern
         * Combat 4 draws landscape into a rootless portrait window sized
         * from the screen, which only the classic screen turns. RAGE HD
         * hard-codes a 1024-point-wide iPad movie view. RoomBreak 4 enters
         * iPad mode only when CCDirector.winSize is 1024x768 at launch.
         * Ancient War 2 hard-codes a 1024x768 iPad view, video ad frame, and
         * touch coordinate scaling. Monsters, Inc. Run, Doodle Fit, Zombie
         * Highway, and Eternity Warriors lay out their iPad UI for a fixed
         * 768x1024 / 1024x768 screen and draw into part of a larger iPad
         * without the classic screen. */
        const bool knownClassic =
            [identifier isEqualToString:@"com.idsoftware.ragehd"] ||
            [identifier isEqualToString:@"com.gameloft.9mm"] ||
            [identifier isEqualToString:@"com.gameloft.ModernCombat4"] ||
            [identifier isEqualToString:@"com.popcap.ios.ZumaHD"] ||
            [identifier isEqualToString:@"kr.gameday.RoomBreaknewGlobal"] ||
            [identifier isEqualToString:@"com.trinitigame.ancientwar2"] ||
            [identifier isEqualToString:@"com.disney.MonstersRun"] ||
            [identifier isEqualToString:@"com.gamelion.doodlefit"] ||
            [identifier isEqualToString:@"com.renderpaz.zombiehwy"] ||
            [identifier isEqualToString:@"com.glu.fantasybros"] ||
            ([identifier isEqualToString:@"com.epicgames.ZenGarden"] &&
             !LC32UIKitIPadScreenIsClassicHeight());
        bool classicAllowed;
        if(aspect == LC32AspectModeFourThree) {
            classicAllowed = true;
        } else if(classicValue && classicValue[0] == '0') {
            classicAllowed = false;
        } else if(classicValue && classicValue[0] == '1') {
            classicAllowed = true;
        } else {
            classicAllowed = knownClassic || (ipadFamilies.supportsPad &&
                !ipadFamilies.supportsPhone);
        }
        result.classicIPadScreen = aspectHost &&
            UIDevice.currentDevice.userInterfaceIdiom ==
                UIUserInterfaceIdiomPad &&
            ipadFamilies.supportsPad &&
            LC32GetGuestExecutableSDKVersion() < 0x80000 &&
            aspect != LC32AspectModeFill && classicAllowed;
        if(result.classicIPadScreen) {
            fprintf(stderr, "LC32: classic 768x1024 iPad screen\n");
        }

        LC32ModernCanvas modern = LC32BundleModernCanvasForHost(
            bundle, LC32GetGuestExecutableSDKVersion(),
            phoneHost && modernHost && result.kind ==
                LC32LegacyIPadCanvasNone,
            hostShortEdge, modernAspect);
        /* "Original" keeps an iPhone X-era game full screen on its phone;
         * on an iPad it still gets an iPhone screen. */
        if(phoneAppOnPad && modern.applies && !modern.letterboxed) {
            modern.letterboxed = YES;
            modern.shortEdge = 375;
            modern.longEdge = 667;
        }
        if(result.padHost)
            modern = LC32ModernCanvasOnPad(bundle, modern, modernAspect);
        /* The same classic iPad screen for SDK 8+ iPad games: only an
         * application built with the iOS 9 SDK and a launch storyboard got
         * an iPad Pro's own screen. UE4 (Zen Garden) picks and turns its
         * splash from the exact iPad screen height. */
        id ipadStoryboard = [[bundle infoDictionary]
            objectForKey:@"UILaunchStoryboardName~ipad"];
        const bool storyboard =
            LC32BundleHasLaunchStoryboard([bundle infoDictionary]) ||
            ([ipadStoryboard isKindOfClass:NSString.class] &&
             [(NSString *)ipadStoryboard length]);
        if(modernHost && aspect != LC32AspectModeFill && classicAllowed &&
                UIDevice.currentDevice.userInterfaceIdiom ==
                    UIUserInterfaceIdiomPad &&
                ipadFamilies.supportsPad &&
                (aspect == LC32AspectModeFourThree ||
                 !(LC32GetGuestExecutableSDKVersion() >= 0x90000 &&
                   storyboard))) {
            result.modernPhoneCanvas = CGSizeMake(768, 1024);
            fprintf(stderr, "LC32: classic 768x1024 iPad screen (SDK 8+)\n");
        } else if(modern.applies && modern.letterboxed) {
            result.modernPhoneCanvas =
                CGSizeMake(modern.shortEdge, modern.longEdge);
            fprintf(stderr, "LC32: LC32_ASPECT=%s: %.0fx%.0f canvas "
                "(SDK 8+)\n", modernAspectName, modern.shortEdge,
                modern.longEdge);
        } else if(modern.applies) {
            fprintf(stderr, "LC32: LC32_ASPECT=%s: full screen (SDK 8+)\n",
                modernAspectName);
        } else if(!canvas.applies && aspect != LC32AspectModeAuto &&
                !result.classicIPadScreen) {
            fprintf(stderr, "LC32: LC32_ASPECT=%s does not apply "
                "(iPad canvas, not a phone host, or a host whose SDK does "
                "not match the guest's)\n", aspectValue);
        }
    });
    return result;
}

CGFloat LC32GuestPhoneCanvasLongEdge(void) {
    return LC32GuestLegacyCanvasPolicy().phoneCanvasLongEdge;
}

CGFloat LC32GuestPhoneCanvasShortEdge(void) {
    return LC32GuestLegacyCanvasPolicy().phoneCanvasShortEdge;
}

extern "C" UIInterfaceOrientationMask LC32UIKitGuestDeclaredOrientations(
        void) {
    return LC32GuestInterfacePolicy().declaredOrientations;
}

extern "C" bool LC32UIKitGuestStatusBarHiddenByDefault(void) {
    return LC32GuestInterfacePolicy().statusBarHidden;
}

/* Portrait-ordered size of an SDK 8+ guest's letterboxed screen, or zero. */
extern "C" CGSize LC32UIKitModernPhoneCanvasSize(void) {
#if LC32_UIKIT_COMPATIBILITY
    return LC32GuestLegacyCanvasPolicy().modernPhoneCanvas;
#else
    return CGSizeZero;
#endif
}

LC32LegacyIPadCanvasKind LC32GuestLegacyIPadCanvasKind(void) {
    return LC32GuestLegacyCanvasPolicy().kind;
}

bool LC32GuestNeedsLegacyIPadCanvas(void) {
    return LC32GuestLegacyIPadCanvasKind() != LC32LegacyIPadCanvasNone;
}

bool LC32GuestUsesFixedLandscapeIPadCanvas(void) {
    return LC32GuestLegacyCanvasPolicy().usesFixedLandscapeIPadCanvas;
}

bool LC32GuestUsesClassicIPadScreen(void) {
    return LC32GuestLegacyCanvasPolicy().classicIPadScreen;
}

/* Whether the guest gets the classic 768x1024 iPad screen, pre-iOS-8
 * (classicIPadScreen) or SDK 8+ (the 768x1024 modern canvas). For code
 * outside UIKit such as the hw.machine overrides and JIT code fixes. */
extern "C" bool LC32UIKitGuestGetsClassicIPadScreen(void) {
#if LC32_UIKIT_COMPATIBILITY
    const LC32LegacyCanvasPolicy &policy = LC32GuestLegacyCanvasPolicy();
    return policy.classicIPadScreen ||
        (policy.modernPhoneCanvas.width == 768 &&
         policy.modernPhoneCanvas.height == 1024);
#else
    return false;
#endif
}

bool LC32GuestUsesFixedLandscapePhoneCanvas(void) {
    return LC32GuestLegacyCanvasPolicy()
        .usesFixedLandscapePhoneCanvas;
}

/* Only with native legacy rotation (device: LiveContainer spoofs the guest's
 * SDK) on a phone canvas host; the older full compatibility path keeps its own screen. */
bool LC32GuestUsesFixedPortraitPhoneCanvas(void) {
    return LC32GuestLegacyCanvasPolicy().usesFixedPortraitPhoneCanvas &&
        !LC32UIKitLegacyCompatibilityEnabled() &&
        LC32NativeLegacyRotationEnabled() &&
        LC32GuestLegacyCanvasPolicy().phoneCanvasHost;
}

/* GuestSelectorHooks.mm: an iPhone game on a fixed phone canvas on an iPad
 * keeps the status bar hidden. iPadOS shows one in landscape, where iPhone
 * OS on the phones these games were made for did not, and showing it lays
 * the scaled, turned game window out again: Starfront's pause menu calls
 * setStatusBarHidden:NO, and the game shrank and turned a quarter. */
extern "C" bool LC32UIKitFixedLandscapePhoneScreen(
        CGRect *bounds, CGRect *applicationFrame);
extern "C" bool LC32UIKitGuestKeepsStatusBarHidden(void) {
    // Only while the fixed phone screen is in force (same gate).
    return LC32GuestLegacyCanvasPolicy().padHost &&
        LC32UIKitFixedLandscapePhoneScreen(nullptr, nullptr);
}

/* GuestSelectorHooks.mm: the guest is an iPhone-only application on an iPad.
 * (phoneCanvasHost is true on an iPad for exactly those.) */
extern "C" bool LC32UIKitGuestIsPhoneAppOnPad(void) {
    const LC32LegacyCanvasPolicy &policy = LC32GuestLegacyCanvasPolicy();
    return policy.padHost && policy.phoneCanvasHost;
}

bool LC32GuestMayRetainLegacyLandscapePhoneCanvas(void) {
    return LC32GuestLegacyCanvasPolicy()
        .mayRetainLegacyLandscapePhoneCanvas;
}

Class LC32NativeWindowDispatchClass(UIWindow *window) {
    Class dispatchClass = object_getClass(window);
    while(dispatchClass && [(id)dispatchClass isGuestClass]) {
        dispatchClass = class_getSuperclass(dispatchClass);
    }
    return dispatchClass;
}

UIViewController *LC32NativeWindowRootViewController(UIWindow *window) {
    Class dispatchClass = LC32NativeWindowDispatchClass(window);
    if(!window || !dispatchClass) return nil;
    struct objc_super superInfo = {window, dispatchClass};
    using GetRootViewController =
        UIViewController *(*)(struct objc_super *, SEL);
    return reinterpret_cast<GetRootViewController>(objc_msgSendSuper)(
        &superInfo, @selector(rootViewController));
}

void LC32NativeSetWindowRootViewController(
        UIWindow *window, UIViewController *controller) {
    Class dispatchClass = LC32NativeWindowDispatchClass(window);
    if(!window || !dispatchClass) return;
    if(LC32UIKitLegacyCompatibilityEnabled() &&
            ![controller isKindOfClass:LC32LegacyWindowRootController.class]) {
        LC32RestoreRootlessRendererAutoresizing(window);
    }
    struct objc_super superInfo = {window, dispatchClass};
    using SetRootViewController =
        void (*)(struct objc_super *, SEL, UIViewController *);
    reinterpret_cast<SetRootViewController>(objc_msgSendSuper)(
        &superInfo, @selector(setRootViewController:), controller);
}

void LC32NativeSetWindowFrame(UIWindow *window, CGRect frame) {
    Class dispatchClass = LC32NativeWindowDispatchClass(window);
    if(!window || !dispatchClass) return;
    using SetFrame = void (*)(id, SEL, CGRect);
    SetFrame setter = reinterpret_cast<SetFrame>(
        class_getMethodImplementation(dispatchClass, @selector(setFrame:)));
    setter(window, @selector(setFrame:), frame);
}

bool LC32WindowNeedsLegacyIPadContainer(UIWindow *window) {
    if(!window || !LC32UIKitLegacyIPadCanvasEnabled()) return false;
    const CGRect hostBounds = LC32WindowSceneBounds(window);
    const CGFloat shortEdge = MIN(hostBounds.size.width,
                                  hostBounds.size.height);
    return shortEdge > 0 && shortEdge < 600;
}

UIInterfaceOrientation LC32LegacyTargetOrientation(
        UIViewController *controller) {
    const UIInterfaceOrientation requested = (UIInterfaceOrientation)
        LC32LegacyRequestedOrientation.load(std::memory_order_relaxed);
    if(LC32MaskForInterfaceOrientation(requested)) return requested;
    const LC32GuestUIKitPolicy &policy = LC32GuestInterfacePolicy();
    const UIInterfaceOrientation settled =
        LC32SettledLegacyOrientation(
            controller, UIInterfaceOrientationMaskAll);
    if(settled != UIInterfaceOrientationUnknown) return settled;
    if(LC32MaskForInterfaceOrientation(policy.preferredOrientation)) {
        return policy.preferredOrientation;
    }
    return LC32FirstOrientationInMask(policy.declaredOrientations);
}

UIViewController *LC32GuestWindowRootViewController(UIWindow *window) {
    UIViewController *root = LC32NativeWindowRootViewController(window);
    if([root isKindOfClass:LC32LegacyIPadContainerController.class]) {
        root = ((LC32LegacyIPadContainerController *)root)
            .guestContentController;
    }
    return [root isKindOfClass:LC32LegacyWindowRootController.class]
        ? nil : root;
}

bool LC32WindowIsPortraitHosted(UIWindow *window);
static void LC32InstallLegacyPortraitWindowMask(void);

void LC32InstallGuestWindowRootViewController(
        UIWindow *window, UIViewController *controller,
        LC32LegacyIPadGeometryMode geometryMode) {
    if(!window || !window.guest_selfOrNull) return;
    LC32LegacyIPadContainerController *container =
        LC32LegacyContainerForWindow(window);
    const bool requestsPhoneCanvas =
        LC32GeometryModePreservesPhoneCanvas(geometryMode);
    const bool preservesInstalledPhoneCanvas = container &&
        LC32GeometryModePreservesPhoneCanvas(container.geometryMode);
    const bool needsPhoneCanvas = requestsPhoneCanvas &&
        (preservesInstalledPhoneCanvas ||
         LC32WindowNeedsLegacyPhoneCanvas(window, controller));
    const bool needsContainer = controller &&
        (LC32WindowNeedsLegacyIPadContainer(window) || needsPhoneCanvas);

    if(!needsContainer) {
        /* nil uninstalls the compatibility root. If the scene no longer
         * needs classic-iPad virtualization, detach the child before
         * promoting it back to UIWindow.rootViewController. */
#if !__has_feature(objc_arc)
        [controller retain];
#endif
        if(container) {
            [container setGuestContentController:nil
                                     geometryMode:geometryMode];
            LC32RestoreLegacyCanvasSiblingViews(window);
        }
        UIView *rootView = nil;
        LC32NativeViewIfLoaded(controller, &rootView);
        const UIInterfaceOrientation oldRootOrientation = rootView
            ? LC32LegacyRootWindowGeometry(rootView, true, window, controller)
            : UIInterfaceOrientationUnknown;
        LC32NativeSetWindowRootViewController(window, controller);
        if(!controller && LC32GuestUsesFixedLandscapePhoneCanvas() &&
                LC32GetGuestExecutableSDKVersion() < 0x80000 &&
                LC32InstallLegacyDirectSubviewRoot(window)) {
            /* Some games (9mm) show a loading controller, then clear the
             * root and keep drawing into a renderer added directly to the
             * window. Old UIKit composited that rootless window; keep the
             * hidden synthetic root (the guest still reads nil) so the
             * fixed canvas continues to be fitted to the scene. */
            LC32ApplyLegacyWindowPolicy(window);
            LC32ScaleLegacyIPadWindow(window);
        }
        if(oldRootOrientation) {
            /* Capture before UIKit's initial root layout can transpose the
             * guest's already-landscape bounds. Unattached renderers perform
             * their old orientation setup before setRootViewController:. */
            objc_setAssociatedObject(rootView, LC32LegacyRootWindowGeometryKey,
                @(oldRootOrientation), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            dispatch_async(dispatch_get_main_queue(), ^{
                LC32FitLegacyControllerRoot(rootView);
            });
        }
#if !__has_feature(objc_arc)
        [controller release];
#endif
        LC32UIKitWindowRootControllerChanged(window);
        return;
    }

    if(!container) {
        /* Retain across replacing UIWindow's old root: UIKit is allowed to
         * release that controller as part of the assignment. Install an
         * empty native container first so addChildViewController: never sees
         * a controller which is simultaneously UIWindow's root. */
#if !__has_feature(objc_arc)
        [controller retain];
#endif
        container = [[LC32LegacyIPadContainerController alloc]
            initWithGuestContentController:nil geometryMode:geometryMode];
        LC32NativeSetWindowRootViewController(window, container);
        /* A window hosted before it had a guest root (its renderer was shown
         * directly first) did not install this when it became hosted. */
        if(LC32WindowIsPortraitHosted(window))
            LC32InstallLegacyPortraitWindowMask();
        [container setGuestContentController:controller
                                 geometryMode:geometryMode];
#if !__has_feature(objc_arc)
        [controller release];
        [container release];
#endif
    } else {
        [container setGuestContentController:controller
                                 geometryMode:geometryMode];
    }
    LC32ScaleLegacyIPadWindow(window);
    LC32UIKitWindowRootControllerChanged(window);
}

CGRect LC32WindowSceneBounds(UIWindow *window) {
    CGRect classicBounds, classicScene;
    if(LC32GetClassicWindowGeometry(window, &classicBounds, &classicScene)) return classicScene;
    UIWindowScene *scene = window.windowScene;
    /* Keep this helper in scene coordinates for eligibility and orientation
     * policy. Canvas placement uses LC32LegacyViewportInView below, which
     * preserves the source coordinate space instead of copying raw numbers. */
    id<UICoordinateSpace> coordinateSpace = nil;
    if(@available(iOS 26.0, *)) {
        coordinateSpace = (id<UICoordinateSpace>)LC32ObjectProperty(
            scene.effectiveGeometry, "coordinateSpace");
        if(coordinateSpace) return coordinateSpace.bounds;
    }
    coordinateSpace = scene.coordinateSpace;
    if(coordinateSpace) return coordinateSpace.bounds;
    return (window.screen ?: UIScreen.mainScreen).bounds;
}

bool LC32WindowNeedsLegacyPhoneCanvas(
        UIWindow *window, UIViewController *controller) {
    if(!window || !window.guest_selfOrNull || !controller ||
            !LC32ObjectUsesGuestClass(controller) ||
            LC32GuestNeedsLegacyIPadCanvas()) {
        return false;
    }

    if(LC32GuestUsesFixedLandscapePhoneCanvas()) {
        /* The bundle classifier already restricts this to pre-iPhone-5,
         * landscape-only phone apps without tall launch art. They need the
         * legacy compositor even when Classic Mode exposes exactly 480x320. */
        return true;
    }

    if(!LC32GuestMayRetainLegacyLandscapePhoneCanvas()) {
        return false;
    }

    const LC32GuestUIKitPolicy &policy = LC32GuestInterfacePolicy();
    if(!policy.usesLegacyInitialOrientation ||
            !UIInterfaceOrientationIsLandscape(
                policy.preferredOrientation)) {
        return false;
    }

    UIView *contentView = nil;
    if(!LC32NativeViewIfLoaded(controller, &contentView) || !contentView) {
        return false;
    }
    const CGRect sceneBounds = LC32WindowSceneBounds(window);
    const CGRect contentBounds = LC32NativeViewBounds(contentView);
    const CGFloat sceneShort = MIN(sceneBounds.size.width,
                                   sceneBounds.size.height);
    const CGFloat sceneLong = MAX(sceneBounds.size.width,
                                  sceneBounds.size.height);
    const CGFloat contentShort = MIN(contentBounds.size.width,
                                     contentBounds.size.height);
    const CGFloat contentLong = MAX(contentBounds.size.width,
                                    contentBounds.size.height);
    constexpr CGFloat epsilon = 0.5;

    /* A few 568-point games include the tall launch image but deliberately
     * retain their old 480x320 drawable. Newer hosts can expose the physical
     * scene (for example 956x440) even when LiveContainer's Classic Mode is
     * enabled, so accept a larger scene while keeping the distinctive legacy
     * content dimensions and initial-orientation policy exact. */
    return sceneShort >= 320 - epsilon &&
           sceneLong >= 568 - epsilon &&
           fabs(contentShort - 320) < epsilon &&
           fabs(contentLong - 480) < epsilon;
}

bool LC32WindowHasVisibleDirectEAGLSubview(UIWindow *window, UIView *excluding) {
    Class eaglLayerClass = NSClassFromString(@"CAEAGLLayer");
    if(!window || !eaglLayerClass) return false;
    for(UIView *subview in LC32NativeViewSubviews(window)) {
        if(subview == excluding || LC32NativeViewHidden(subview)) continue;
        CALayer *layer = LC32NativeViewLayer(subview);
        if(layer && [layer isKindOfClass:eaglLayerClass]) return true;
    }
    return false;
}

bool LC32IsHiddenBookkeepingDirectRoot(
        UIWindow *window, UIViewController *controller) {
    UIView *contentView = nil;
    if(!LC32NativeViewIfLoaded(controller, &contentView) ||
            !LC32NativeViewHidden(contentView)) {
        return false;
    }
    UIView *superview = LC32NativeViewSuperview(contentView);
    if(superview == window) return true;
    /* Real Racing 2 1.0.0 adds EAGLView directly to UIWindow, hides
     * GameViewController.view without adding it to the window, and then calls
     * setRootViewController:. Wrapping that hidden controller in a canvas
     * container leaves EAGLView as a direct window child and resizes it to the
     * full scene, re-running layoutSubviews/Construct() and corrupting heap. */
    return superview == nil &&
        LC32WindowHasVisibleDirectEAGLSubview(window, contentView);
}

bool LC32WindowNeedsImmediateLegacyPhoneCanvas(
        UIWindow *window, UIViewController *controller) {
    if(!window || !window.guest_selfOrNull || !controller ||
            !LC32ObjectUsesGuestClass(controller) ||
            LC32GuestNeedsLegacyIPadCanvas()) {
        return false;
    }

    if(!LC32GuestUsesFixedLandscapePhoneCanvas()) return false;

    if(LC32IsHiddenBookkeepingDirectRoot(window, controller)) return false;

    /* Unattached roots still need their fixed portrait surface isolated
     * before UIKit creates and lays out the renderer. */
    return true;
}

NSNumber *LC32LegacyDirectGuestRootStateForAssignment(
        UIWindow *window, UIViewController *controller) {
    if(!window || !window.guest_selfOrNull || !controller ||
            !LC32ObjectUsesGuestClass(controller) ||
            !LC32GuestUsesFixedLandscapePhoneCanvas()) {
        return nil;
    }
    UIViewController *currentController =
        LC32GuestWindowRootViewController(window);
    if(currentController) {
        if(currentController != controller) return nil;
        return objc_getAssociatedObject(
            window, LC32HideLegacyDirectGuestWindowRootKey);
    }
    if(LC32NativeApplicationState() == UIApplicationStateActive) return nil;

    if(!LC32IsHiddenBookkeepingDirectRoot(window, controller)) return nil;

    /* Main-nib games can archive a hidden bookkeeping controller alongside
     * their real renderer as direct UIWindow children, then assign that
     * controller as root during launch. Old UIKit left rootViewController nil
     * through the first renderer layouts. Modern UIKit exposes it immediately,
     * which can enter post-launch guest UI before engine-owned buffers exist.
     * Keep the native root for scene policy, but preserve the old
     * guest-visible nil for the lifetime of this direct hierarchy. Exposing
     * or reparenting it can synchronously force layout before engine-owned
     * buffers have finished initializing. */
    return @YES;
}

void LC32RestoreLegacyDirectWindowSublayerTransform(
        UIWindow *window, CALayer *windowLayer, NSValue *savedTransform) {
    if(!window || !windowLayer || !savedTransform) return;

    CATransform3D originalTransform;
    [savedTransform getValue:&originalTransform
                        size:sizeof(originalTransform)];
    NSValue *appliedValue = objc_getAssociatedObject(
        window, LC32LegacyDirectWindowAppliedSublayerTransformKey);
    CATransform3D appliedTransform = CATransform3DIdentity;
    if(appliedValue) {
        [appliedValue getValue:&appliedTransform
                          size:sizeof(appliedTransform)];
    }
    const CATransform3D currentTransform = windowLayer.sublayerTransform;
    const bool stillOwnsTransform = appliedValue &&
        CATransform3DEqualToTransform(currentTransform, appliedTransform);
    if(stillOwnsTransform && !CATransform3DEqualToTransform(
            currentTransform, originalTransform)) {
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        windowLayer.sublayerTransform = originalTransform;
        [CATransaction commit];
    }
    objc_setAssociatedObject(
        window, LC32LegacyDirectWindowSublayerTransformKey,
        nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(
        window, LC32LegacyDirectWindowAppliedSublayerTransformKey,
        nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

/* The legacy canvas is a sublayerTransform on the window layer, which UIKit
 * hit testing honours but window-space touch locations do not. A guest that
 * asks for -[UITouch locationInView:nil] (Top Gear Stunt School) expects its
 * own 320x480 window space, so map the point back through that transform. */
/* LC32FitClassicIPadSceneWindow: the classic iPad screen scaled into a
 * scene-sized window on an iPad. */
const void *LC32ClassicIPadContentScaleKey = &LC32ClassicIPadContentScaleKey;

/* The canvas view of a fixed landscape phone canvas in the compatibility
 * container, when it shows the game's unturned landscape root turned a
 * quarter in a portrait native window: by the container's wrapper while the
 * scene is held portrait (portrait-hosted), or inside the container view
 * UIKit's legacy rotation turned. Either way the displayed turn is the one
 * iPhone OS gave that root in its portrait window. Gives the canvas centre
 * in window coordinates and its scale, and the side that turn shows:
 * +pi/2 is interface LandscapeRight (3), -pi/2 LandscapeLeft (4). */
static bool LC32TurnedPhoneCanvasPlacement(UIWindow *window, CGPoint &center,
        CGFloat &scale, UIInterfaceOrientation &side) {
    if(!window || !pthread_main_np() ||
            !LC32GuestUsesFixedLandscapePhoneCanvas()) return false;
    LC32LegacyIPadContainerController *container =
        LC32LegacyContainerForWindow(window);
    if(!container || container.geometryMode !=
            LC32LegacyIPadGeometryModePreservePhoneLandscapeCanvas) {
        return false;
    }
    UIView *canvas = container.guestCanvasView;
    if(!canvas || LC32NativeViewWindow(canvas) != window) return false;
    CALayer *windowLayer = LC32NativeViewLayer(window);
    CALayer *canvasLayer = LC32NativeViewLayer(canvas);
    const CGRect windowBounds = windowLayer.bounds;
    const CGRect bounds = canvasLayer.bounds;
    if(!(windowBounds.size.height > windowBounds.size.width) ||
            !(bounds.size.width > bounds.size.height)) return false;
    const CGPoint mid = CGPointMake(CGRectGetMidX(bounds),
                                    CGRectGetMidY(bounds));
    center = [canvasLayer convertPoint:mid toLayer:windowLayer];
    const CGPoint step = [canvasLayer
        convertPoint:CGPointMake(mid.x + 1, mid.y) toLayer:windowLayer];
    const CGFloat dx = step.x - center.x;
    const CGFloat dy = step.y - center.y;
    scale = hypot(dx, dy);
    if(!(scale > 0) || !isfinite(scale) || !isfinite(center.x) ||
            !isfinite(center.y)) return false;
    // Only a quarter turn shows the landscape canvas in a portrait window,
    // and only a turn and a uniform scale can be undone this way: the y axis
    // must be the x axis turned a further quarter (no mirror or shear).
    const CGPoint stepY = [canvasLayer
        convertPoint:CGPointMake(mid.x, mid.y + 1) toLayer:windowLayer];
    const CGFloat ydx = stepY.x - center.x;
    const CGFloat ydy = stepY.y - center.y;
    if(fabs(dx) > 0.01 * scale || fabs(ydx + dy) > 0.01 * scale ||
            fabs(ydy - dx) > 0.01 * scale) return false;
    side = dy > 0 ? UIInterfaceOrientationLandscapeRight
                  : UIInterfaceOrientationLandscapeLeft;
    return true;
}

/* Hit testing goes through the canvas transforms above, but a window point
 * is in the scene-sized native window (393x852), not the 320x568 portrait
 * window the game knows. Death Rally reads locationInView:nil and turns it
 * into game space for its UIDevice side, so under LC32_ASPECT=original its
 * touches missed, more so towards either end of the picture. Undo the
 * canvas scale and centring and keep the displayed turn. */
static bool LC32TurnedPhoneCanvasWindowPoint(UIWindow *window,
                                             CGPoint *point) {
    CGPoint center;
    CGFloat scale;
    UIInterfaceOrientation side;
    if(!LC32TurnedPhoneCanvasPlacement(window, center, scale, side)) {
        return false;
    }
    *point = CGPointMake(
        LC32GuestPhoneCanvasShortEdge() * 0.5 + (point->x - center.x) / scale,
        LC32GuestPhoneCanvasLongEdge() * 0.5 + (point->y - center.y) / scale);
    return true;
}

/* GuestSelectorHooks.mm: the landscape side this window's turned phone
 * canvas shows (0 if it holds none). */
extern "C" NSInteger LC32UIKitTurnedPhoneCanvasSide(UIWindow *window) {
    CGPoint center;
    CGFloat scale;
    UIInterfaceOrientation side;
    return LC32TurnedPhoneCanvasPlacement(window, center, scale, side)
        ? side : 0;
}

extern "C" bool LC32UIKitGuestWindowPointFromHost(
        UIWindow *window, CGPoint *point) {
    if(!window || !point) return false;
    NSValue *appliedValue = objc_getAssociatedObject(
        window, LC32LegacyDirectWindowAppliedSublayerTransformKey);
    if(!appliedValue) {
        appliedValue = objc_getAssociatedObject(
            window, LC32ClassicIPadContentScaleKey);
    }
    if(!appliedValue) return LC32TurnedPhoneCanvasWindowPoint(window, point);
    CATransform3D applied;
    [appliedValue getValue:&applied size:sizeof(applied)];
    CALayer *windowLayer = window.layer;
    if(!CATransform3DEqualToTransform(windowLayer.sublayerTransform,
            applied) || CATransform3DIsIdentity(applied) ||
            !CATransform3DIsAffine(applied)) {
        return false;
    }
    const CGAffineTransform forward =
        CATransform3DGetAffineTransform(applied);
    const CGAffineTransform inverse = CGAffineTransformInvert(forward);
    if(CGAffineTransformEqualToTransform(inverse, forward)) return false;
    const CGRect bounds = windowLayer.bounds;
    const CGPoint anchor = {
        bounds.origin.x + windowLayer.anchorPoint.x * bounds.size.width,
        bounds.origin.y + windowLayer.anchorPoint.y * bounds.size.height,
    };
    const CGPoint relative = CGPointApplyAffineTransform(
        CGPointMake(point->x - anchor.x, point->y - anchor.y), inverse);
    *point = CGPointMake(anchor.x + relative.x, anchor.y + relative.y);
    return true;
}

bool LC32LegacyLayerPreservesPortraitCanvas(CALayer *layer) {
    const CGRect bounds = layer.bounds;
    const CGPoint position = layer.position;
    const CGPoint anchor = layer.anchorPoint;
    constexpr CGFloat epsilon = 0.5;
    return fabs(bounds.origin.x) < epsilon &&
        fabs(bounds.origin.y) < epsilon &&
        fabs(bounds.size.width - LC32GuestPhoneCanvasShortEdge()) < epsilon &&
        fabs(bounds.size.height - LC32GuestPhoneCanvasLongEdge()) < epsilon &&
        fabs(position.x - anchor.x * bounds.size.width) < epsilon &&
        fabs(position.y - anchor.y * bounds.size.height) < epsilon &&
        CATransform3DIsIdentity(layer.transform) &&
        CATransform3DIsIdentity(layer.sublayerTransform);
}

bool LC32LayerHasLandscapePhoneCanvasSize(CALayer *layer) {
    const CGRect bounds = layer.bounds;
    constexpr CGFloat epsilon = 0.5;
    return fabs(bounds.size.width - LC32GuestPhoneCanvasLongEdge()) < epsilon &&
        fabs(bounds.size.height - LC32GuestPhoneCanvasShortEdge()) < epsilon;
}

/* Pre-rootViewController landscape games (e.g. Final Fantasy I) sometimes
 * create a 480x320 CAEAGLLayer and apply a pure ±90° transform so its frame
 * fills the 320x480 portrait UIWindow directly. */
bool LC32LegacyLayerIsQuarterTurnedPortraitCanvas(CALayer *layer) {
    if(!layer || LC32ObjectUsesGuestClass(layer)) return false;
    const CGRect bounds = layer.bounds;
    constexpr CGFloat epsilon = 0.5;
    if(fabs(bounds.origin.x) >= epsilon || fabs(bounds.origin.y) >= epsilon ||
            !LC32LayerHasLandscapePhoneCanvasSize(layer) ||
            !CATransform3DIsIdentity(layer.sublayerTransform) ||
            !CATransform3DIsAffine(layer.transform)) {
        return false;
    }
    const CGAffineTransform t =
        CATransform3DGetAffineTransform(layer.transform);
    constexpr CGFloat tfEps = 0.0001;
    if(fabs(t.a) >= tfEps || fabs(t.d) >= tfEps ||
            fabs(fabs(t.b) - 1) >= tfEps || fabs(fabs(t.c) - 1) >= tfEps ||
            fabs(t.b * t.c + 1) >= tfEps ||
            fabs(t.tx) >= epsilon || fabs(t.ty) >= epsilon) {
        return false;
    }
    const CGRect frame = layer.frame;
    return fabs(frame.origin.x) < epsilon &&
        fabs(frame.origin.y) < epsilon &&
        fabs(frame.size.width - LC32GuestPhoneCanvasShortEdge()) < epsilon &&
        fabs(frame.size.height - LC32GuestPhoneCanvasLongEdge()) < epsilon;
}

bool LC32FindLegacyNestedPortraitRenderer(
        CALayer *layer, Class rendererClass, bool portraitAncestors,
        unsigned depth, unsigned &remainingLayers, CALayer *&renderer) {
    /* Inspect native backing layers only. Guest CALayer overrides can enter
     * the emulator even for a getter; an unfamiliar or overly deep tree is
     * not evidence that its compositor is missing. */
    if(!layer || !remainingLayers || depth > 32 ||
            LC32ObjectUsesGuestClass(layer)) return false;
    --remainingLayers;
    const bool portraitChain = portraitAncestors &&
        LC32LegacyLayerPreservesPortraitCanvas(layer);
    if([layer isKindOfClass:rendererClass]) {
        const bool quarterTurned = portraitAncestors &&
            LC32LegacyLayerIsQuarterTurnedPortraitCanvas(layer);
        if((!portraitChain && !quarterTurned) || renderer) return false;
        renderer = layer;
    }
    for(CALayer *child in layer.sublayers) {
        if(!LC32FindLegacyNestedPortraitRenderer(child, rendererClass,
                portraitChain, depth + 1, remainingLayers, renderer)) {
            return false;
        }
    }
    return true;
}

/* Fallback for rootless fixed-landscape phone games that render into a direct
 * guest UIView (CoreGraphics -drawRect:, such as Inotia 1 / feanor2i) rather
 * than a CAEAGLLayer. Returns the first direct visible guest portrait canvas
 * view layer when no direct guest sibling is controller-owned, rotated, or
 * already sized to landscape. */
CALayer *LC32FindLegacyDirectPortraitViewLayer(
        UIWindow *window, UIViewController *nativeRoot) {
    using NextResponder = UIResponder *(*)(id, SEL);
    static NextResponder nativeNextResponder = reinterpret_cast<NextResponder>(
        class_getMethodImplementation(UIView.class, @selector(nextResponder)));
    UIView *nativeRootView = nil;
    if(nativeRoot) LC32NativeViewIfLoaded(nativeRoot, &nativeRootView);
    CALayer *candidate = nil;
    for(UIView *subview in LC32NativeViewSubviews(window)) {
        if(subview == nativeRootView || LC32NativeViewHidden(subview)) continue;
        if(!LC32ObjectUsesGuestClass(subview)) continue;
        UIResponder *next = nativeNextResponder(subview, @selector(nextResponder));
        if([next isKindOfClass:UIViewController.class])
            return nil;
        CALayer *layer = LC32NativeViewLayer(subview);
        if(!layer || LC32ObjectUsesGuestClass(layer)) return nil;
        if(LC32LegacyLayerPreservesPortraitCanvas(layer)) {
            if(!candidate) candidate = layer;
            continue;
        }
        if(!CATransform3DIsIdentity(layer.transform) ||
                LC32LayerHasLandscapePhoneCanvasSize(layer)) {
            return nil;
        }
    }
    return candidate;
}

/* Fallback for rootless fixed-landscape phone games (e.g. Horror Racing) that
 * have no CAEAGLLayer in the window and instead place 480x320/568x320 UIKit
 * views directly inside the portrait UIWindow with a pure ±90° transform. */
CALayer *LC32FindLegacyDirectQuarterTurnedCanvasLayer(
        UIWindow *window, UIViewController *nativeRoot) {
    UIView *nativeRootView = nil;
    if(nativeRoot) LC32NativeViewIfLoaded(nativeRoot, &nativeRootView);
    static Class transitionViewClass = NSClassFromString(@"UITransitionView");
    CALayer *candidate = nil;
    for(UIView *subview in [LC32NativeViewSubviews(window) reverseObjectEnumerator]) {
        if(subview == nativeRootView || LC32NativeViewHidden(subview)) continue;
        if(transitionViewClass && [subview isKindOfClass:transitionViewClass]) {
            continue;
        }
        CALayer *layer = LC32NativeViewLayer(subview);
        if(!layer || LC32ObjectUsesGuestClass(layer)) return nil;
        if(CATransform3DIsIdentity(layer.transform) &&
                LC32LayerHasLandscapePhoneCanvasSize(layer)) {
            return nil;
        }
        if(!candidate && LC32LegacyLayerIsQuarterTurnedPortraitCanvas(layer)) {
            candidate = layer;
        }
    }
    return candidate;
}

bool LC32GuestWindowOverridesPlacement(UIWindow *window) {
    if(!LC32ObjectUsesGuestClass(window)) return false;
    static const SEL placementSelectors[] = {
        @selector(setTransform:),
        @selector(setCenter:),
        @selector(setBounds:),
        @selector(setFrame:),
        @selector(layoutSubviews),
    };
    for(Class current = object_getClass(window);
            current && [(id)current isGuestClass];
            current = class_getSuperclass(current)) {
        for(SEL selector : placementSelectors) {
            if(LC32ClassOwnMethod(current, selector)) return true;
        }
    }
    return false;
}

bool LC32TransformIsQuarterTurn(CATransform3D transform) {
    if(!CATransform3DIsAffine(transform)) return false;
    const CGAffineTransform t = CATransform3DGetAffineTransform(transform);
    constexpr CGFloat epsilon = 0.0001;
    const bool axisAligned = (fabs(t.b) < epsilon && fabs(t.c) < epsilon &&
            fabs(fabs(t.a) - 1) < epsilon && fabs(fabs(t.d) - 1) < epsilon) ||
        (fabs(t.a) < epsilon && fabs(t.d) < epsilon &&
            fabs(fabs(t.b) - 1) < epsilon && fabs(fabs(t.c) - 1) < epsilon);
    return axisAligned && fabs(t.a * t.d - t.b * t.c - 1) < epsilon;
}

/* allowQuarterTurns: with native legacy rotation UIKit hosts the portrait
 * guest window in a rotated (unscaled) window layer to present it in a
 * landscape scene. That orientation compositor is not a fit of its own. */
bool LC32LegacyWindowHasAncestorCompositor(
        CALayer *windowLayer, CATransform3D allowedWindowTransform,
        bool allowQuarterTurns = false) {
    if(!CATransform3DEqualToTransform(
            windowLayer.transform, allowedWindowTransform)) return true;
    unsigned remainingLayers = 32;
    for(CALayer *layer = windowLayer.superlayer; layer;
            layer = layer.superlayer) {
        const bool transformAllowed =
            CATransform3DIsIdentity(layer.transform) ||
            (allowQuarterTurns && LC32TransformIsQuarterTurn(layer.transform));
        if(!remainingLayers-- || LC32ObjectUsesGuestClass(layer) ||
                !transformAllowed ||
                !CATransform3DIsIdentity(layer.sublayerTransform)) {
            return true;
        }
    }
    return false;
}

bool LC32WindowUsesRootlessPhoneCanvas(
        UIWindow *window, bool installingDirectRoot = false) {
    return window && window.guest_selfOrNull &&
        LC32GetGuestExecutableSDKVersion() < 0x80000 &&
        LC32GuestUsesFixedLandscapePhoneCanvas() &&
        (installingDirectRoot ||
         [LC32NativeWindowRootViewController(window)
             isKindOfClass:LC32LegacyWindowRootController.class] ||
         [objc_getAssociatedObject(
             window, LC32HideLegacyDirectGuestWindowRootKey) boolValue]);
}

void LC32RestoreRootlessRendererAutoresizing(UIWindow *window) {
    NSMapTable<UIView *, LC32LegacyRendererAutoresizingState *> *saved =
        objc_getAssociatedObject(
            window, LC32LegacyRootlessRendererAutoresizingKey);
    for(UIView *view in saved.keyEnumerator) {
        LC32LegacyRendererAutoresizingState *state = [saved objectForKey:view];
        if(objc_getAssociatedObject(view,
                LC32LegacyRootlessRendererAutoresizingStateKey) != state) continue;
        if(!state.yielded &&
                LC32NativeViewAutoresizingMask(view) == UIViewAutoresizingNone) {
            LC32NativeSetViewAutoresizingMask(view, state.originalMask);
        }
        objc_setAssociatedObject(view,
            LC32LegacyRootlessRendererAutoresizingStateKey, nil,
            OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    objc_setAssociatedObject(window, LC32LegacyRootlessRendererAutoresizingKey,
        nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

void LC32PreserveRootlessRendererAutoresizing(
        UIWindow *window, bool installingSyntheticRoot = false) {
    if(!window || !window.guest_selfOrNull ||
            LC32GetGuestExecutableSDKVersion() >= 0x80000 ||
            !LC32GuestUsesFixedLandscapePhoneCanvas()) return;
    UIViewController *root = LC32NativeWindowRootViewController(window);
    if(installingSyntheticRoot ? root != nil
            : (![root isKindOfClass:LC32LegacyWindowRootController.class] &&
               ![objc_getAssociatedObject(
                   window, LC32HideLegacyDirectGuestWindowRootKey) boolValue])) {
        return;
    }

    static Class rendererClass = NSClassFromString(@"CAEAGLLayer");
    NSMapTable<UIView *, LC32LegacyRendererAutoresizingState *> *saved =
        objc_getAssociatedObject(
            window, LC32LegacyRootlessRendererAutoresizingKey);
    bool alreadyPreserved = false;
    bool preservedIsGL = false;
    for(UIView *view in saved.keyEnumerator) {
        LC32LegacyRendererAutoresizingState *state = [saved objectForKey:view];
        if(state.yielded || objc_getAssociatedObject(view,
                LC32LegacyRootlessRendererAutoresizingStateKey) != state) continue;
        if(LC32NativeViewAutoresizingMask(view) != UIViewAutoresizingNone) {
            /* A later guest setting takes ownership. Remember that decision
             * while this window remains rootless instead of freezing it again. */
            state.yielded = YES;
        } else if(LC32NativeViewSuperview(view) != window) {
            LC32NativeSetViewAutoresizingMask(view, state.originalMask);
            state.yielded = YES;
            objc_setAssociatedObject(view,
                LC32LegacyRootlessRendererAutoresizingStateKey, nil,
                OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        } else {
            alreadyPreserved = true;
            if(rendererClass &&
                    [LC32NativeViewLayer(view) isKindOfClass:rendererClass]) {
                preservedIsGL = true;
            }
        }
    }
    if(alreadyPreserved && preservedIsGL) return;

    CALayer *windowLayer = LC32NativeViewLayer(window);
    if(!windowLayer || LC32ObjectUsesGuestClass(windowLayer) ||
            !LC32TransformNearlyEquals(LC32NativeViewTransform(window),
                CGAffineTransformIdentity) ||
            !CATransform3DIsIdentity(windowLayer.sublayerTransform)) return;
    if(!rendererClass) return;
    CALayer *renderer = nil;
    unsigned remainingLayers = 1024;
    for(CALayer *layer in windowLayer.sublayers) {
        if(!LC32FindLegacyNestedPortraitRenderer(layer, rendererClass,
                true, 0, remainingLayers, renderer)) return;
    }
    if(alreadyPreserved) {
        /* A direct non-GL view was preserved earlier; yield to a proven GL
         * renderer if one has now been added to the window. */
        if(!renderer) return;
        LC32RestoreRootlessRendererAutoresizing(window);
        saved = nil;
    }
    if(!renderer) renderer = LC32FindLegacyDirectPortraitViewLayer(window, root);
    if(!renderer) return;

    for(UIView *view in LC32NativeViewSubviews(window)) {
        if(LC32NativeViewLayer(view) != renderer || !view.guest_selfOrNull ||
                [saved objectForKey:view]) continue;
        LC32LegacyRendererAutoresizingState *previous = objc_getAssociatedObject(
            view, LC32LegacyRootlessRendererAutoresizingStateKey);
        if(previous) {
            /* A renderer can move to a different rootless window before its
             * former window refits. Retire only that old preservation record;
             * its later cleanup must not alter this window's new ownership. */
            if(!previous.yielded &&
                    LC32NativeViewAutoresizingMask(view) ==
                        UIViewAutoresizingNone) {
                LC32NativeSetViewAutoresizingMask(view, previous.originalMask);
            }
            previous.yielded = YES;
            objc_setAssociatedObject(view,
                LC32LegacyRootlessRendererAutoresizingStateKey, nil,
                OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        const UIViewAutoresizing mask = LC32NativeViewAutoresizingMask(view);
        if(!(mask & (UIViewAutoresizingFlexibleWidth |
                     UIViewAutoresizingFlexibleHeight))) return;
        if(!saved) {
            /* Weak pointer-identity keys neither extend a removed renderer's
             * lifetime nor call guest -hash/-isEqual: implementations. */
            saved = [NSMapTable
                mapTableWithKeyOptions:NSPointerFunctionsWeakMemory |
                    NSPointerFunctionsObjectPointerPersonality
                valueOptions:NSPointerFunctionsStrongMemory];
            objc_setAssociatedObject(window,
                LC32LegacyRootlessRendererAutoresizingKey, saved,
                OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        LC32LegacyRendererAutoresizingState *state =
            [LC32LegacyRendererAutoresizingState new];
        state.originalMask = mask;
        [saved setObject:state forKey:view];
        objc_setAssociatedObject(view,
            LC32LegacyRootlessRendererAutoresizingStateKey, state,
            OBJC_ASSOCIATION_RETAIN_NONATOMIC);
#if !__has_feature(objc_arc)
        [state release];
#endif
        /* The synthetic root makes modern UIWindow adopt scene-oriented
         * bounds. A main-nib portrait drawable with flexible dimensions would
         * otherwise be resized before our compositor can recognize it.
         * Preserve only the proven direct renderer, without changing its
         * bounds, center, descendants, or parent or forcing guest layout. */
        LC32NativeSetViewAutoresizingMask(view, UIViewAutoresizingNone);
        return;
    }
}

struct LC32LegacyRootlessWindowPlacement {
    CGAffineTransform originalTransform;
    CGAffineTransform appliedTransform;
    CGPoint originalCenter;
    CGPoint appliedCenter;
    bool yielded;
};

void LC32SaveRootlessWindowPlacement(
        UIWindow *window, const LC32LegacyRootlessWindowPlacement &placement) {
    objc_setAssociatedObject(window, LC32LegacyRootlessWindowPlacementKey,
        [NSValue value:&placement
            withObjCType:@encode(LC32LegacyRootlessWindowPlacement)],
        OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

bool LC32ReadRootlessWindowPlacement(
        UIWindow *window, LC32LegacyRootlessWindowPlacement &placement) {
    NSValue *value = objc_getAssociatedObject(
        window, LC32LegacyRootlessWindowPlacementKey);
    if(!value) return false;
    [value getValue:&placement size:sizeof(placement)];
    return true;
}

bool LC32ReconcileRootlessWindowPlacement(
        UIWindow *window, CALayer *layer, bool restore) {
    LC32LegacyRootlessWindowPlacement placement;
    if(!LC32ReadRootlessWindowPlacement(window, placement) ||
            placement.yielded || !layer || LC32ObjectUsesGuestClass(layer)) {
        return false;
    }
    const bool ownsTransform = CATransform3DEqualToTransform(
        layer.transform, CATransform3DMakeAffineTransform(
            placement.appliedTransform));
    const bool ownsCenter = CGPointEqualToPoint(
        LC32NativeViewCenter(window), placement.appliedCenter);
    if(ownsTransform && ownsCenter && !restore) return true;

    /* An application/scene can take over either component independently.
     * Restore only the pieces still ours, then stop fitting this window if
     * another owner intervened. Otherwise the next pass could silently
     * replace an authored center after restoring our scale to identity. */
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    if(ownsTransform) {
        LC32NativeSetViewTransform(window, placement.originalTransform);
    }
    if(ownsCenter) LC32NativeSetViewCenter(window, placement.originalCenter);
    [CATransaction commit];
    if(!ownsTransform || !ownsCenter) {
        placement.yielded = true;
        LC32SaveRootlessWindowPlacement(window, placement);
    } else {
        objc_setAssociatedObject(window, LC32LegacyRootlessWindowPlacementKey,
            nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    return false;
}

void LC32FitRootlessWindowPlacement(UIWindow *window, CALayer *layer) {
    /* Do not resize the guest window: its local 480x320 bounds and every
     * locked 320x480 drawable must survive. Moving/scaling the native window
     * also keeps UIKit hit-testing aligned with the visible content, unlike
     * drawing enlarged sublayers beyond the original window hit region. */
    const CGRect bounds = layer.bounds;
    const CGPoint anchor = layer.anchorPoint;
    if(LC32ObjectUsesGuestClass(window) || !window.windowScene ||
            !CGRectEqualToRect(bounds, CGRectMake(
                0, 0, LC32GuestPhoneCanvasLongEdge(), LC32GuestPhoneCanvasShortEdge())) ||
            !CGPointEqualToPoint(anchor, CGPointMake(0.5, 0.5))) {
        LC32ReconcileRootlessWindowPlacement(window, layer, true);
        return;
    }
    LC32LegacyRootlessWindowPlacement placement;
    const bool hasPlacement = LC32ReadRootlessWindowPlacement(window, placement);
    if(hasPlacement && placement.yielded) return;
    const CGAffineTransform current = LC32NativeViewTransform(window);
    if(!hasPlacement && !CGAffineTransformIsIdentity(current)) return;
    const CGPoint center = LC32NativeViewCenter(window);
    const CGRect viewport = LC32LegacyViewportInView(window, window);
    /* The window can reach landscape before its scene/source space settles.
     * Do not claim placement ownership in that provisional portrait space:
     * UIKit's subsequent ordinary recenter is not an application takeover. */
    if(!(viewport.size.width > viewport.size.height) ||
            !(viewport.size.height > 0) || !isfinite(viewport.size.width) ||
            !isfinite(viewport.size.height)) return;
    /* Coordinate conversion removes our existing scale. Put the viewport
     * back into the native parent space before fitting, so repeated passes
     * neither compound nor cancel the previous placement. */
    const CGFloat scale = MIN(viewport.size.width / bounds.size.width,
                              viewport.size.height / bounds.size.height) *
        current.a;
    const CGPoint targetCenter = {
        center.x + (CGRectGetMidX(viewport) - CGRectGetMidX(bounds)) * current.a,
        center.y + (CGRectGetMidY(viewport) - CGRectGetMidY(bounds)) * current.d,
    };
    if(!(scale > 0) || !isfinite(scale) || !isfinite(targetCenter.x) ||
            !isfinite(targetCenter.y)) return;
    const CGAffineTransform target = CGAffineTransformMakeScale(scale, scale);
    if(!hasPlacement && CGAffineTransformEqualToTransform(current, target) &&
            CGPointEqualToPoint(center, targetCenter)) return;
    if(!hasPlacement) {
        placement.originalTransform = current;
        placement.originalCenter = center;
        placement.yielded = false;
    }
    placement.appliedTransform = target;
    placement.appliedCenter = targetCenter;
    LC32SaveRootlessWindowPlacement(window, placement);
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    if(!CGAffineTransformEqualToTransform(current, target)) {
        LC32NativeSetViewTransform(window, target);
    }
    if(!CGPointEqualToPoint(center, targetCenter)) {
        LC32NativeSetViewCenter(window, targetCenter);
    }
    [CATransaction commit];
}

/* With native legacy rotation, iOS 3/4 phone games (Starfront) that never
 * install a root controller keep their window at the 320x480 guest screen
 * size. UIKit now only quarter-turns windows that it rotates for a root
 * controller, so this window would sit unrotated in a corner of the
 * landscape scene. Do what the old compositor did and turn the whole native
 * window: its portrait drawable, touch coordinates and any presented
 * controller (which UIKit counter-rotates for the scene) stay intact. */
bool LC32LegacyWindowHasQuarterTurnAncestor(CALayer *windowLayer) {
    unsigned remainingLayers = 32;
    for(CALayer *layer = windowLayer.superlayer; layer && remainingLayers--;
            layer = layer.superlayer) {
        if(!CATransform3DIsIdentity(layer.transform) &&
                LC32TransformIsQuarterTurn(layer.transform)) return true;
    }
    return false;
}

/* Whether the window's ancestors together swap its axes (a net quarter
 * turn), unlike LC32LegacyWindowHasQuarterTurnAncestor, which also counts a
 * half turn or two turns that cancel out. */
bool LC32LegacyWindowAncestorRotation(CALayer *windowLayer, CGFloat &angle) {
    CGAffineTransform total = CGAffineTransformIdentity;
    unsigned remainingLayers = 32;
    for(CALayer *layer = windowLayer.superlayer; layer && remainingLayers--;
            layer = layer.superlayer) {
        if(!CATransform3DIsAffine(layer.transform)) return false;
        total = CGAffineTransformConcat(total,
            CATransform3DGetAffineTransform(layer.transform));
    }
    if(!(hypot(total.a, total.b) > 0)) return false;
    angle = atan2(total.b, total.a);
    return true;
}

bool LC32LegacyWindowAncestorsSwapAxes(CALayer *windowLayer) {
    CGFloat angle;
    return LC32LegacyWindowAncestorRotation(windowLayer, angle) &&
        fabs(sin(angle)) > 0.5;
}

/* A landscape-only rootless phone game launched while the device is held
 * upright (the normal case from LiveContainer's portrait UI). Turning the
 * scene to landscape for it leaves UIKit's legacy window layers portrait-sized
 * and the system then routes touches unrotated (clamped to the landscape
 * height), so taps land in the wrong place. Do what iPhone OS did instead:
 * keep the scene portrait and show the game's sideways portrait drawable
 * scaled to the screen; the guest still reports its landscape status-bar
 * orientation and converts its portrait touches itself. Decided once, from
 * the scene orientation when the window's policy is first applied. */
enum class LC32PortraitHostState { Undecided, Hosted, NotHosted };
/* Atomic: the main queue can leave hosting mid-run
 * (LC32LeavePortraitHostForLandscapeDevice) while guest threads read it
 * through the status-bar hooks. */
std::atomic<LC32PortraitHostState> LC32PortraitHostedLandscape{
    LC32PortraitHostState::Undecided};

bool LC32WindowHasGuestPortraitCanvasSize(CALayer *windowLayer) {
    const CGRect bounds = windowLayer.bounds;
    constexpr CGFloat epsilon = 0.5;
    return fabs(bounds.size.width - LC32GuestPhoneCanvasShortEdge()) < epsilon &&
        fabs(bounds.size.height - LC32GuestPhoneCanvasLongEdge()) < epsilon;
}

bool LC32WindowIsPortraitHostedLandscape(UIWindow *window) {
    return LC32PortraitHostedLandscape == LC32PortraitHostState::Hosted &&
        LC32WindowUsesRootlessPhoneCanvas(window) &&
        LC32WindowHasGuestPortraitCanvasSize(LC32NativeViewLayer(window));
}

/* The other two shapes a landscape phone game's portrait drawable takes under
 * native legacy rotation: a rootless renderer in a native-size window, fitted
 * by a scale-only sublayer transform (9mm), or an adopted root controller kept
 * as a portrait canvas in the compatibility container (Grabatron). Both are
 * upright in their window once UIKit no longer turns it for a landscape scene,
 * so hosting them only needs the portrait scene. */
bool LC32WindowUsesPortraitPhoneCanvas(
        UIWindow *window, bool installingDirectRoot = false) {
    if(LC32WindowUsesRootlessPhoneCanvas(window, installingDirectRoot))
        return true;
    LC32LegacyIPadContainerController *container =
        window && window.guest_selfOrNull
            ? LC32LegacyContainerForWindow(window) : nil;
    /* A turned 480x320 root canvas (Zenonia 2/4) is hosted the same way:
     * UIKit still quarter-turns the root for the landscape status bar. */
    return container && (container.geometryMode ==
            LC32LegacyIPadGeometryModePreservePhonePortraitCanvas ||
         container.geometryMode ==
            LC32LegacyIPadGeometryModePreservePhoneLandscapeCanvas) &&
        LC32GetGuestExecutableSDKVersion() < 0x80000 &&
        LC32GuestUsesFixedLandscapePhoneCanvas();
}

bool LC32WindowIsPortraitHosted(UIWindow *window) {
    return LC32PortraitHostedLandscape == LC32PortraitHostState::Hosted &&
        LC32WindowUsesPortraitPhoneCanvas(window);
}

extern "C" bool LC32UIKitGuestFixedCanvasDeviceOrientation(
    UIDeviceOrientation *orientation);
extern "C" bool LC32UIKitGuestFixedCanvasFollowsRootPolicy(void);
UIDeviceOrientation LC32SceneDeviceOrientation(UIWindowScene *scene);

/* Modern Combat 4 (SDK 7.1, fixed 568 canvas, lists Portrait and both
 * landscape sides) draws for its launch side whatever the device does (see
 * LC32UIKitGuestFixedCanvasDeviceOrientation); a sideways launch turns the
 * whole window to either landscape side. Hosting it upright is only needed
 * while the phone is upright: once it is actually held sideways, let the
 * scene follow and leave hosting for that turned window (see
 * LC32LeavePortraitHostForLandscapeDevice). Modern Combat 3 on the same
 * canvas (LC32_ASPECT=original) leaves hosting the same way; its window then
 * follows the scene side (LC32FitLegacyDirectWindowLayers). */
bool LC32PortraitHostFollowsLandscapeDevice(UIWindow *window) {
    if(@available(iOS 16.0, *)) {
    } else {
        return false;
    }
    return LC32WindowIsPortraitHostedLandscape(window) &&
        LC32UIKitGuestFixedCanvasFollowsRootPolicy() &&
        (LC32GuestInterfacePolicy().declaredOrientations &
            UIInterfaceOrientationMaskLandscape) ==
                UIInterfaceOrientationMaskLandscape;
}

/* The phone was turned sideways after an upright launch and the scene
 * followed (LC32PortraitHostFollowsLandscapeDevice). The touch problem that
 * hosting avoids only exists while the device is upright, so from here on
 * the window is placed like a sideways launch: turned and filling the
 * landscape scene, on either side, and kept landscape. */
bool LC32LeavePortraitHostForLandscapeDevice(UIWindow *window) {
    if(!LC32PortraitHostFollowsLandscapeDevice(window)) return false;
    UIWindowScene *scene = window.windowScene;
    if(!scene || !UIInterfaceOrientationIsLandscape(scene.interfaceOrientation) ||
            !UIDeviceOrientationIsLandscape(
                LC32SceneDeviceOrientation(scene))) return false;
    LC32PortraitHostedLandscape = LC32PortraitHostState::NotHosted;
    fprintf(stderr, "LC32: portrait-hosted game follows the phone to "
        "landscape (io=%ld); window turned like a sideways launch\n",
        (long)scene.interfaceOrientation);
    UIViewController *root = LC32NativeWindowRootViewController(window);
    [root setNeedsStatusBarAppearanceUpdate];
    if(@available(iOS 16.0, *))
        [root setNeedsUpdateOfSupportedInterfaceOrientations];
    return true;
}

/* While hosted, the root allows landscape only when the phone is held
 * sideways (LC32PortraitHostDeviceIsSideways), so nothing presented can turn
 * the scene under an upright phone. UIKit hands FrontBoard a new mask only
 * when asked, so ask on every device turn. */
bool LC32PortraitHostDeviceIsSideways(UIWindow *window) {
    return UIDeviceOrientationIsLandscape(
            LC32SceneDeviceOrientation(window.windowScene)) ||
        UIDeviceOrientationIsLandscape(UIDevice.currentDevice.orientation);
}

void LC32ScheduleRootlessWindowLayerLayout(UIWindow *window);

void LC32WatchPortraitHostDeviceTurns(UIWindow *window) {
    static bool installed;
    if(installed || !LC32PortraitHostFollowsLandscapeDevice(window)) return;
    installed = true;
    UIWindow *target = window;
    [NSNotificationCenter.defaultCenter
        addObserverForName:UIDeviceOrientationDidChangeNotification
        object:nil queue:NSOperationQueue.mainQueue
        usingBlock:^(NSNotification *) {
            if(!LC32PortraitHostFollowsLandscapeDevice(target)) return;
            if(@available(iOS 16.0, *)) {
                [LC32NativeWindowRootViewController(target)
                    setNeedsUpdateOfSupportedInterfaceOrientations];
            }
            /* A scene that is already on the side the phone turned to (an
             * upright launch whose portrait request was refused) changes no
             * geometry, so the scene observer never sees this turn. Check
             * once FrontBoard has the new device side. */
            dispatch_async(dispatch_get_main_queue(), ^{
                if(LC32LeavePortraitHostForLandscapeDevice(target))
                    LC32ScheduleRootlessWindowLayerLayout(target);
            });
        }];
}

/* The device side FrontBoard reports to the scene (it honors the rotation
 * lock); UIDevice only learns it once orientation tracking has started. */
UIDeviceOrientation LC32SceneDeviceOrientation(UIWindowScene *scene) {
    @try {
        SEL fbsSceneSelector = sel_registerName("_FBSScene");
        id fbsScene = [scene respondsToSelector:fbsSceneSelector]
            ? ((id (*)(id, SEL))objc_msgSend)(scene, fbsSceneSelector) : nil;
        id settings = [fbsScene respondsToSelector:@selector(settings)]
            ? ((id (*)(id, SEL))objc_msgSend)(fbsScene, @selector(settings))
            : nil;
        SEL deviceSelector = sel_registerName("deviceOrientation");
        if([settings respondsToSelector:deviceSelector]) {
            const NSInteger orientation = ((NSInteger (*)(id, SEL))
                objc_msgSend)(settings, deviceSelector);
            if(orientation >= UIDeviceOrientationPortrait &&
                    orientation <= UIDeviceOrientationLandscapeRight) {
                return (UIDeviceOrientation)orientation;
            }
        }
    } @catch(id) {
    }
    return UIDevice.currentDevice.orientation;
}

void LC32DecidePortraitHostedLandscape(UIWindow *window,
                                       UIInterfaceOrientation current,
                                       bool installingDirectRoot = false) {
    if(LC32PortraitHostedLandscape != LC32PortraitHostState::Undecided ||
            !LC32MaskForInterfaceOrientation(current) ||
            !LC32WindowUsesPortraitPhoneCanvas(window, installingDirectRoot))
        return;
    /* A rootless window sized like the guest screen is turned as a whole
     * (Starfront); one already resized to the scene is the 9mm shape. */
    const bool rootless =
        LC32WindowUsesRootlessPhoneCanvas(window, installingDirectRoot);
    const CGRect windowBounds = LC32NativeViewLayer(window).bounds;
    if(rootless && !LC32WindowHasGuestPortraitCanvasSize(
            LC32NativeViewLayer(window)) &&
            !(windowBounds.size.height > windowBounds.size.width &&
              windowBounds.size.width > LC32GuestPhoneCanvasShortEdge() + 0.5)) return;
    const LC32GuestUIKitPolicy &policy = LC32GuestInterfacePolicy();
    /* The system routes touches by the device's (lock-aware) orientation,
     * not by the scene's: a landscape-only guest plist can start the scene
     * landscape on an upright phone and taps are still delivered portrait.
     * Use the scene's side only while the device has no upright/sideways
     * reading (flat, unknown). */
    const UIDeviceOrientation device =
        LC32SceneDeviceOrientation(window.windowScene);
    const bool uprightDevice = UIDeviceOrientationIsPortrait(device) ||
        (!UIDeviceOrientationIsLandscape(device) &&
         UIInterfaceOrientationIsPortrait(current));
    /* The fixed phone canvas is a landscape screen whatever else the plist
     * lists (Modern Combat 4 also names Portrait). */
    UIInterfaceOrientationMask declared = policy.declaredOrientations;
    if(LC32GuestUsesFixedLandscapePhoneCanvas() &&
            (declared & UIInterfaceOrientationMaskLandscape))
        declared &= UIInterfaceOrientationMaskLandscape;
    const bool hosted = LC32NativeLegacyRotationEnabled() && uprightDevice &&
        !(declared & (UIInterfaceOrientationMaskPortrait |
            UIInterfaceOrientationMaskPortraitUpsideDown));
    LC32PortraitHostedLandscape = hosted ? LC32PortraitHostState::Hosted
                                         : LC32PortraitHostState::NotHosted;
    /* Keeps a hosted canvas container's (or hidden direct root's) scene
     * portrait under presented landscape-only controllers
     * (LC32WindowSupportedOrientationsConsultingApp). */
    if(hosted && (!rootless || [objc_getAssociatedObject(
            window, LC32HideLegacyDirectGuestWindowRootKey) boolValue]))
        LC32InstallLegacyPortraitWindowMask();
}

/* The landscape side a hosted legacy window was last turned to while its
 * scene stayed portrait (LegacyRotation.mm announces that turn to the guest);
 * 0 until the phone is first turned to the other side. */
std::atomic<long> LC32PortraitHostedTurnedSide{0};

extern "C" void LC32UIKitPortraitHostedSideChanged(
        UIInterfaceOrientation side) {
    if(!UIInterfaceOrientationIsLandscape(side)) return;
    LC32PortraitHostedTurnedSide.store(side);
    if(!pthread_main_np()) return;
    for(UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if(![scene isKindOfClass:UIWindowScene.class]) continue;
        for(UIWindow *window in ((UIWindowScene *)scene).windows) {
            LC32LegacyIPadContainerController *container =
                LC32LegacyContainerForWindow(window);
            if(container && container.isViewLoaded) {
                [container fitGuestContentForViewport:container.view.bounds
                    hostOrientation:UIInterfaceOrientationUnknown];
            }
        }
    }
}

/* The side the guest draws its sideways canvas for: its launch side
 * (UIInterfaceOrientation), not whatever side a transient landscape scene
 * settled on before it was turned back to portrait, until the phone turns
 * the hosted window to the other side (Alien Space Retro). */
UIInterfaceOrientation LC32PortraitHostedLandscapeSide(void) {
    const UIInterfaceOrientation turned =
        (UIInterfaceOrientation)LC32PortraitHostedTurnedSide.load();
    if(UIInterfaceOrientationIsLandscape(turned)) return turned;
    const LC32GuestUIKitPolicy &policy = LC32GuestInterfacePolicy();
    if(UIInterfaceOrientationIsLandscape(policy.preferredOrientation)) {
        return policy.preferredOrientation;
    }
    return (policy.declaredOrientations &
            UIInterfaceOrientationMaskLandscapeRight) ||
        !(policy.declaredOrientations &
            UIInterfaceOrientationMaskLandscapeLeft)
        ? UIInterfaceOrientationLandscapeRight
        : UIInterfaceOrientationLandscapeLeft;
}

/* The landscape area the turned window must cover, in its superlayer's
 * coordinates. When the device itself is portrait and the scene was turned to
 * landscape for the guest (the usual case on a phone held upright at launch,
 * or when the scene geometry request is refused), UIKit's legacy rotation
 * leaves the window transform layers at their portrait size while the scene
 * is presented landscape: the layer origin is the landscape screen's corner
 * and its long edge runs along x. */
bool LC32TurnedRootlessWindowViewport(UIWindow *window, CALayer *windowLayer,
                                      CGRect &viewport) {
    const CGRect parent = windowLayer.superlayer.bounds;
    if(parent.size.width > parent.size.height) {
        viewport = parent;
        return true;
    }
    UIWindowScene *scene = window.windowScene;
    if(!scene || !UIInterfaceOrientationIsLandscape(
            scene.interfaceOrientation)) return false;
    const CGRect sceneBounds = scene.coordinateSpace.bounds;
    if(!(sceneBounds.size.width > sceneBounds.size.height) ||
            fabs(sceneBounds.size.width - parent.size.height) > 0.5 ||
            fabs(sceneBounds.size.height - parent.size.width) > 0.5) {
        return false;
    }
    viewport = CGRectMake(parent.origin.x, parent.origin.y,
                          parent.size.height, parent.size.width);
    return true;
}

/* The 9mm shape: a rootless window UIKit already resized to the portrait
 * scene (while a guest root was installed) rather than the guest screen. */
bool LC32WindowHasScenePortraitSize(UIWindow *window, CALayer *windowLayer) {
    UIWindowScene *scene = window.windowScene;
    if(!scene || !windowLayer) return false;
    const CGSize sceneSize = scene.coordinateSpace.bounds.size;
    const CGSize size = windowLayer.bounds.size;
    constexpr CGFloat epsilon = 0.5;
    return size.height > size.width && size.width > LC32GuestPhoneCanvasShortEdge() + epsilon &&
        fabs(size.width - MIN(sceneSize.width, sceneSize.height)) < epsilon &&
        fabs(size.height - MAX(sceneSize.width, sceneSize.height)) < epsilon;
}

bool LC32RootlessWindowNeedsTurnedPlacement(
        UIWindow *window, CALayer *windowLayer) {
    if(!windowLayer || LC32GuestWindowOverridesPlacement(window)) return false;
    if(LC32WindowIsPortraitHostedLandscape(window)) return true;
    CGRect viewport;
    /* A scene-sized window normally sits in transform layers UIKit
     * quarter-turned for the scene. UIKit rebuilds them unturned once the
     * phone turns (no guest controller is left to ask for the legacy
     * backing), so it then needs the same turn as a guest-sized one. */
    if(LC32WindowHasScenePortraitSize(window, windowLayer)) {
        return LC32TurnedRootlessWindowViewport(window, windowLayer, viewport) &&
            !LC32LegacyWindowAncestorsSwapAxes(windowLayer);
    }
    return LC32WindowHasGuestPortraitCanvasSize(windowLayer) &&
        LC32TurnedRootlessWindowViewport(window, windowLayer, viewport) &&
        !LC32LegacyWindowHasQuarterTurnAncestor(windowLayer);
}

void LC32FitTurnedRootlessWindowPlacement(
        UIWindow *window, CALayer *layer, UIInterfaceOrientation orientation) {
    CGFloat angle;
    const bool hosted = LC32WindowIsPortraitHostedLandscape(window);
    if(hosted) {
        angle = 0;
    } else if(orientation == UIInterfaceOrientationLandscapeLeft) {
        angle = M_PI_2;
    } else if(orientation == UIInterfaceOrientationLandscapeRight) {
        angle = -M_PI_2;
    } else {
        LC32ReconcileRootlessWindowPlacement(window, layer, true);
        return;
    }
    /* A scene-sized window can still sit in transform layers UIKit
     * quarter-turned for the scene side it had when a guest controller was
     * last installed (the logo movie). UIKit rebuilds them only when the
     * phone passes through portrait, not on a direct landscape flip (seen on
     * iOS 27 devices), so they keep the old side: turn the window by the
     * difference, a half turn or none. */
    CGFloat ancestorAngle = 0;
    const bool ancestorsTurned = !hosted &&
        LC32WindowHasScenePortraitSize(window, layer) &&
        LC32LegacyWindowAncestorRotation(layer, ancestorAngle) &&
        fabs(sin(ancestorAngle)) > 0.5;
    if(ancestorsTurned) {
        ancestorAngle = round(ancestorAngle / M_PI_2) * M_PI_2;
        angle = remainder(angle - ancestorAngle, 2 * M_PI);
        if(fabs(angle) < 0.01) {
            LC32ReconcileRootlessWindowPlacement(window, layer, true);
            return;
        }
    }
    LC32LegacyRootlessWindowPlacement placement;
    bool hasPlacement = LC32ReadRootlessWindowPlacement(window, placement);
    if(hasPlacement && placement.yielded && !hosted &&
            LC32WindowHasScenePortraitSize(window, layer) &&
            CGAffineTransformIsIdentity(LC32NativeViewTransform(window))) {
        /* UIKit re-centred or reset the window while it rebuilt its layers
         * (a movie root, a device turn). Nothing else turns this window, and
         * left as it is it stays sideways: own its placement again. */
        objc_setAssociatedObject(window, LC32LegacyRootlessWindowPlacementKey,
            nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        hasPlacement = false;
    }
    if(hasPlacement && placement.yielded) {
        static int remaining = 4;
        if(remaining > 0) {
            remaining--;
            fprintf(stderr, "LC32: rootless window turn for side %ld skipped "
                "(placement yielded)\n", (long)orientation);
        }
        return;
    }
    const CGAffineTransform current = LC32NativeViewTransform(window);
    if(!hasPlacement && !CGAffineTransformIsIdentity(current)) return;
    const CGPoint center = LC32NativeViewCenter(window);
    /* The window's center lives in its superlayer (the scene transform
     * layer), which is unaffected by the window's own transform. */
    CGRect parent = layer.superlayer.bounds;
    if(hosted) {
        /* A scene that started landscape and was turned back to portrait
         * keeps landscape-sized window layers, while the screen now shows
         * them unrotated: fit to the scene's portrait bounds instead. */
        const CGRect sceneBounds = window.windowScene.coordinateSpace.bounds;
        if(sceneBounds.size.height > sceneBounds.size.width) {
            parent = CGRectMake(parent.origin.x, parent.origin.y,
                sceneBounds.size.width, sceneBounds.size.height);
        }
    } else if(!ancestorsTurned &&
            !LC32TurnedRootlessWindowViewport(window, layer, parent)) {
        return;
    }
    const CGRect bounds = layer.bounds;
    /* The ancestors' turn already swaps the axes; a half turn does not. */
    const CGFloat scale = hosted || ancestorsTurned
        ? MIN(parent.size.width / bounds.size.width,
              parent.size.height / bounds.size.height)
        : MIN(parent.size.width / bounds.size.height,
              parent.size.height / bounds.size.width);
    const CGPoint targetCenter = {CGRectGetMidX(parent), CGRectGetMidY(parent)};
    if(!(scale > 0) || !isfinite(scale)) return;
    const CGAffineTransform target = CGAffineTransformScale(
        CGAffineTransformMakeRotation(angle), scale, scale);
    if(!hasPlacement) {
        placement.originalTransform = current;
        placement.originalCenter = center;
        placement.yielded = false;
    }
    placement.appliedTransform = target;
    placement.appliedCenter = targetCenter;
    LC32SaveRootlessWindowPlacement(window, placement);
    if(!LC32TransformNearlyEquals(current, target)) {
        static int remaining = 40;
        if(remaining > 0) {
            remaining--;
            fprintf(stderr, "LC32: rootless window turned for side %ld "
                "(%.0fx%.0f, scale %.2f)\n", (long)orientation,
                bounds.size.width, bounds.size.height, scale);
        }
    }
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    if(!LC32TransformNearlyEquals(current, target)) {
        LC32NativeSetViewTransform(window, target);
    }
    if(!CGPointEqualToPoint(center, targetCenter)) {
        LC32NativeSetViewCenter(window, targetCenter);
    }
    [CATransaction commit];
}

/* A full-screen controller presented inside a turned rootless window (the
 * game's movie player) is laid out by UIKit's legacy window-controller
 * transition from scene geometry, which ignores the window's own turn and
 * puts it off-canvas. As old UIKit did, cover the window with a landscape
 * view, counter-rotated against the window's turn. Returns true when the view
 * is counter-turned (now or already). */
bool LC32FitPresentedViewInTurnedRootlessWindow(UIView *view) {
    UIWindow *window = LC32NativeViewWindow(view);
    UIView *container = LC32NativeViewSuperview(view);
    if(!window || !container || !LC32WindowUsesRootlessPhoneCanvas(window))
        return false;
    LC32LegacyRootlessWindowPlacement placement;
    const bool hasPlacement =
        LC32ReadRootlessWindowPlacement(window, placement) &&
        !placement.yielded;
    CALayer *windowLayer = LC32NativeViewLayer(window);
    NSValue *appliedSublayer = objc_getAssociatedObject(
        window, LC32LegacyDirectWindowAppliedSublayerTransformKey);
    bool sublayerScaled = false;
    if(appliedSublayer && windowLayer) {
        CATransform3D appliedTransform;
        [appliedSublayer getValue:&appliedTransform
                             size:sizeof(appliedTransform)];
        sublayerScaled = CATransform3DEqualToTransform(
            windowLayer.sublayerTransform, appliedTransform);
    }
    CGAffineTransform turn = CGAffineTransformIdentity;
    if(hasPlacement) {
        turn = placement.appliedTransform;
        if(!LC32TransformNearlyEquals(LC32NativeViewTransform(window), turn))
            return false;
    } else if(sublayerScaled &&
            LC32TransformNearlyEquals(LC32NativeViewTransform(window),
                CGAffineTransformIdentity)) {
        CGFloat ancestorAngle = 0;
        if(LC32LegacyWindowAncestorRotation(windowLayer, ancestorAngle) &&
                fabs(sin(ancestorAngle)) > 0.5) {
            turn = CGAffineTransformMakeRotation(ancestorAngle);
        } else if(LC32NativeViewBounds(window).size.height >
                LC32NativeViewBounds(window).size.width) {
            const UIInterfaceOrientation orientation =
                LC32WindowIsPortraitHostedLandscape(window)
                    ? LC32PortraitHostedLandscapeSide()
                    : LC32GuestInterfacePolicy().preferredOrientation;
            if(UIInterfaceOrientationIsLandscape(orientation)) {
                turn = CGAffineTransformMakeRotation(
                    orientation == UIInterfaceOrientationLandscapeLeft
                        ? M_PI_2 : -M_PI_2);
            }
        }
    } else {
        return false;
    }
    if(LC32WindowIsPortraitHostedLandscape(window)) {
        /* The window itself stays upright; turn the presentation as the
         * window would have been turned for the guest's landscape side. */
        const UIInterfaceOrientation orientation =
            LC32PortraitHostedLandscapeSide();
        turn = CGAffineTransformMakeRotation(
            orientation == UIInterfaceOrientationLandscapeLeft
                ? M_PI_2 : -M_PI_2);
    }
    if(fabs(turn.a) > 0.0001 || fabs(turn.d) > 0.0001) return false;
    UIResponder *next = view.nextResponder;
    if(![next isKindOfClass:UIViewController.class] ||
            !((UIViewController *)next).presentingViewController) return false;
    for(UIView *ancestor = container; ancestor && ancestor != window;
            ancestor = LC32NativeViewSuperview(ancestor)) {
        if(!LC32TransformNearlyEquals(LC32NativeViewTransform(ancestor),
                CGAffineTransformIdentity)) return false;
    }
    const CGFloat scale = hypot(turn.a, turn.b);
    if(!(scale > 0)) return false;
    const CGAffineTransform counterTurn = CGAffineTransformMake(
        turn.a / scale, -turn.b / scale, -turn.c / scale, turn.d / scale, 0, 0);
    const CGRect windowBounds = LC32NativeViewBounds(window);
    const CGRect canvasBounds =
        (sublayerScaled && windowBounds.size.height > windowBounds.size.width)
            ? CGRectMake(0, 0, LC32GuestPhoneCanvasShortEdge(),
                LC32GuestPhoneCanvasLongEdge())
            : windowBounds;
    const CGPoint center = [container convertPoint:CGPointMake(
            CGRectGetMidX(canvasBounds), CGRectGetMidY(canvasBounds))
        fromView:window];
    const CGRect bounds = CGRectMake(0, 0,
        canvasBounds.size.height, canvasBounds.size.width);
    const CGPoint childCenter =
        CGPointMake(CGRectGetMidX(bounds), CGRectGetMidY(bounds));
    /* The transition also leaves the presented content (AVPlayerView) offset
     * for the scene-sized frame; autoresizing keeps that offset. */
    constexpr UIViewAutoresizing fill =
        UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    auto fillsView = [&](UIView *child) {
        return !LC32ObjectUsesGuestClass(child) &&
            (LC32NativeViewAutoresizingMask(child) & fill) == fill &&
            LC32TransformNearlyEquals(LC32NativeViewTransform(child),
                CGAffineTransformIdentity);
    };
    auto samePoint = [](CGPoint a, CGPoint b) {
        return fabs(a.x - b.x) < 0.01 && fabs(a.y - b.y) < 0.01;
    };
    bool placed =
        LC32TransformNearlyEquals(LC32NativeViewTransform(view), counterTurn) &&
        CGRectEqualToRect(LC32NativeViewBounds(view), bounds) &&
        samePoint(LC32NativeViewCenter(view), center);
    for(UIView *child in placed ? view.subviews : nil) {
        if(fillsView(child) &&
                (!CGRectEqualToRect(LC32NativeViewBounds(child), bounds) ||
                 !samePoint(LC32NativeViewCenter(child), childCenter))) {
            placed = false;
        }
    }
    if(placed) return true;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    LC32NativeSetViewTransform(view, counterTurn);
    LC32NativeSetViewBounds(view, bounds);
    LC32NativeSetViewCenter(view, center);
    for(UIView *child in view.subviews) {
        if(!fillsView(child)) continue;
        LC32NativeSetViewBounds(child, bounds);
        LC32NativeSetViewCenter(child, childCenter);
    }
    [CATransaction commit];
    return true;
}

/* UIKit lays a presented view out from scene geometry again when the scene
 * turns: after a landscape flip during Modern Combat 4's logo, AVKit's
 * full-screen container kept our counter-turn but got the 874x402 scene size
 * inside the 320x568 canvas (enlarged, off-centre). The window refits after
 * a device turn or a movie put such views back. Only UIKit's own views are
 * searched; the game's views are left alone. */
void LC32FitPresentedViewsInTurnedRootlessWindow(UIView *view, int depth) {
    for(UIView *child in LC32NativeViewSubviews(view)) {
        if(LC32ObjectUsesGuestClass(child)) continue;
        UIResponder *next = child.nextResponder;
        if([next isKindOfClass:UIViewController.class] &&
                ((UIViewController *)next).presentingViewController) {
            /* Mid-transition the transition itself places it on completion. */
            UIViewController *presented = (UIViewController *)next;
            if(!presented.isBeingPresented && !presented.isBeingDismissed)
                LC32FitPresentedViewInTurnedRootlessWindow(child);
        } else if(depth < 3) {
            LC32FitPresentedViewsInTurnedRootlessWindow(child, depth + 1);
        }
    }
}

/* Landscape phone games that are not given the fixed phone canvas (Unity 3.x
 * universal builds such as Air Mail, which allow both landscape sides) put
 * their renderer straight into a screen-sized portrait window and never
 * install a root controller; the renderer turns itself inside that window.
 * iPhone OS showed such a window unrotated on the portrait panel. In a
 * landscape scene UIKit now leaves it unturned, so only a corner of it is
 * visible. Turn it at the layer above the window, as the old compositor did:
 * the guest's window and view geometry stay portrait (Unity sizes overlays
 * from window.frame) and touches still convert through the layer tree. */
const void *LC32FullScreenRootlessTurnKey = &LC32FullScreenRootlessTurnKey;
const void *LC32FullScreenRootlessObserverKey =
    &LC32FullScreenRootlessObserverKey;

/* On a device whose orientation the scene does not take over (held upright,
 * flat, or at launch from LiveContainer's portrait UI), UIKit presents the
 * turned landscape scene with portrait-sized window layers, and touches then
 * arrive unrotated (see LC32DecidePortraitHostedLandscape). There, do what
 * iPhone OS did on its portrait panel instead: keep the scene portrait, leave
 * the window upright and only turn the renderer's view for the guest's
 * landscape side; it shows the game sideways, as the player holds it. */
enum class LC32FullScreenRootlessShape {
    None, Turned, Hosted, Resync,
    /* UIKit quarter-turns an ancestor for the scene itself (after the phone
     * is turned to the other side): only the renderer's view needs turning. */
    NativeTurned,
};
const void *LC32FullScreenRootlessHostedKey = &LC32FullScreenRootlessHostedKey;
const void *LC32FullScreenRootlessResyncKey = &LC32FullScreenRootlessResyncKey;
const void *LC32FullScreenRootlessNativeResyncKey =
    &LC32FullScreenRootlessNativeResyncKey;

std::atomic<bool> LC32FullScreenRootlessHosting{false};

bool LC32WindowIsFullScreenRootlessHosted(UIWindow *window) {
    return window &&
        objc_getAssociatedObject(window, LC32FullScreenRootlessHostedKey);
}

LC32FullScreenRootlessShape LC32ClassifyFullScreenRootlessWindow(
        UIWindow *window, UIInterfaceOrientation &orientation) {
    using Shape = LC32FullScreenRootlessShape;
    if(!window || !window.guest_selfOrNull ||
            LC32GetGuestExecutableSDKVersion() >= 0x80000 ||
            !LC32NativeLegacyRotationEnabled() ||
            UIDevice.currentDevice.userInterfaceIdiom !=
                UIUserInterfaceIdiomPhone ||
            LC32GuestUsesFixedLandscapePhoneCanvas() ||
            LC32GuestNeedsLegacyIPadCanvas() ||
            LC32NativeWindowRootViewController(window)) return Shape::None;
    const UIInterfaceOrientationMask declared =
        LC32GuestInterfacePolicy().declaredOrientations;
    if(!(declared & UIInterfaceOrientationMaskLandscape) ||
            (declared & (UIInterfaceOrientationMaskPortrait |
                         UIInterfaceOrientationMaskPortraitUpsideDown)))
        return Shape::None;
    UIWindowScene *scene = window.windowScene;
    CALayer *layer = LC32NativeViewLayer(window);
    CALayer *parent = layer.superlayer;
    if(!scene || !parent || LC32ObjectUsesGuestClass(layer) ||
            !LC32TransformNearlyEquals(LC32NativeViewTransform(window),
                CGAffineTransformIdentity)) return Shape::None;
    if(LC32LegacyWindowHasQuarterTurnAncestor(layer)) {
        // Our own earlier turn is removed by the caller.
        if(!UIInterfaceOrientationIsLandscape(scene.interfaceOrientation) ||
                (!CATransform3DIsIdentity(parent.sublayerTransform) &&
                 !objc_getAssociatedObject(parent,
                    LC32FullScreenRootlessTurnKey)))
            return Shape::None;
        orientation = scene.interfaceOrientation;
        return Shape::NativeTurned;
    }
    const CGSize sceneSize = scene.coordinateSpace.bounds.size;
    const CGFloat shortEdge = MIN(sceneSize.width, sceneSize.height);
    const CGFloat longEdge = MAX(sceneSize.width, sceneSize.height);
    const CGSize size = layer.bounds.size;
    const CGSize parentSize = parent.bounds.size;
    constexpr CGFloat epsilon = 0.5;
    // A screen-sized portrait window.
    if(fabs(size.width - shortEdge) > epsilon ||
            fabs(size.height - longEdge) > epsilon) return Shape::None;
    const UIInterfaceOrientation sceneOrientation = scene.interfaceOrientation;
    const bool parentLandscape =
        fabs(parentSize.width - longEdge) < epsilon &&
        fabs(parentSize.height - shortEdge) < epsilon;
    const bool parentPortrait =
        fabs(parentSize.width - shortEdge) < epsilon &&
        fabs(parentSize.height - longEdge) < epsilon;
    /* Follow the scene, not the device reading (it is unknown or briefly
     * upright on a phone held sideways, and UIKit refuses a portrait scene
     * while a landscape-only movie is up): a portrait scene is hosted. */
    if(UIInterfaceOrientationIsPortrait(sceneOrientation)) {
        if(!parentPortrait) return Shape::None;
        orientation = LC32PortraitHostedLandscapeSide();
        return Shape::Hosted;
    }
    if(!UIInterfaceOrientationIsLandscape(sceneOrientation)) return Shape::None;
    orientation = sceneOrientation;
    if(parentLandscape) return Shape::Turned;
    /* Created while the scene was still portrait (LiveContainer's UI): UIKit
     * leaves a rootless window's transform layers portrait when the scene
     * turns, until the app is next activated. */
    return parentPortrait ? Shape::Resync : Shape::None;
}

/* fullScreen: called for a full-screen rootless window (the launch-turn
 * hold and the missed-turn repair apply only there, not to the fixed
 * portrait canvas, which shares the turn itself). */
void LC32RotateFullScreenRootlessController(
        UIWindow *window, UIInterfaceOrientation orientation,
        bool fullScreen = true, bool allowDuringLaunch = false);


// TEMP device diagnostics for the Air Mail/Starfront landscape report.
void LC32LogFullScreenRootlessState(UIWindow *window, const char *where) {
    static int remaining = 600;
    if(!window || remaining <= 0) return;
    remaining--;
    UIWindowScene *scene = window.windowScene;
    const UIInterfaceOrientationMask declared =
        LC32GuestInterfacePolicy().declaredOrientations;
    UIViewController *root = LC32NativeWindowRootViewController(window);
    fprintf(stderr, "LC32GEO %s win=%p cls=%s guest=%d sdk=%x legacyRot=%d "
        "fixedPhone=%d ipad=%d root=%s declared=%lx io=%ld dev=%ld "
        "sceneDev=%ld scene=(%.0fx%.0f) winTf=[%.2f %.2f]\n",
        where, window, object_getClassName(window),
        window.guest_selfOrNull ? 1 : 0, LC32GetGuestExecutableSDKVersion(),
        (int)LC32NativeLegacyRotationEnabled(),
        (int)LC32GuestUsesFixedLandscapePhoneCanvas(),
        (int)LC32GuestNeedsLegacyIPadCanvas(),
        root ? object_getClassName(root) : "nil", (unsigned long)declared,
        scene ? (long)scene.interfaceOrientation : -1L,
        (long)UIDevice.currentDevice.orientation,
        scene ? (long)LC32SceneDeviceOrientation(scene) : -1L,
        scene.coordinateSpace.bounds.size.width,
        scene.coordinateSpace.bounds.size.height,
        LC32NativeViewTransform(window).a, LC32NativeViewTransform(window).b);
    int depth = 0;
    for(CALayer *layer = LC32NativeViewLayer(window); layer && depth < 6;
            layer = layer.superlayer, depth++) {
        const CATransform3D t = layer.transform;
        const CATransform3D st = layer.sublayerTransform;
        fprintf(stderr, "LC32GEO   %d %s b=(%.0f,%.0f %.0fx%.0f) p=(%.0f,%.0f) "
            "tf=[%.2f %.2f %.2f %.2f] sub=[%.2f %.2f %.1f %.1f]\n", depth,
            object_getClassName(layer), layer.bounds.origin.x,
            layer.bounds.origin.y, layer.bounds.size.width,
            layer.bounds.size.height, layer.position.x, layer.position.y,
            t.m11, t.m12, t.m21, t.m22, st.m11, st.m12, st.m41, st.m42);
    }
    UIView *first = LC32NativeViewSubviews(window).firstObject;
    if(first) {
        const CGRect b = LC32NativeViewBounds(first);
        const CGAffineTransform t = LC32NativeViewTransform(first);
        fprintf(stderr, "LC32GEO   first=%s next=%s b=(%.0fx%.0f) tf=[%.2f %.2f]\n",
            object_getClassName(first),
            object_getClassName(first.nextResponder), b.size.width,
            b.size.height, t.a, t.b);
    }
}

/* TEMP device diagnostics (Air Mail: "only the top half shows the game after
 * holding the phone upright"): dump every scene window shortly after each
 * device orientation change, including the first subview's placement. */
void LC32LogDeviceRotationState(UIWindow *window, const char *where) {
    static int remaining = 80;
    if(!window || remaining <= 0) return;
    remaining--;
    UIWindowScene *scene = window.windowScene;
    const CGRect screen = UIScreen.mainScreen.bounds;
    fprintf(stderr, "LC32ROT %s dev=%ld io=%ld screen=(%.0fx%.0f) "
        "windows=%lu\n", where, (long)UIDevice.currentDevice.orientation,
        scene ? (long)scene.interfaceOrientation : -1L, screen.size.width,
        screen.size.height, (unsigned long)scene.windows.count);
    for(UIWindow *w in scene.windows) {
        LC32LogFullScreenRootlessState(w, where);
        for(UIView *view in LC32NativeViewSubviews(w)) {
            CALayer *layer = LC32NativeViewLayer(view);
            const CGRect frame = layer.frame;
            const CGAffineTransform t = LC32NativeViewTransform(view);
            fprintf(stderr, "LC32ROT   sub %s hidden=%d frame=(%.0f,%.0f %.0fx%.0f)"
                " center=(%.0f,%.0f) tf=[%.2f %.2f %.2f %.2f %.0f %.0f]\n",
                object_getClassName(view), (int)view.hidden, frame.origin.x,
                frame.origin.y, frame.size.width, frame.size.height,
                layer.position.x, layer.position.y, t.a, t.b, t.c, t.d,
                t.tx, t.ty);
        }
    }
}

void LC32FitFullScreenRootlessWindow(UIWindow *window);

/* UIKit can re-lay out the game window by itself without the scene turning
 * (on an iOS 27 device after the intro movie closed, while the scene had
 * turned landscape under a portrait launch): the window's layers become
 * portrait-sized under a quarter-turned root layer, our own landscape turn
 * stays on top, and the game shows sideways in a square at one end. No scene
 * geometry change reports it, so fit again whenever the device turns and
 * after a movie is dismissed; the fit then sees NativeTurned and drops ours. */
void LC32RefitFullScreenRootlessWindowLater(UIWindow *window,
                                            const char *why) {
    if(!window || !window.guest_selfOrNull) return;
    // The game's window lives as long as the process.
    UIWindow *target = window;
    for(int64_t delay : {(int64_t)150, (int64_t)1200}) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                delay * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
            LC32LogDeviceRotationState(target, why);
            LC32FitFullScreenRootlessWindow(target);
        });
    }
}

void LC32WatchDeviceRotationForDiagnostics(UIWindow *window) {
    static bool installed;
    if(installed || !window) return;
    installed = true;
    UIWindow *target = window;
    [NSNotificationCenter.defaultCenter
        addObserverForName:UIDeviceOrientationDidChangeNotification
        object:nil queue:NSOperationQueue.mainQueue
        usingBlock:^(NSNotification *) {
            LC32RefitFullScreenRootlessWindowLater(target, "devrot");
        }];
}

/* A rootless iPad-only main-nib game (Asphalt 6 HD) keeps its archived
 * 768x1024 window and draws into a 768x1024 EAGL surface, rotating in its
 * own projection. The classic-iPad container needs a guest root controller,
 * so on a phone this window was shown 1:1 in a corner of the scene. Present
 * it as the iPad compositor did: turn the portrait window for a landscape
 * scene and scale it into the scene at the layer above the window, keeping
 * every guest geometry (and touch conversion) in iPad points. */
const void *LC32RootlessIPadTransformKey = &LC32RootlessIPadTransformKey;
const void *LC32RootlessIPadResyncKey = &LC32RootlessIPadResyncKey;
const void *LC32RootlessIPadSideKey = &LC32RootlessIPadSideKey;

bool LC32WindowIsRootlessIPadCanvas(UIWindow *window) {
    if(!window || !window.guest_selfOrNull ||
            LC32GetGuestExecutableSDKVersion() >= 0x80000) return false;
    /* On an iPad the classic 768x1024 screen is shown the same way. */
    if(!LC32GuestUsesClassicIPadScreen() &&
            (!LC32GuestNeedsLegacyIPadCanvas() ||
             !LC32WindowNeedsLegacyIPadContainer(window))) return false;
    UIViewController *root = LC32NativeWindowRootViewController(window);
    if(root && ![root isKindOfClass:LC32LegacyWindowRootController.class])
        return false;
    CALayer *layer = LC32NativeViewLayer(window);
    const CGSize size = layer.bounds.size;
    constexpr CGFloat epsilon = 0.5;
    return layer && !LC32ObjectUsesGuestClass(layer) &&
        fabs(size.width - 768) < epsilon && fabs(size.height - 1024) < epsilon &&
        LC32TransformNearlyEquals(LC32NativeViewTransform(window),
            CGAffineTransformIdentity);
}

/* LegacyRotation.mm: a rootless guest window on the classic iPad screen keeps
 * the portrait bounds of an iPhone OS window in every orientation, and only
 * UIKit's root-layer turn shows it in a landscape scene. UIKit turns a window
 * that does not own its interface orientation only during an orientation
 * transaction (the launch); once the app's client orientation has followed
 * the device through portrait and back, it lays the layers out unturned for
 * the landscape scene, and Gangstar Rio's portrait canvas showed sideways on
 * one side of the screen. Such a window owns its orientation, as on iPhone OS. */
extern "C" bool LC32UIKitClassicIPadWindowOwnsOrientation(UIWindow *window) {
    if(!window || !window.guest_selfOrNull ||
            LC32GetGuestExecutableSDKVersion() >= 0x80000 ||
            !LC32GuestUsesClassicIPadScreen()) return false;
    UIViewController *root = LC32NativeWindowRootViewController(window);
    if(root && ![root isKindOfClass:LC32LegacyWindowRootController.class])
        return false;
    CALayer *layer = LC32NativeViewLayer(window);
    if(!layer || LC32ObjectUsesGuestClass(layer)) return false;
    /* Only the window UIKit sized to the portrait scene (the one
     * LC32FitClassicIPadSceneWindow scales). A 768x1024 canvas window
     * (Asphalt 6 HD's nib window) is placed by LC32FitRootlessIPadWindow
     * from UIKit's own layout and stays as it was. */
    const CGSize size = layer.bounds.size;
    const CGRect scene = LC32WindowSceneBounds(window);
    const CGFloat sceneShort = MIN(scene.size.width, scene.size.height);
    const CGFloat sceneLong = MAX(scene.size.width, scene.size.height);
    constexpr CGFloat epsilon = 0.5;
    return size.height > size.width &&
        fabs(size.width - sceneShort) < epsilon &&
        fabs(size.height - sceneLong) < epsilon &&
        !(fabs(size.width - 768) < epsilon &&
          fabs(size.height - 1024) < epsilon) &&
        LC32TransformNearlyEquals(LC32NativeViewTransform(window),
            CGAffineTransformIdentity);
}

/* A controller presented over such a window (Asphalt's intro movie, shown
 * from a controller whose view is embedded in the EAGLView) is laid out by
 * UIKit's legacy window-controller transition from the phone scene, so it
 * covered only a 402x874 corner of the iPad window. iPhone OS 3.2 covered the
 * whole 768x1024 window, turned for the interface orientation; with the
 * window turned for the scene, that is the counter-turn of our turn. */
extern "C" void LC32UIKitAttachRootlessIPadMovieTapSkip(UIView *view);

void LC32FitPresentedViewInRootlessIPadWindow(UIView *view) {
    UIWindow *window = LC32NativeViewWindow(view);
    UIView *container = LC32NativeViewSuperview(view);
    if(!window || !container || LC32ObjectUsesGuestClass(view) ||
            !LC32WindowIsRootlessIPadCanvas(window)) return;
    CALayer *parent = LC32NativeViewLayer(window).superlayer;
    NSValue *applied = objc_getAssociatedObject(
        parent, LC32RootlessIPadTransformKey);
    if(!applied) return;
    UIResponder *next = view.nextResponder;
    if(![next isKindOfClass:UIViewController.class] ||
            !((UIViewController *)next).presentingViewController) return;
    for(UIView *ancestor = container; ancestor && ancestor != window;
            ancestor = LC32NativeViewSuperview(ancestor)) {
        if(!LC32TransformNearlyEquals(LC32NativeViewTransform(ancestor),
                CGAffineTransformIdentity)) return;
    }
    LC32UIKitAttachRootlessIPadMovieTapSkip(view);
    CATransform3D turn;
    [applied getValue:&turn size:sizeof(turn)];
    const CGFloat scale = hypot(turn.m11, turn.m12);
    if(!(scale > 0)) return;
    const CGAffineTransform counterTurn = CGAffineTransformMake(
        turn.m11 / scale, -turn.m12 / scale, -turn.m21 / scale,
        turn.m22 / scale, 0, 0);
    const bool quarter = fabs(counterTurn.a) < 0.0001;
    const CGRect windowBounds = LC32NativeViewBounds(window);
    const CGPoint center = [container convertPoint:CGPointMake(
            CGRectGetMidX(windowBounds), CGRectGetMidY(windowBounds))
        fromView:window];
    const CGRect bounds = quarter
        ? CGRectMake(0, 0, windowBounds.size.height, windowBounds.size.width)
        : CGRectMake(0, 0, windowBounds.size.width, windowBounds.size.height);
    if(LC32TransformNearlyEquals(LC32NativeViewTransform(view), counterTurn) &&
            CGSizeEqualToSize(LC32NativeViewBounds(view).size, bounds.size) &&
            CGPointEqualToPoint(LC32NativeViewCenter(view), center)) return;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    LC32NativeSetViewTransform(view, counterTurn);
    LC32NativeSetViewBounds(view, bounds);
    LC32NativeSetViewCenter(view, center);
    // The transition leaves the content (AVPlayerView) offset; refill it.
    for(UIView *child in view.subviews) {
        if(LC32ObjectUsesGuestClass(child) ||
                !LC32TransformNearlyEquals(LC32NativeViewTransform(child),
                    CGAffineTransformIdentity)) continue;
        LC32NativeSetViewBounds(child, bounds);
        LC32NativeSetViewCenter(child,
            CGPointMake(CGRectGetMidX(bounds), CGRectGetMidY(bounds)));
    }
    [CATransaction commit];
    fprintf(stderr, "LC32: presented %s covers rootless iPad window\n",
        object_getClassName(next));
}

void LC32FitPresentedViewsInRootlessIPadWindow(UIView *view, int depth) {
    for(UIView *child in LC32NativeViewSubviews(view)) {
        UIResponder *next = child.nextResponder;
        if([next isKindOfClass:UIViewController.class] &&
                ((UIViewController *)next).presentingViewController) {
            LC32FitPresentedViewInRootlessIPadWindow(child);
        } else if(depth < 3) {
            LC32FitPresentedViewsInRootlessIPadWindow(child, depth + 1);
        }
    }
}

/* Undo the turn LC32FitRootlessIPadWindow put on the window's parent layer
 * (the window was 768x1024 then and has changed shape since). */
static void LC32ClearRootlessIPadParentTurn(UIWindow *window) {
    CALayer *parent = LC32NativeViewLayer(window).superlayer;
    NSValue *applied = parent ? objc_getAssociatedObject(
        parent, LC32RootlessIPadTransformKey) : nil;
    if(!applied) return;
    CATransform3D appliedTransform;
    [applied getValue:&appliedTransform size:sizeof(appliedTransform)];
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    if(CATransform3DEqualToTransform(parent.sublayerTransform,
            appliedTransform)) {
        parent.sublayerTransform = CATransform3DIdentity;
    }
    [CATransaction commit];
    objc_setAssociatedObject(parent, LC32RootlessIPadTransformKey, nil,
        OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

/* On an iPad host UIKit resizes a rootless guest window that once had a
 * root controller (9mm's loading controller) to the portrait scene and turns
 * it the iOS 6 way, while the game keeps drawing its 768x1024 iPad screen at
 * the window's origin. Scale the window's content so that 768x1024 region
 * fills the window, centred; the window itself stays UIKit's.
 * A window with a guest root controller (Zuma's Revenge HD) gets the same
 * scale, and its root view keeps the classic screen's size at the window
 * origin: UIKit sizes it to the scene-sized window, so the game would draw
 * its 1024x768 screen into a corner of a larger drawable. At the origin,
 * window coordinates (window-space touches included) stay the guest's
 * 768x1024 window space, as for a rootless window. Returns false
 * when the window is not such a window. */
static bool LC32TransformIsQuarterTurn(CGAffineTransform transform);
static id LC32SettledFullScreenPresentedController(UIView *child);
static bool LC32SizeMatchesWindow(CGSize size, CGSize window);
/* The canvas size this fit gave a root view, so leaving the fit can return
 * that view to the window's size unless something else resized it since. */
const void *LC32ClassicIPadRootCanvasKey = &LC32ClassicIPadRootCanvasKey;
/* The window-derived size LC32RestoreClassicIPadRootView gave a client view
 * during a transient non-classic resize (e.g. iPadOS app-switch snapshot), so
 * a view without autoresizing is recognised again when the classic fit resumes. */
const void *LC32ClassicIPadRestoredSizeKey = &LC32ClassicIPadRestoredSizeKey;
/* `resized`: a held window client view (LC32IsClassicIPadWindowClientView)
 * whose own autoresizing already applied the window's size change to its
 * canvas size; it goes back to the window's size all the same. */
static void LC32RestoreClassicIPadRootView(UIView *view, CGSize windowSize,
                                           bool resized = false) {
    NSValue *canvas = objc_getAssociatedObject(view,
        LC32ClassicIPadRootCanvasKey);
    if(!canvas) return;
    const CGSize held = canvas.CGSizeValue; // clearing the key frees the value
    objc_setAssociatedObject(view, LC32ClassicIPadRootCanvasKey, nil,
        OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    if(!resized && !CGSizeEqualToSize(LC32NativeViewBounds(view).size,
                                      held)) return;
    /* Swapped axes (any translation aside) keep the window's swapped size. */
    const CGAffineTransform turn = LC32NativeViewTransform(view);
    const bool swapped = fabs(turn.a) < 0.01 && fabs(turn.d) < 0.01 &&
        fabs(turn.b) > 0.01;
    const CGSize size = swapped
        ? CGSizeMake(windowSize.height, windowSize.width) : windowSize;
    LC32NativeSetViewBounds(view, CGRectMake(0, 0, size.width, size.height));
    LC32NativeSetViewCenter(view,
        CGPointMake(windowSize.width / 2, windowSize.height / 2));
    objc_setAssociatedObject(view, LC32ClassicIPadRestoredSizeKey,
        [NSValue valueWithCGSize:size], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    fprintf(stderr, "LC32: classic iPad root view %s back to %.0fx%.0f\n",
        object_getClassName(view), size.width, size.height);
}
/* A view controller's view that the app added straight to a rootless
 * window (N.O.V.A. 2 HD's MPMoviePlayerViewController view). UIKit makes
 * that controller the window's rotation client and turns its view for the
 * scene-sized window (and the view's autoresizing grows it with the
 * window), so in the scaled classic screen the movie would cover 1.33x the
 * screen, off centre. Such a view, sized by UIKit to the window (or held
 * by this fit already), keeps the classic screen like a root view. */
static bool LC32IsClassicIPadWindowClientView(UIView *view, CGSize windowSize) {
    using ObjectGetter = id (*)(id, SEL);
    static ObjectGetter nextResponder = reinterpret_cast<ObjectGetter>(
        class_getMethodImplementation(UIView.class, @selector(nextResponder)));
    static ObjectGetter presenting = reinterpret_cast<ObjectGetter>(
        class_getMethodImplementation(UIViewController.class,
            @selector(presentingViewController)));
    id owner = view ? nextResponder(view, @selector(nextResponder)) : nil;
    if(!owner || !LC32ClassIsUIViewController(object_getClass(owner)) ||
            [owner isKindOfClass:LC32LegacyWindowRootController.class] ||
            [owner isKindOfClass:LC32LegacyIPadContainerController.class] ||
            presenting(owner, @selector(presentingViewController))) {
        return false;
    }
    const CGAffineTransform turn = LC32NativeViewTransform(view);
    if(!LC32TransformIsQuarterTurn(turn) &&
            !LC32TransformNearlyEquals(turn, CGAffineTransformIdentity)) {
        return false;
    }
    const CGSize bounds = LC32NativeViewBounds(view).size;
    constexpr CGFloat epsilon = 0.5;
    /* Held already (or still at the size LC32RestoreClassicIPadRootView gave
     * it on a transient non-classic window resize): only while it keeps that
     * size (either way round); a size the app gave it since is the app's. */
    auto matchesSize = [&](CGSize target) {
        return (fabs(bounds.width - target.width) < epsilon &&
                fabs(bounds.height - target.height) < epsilon) ||
               (fabs(bounds.width - target.height) < epsilon &&
                fabs(bounds.height - target.width) < epsilon);
    };
    if(NSValue *held = objc_getAssociatedObject(view,
            LC32ClassicIPadRootCanvasKey)) {
        if(matchesSize(held.CGSizeValue)) return true;
    }
    if(NSValue *restored = objc_getAssociatedObject(view,
            LC32ClassicIPadRestoredSizeKey)) {
        if(matchesSize(restored.CGSizeValue)) return true;
    }
    return matchesSize(windowSize);
}

/* A landscape-only LC32GameProfileLandscapeGLRoot game (RAGE HD). */
static bool LC32GuestIsLandscapeGLRootGame(void) {
    return LC32GameProfileLandscapeGLRoot() &&
        !(LC32GuestInterfacePolicy().declaredOrientations &
          (UIInterfaceOrientationMaskPortrait |
           UIInterfaceOrientationMaskPortraitUpsideDown));
}

/* RAGE HD adds its landscape-only controller's EAGLView to a rootless window
 * and allocates its only framebuffer a few seconds later, while the intro
 * movie covers it. iPhone OS had turned that view to 1024x768 by then; current
 * UIKit turns it only when the movie is dismissed, so the drawable kept a
 * portrait (or twice autoresized, 682x1708) size and every menu touch was
 * scaled against the wrong picture. Per game, like the phone canvas rule in
 * LC32LegacyPhoneCanvasGeometryMode. Whatever size UIKit gave the view, it is
 * the classic screen's. */
static bool LC32IsClassicIPadLandscapeGLRoot(UIView *view) {
    if(!LC32GuestIsLandscapeGLRootGame()) return false;
    static Class eaglLayerClass = NSClassFromString(@"CAEAGLLayer");
    if(![LC32NativeViewLayer(view) isKindOfClass:eaglLayerClass]) return false;
    using ObjectGetter = id (*)(id, SEL);
    static ObjectGetter nextResponder = reinterpret_cast<ObjectGetter>(
        class_getMethodImplementation(UIView.class, @selector(nextResponder)));
    id owner = nextResponder(view, @selector(nextResponder));
    if(!owner || !LC32ClassIsUIViewController(object_getClass(owner)))
        return false;
    const CGAffineTransform turn = LC32NativeViewTransform(view);
    return LC32TransformIsQuarterTurn(turn) ||
        LC32TransformNearlyEquals(turn, CGAffineTransformIdentity);
}

/* UIKit's own accessors: a guest window may override them. */
static void LC32BlackenWindowBackground(UIWindow *window) {
    using Getter = UIColor *(*)(id, SEL);
    using Setter = void (*)(id, SEL, UIColor *);
    static Getter getter = reinterpret_cast<Getter>(
        class_getMethodImplementation(UIWindow.class,
                                      @selector(backgroundColor)));
    static Setter setter = reinterpret_cast<Setter>(
        class_getMethodImplementation(UIWindow.class,
                                      @selector(setBackgroundColor:)));
    UIColor *black = UIColor.blackColor;
    if([getter(window, @selector(backgroundColor)) isEqual:black]) return;
    setter(window, @selector(setBackgroundColor:), black);
}

/* Turns a landscape view of the portrait window upright on `side`. */
static void LC32TurnClassicIPadViewForSide(UIView *view,
                                           UIInterfaceOrientation side) {
    if(!UIInterfaceOrientationIsLandscape(side)) return;
    const CGAffineTransform turn = side == UIInterfaceOrientationLandscapeLeft
        ? CGAffineTransformMake(0, -1, 1, 0, 0, 0)
        : CGAffineTransformMake(0, 1, -1, 0, 0, 0);
    if(!LC32TransformNearlyEquals(LC32NativeViewTransform(view), turn))
        LC32NativeSetViewTransform(view, turn);
}

/* Upright on the landscape side the window is shown for; on an upright iPad
 * the side the game declares, as iPhone OS launched it. */
static void LC32TurnClassicIPadLandscapeGLRoot(UIView *view,
                                               UIInterfaceOrientation side) {
    if(UIInterfaceOrientationIsLandscape(side)) {
        LC32TurnClassicIPadViewForSide(view, side);
    } else if(!LC32TransformIsQuarterTurn(LC32NativeViewTransform(view))) {
        LC32TurnClassicIPadViewForSide(view,
            LC32GuestInterfacePolicy().preferredOrientation);
    }
}

/* The same root in a window that is the classic screen itself (a 768x1024
 * iPad, where LC32FitClassicIPadSceneWindow has nothing to scale). */
static void LC32FitClassicIPadLandscapeGLRootInCanvas(UIWindow *window) {
    if(!LC32GuestUsesClassicIPadScreen() || !LC32GuestIsLandscapeGLRootGame())
        return;
    UIWindowScene *scene = window.windowScene;
    for(UIView *child in LC32NativeViewSubviews(window)) {
        if(!LC32IsClassicIPadLandscapeGLRoot(child)) continue;
        LC32TurnClassicIPadLandscapeGLRoot(child, scene
            ? scene.interfaceOrientation : UIInterfaceOrientationUnknown);
        if(!CGSizeEqualToSize(LC32NativeViewBounds(child).size,
                              CGSizeMake(1024, 768))) {
            LC32NativeSetViewBounds(child, CGRectMake(0, 0, 1024, 768));
        }
        if(!CGPointEqualToPoint(LC32NativeViewCenter(child),
                                CGPointMake(384, 512))) {
            LC32NativeSetViewCenter(child, CGPointMake(384, 512));
        }
    }
}

/* UIKit's own keyboard windows (UITextEffectsWindow and its
 * UIRemoteKeyboardWindow subclass) lay the keyboard out for the real
 * screen. Once the app has touched one it has a guest wrapper too, and
 * fitting it as a classic screen (PvZ2's name prompt) scaled it and held
 * its UIInputSetContainerView at 1024x768: the keyboard never showed. */
static bool LC32IsKeyboardWindow(UIWindow *window) {
    static Class textEffects = NSClassFromString(@"UITextEffectsWindow");
    return textEffects && [window isKindOfClass:textEffects];
}

static bool LC32FitClassicIPadSceneWindow(UIWindow *window) {
    if(!window || !window.guest_selfOrNull ||
            !LC32GuestUsesClassicIPadScreen() ||
            LC32GetGuestExecutableSDKVersion() >= 0x80000 ||
            LC32IsKeyboardWindow(window)) return false;
    CALayer *layer = LC32NativeViewLayer(window);
    if(!layer || LC32ObjectUsesGuestClass(layer)) return false;
    UIViewController *root = LC32NativeWindowRootViewController(window);
    const CGSize size = layer.bounds.size;
    constexpr CGFloat epsilon = 0.5;
    const bool canvasSized = fabs(size.width - 768) < epsilon &&
        fabs(size.height - 1024) < epsilon;
    const bool rootless = !root ||
        [root isKindOfClass:LC32LegacyWindowRootController.class];
    /* The guest root controller's view, sized by UIKit to the window
     * (upright, or quarter-turned with the window's swapped size). */
    UIView *directRoot = nil;
    if(!rootless &&
            ![root isKindOfClass:LC32LegacyIPadContainerController.class] &&
            LC32NativeViewIfLoaded(root, &directRoot) && directRoot &&
            LC32NativeViewSuperview(directRoot) != window) {
        directRoot = nil;
    }
    const CGAffineTransform rootTurn = directRoot
        ? LC32NativeViewTransform(directRoot) : CGAffineTransformIdentity;
    const bool rootQuarter = LC32TransformIsQuarterTurn(rootTurn);
    UIView *rootView = directRoot && (rootQuarter ||
        LC32TransformNearlyEquals(rootTurn, CGAffineTransformIdentity))
        ? directRoot : nil;
    NSValue *applied = objc_getAssociatedObject(
        window, LC32ClassicIPadContentScaleKey);
    CATransform3D target = CATransform3DIdentity;
    /* The window UIKit sized to the portrait scene (larger than the canvas
     * on most iPads, smaller on an iPad mini 6's 744x1133). */
    const CGRect sceneBounds = LC32WindowSceneBounds(window);
    const CGFloat sceneShort = MIN(sceneBounds.size.width,
                                   sceneBounds.size.height);
    const CGFloat sceneLong = MAX(sceneBounds.size.width,
                                  sceneBounds.size.height);
    const bool wanted = (rootless || rootView) && !canvasSized &&
        size.height > size.width &&
        fabs(size.width - sceneShort) < epsilon &&
        fabs(size.height - sceneLong) < epsilon &&
        LC32TransformNearlyEquals(LC32NativeViewTransform(window),
            CGAffineTransformIdentity);
    if(wanted) {
        /* A 12.9-inch iPad is 1024x1366 points, a fraction off 4:3: fitting
         * the short edge left a pixel column of the window's background on
         * each side (white in RAGE HD). Cover the screen when that cuts off
         * less than a point. */
        const CGFloat fitScale = MIN(size.width / 768, size.height / 1024);
        const CGFloat coverScale = MAX(size.width / 768, size.height / 1024);
        const CGFloat scale = (coverScale - fitScale) * 1024 < 1
            ? coverScale : fitScale;
        /* The game draws for the portrait window of an iPad held at the
         * scene's side (9mm flips its own picture when the device turns).
         * UIKit keeps the quarter turn it gave the window for the launch
         * side when the scene flips straight to the other landscape side,
         * leaving the window upside down; add the missing half turn. */
        CGFloat extra = 0;
        CGFloat ancestorAngle = 0;
        /* The landscape side a quarter-turned window is now shown for. */
        UIInterfaceOrientation turnedSide = UIInterfaceOrientationUnknown;
        UIWindowScene *scene = window.windowScene;
        if(scene && LC32LegacyWindowAncestorRotation(layer, ancestorAngle)) {
            CGFloat sceneAngle = NAN;
            switch(scene.interfaceOrientation) {
                case UIInterfaceOrientationLandscapeRight:
                    sceneAngle = -M_PI_2; break;
                case UIInterfaceOrientationLandscapeLeft:
                    sceneAngle = M_PI_2; break;
                default: break;
            }
            if(isfinite(sceneAngle) && fabs(sin(ancestorAngle)) > 0.5) {
                turnedSide = scene.interfaceOrientation;
                if(cos(sceneAngle - ancestorAngle) < -0.5) extra = M_PI;
            }
        }
        /* sublayerTransform maps about the layer's anchor (its centre):
         * the canvas centre (384,512) must land on the window centre. */
        const CGPoint anchor = {
            layer.bounds.origin.x + layer.anchorPoint.x * size.width,
            layer.bounds.origin.y + layer.anchorPoint.y * size.height,
        };
        const CGPoint canvasMid = CGPointMake(384, 512);
        auto holdCanvas = [&](UIView *view, bool quarter) {
            const CGSize canvas = quarter ? CGSizeMake(1024, 768)
                                          : CGSizeMake(768, 1024);
            if(!CGSizeEqualToSize(LC32NativeViewBounds(view).size,
                                  canvas)) {
                LC32NativeSetViewBounds(view,
                    CGRectMake(0, 0, canvas.width, canvas.height));
                fprintf(stderr, "LC32: classic iPad root view %s kept at "
                    "%.0fx%.0f in window %.0fx%.0f\n",
                    object_getClassName(view), canvas.width,
                    canvas.height, size.width, size.height);
            }
            /* Upright or quarter-turned, its frame is then the canvas. */
            if(!CGPointEqualToPoint(LC32NativeViewCenter(view), canvasMid)) {
                LC32NativeSetViewCenter(view, canvasMid);
            }
            objc_setAssociatedObject(view, LC32ClassicIPadRootCanvasKey,
                [NSValue valueWithCGSize:canvas],
                OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            objc_setAssociatedObject(view, LC32ClassicIPadRestoredSizeKey, nil,
                OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        };
        if(rootView) holdCanvas(rootView, rootQuarter);
        /* A landscape game's root still upright: its launch turn may be
         * missing (LegacyRotation.mm decides). */
        if(rootView && !rootQuarter)
            LC32NativeLegacyRotationFinishClassicIPadLaunchTurn(window);
        /* A controller presented full screen: UIKit sizes its view to the
         * scene-sized window and places it through the content scale, so
         * RAGE HD's intro movie showed cropped in the top right corner. It
         * covers the classic screen; a size the app gave it since (RAGE's
         * 1024x786) stays, centred where UIKit put it on iPhone OS. Rootless
         * windows only: UIKit takes a root controller's view off its window
         * for such a presentation, which ends this fit (and its scale). */
        auto fitPresented = [&](UIView *child, id presented) {
            const CGAffineTransform turn = LC32NativeViewTransform(child);
            bool quarter = LC32TransformIsQuarterTurn(turn);
            if(!quarter && !LC32TransformNearlyEquals(turn,
                    CGAffineTransformIdentity)) return;
            /* Presented on an upright iPad: sideways like the game's own
             * root, since RAGE sizes its tap-to-skip overlay from the turned
             * movie view. */
            if(!quarter && LC32GuestIsLandscapeGLRootGame()) {
                LC32TurnClassicIPadViewForSide(child,
                    LC32GuestInterfacePolicy().preferredOrientation);
                quarter = LC32TransformIsQuarterTurn(
                    LC32NativeViewTransform(child));
            }
            /* UIKit leaves it turned for the old side when the scene goes to
             * the other one, which showed the movie upside down. */
            if(quarter) LC32TurnClassicIPadViewForSide(child, turnedSide);
            const CGSize shown = LC32NativeViewBounds(child).size;
            NSValue *held = objc_getAssociatedObject(child,
                LC32ClassicIPadRootCanvasKey);
            if(LC32SizeMatchesWindow(shown, size) ||
                    (held && LC32SizeMatchesWindow(shown, held.CGSizeValue))) {
                holdCanvas(child, quarter);
                return;
            }
            if(held) objc_setAssociatedObject(child,
                LC32ClassicIPadRootCanvasKey, nil,
                OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            if(quarter && !CGPointEqualToPoint(LC32NativeViewCenter(child),
                                               canvasMid)) {
                LC32NativeSetViewCenter(child, canvasMid);
                fprintf(stderr, "LC32: presented %s centred on the classic "
                    "iPad screen\n", object_getClassName(presented));
            }
        };
        if(rootless) {
            /* Bars beside the canvas on an iPad that is not 4:3 show the
             * window, white in RAGE HD's nib; its GL root or movie covers
             * the canvas itself. */
            if(LC32GuestIsLandscapeGLRootGame())
                LC32BlackenWindowBackground(window);
            for(UIView *child in LC32NativeViewSubviews(window)) {
                if(id presented =
                        LC32SettledFullScreenPresentedController(child)) {
                    fitPresented(child, presented);
                    continue;
                }
                if(LC32IsClassicIPadLandscapeGLRoot(child)) {
                    LC32TurnClassicIPadLandscapeGLRoot(child, turnedSide);
                    holdCanvas(child, true);
                    continue;
                }
                if(!LC32IsClassicIPadWindowClientView(child, size)) {
                    /* The app resized a held view: it is the app's again. */
                    objc_setAssociatedObject(child,
                        LC32ClassicIPadRootCanvasKey, nil,
                        OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                    objc_setAssociatedObject(child,
                        LC32ClassicIPadRestoredSizeKey, nil,
                        OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                    continue;
                }
                holdCanvas(child, LC32TransformIsQuarterTurn(
                    LC32NativeViewTransform(child)));
            }
            /* iPhone OS turned a rootless window's rotation client (Alien
             * Space Retro's MainViewController) to the declared side. */
            LC32NativeLegacyRotationFinishClassicIPadLaunchTurn(window);
        }
        CGAffineTransform affine = CGAffineTransformScale(
            CGAffineTransformMakeRotation(extra), scale, scale);
        const CGPoint offset = CGPointApplyAffineTransform(
            CGPointMake(anchor.x - canvasMid.x, anchor.y - canvasMid.y),
            affine);
        affine.tx = offset.x + (CGRectGetMidX(layer.bounds) - anchor.x);
        affine.ty = offset.y + (CGRectGetMidY(layer.bounds) - anchor.y);
        target = CATransform3DMakeAffineTransform(affine);
        LC32WatchDeviceRotationForDiagnostics(window);
    }
    if(!wanted && directRoot) LC32RestoreClassicIPadRootView(directRoot, size);
    if(!wanted && rootless && applied) {
        for(UIView *child in LC32NativeViewSubviews(window)) {
            if(child == directRoot) continue;
            LC32RestoreClassicIPadRootView(child, size, true);
        }
    }
    if(!wanted && !applied) return false;
    if(wanted) LC32ClearRootlessIPadParentTurn(window);
    if(!CATransform3DEqualToTransform(layer.sublayerTransform, target)) {
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        layer.sublayerTransform = target;
        [CATransaction commit];
        static int remaining = 20;
        if(remaining > 0) {
            remaining--;
            fprintf(stderr, "LC32: classic iPad content of window %.0fx%.0f "
                "scaled %.3f%s\n", size.width, size.height,
                wanted ? hypot(target.m11, target.m12) : 1.0,
                wanted && target.m11 < 0 ? ", half turn for the scene side"
                    : "");
        }
    }
    objc_setAssociatedObject(window, LC32ClassicIPadContentScaleKey,
        wanted ? [NSValue valueWithBytes:&target
                                 objCType:@encode(CATransform3D)] : nil,
        OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return wanted;
}

bool LC32FitRootlessIPadWindow(UIWindow *window);

/* LegacyIPadRootLayer.mm: after UIKit lays out or re-turns a window on an
 * iPad host, keep the classic iPad screen placed. */
/* LegacyIPadRootLayer.mm: after UIKit rebuilt a window's transform
 * layers for its current shape, give the root view that shape too. */
extern "C" void LC32UIKitRelayoutLegacyRootView(UIWindow *window) {
    UIViewController *root = LC32NativeWindowRootViewController(window);
    UIView *view = root.viewIfLoaded;
    if(!view || LC32NativeViewSuperview(view) != window) return;
    /* A classic iPad screen keeps its root view at 768x1024. */
    if(LC32FitClassicIPadSceneWindow(window)) {
        [view setNeedsLayout];
        [view layoutIfNeeded];
        return;
    }
    const CGRect bounds = LC32NativeViewBounds(window);
    /* UIKit's iOS 6 rotation turns the root view inside the portrait
     * window: a quarter-turned root has the window's swapped size. */
    const CGAffineTransform turn = LC32NativeViewTransform(view);
    const bool quarter = fabs(turn.a) < 0.01 && fabs(turn.d) < 0.01 &&
        fabs(fabs(turn.b) - 1) < 0.01;
    const bool upright = LC32TransformNearlyEquals(turn,
        CGAffineTransformIdentity);
    const CGSize wanted = quarter
        ? CGSizeMake(bounds.size.height, bounds.size.width) : bounds.size;
    if((quarter || upright) &&
            !CGSizeEqualToSize(LC32NativeViewBounds(view).size, wanted)) {
        LC32NativeSetViewBounds(view, CGRectMake(0, 0, wanted.width,
                                                 wanted.height));
        LC32NativeSetViewCenter(view, CGPointMake(CGRectGetMidX(bounds),
                                                  CGRectGetMidY(bounds)));
        fprintf(stderr, "LC32: root view of %.0fx%.0f window resized to "
            "%.0fx%.0f\n", bounds.size.width, bounds.size.height,
            wanted.width, wanted.height);
    }
    [view setNeedsLayout];
    [view layoutIfNeeded];
}

extern "C" void LC32UIKitFitClassicIPadWindow(UIWindow *window) {
    if(!window || !window.guest_selfOrNull ||
            !LC32GuestUsesClassicIPadScreen()) return;
    LC32FitRootlessIPadWindow(window);
}

/* LegacyRotation.mm keeps a classic window on its landscape side when UIKit
 * re-syncs it to the portrait scene (KeepsClassicIPadLandscapeSide), with a
 * forced update for that side instead. For a root window that update also
 * sizes the window to the scene; a rootless one (RAGE HD, Dungeon Defenders
 * 2) kept the size the app switcher's snapshot gave it (639x1366 on a
 * 12.9-inch iPad), so the game came back unscaled and cut off. Give it the
 * scene's size, as the update UIKit asked for would have. */
extern "C" void LC32UIKitRestoreClassicIPadWindowSize(UIWindow *window) {
    if(!window || !window.guest_selfOrNull ||
            !LC32GuestUsesClassicIPadScreen() || LC32IsKeyboardWindow(window))
        return;
    const CGRect scene = LC32WindowSceneBounds(window);
    const CGRect bounds = LC32NativeViewBounds(window);
    if(CGRectIsEmpty(scene) || CGSizeEqualToSize(bounds.size, scene.size))
        return;
    /* The snapshot changes only the width of the portrait scene. A window
     * the game sized itself is sized in the guest's 768x1024 points and so
     * has the scene's full height on no iPad bigger than that: left alone. */
    if(fabs(bounds.size.height - scene.size.height) > 0.5 ||
            scene.size.height <= scene.size.width) return;
    LC32NativeSetViewBounds(window, CGRectMake(bounds.origin.x,
        bounds.origin.y, scene.size.width, scene.size.height));
    LC32NativeSetViewCenter(window, CGPointMake(CGRectGetMidX(scene),
                                                CGRectGetMidY(scene)));
    static int remaining = 10;
    if(remaining > 0) {
        remaining--;
        fprintf(stderr, "LC32: classic iPad window %.0fx%.0f back to the "
            "scene's %.0fx%.0f\n", bounds.size.width, bounds.size.height,
            scene.size.width, scene.size.height);
    }
    LC32FitRootlessIPadWindow(window);
}

/* Returns false when the window is not such a canvas (callers continue). */
bool LC32FitRootlessIPadWindow(UIWindow *window) {
    if(LC32FitClassicIPadSceneWindow(window)) return true;
    if(!LC32WindowIsRootlessIPadCanvas(window)) return false;
    LC32FitClassicIPadLandscapeGLRootInCanvas(window);
    CALayer *layer = LC32NativeViewLayer(window);
    CALayer *parent = layer.superlayer;
    UIWindowScene *scene = window.windowScene;
    if(!parent || !scene) return true;
    NSValue *applied = objc_getAssociatedObject(
        parent, LC32RootlessIPadTransformKey);
    if(applied) {
        CATransform3D appliedTransform;
        [applied getValue:&appliedTransform size:sizeof(appliedTransform)];
        if(!CATransform3DEqualToTransform(
                parent.sublayerTransform, appliedTransform)) {
            objc_setAssociatedObject(parent, LC32RootlessIPadTransformKey,
                nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            return true;
        }
    } else if(!CATransform3DIsIdentity(parent.sublayerTransform)) {
        return true;
    }

    UIInterfaceOrientation orientation = scene.interfaceOrientation;
    const CGRect parentBounds = parent.bounds;
    const bool parentLandscape =
        parentBounds.size.width > parentBounds.size.height;
    if(UIInterfaceOrientationIsLandscape(orientation)) {
        objc_setAssociatedObject(window, LC32RootlessIPadSideKey,
            @(orientation), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    } else if(parentLandscape) {
        /* The scene briefly reads portrait while its layers are already
         * landscape (around the movie's presentation); keep the last side. */
        NSNumber *side = objc_getAssociatedObject(
            window, LC32RootlessIPadSideKey);
        const UIInterfaceOrientation preferred =
            LC32GuestInterfacePolicy().preferredOrientation;
        orientation = side ? (UIInterfaceOrientation)side.integerValue
            : UIInterfaceOrientationIsLandscape(preferred) ? preferred
            : UIInterfaceOrientationLandscapeRight;
    }
    CGFloat angle = 0;
    if(LC32LegacyWindowHasQuarterTurnAncestor(layer)) {
        /* UIKit already turns an ancestor for the scene; only scale, unless
         * it kept the launch side's turn after a flip to the other side
         * (see LC32FitClassicIPadSceneWindow). */
        CGFloat ancestorAngle = 0;
        const CGFloat sceneAngle =
            orientation == UIInterfaceOrientationLandscapeRight ? -M_PI_2 :
            orientation == UIInterfaceOrientationLandscapeLeft ? M_PI_2 : NAN;
        if(isfinite(sceneAngle) &&
                LC32LegacyWindowAncestorRotation(layer, ancestorAngle) &&
                cos(sceneAngle - ancestorAngle) < -0.5) {
            angle = M_PI;
        }
    } else if(UIInterfaceOrientationIsLandscape(orientation)) {
        if(!parentLandscape) {
            /* Created while the scene was portrait: UIKit leaves a rootless
             * window's transform layers portrait until it is asked again. */
            if(!objc_getAssociatedObject(window, LC32RootlessIPadResyncKey)) {
                objc_setAssociatedObject(window, LC32RootlessIPadResyncKey,
                    @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                SEL update = sel_registerName("_updateTransformLayer");
                if([window respondsToSelector:update]) {
                    ((void (*)(id, SEL))objc_msgSend)(window, update);
                }
                dispatch_async(dispatch_get_main_queue(), ^{
                    LC32FitRootlessIPadWindow(window);
                });
                return true;
            }
        } else {
            angle = orientation == UIInterfaceOrientationLandscapeLeft
                ? M_PI_2 : -M_PI_2;
        }
    }
    if(parentLandscape == UIInterfaceOrientationIsLandscape(orientation)) {
        objc_setAssociatedObject(window, LC32RootlessIPadResyncKey,
            nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    const CGSize windowSize = layer.bounds.size;
    const CGSize shownSize = fabs(sin(angle)) > 0.5
        ? CGSizeMake(windowSize.height, windowSize.width) : windowSize;
    const CGFloat scale = MIN(parentBounds.size.width / shownSize.width,
                              parentBounds.size.height / shownSize.height);
    if(!(scale > 0) || !isfinite(scale)) return true;
    /* sublayerTransform applies about the parent's anchor point: map the
     * window's center there, then move it onto the parent's center. */
    const CGPoint anchor = {
        parentBounds.origin.x +
            parent.anchorPoint.x * parentBounds.size.width,
        parentBounds.origin.y +
            parent.anchorPoint.y * parentBounds.size.height,
    };
    CGAffineTransform turn = CGAffineTransformScale(
        CGAffineTransformMakeRotation(angle), scale, scale);
    const CGPoint offset = CGPointApplyAffineTransform(CGPointMake(
        layer.position.x - anchor.x, layer.position.y - anchor.y), turn);
    turn.tx = CGRectGetMidX(parentBounds) - anchor.x - offset.x;
    turn.ty = CGRectGetMidY(parentBounds) - anchor.y - offset.y;
    const CATransform3D target = CATransform3DMakeAffineTransform(turn);
    if(!CATransform3DEqualToTransform(parent.sublayerTransform, target)) {
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        parent.sublayerTransform = target;
        [CATransaction commit];
        static int remaining = 40;
        if(remaining > 0) {
            remaining--;
            fprintf(stderr, "LC32: rootless iPad window fitted io=%ld "
                "parent=(%.0fx%.0f) angle=%.0f scale=%.3f\n", (long)orientation,
                parentBounds.size.width, parentBounds.size.height,
                angle * 180 / M_PI, scale);
        }
    }
    objc_setAssociatedObject(parent, LC32RootlessIPadTransformKey,
        [NSValue valueWithBytes:&target objCType:@encode(CATransform3D)],
        OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    LC32FitPresentedViewsInRootlessIPadWindow(window, 0);
    if(!objc_getAssociatedObject(scene, LC32FullScreenRootlessObserverKey)) {
        LC32FullScreenRootlessGeometryObserver *observer =
            [LC32FullScreenRootlessGeometryObserver new];
        observer.window = window;
        [scene addObserver:observer forKeyPath:@"effectiveGeometry"
                   options:0 context:nullptr];
        objc_setAssociatedObject(scene, LC32FullScreenRootlessObserverKey,
            observer, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
#if !__has_feature(objc_arc)
        [observer release];
#endif
    }
    return true;
}

extern "C" bool LC32UIKitGuestStatusBarOrientationIsCosmetic(
        UIWindow *guestKeyWindow);

/* A pre-iOS-6, portrait-only game window without a root controller never
 * rotated on iPhone OS (H.A.W.X. draws its landscape picture into the
 * portrait drawable and flips it from UIDevice.orientation itself). Without
 * a controller, current UIKit gives the scene LiveContainer's all-orientations
 * mask, so it turned with the phone under the portrait canvas. Neither the
 * application mask nor window autorotation queries change that; only the
 * top visible window's root controller does. Keep a transparent host window
 * that ignores touches above the game, whose controller allows portrait. */
extern "C" bool LC32WindowKeepsLegacyPortrait(UIWindow *window) {
    /* A fixed phone canvas turns with a landscape scene instead (see
     * LC32UIKitGuestFixedCanvasDeviceOrientation). */
    return [window isKindOfClass:UIWindow.class] && window.guest_selfOrNull &&
        !LC32GuestUsesFixedLandscapePhoneCanvas() &&
        LC32UIKitGuestStatusBarOrientationIsCosmetic(window);
}

}  // namespace

static void LC32RetireStaleLegacyPortraitAnchor(UIWindowScene *scene);

@interface LC32LegacyPortraitAnchorController : UIViewController
@end

@implementation LC32LegacyPortraitAnchorController
- (void)loadView {
    UIView *view = [[UIView alloc] initWithFrame:CGRectZero];
    view.backgroundColor = UIColor.clearColor;
    view.opaque = NO;
    view.userInteractionEnabled = NO;
    self.view = view;
#if !__has_feature(objc_arc)
    [view release];
#endif
}
- (UIInterfaceOrientationMask)supportedInterfaceOrientations {
    return UIInterfaceOrientationMaskPortrait;
}
- (UIInterfaceOrientation)preferredInterfaceOrientationForPresentation {
    return UIInterfaceOrientationPortrait;
}
- (BOOL)shouldAutorotate { return NO; }
- (BOOL)prefersStatusBarHidden {
    return LC32GuestInterfacePolicy().statusBarHidden;
}
@end

namespace {

/* The scene's orientation follows the key window. A rootless key window has
 * no controller, so UIKit derives its mask from the application (the guest
 * Info.plist), and a guest declaring portrait and landscape (Modern Combat 4)
 * let FrontBoard turn the scene with the phone before the anchor could pull
 * it back. Report portrait for that window itself; the application mask is
 * left alone so presented landscape controllers still find a common side. */
static IMP LC32OriginalWindowSupportedOrientationsConsultingApp;

/* Modern Combat 4's logo movie leaves AVKit's AVFullScreenViewController
 * presented on the synthetic root of its fixed-canvas window for the rest of
 * the run. It names no orientations, so UIKit falls back to the guest plist
 * (portrait and both landscape sides) and turned the scene with the phone:
 * portrait after a sideways launch (picture cropped), landscape under a
 * portrait-hosted window (picture sideways in a strip). Let the synthetic
 * root's policy decide for that window. Modern Combat 3 under
 * LC32_ASPECT=original has the same canvas and movie
 * (LC32UIKitGuestFixedCanvasFollowsRootPolicy). */
static bool LC32WindowFollowsFixedCanvasRootPolicy(
        UIWindow *window, UIViewController *&root) {
    if(![window isKindOfClass:UIWindow.class] || !window.guest_selfOrNull ||
            !LC32UIKitGuestFixedCanvasFollowsRootPolicy()) return false;
    root = LC32NativeWindowRootViewController(window);
    return [root isKindOfClass:LC32LegacyWindowRootController.class];
}

bool LC32ControllerIsMoviePlayer(UIViewController *controller);

/* Whether everything presented over this root is the game's own controller.
 * A native or movie presentation (Horn's and Time Tangle's intro movies,
 * MPMoviePlayerController's full-screen controller) still turns the scene to
 * landscape as before; held portrait, it played upside down. */
static bool LC32PresentationsAreGuestControllers(UIViewController *root) {
    using Getter = UIViewController *(*)(id, SEL);
    static const Getter presentedGetter = (Getter)class_getMethodImplementation(
        UIViewController.class, @selector(presentedViewController));
    static const Class avPlayer = NSClassFromString(@"AVPlayerViewController");
    unsigned depth = 0;
    for(UIViewController *controller =
                presentedGetter(root, @selector(presentedViewController));
            controller; controller = presentedGetter(controller,
                @selector(presentedViewController))) {
        if(++depth > 16 || !LC32ObjectUsesGuestClass(controller) ||
                LC32ControllerIsMoviePlayer(controller) ||
                (avPlayer && [controller isKindOfClass:avPlayer])) return false;
    }
    return true;
}

static UIInterfaceOrientationMask LC32WindowSupportedOrientationsConsultingApp(
        UIWindow *self, SEL cmd, BOOL consultApp) {
    const UIInterfaceOrientationMask mask =
        ((UIInterfaceOrientationMask (*)(id, SEL, BOOL))
            LC32OriginalWindowSupportedOrientationsConsultingApp)(
                self, cmd, consultApp);
    /* A hosted canvas container stays portrait whatever is presented over
     * it. Battleship Craft presents landscape-only navigation controllers
     * full screen from its landscape canvas: the scene turned under the
     * portrait window, leaving the presented view with the quarter turn and
     * portrait bounds the legacy presentation had given it, off centre and
     * squeezed until the phone was turned a few times. */
    UIViewController *hostedRoot =
        [self isKindOfClass:UIWindow.class] && self.guest_selfOrNull &&
            LC32WindowIsPortraitHosted(self)
        ? LC32NativeWindowRootViewController(self) : nil;
    const bool hostedHiddenDirectRoot =
        hostedRoot && [objc_getAssociatedObject(
            self, LC32HideLegacyDirectGuestWindowRootKey) boolValue];
    const bool hostedCanvasRoot =
        [hostedRoot isKindOfClass:LC32LegacyIPadContainerController.class] ||
        hostedHiddenDirectRoot;
    if(hostedCanvasRoot &&
            !(hostedHiddenDirectRoot &&
              LC32PortraitHostFollowsLandscapeDevice(self) &&
              LC32PortraitHostDeviceIsSideways(self)) &&
            LC32PresentationsAreGuestControllers(hostedRoot)) {
        /* Not the container's own answer: a full-screen presentation takes
         * its view out of the window, and it then no longer sees itself
         * hosted. */
        return UIInterfaceOrientationMaskPortrait;
    }
    UIViewController *fixedCanvasRoot = nil;
    if(LC32WindowFollowsFixedCanvasRootPolicy(self, fixedCanvasRoot)) {
        const UIInterfaceOrientationMask policy =
            [fixedCanvasRoot supportedInterfaceOrientations];
        if(!policy) return mask;
        /* While hosted the root alone decides: a presented landscape-only
         * controller must not turn the scene under an upright phone. */
        if(LC32WindowIsPortraitHosted(self)) return policy;
        const UIInterfaceOrientationMask common = mask & policy;
        return common ? common : policy;
    }
    if(!(mask & UIInterfaceOrientationMaskPortrait) ||
            !LC32WindowKeepsLegacyPortrait(self)) return mask;
    return UIInterfaceOrientationMaskPortrait;
}

static void LC32InstallLegacyPortraitWindowMask(void) {
    static bool installed;
    if(installed) return;
    installed = true;
    Method method = class_getInstanceMethod(UIWindow.class,
        sel_registerName("_supportedInterfaceOrientationsConsultingApp:"));
    if(!method) {
        fprintf(stderr, "LC32: no UIWindow orientation-mask method; the "
            "portrait anchor alone keeps the legacy scene portrait\n");
        return;
    }
    LC32OriginalWindowSupportedOrientationsConsultingApp =
        method_setImplementation(method,
            (IMP)LC32WindowSupportedOrientationsConsultingApp);
}

/* One anchor per scene (UIKit.mm is non-ARC: the tables are retained once),
 * and the guest window it currently stands in for. */
static NSMapTable<UIWindowScene *, UIWindow *> *LC32LegacyPortraitAnchors(void) {
    static NSMapTable<UIWindowScene *, UIWindow *> *anchors;
    if(!anchors) {
        anchors = [NSMapTable weakToStrongObjectsMapTable];
#if !__has_feature(objc_arc)
        [anchors retain];
#endif
    }
    return anchors;
}

static NSMapTable<UIWindowScene *, UIWindow *> *
LC32LegacyPortraitAnchorOwners(void) {
    static NSMapTable<UIWindowScene *, UIWindow *> *owners;
    if(!owners) {
        owners = [NSMapTable weakToWeakObjectsMapTable];
#if !__has_feature(objc_arc)
        [owners retain];
#endif
    }
    return owners;
}

/* UIKit read the game window's mask when the window was shown, before
 * LC32InstallLegacyPortraitWindowMask could answer, and asks again only
 * through a root controller. Where that window and not the anchor speaks for
 * the scene (Zenonia 3), the system kept the old mask with both landscape
 * sides, and turned the scene under the portrait canvas when the player came
 * back to the game with the phone held sideways. */
static void LC32RefreshLegacyPortraitWindowMask(UIWindow *window) {
    static SEL update =
        sel_registerName("_updateOrientationPreferencesAnimated:");
    if([UIWindow instancesRespondToSelector:update])
        ((void (*)(id, SEL, BOOL))objc_msgSend)(window, update, NO);
}

static void LC32InstallLegacyPortraitAnchor(UIWindow *window) {
    UIWindowScene *scene = window.windowScene;
    if(!scene) return;
    LC32InstallLegacyPortraitWindowMask();
    NSMapTable<UIWindowScene *, UIWindow *> *anchors =
        LC32LegacyPortraitAnchors();
    const bool newOwner =
        [LC32LegacyPortraitAnchorOwners() objectForKey:scene] != window;
    [LC32LegacyPortraitAnchorOwners() setObject:window forKey:scene];
    UIWindow *existing = [anchors objectForKey:scene];
    if(existing) {
        if(existing.hidden) {
            existing.hidden = NO;
            if(@available(iOS 16.0, *))
                [existing.rootViewController
                    setNeedsUpdateOfSupportedInterfaceOrientations];
            fprintf(stderr, "LC32: portrait anchor window restored\n");
        }
        if(newOwner) LC32RefreshLegacyPortraitWindowMask(window);
        return;
    }
    UIWindow *anchor = [[UIWindow alloc] initWithWindowScene:scene];
    anchor.windowLevel = UIWindowLevelNormal + 5;
    anchor.backgroundColor = UIColor.clearColor;
    anchor.opaque = NO;
    anchor.userInteractionEnabled = NO;
    UIViewController *controller =
        [[LC32LegacyPortraitAnchorController alloc] initWithNibName:nil
                                                             bundle:nil];
    anchor.rootViewController = controller;
    anchor.hidden = NO;
    [anchors setObject:anchor forKey:scene];
    if(@available(iOS 16.0, *))
        [controller setNeedsUpdateOfSupportedInterfaceOrientations];
    LC32RefreshLegacyPortraitWindowMask(window);
    fprintf(stderr, "LC32: portrait anchor window installed for a "
        "portrait-only rootless legacy window\n");
#if !__has_feature(objc_arc)
    [controller release];
    [anchor release];
#endif
}

/* Install the anchor, and if the scene is already landscape (the phone was
 * held sideways at launch), ask for portrait back. */
static void LC32RestoreLegacyPortraitScene(UIWindow *window) {
    UIWindowScene *scene = window.windowScene;
    if(!LC32WindowKeepsLegacyPortrait(window)) {
        // The window the anchor stands in for may have gained a root.
        if(scene && [LC32LegacyPortraitAnchorOwners() objectForKey:scene] ==
                window)
            LC32RetireStaleLegacyPortraitAnchor(scene);
        return;
    }
    LC32InstallLegacyPortraitAnchor(window);
    if(!scene || !UIInterfaceOrientationIsLandscape(scene.interfaceOrientation))
        return;
    if(@available(iOS 16.0, *)) {
        fprintf(stderr, "LC32: portrait-only legacy window in a landscape "
            "scene (%ld); requesting portrait\n",
            (long)scene.interfaceOrientation);
        UIWindowSceneGeometryPreferencesIOS *preferences =
            [[UIWindowSceneGeometryPreferencesIOS alloc]
                initWithInterfaceOrientations:UIInterfaceOrientationMaskPortrait];
        [scene requestGeometryUpdateWithPreferences:preferences
            errorHandler:^(NSError *error) {
                fprintf(stderr, "LC32: portrait request failed: %s\n",
                    error.localizedDescription.UTF8String ?: "?");
            }];
#if !__has_feature(objc_arc)
        [preferences release];
#endif
    }
}

}  // namespace

/* The anchor stands in for a guest window that iPhone OS never rotated. When
 * that window later gets a rotating root controller of its own (installed
 * after the anchor went up) or goes away, the guest's controller decides the
 * scene again: hide the anchor rather than pin the scene to portrait. */
static void LC32RetireStaleLegacyPortraitAnchor(UIWindowScene *scene) {
    UIWindow *anchor = scene ? [LC32LegacyPortraitAnchors() objectForKey:scene]
                             : nil;
    if(!anchor || anchor.hidden) return;
    UIWindow *owner = [LC32LegacyPortraitAnchorOwners() objectForKey:scene];
    if(owner && owner.windowScene == scene &&
            LC32WindowKeepsLegacyPortrait(owner)) return;
    anchor.hidden = YES;
    fprintf(stderr, "LC32: portrait anchor window retired (%s)\n",
        owner ? "guest window is no longer a portrait-only rootless window"
              : "guest window is gone");
    UIViewController *root =
        owner ? LC32NativeWindowRootViewController(owner) : nil;
    if(@available(iOS 16.0, *))
        [root setNeedsUpdateOfSupportedInterfaceOrientations];
}

#if LC32_UIKIT_COMPATIBILITY
extern "C" void LC32GuestNoteWindowRootControllerChanged(UIWindow *window);
#endif

/* LegacyRotation.mm's -[UIWindow setRootViewController:] hook: a root
 * installed after the anchor went up decides the scene from now on. */
extern "C" void LC32UIKitWindowRootControllerChanged(UIWindow *window) {
#if LC32_UIKIT_COMPATIBILITY
    LC32GuestNoteWindowRootControllerChanged(window);
#endif
    UIWindowScene *scene = window.windowScene;
    if(!scene ||
            [LC32LegacyPortraitAnchorOwners() objectForKey:scene] != window)
        return;
    dispatch_async(dispatch_get_main_queue(), ^{
        LC32RetireStaleLegacyPortraitAnchor(scene);
    });
}

/* LegacyRotation.mm, after UIKit told a window its scene's orientation. UIKit
 * hands that on to the window's rotation client, and a rootless window has
 * none: started with the phone held sideways, it stayed a landscape window
 * after the scene went back to portrait (LC32RestoreLegacyPortraitScene). Its
 * old layers happened to show it in the right place until the player left the
 * game and came back; UIKit then rebuilt them with the quarter turn between
 * the two orientations, and the picture stood turned and cut off at one end
 * (H.A.W.X, Modern Conflict). Zenonia 3, whose controller we turn inside the
 * canvas (no client either), showed that from the start when its scene went
 * back to portrait only after its launch work. Record the side the scene
 * really has, which is how an upright launch leaves the window. An iOS 6/7
 * game's controller may still get its first turn from LegacyRotation.mm's
 * UpdateWindow, which compares with the window's side: leave those alone. */
extern "C" void LC32UIKitSyncLegacyPortraitWindow(
        UIWindow *window, bool hasController) {
    UIWindowScene *scene = pthread_main_np() ? window.windowScene : nil;
    if(!scene || scene.interfaceOrientation != UIInterfaceOrientationPortrait ||
            LC32GuestUsesClassicIPadScreen() ||
            (hasController && LC32GetGuestExecutableSDKVersion() >= 0x60000) ||
            !LC32WindowKeepsLegacyPortrait(window)) return;
    static SEL get = sel_registerName("_windowInterfaceOrientation");
    static SEL set = sel_registerName("_setWindowInterfaceOrientation:");
    static SEL client = sel_registerName("_delegateViewController");
    static SEL update = sel_registerName("_updateTransformLayer");
    for(SEL selector : {get, set, client, update})
        if(![UIWindow instancesRespondToSelector:selector]) return;
    const UIInterfaceOrientation stale =
        ((UIInterfaceOrientation (*)(id, SEL))objc_msgSend)(window, get);
    if(!UIInterfaceOrientationIsLandscape(stale) ||
            ((id (*)(id, SEL))objc_msgSend)(window, client)) return;
    // The picture does not move: no part of the scene's turn to animate.
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    ((void (*)(id, SEL, UIInterfaceOrientation))objc_msgSend)(
        window, set, UIInterfaceOrientationPortrait);
    ((void (*)(id, SEL))objc_msgSend)(window, update);
    [CATransaction commit];
    fprintf(stderr, "LC32: portrait-only rootless window follows its scene "
        "back to portrait (was %ld)\n", (long)stale);
}

namespace {

void LC32ScheduleRootlessWindowLayerLayout(UIWindow *window);

/* Modern Combat 3 (auto aspect) presents its Gameloft logo
 * (MPMoviePlayerViewController) from a controller whose view is the game's
 * renderer view, so after UIKit's legacy window-controller transition the
 * movie view sits inside that view instead of straight in the window
 * (LC32FitViewInFullScreenRootlessWindow). The transition places it from its
 * own idea of the window: on an upright launch (the movie turned the scene)
 * unturned at x=402 of a 402-point window, entirely off screen; on a
 * sideways launch turned but centred at y=839, half off. Cover the window
 * with it, counter-turned against the window's net turn (ours or UIKit's),
 * so it stands upright on the landscape screen. Only the view of a presented
 * (and settled) movie controller, inside an unturned window-covering view,
 * is moved; the game's own views are left alone. Native IMPs and native
 * geometry keep guest overrides out of this path. */
bool LC32FullScreenRootlessWindowTurn(UIWindow *window, CGFloat &angle) {
    // The eligibility of LC32ClassifyFullScreenRootlessWindow.
    const UIInterfaceOrientationMask declared =
        LC32GuestInterfacePolicy().declaredOrientations;
    if(!window || !window.guest_selfOrNull ||
            LC32GetGuestExecutableSDKVersion() >= 0x80000 ||
            !LC32NativeLegacyRotationEnabled() ||
            UIDevice.currentDevice.userInterfaceIdiom !=
                UIUserInterfaceIdiomPhone ||
            LC32GuestUsesFixedLandscapePhoneCanvas() ||
            LC32GuestNeedsLegacyIPadCanvas() ||
            LC32NativeWindowRootViewController(window) ||
            !(declared & UIInterfaceOrientationMaskLandscape) ||
            (declared & (UIInterfaceOrientationMaskPortrait |
                         UIInterfaceOrientationMaskPortraitUpsideDown)))
        return false;
    UIWindowScene *scene = window.windowScene;
    CALayer *layer = LC32NativeViewLayer(window);
    if(!scene || !layer || LC32ObjectUsesGuestClass(layer) ||
            !UIInterfaceOrientationIsLandscape(scene.interfaceOrientation) ||
            !LC32TransformNearlyEquals(LC32NativeViewTransform(window),
                CGAffineTransformIdentity))
        return false;
    // A screen-sized portrait window.
    const CGSize sceneSize = scene.coordinateSpace.bounds.size;
    const CGSize size = layer.bounds.size;
    constexpr CGFloat epsilon = 0.5;
    if(fabs(size.width - MIN(sceneSize.width, sceneSize.height)) > epsilon ||
            fabs(size.height - MAX(sceneSize.width, sceneSize.height)) >
                epsilon) return false;
    // The net turn above the window: layer transforms and sublayer transforms.
    CGAffineTransform total = CGAffineTransformIdentity;
    unsigned remainingLayers = 32;
    for(CALayer *ancestor = layer.superlayer; ancestor && remainingLayers--;
            ancestor = ancestor.superlayer) {
        if(!CATransform3DIsAffine(ancestor.sublayerTransform) ||
                !CATransform3DIsAffine(ancestor.transform)) return false;
        total = CGAffineTransformConcat(total,
            CATransform3DGetAffineTransform(ancestor.sublayerTransform));
        total = CGAffineTransformConcat(total,
            CATransform3DGetAffineTransform(ancestor.transform));
    }
    if(!(hypot(total.a, total.b) > 0)) return false;
    // Only an exact quarter turn either way (ours or UIKit's).
    const CGFloat measured = atan2(total.b, total.a);
    angle = round(measured / M_PI_2) * M_PI_2;
    return fabs(measured - angle) < 0.01 && fabs(sin(angle)) > 0.5;
}

void LC32FitNestedPresentedViewsInFullScreenRootlessWindow(UIWindow *window) {
    CGFloat angle;
    if(!LC32FullScreenRootlessWindowTurn(window, angle)) return;
    using ObjectGetter = id (*)(id, SEL);
    using FlagGetter = BOOL (*)(id, SEL);
    static ObjectGetter nextResponder = reinterpret_cast<ObjectGetter>(
        class_getMethodImplementation(UIView.class, @selector(nextResponder)));
    static ObjectGetter presenting = reinterpret_cast<ObjectGetter>(
        class_getMethodImplementation(UIViewController.class,
            @selector(presentingViewController)));
    static FlagGetter beingPresented = reinterpret_cast<FlagGetter>(
        class_getMethodImplementation(UIViewController.class,
            @selector(isBeingPresented)));
    static FlagGetter beingDismissed = reinterpret_cast<FlagGetter>(
        class_getMethodImplementation(UIViewController.class,
            @selector(isBeingDismissed)));
    static ObjectGetter presented = reinterpret_cast<ObjectGetter>(
        class_getMethodImplementation(UIViewController.class,
            @selector(presentedViewController)));
    static ObjectGetter parent = reinterpret_cast<ObjectGetter>(
        class_getMethodImplementation(UIViewController.class,
            @selector(parentViewController)));
    const CGRect windowBounds = LC32NativeViewBounds(window);
    const CGAffineTransform counterTurn = CGAffineTransformMakeRotation(-angle);
    const CGAffineTransform turn = CGAffineTransformMake(
        round(counterTurn.a), round(counterTurn.b),
        round(counterTurn.c), round(counterTurn.d), 0, 0);
    const CGRect bounds = CGRectMake(0, 0,
        windowBounds.size.height, windowBounds.size.width);
    const CGPoint childCenter =
        CGPointMake(CGRectGetMidX(bounds), CGRectGetMidY(bounds));
    constexpr UIViewAutoresizing fill =
        UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    constexpr CGFloat epsilon = 0.5;
    auto samePoint = [](CGPoint a, CGPoint b) {
        return fabs(a.x - b.x) < 0.01 && fabs(a.y - b.y) < 0.01;
    };
    static Class movieController =
        NSClassFromString(@"MPMoviePlayerViewController");
    if(!movieController) return;
    auto isMovieController = [](Class cls) {
        for(; cls; cls = class_getSuperclass(cls))
            if(cls == movieController) return true;
        return false;
    };
    for(UIView *host in LC32NativeViewSubviews(window)) {
        /* The renderer view the movie was presented from covers the window
         * unturned (a view LC32RotateFullScreenRootlessController turned is
         * already upright and is left alone). Native geometry only: the host
         * is usually a guest class. */
        CALayer *hostLayer = LC32NativeViewLayer(host);
        if(!hostLayer || !LC32TransformNearlyEquals(
                LC32NativeViewTransform(host), CGAffineTransformIdentity))
            continue;
        const CGRect hostBounds = LC32NativeViewBounds(host);
        const CGPoint hostCenter = LC32NativeViewCenter(host);
        const CGPoint anchor = hostLayer.anchorPoint;
        const CGPoint hostOrigin = {
            hostCenter.x - anchor.x * hostBounds.size.width,
            hostCenter.y - anchor.y * hostBounds.size.height,
        };
        if(fabs(hostBounds.size.width - windowBounds.size.width) > epsilon ||
                fabs(hostBounds.size.height - windowBounds.size.height) >
                    epsilon ||
                fabs(hostOrigin.x - windowBounds.origin.x) > epsilon ||
                fabs(hostOrigin.y - windowBounds.origin.y) > epsilon) continue;
        // The window's centre in the host's bounds.
        const CGPoint center = {
            CGRectGetMidX(windowBounds) - hostOrigin.x + hostBounds.origin.x,
            CGRectGetMidY(windowBounds) - hostOrigin.y + hostBounds.origin.y,
        };
        for(UIView *view in LC32NativeViewSubviews(host)) {
            if(LC32ObjectUsesGuestClass(view)) continue;
            id next = nextResponder(view, @selector(nextResponder));
            // Movie presentations only (MPMoviePlayerViewController or the
            // game's subclass of it).
            if(!next || !isMovieController(object_getClass(next)) ||
                    parent(next, @selector(parentViewController)) ||
                    beingPresented(next, @selector(isBeingPresented)) ||
                    beingDismissed(next, @selector(isBeingDismissed)))
                continue;
            /* The presented controller itself, not a child (AVKit's player
             * controller inside a movie view reports its parent's
             * presenter). */
            id presenter = presenting(next, @selector(presentingViewController));
            if(!presenter ||
                    presented(presenter, @selector(presentedViewController)) !=
                        next) continue;
            // A full-window presentation, upright or turned.
            const CGSize size = LC32NativeViewBounds(view).size;
            const bool fullWindow =
                (fabs(size.width - windowBounds.size.width) < epsilon &&
                 fabs(size.height - windowBounds.size.height) < epsilon) ||
                (fabs(size.width - windowBounds.size.height) < epsilon &&
                 fabs(size.height - windowBounds.size.width) < epsilon);
            if(!fullWindow) continue;
            auto fillsView = [&](UIView *child) {
                return !LC32ObjectUsesGuestClass(child) &&
                    (LC32NativeViewAutoresizingMask(child) & fill) == fill &&
                    LC32TransformNearlyEquals(LC32NativeViewTransform(child),
                        CGAffineTransformIdentity);
            };
            bool placed =
                LC32TransformNearlyEquals(LC32NativeViewTransform(view), turn) &&
                CGRectEqualToRect(LC32NativeViewBounds(view), bounds) &&
                samePoint(LC32NativeViewCenter(view), center);
            for(UIView *child in placed ? LC32NativeViewSubviews(view) : nil) {
                if(fillsView(child) &&
                        (!CGRectEqualToRect(LC32NativeViewBounds(child),
                            bounds) ||
                         !samePoint(LC32NativeViewCenter(child),
                            childCenter))) placed = false;
            }
            if(placed) continue;
            const CGPoint before = LC32NativeViewCenter(view);
            [CATransaction begin];
            [CATransaction setDisableActions:YES];
            LC32NativeSetViewTransform(view, turn);
            LC32NativeSetViewBounds(view, bounds);
            LC32NativeSetViewCenter(view, center);
            for(UIView *child in LC32NativeViewSubviews(view)) {
                if(!fillsView(child)) continue;
                LC32NativeSetViewBounds(child, bounds);
                LC32NativeSetViewCenter(child, childCenter);
            }
            [CATransaction commit];
            static int remaining = 20;
            if(remaining > 0) {
                remaining--;
                fprintf(stderr, "LC32: presented %s inside %s covers the "
                    "turned window (centre %.0f,%.0f -> %.0f,%.0f)\n",
                    object_getClassName(next), object_getClassName(host),
                    before.x, before.y, center.x, center.y);
            }
        }
    }
}

void LC32FitFullScreenRootlessWindowLayers(UIWindow *window);

void LC32FitFullScreenRootlessWindow(UIWindow *window) {
    LC32FitFullScreenRootlessWindowLayers(window);
    LC32FitNestedPresentedViewsInFullScreenRootlessWindow(window);
}

void LC32FitFullScreenRootlessWindowLayers(UIWindow *window) {
    LC32RestoreLegacyPortraitScene(window);
    if(LC32FitRootlessIPadWindow(window)) return;
    if(LC32WindowUsesRootlessPhoneCanvas(window)) {
        LC32FitPresentedViewsInTurnedRootlessWindow(window, 0);
        /* A device turn can make UIKit rebuild the window's transform
         * layers without laying out anything of ours (9mm). */
        LC32ScheduleRootlessWindowLayerLayout(window);
    }
    if(window.guest_selfOrNull) LC32WatchDeviceRotationForDiagnostics(window);
    LC32LogFullScreenRootlessState(window,
        LC32WindowIsFullScreenRootlessHosted(window) ? "fit(hosted)" : "fit");
    CALayer *layer = LC32NativeViewLayer(window);
    CALayer *parent = layer.superlayer;
    if(!parent) return;
    NSValue *applied = objc_getAssociatedObject(
        parent, LC32FullScreenRootlessTurnKey);
    if(applied) {
        CATransform3D appliedTransform;
        [applied getValue:&appliedTransform size:sizeof(appliedTransform)];
        if(!CATransform3DEqualToTransform(
                parent.sublayerTransform, appliedTransform)) {
            // Another owner replaced it; leave theirs alone from now on.
            objc_setAssociatedObject(parent, LC32FullScreenRootlessTurnKey,
                nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            return;
        }
    } else if(!CATransform3DIsIdentity(parent.sublayerTransform)) {
        return;
    }
    UIInterfaceOrientation orientation = UIInterfaceOrientationUnknown;
    const LC32FullScreenRootlessShape shape =
        LC32ClassifyFullScreenRootlessWindow(window, orientation);
    {
        static int remaining = 100;
        if(remaining > 0 && shape != LC32FullScreenRootlessShape::None) {
            remaining--;
            fprintf(stderr, "LC32GEO shape=%d orientation=%ld\n",
                (int)shape, (long)orientation);
        }
    }
    if(shape != LC32FullScreenRootlessShape::Turned) {
        if(applied) {
            [CATransaction begin];
            [CATransaction setDisableActions:YES];
            parent.sublayerTransform = CATransform3DIdentity;
            [CATransaction commit];
            objc_setAssociatedObject(parent, LC32FullScreenRootlessTurnKey,
                nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        if(shape == LC32FullScreenRootlessShape::Hosted) {
            objc_setAssociatedObject(window, LC32FullScreenRootlessHostedKey,
                @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            LC32FullScreenRootlessHosting.store(true, std::memory_order_release);
            objc_setAssociatedObject(window, LC32FullScreenRootlessResyncKey,
                nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            objc_setAssociatedObject(window, LC32FullScreenRootlessNativeResyncKey,
                nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            LC32RotateFullScreenRootlessController(window, orientation);
            return;
        }
        if(LC32WindowIsFullScreenRootlessHosted(window)) {
            objc_setAssociatedObject(window, LC32FullScreenRootlessHostedKey,
                nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            LC32FullScreenRootlessHosting.store(false, std::memory_order_release);
        }
        if(shape == LC32FullScreenRootlessShape::NativeTurned) {
            /* UIKit sometimes lays this window out portrait-sized under a
             * quarter-turned root layer while the scene is landscape (iOS 27
             * device: launched upright, the intro movie turned the scene).
             * Shown that way the game and its movies land sideways in a
             * square at one end of the screen. Asking UIKit to rebuild the
             * window's transform layers returns it to the landscape shape
             * we turn ourselves (Turned). Once per episode; a Turned or
             * Hosted fit re-arms it. */
            NSNumber *tries = objc_getAssociatedObject(window,
                LC32FullScreenRootlessNativeResyncKey);
            SEL update = sel_registerName("_updateTransformLayer");
            /* Only a presented movie (or its transition) needs it: the game's
             * own controller view is turned correctly below that root. */
            UIResponder *firstNext =
                LC32NativeViewSubviews(window).firstObject.nextResponder;
            static Class movieController =
                NSClassFromString(@"MPMoviePlayerViewController");
            const bool presenting =
                ![firstNext isKindOfClass:UIViewController.class] ||
                (movieController && [firstNext isKindOfClass:movieController]);
            if(presenting && tries.intValue < 6 &&
                    [window respondsToSelector:update]) {
                objc_setAssociatedObject(window,
                    LC32FullScreenRootlessNativeResyncKey,
                    @(tries.intValue + 1), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                fprintf(stderr, "LC32: natively turned full-screen window; "
                    "rebuilding its transform layers (try %d)\n",
                    tries.intValue + 1);
                ((void (*)(id, SEL))objc_msgSend)(window, update);
                // UIKit may turn it again while a presentation settles.
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                        400 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
                    LC32FitFullScreenRootlessWindow(window);
                });
            }
            LC32RotateFullScreenRootlessController(window, orientation);
            return;
        }
        if(shape == LC32FullScreenRootlessShape::Resync) {
            // One attempt per stale episode; a later good fit re-arms it.
            if(objc_getAssociatedObject(window, LC32FullScreenRootlessResyncKey))
                return;
            objc_setAssociatedObject(window, LC32FullScreenRootlessResyncKey,
                @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            SEL update = sel_registerName("_updateTransformLayer");
            if([window respondsToSelector:update]) {
                ((void (*)(id, SEL))objc_msgSend)(window, update);
            }
            dispatch_async(dispatch_get_main_queue(), ^{
                LC32FitFullScreenRootlessWindow(window);
            });
        }
        return;
    }
    /* sublayerTransform applies about the parent's anchor point: turn the
     * window's center there, then move it back onto the parent's center. */
    const CGRect parentBounds = parent.bounds;
    const CGPoint anchor = {
        parentBounds.origin.x +
            parent.anchorPoint.x * parentBounds.size.width,
        parentBounds.origin.y +
            parent.anchorPoint.y * parentBounds.size.height,
    };
    CGAffineTransform turn = CGAffineTransformMakeRotation(
        orientation == UIInterfaceOrientationLandscapeLeft ? M_PI_2 : -M_PI_2);
    const CGPoint offset = CGPointApplyAffineTransform(CGPointMake(
        layer.position.x - anchor.x, layer.position.y - anchor.y), turn);
    turn.tx = CGRectGetMidX(parentBounds) - anchor.x - offset.x;
    turn.ty = CGRectGetMidY(parentBounds) - anchor.y - offset.y;
    const CATransform3D target = CATransform3DMakeAffineTransform(turn);
    if(!CATransform3DEqualToTransform(parent.sublayerTransform, target)) {
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        parent.sublayerTransform = target;
        [CATransaction commit];
    }
    objc_setAssociatedObject(parent, LC32FullScreenRootlessTurnKey,
        [NSValue valueWithBytes:&target objCType:@encode(CATransform3D)],
        OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(window, LC32FullScreenRootlessResyncKey,
        nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(window, LC32FullScreenRootlessNativeResyncKey,
        nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    LC32RotateFullScreenRootlessController(window, orientation);
}

/* Before iOS 6, UIKit autorotated the controller owning a window's first
 * subview even without a root controller; Unity 3.x relies on that (it never
 * sets one) and switches its renderer to landscape from those callbacks. Do
 * the same in the turned window: turn that view to the landscape side with
 * landscape bounds and send the deprecated rotation callbacks. */
const void *LC32FullScreenRootlessControllerOrientationKey =
    &LC32FullScreenRootlessControllerOrientationKey;

/* Set once the guest has presented a GL frame (LegacyFrameRate.mm), or once
 * the wait for one has timed out after startup. */
std::atomic<bool> LC32GuestPresentedFrame{false};
std::atomic<bool> LC32FullScreenRootlessFrameWaitOver{false};

void LC32RefitAllFullScreenRootlessWindows(void) {
    for(UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if(![scene isKindOfClass:UIWindowScene.class]) continue;
        for(UIWindow *window in ((UIWindowScene *)scene).windows)
            LC32FitFullScreenRootlessWindow(window);
    }
}

/* The size of the GL storage last allocated for this layer (OpenGLES.mm
 * records it under the same selector-named key). */
bool LC32LayerDrawableStorageSize(CALayer *layer, CGSize *size) {
    static const void *key = (const void *)sel_registerName(
        "lc32_drawableStorageSize");
    NSValue *value = layer ? objc_getAssociatedObject(layer, key) : nil;
    if(!value || strcmp(value.objCType, @encode(CGSize)) != 0) return false;
    [value getValue:size size:sizeof(*size)];
    return size->width > 0 && size->height > 0;
}

/* A renderer view that ended up turned to landscape (UIKit's legacy movie
 * transition does that when it restores the presenter) while its GL storage
 * is still the portrait one: the game was never told about the turn. */
bool LC32RendererMissedLandscapeTurn(UIView *view) {
    CALayer *layer = LC32NativeViewLayer(view);
    if(![layer isKindOfClass:CAEAGLLayer.class]) return false;
    CGSize storage;
    if(!LC32LayerDrawableStorageSize(layer, &storage)) return false;
    const CGRect bounds = LC32NativeViewBounds(view);
    return storage.width < storage.height &&
        bounds.size.width > bounds.size.height;
}

/* iPhone OS turned a launching app after its first frame, and engines read
 * the screen during that frame: Air Mail picks its iPad 3 fonts when
 * Screen.width > 1200 there, so an earlier turn (2x landscape is 1704 wide)
 * blows its menu text up. Hold a full-screen renderer controller's first
 * turn until the guest has presented once (or the wait has timed out). */
bool LC32HoldsRendererLaunchRotation(UIView *view,
                                     UIViewController *controller) {
    return !LC32GuestPresentedFrame.load(std::memory_order_acquire) &&
        !LC32FullScreenRootlessFrameWaitOver.load(std::memory_order_acquire) &&
        [LC32NativeViewLayer(view) isKindOfClass:CAEAGLLayer.class] &&
        !objc_getAssociatedObject(controller,
            LC32FullScreenRootlessControllerOrientationKey);
}

void LC32LogHeldRendererLaunchRotation(UIViewController *controller) {
    static bool logged;
    if(logged) return;
    logged = true;
    fprintf(stderr, "LC32: holding %s's launch rotation until its first "
        "frame\n", object_getClassName(controller));
}

/* UIKit's legacy movie transition can restore a renderer view already
 * turned to landscape without the rotation callbacks. LegacyRotation.mm
 * normally sends them when the view returns to the window, but on an iOS 27
 * device the dismissed logo movie stays listed as presented, which makes it
 * skip: Unity then stretches its portrait surface over the landscape screen
 * and maps touches wrongly. Send them if the storage is still portrait a
 * little later (that sync, or a didRotate UIKit sent, reallocates it on the
 * game's next frame). */
void LC32RepairMissedLandscapeTurnLater(UIWindow *window, UIView *view,
        UIViewController *controller, UIInterfaceOrientation orientation) {
    // Process-lifetime game objects; the block retains them until it runs.
    UIWindow *pendingWindow = window;
    UIView *pendingView = view;
    UIViewController *pendingController = controller;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 300 * NSEC_PER_MSEC),
            dispatch_get_main_queue(), ^{
        if(!LC32CanQueryGuestOrientation() ||
                LC32NativeViewSubviews(pendingWindow).firstObject !=
                    pendingView ||
                pendingView.nextResponder != pendingController ||
                !LC32RendererMissedLandscapeTurn(pendingView)) return;
        // Still the full-screen rootless window, on this side.
        UIInterfaceOrientation side = UIInterfaceOrientationUnknown;
        if(LC32ClassifyFullScreenRootlessWindow(pendingWindow, side) ==
                LC32FullScreenRootlessShape::None || side != orientation ||
                !LC32TransformNearlyEquals(LC32NativeViewTransform(pendingView),
                    CGAffineTransformMakeRotation(
                        orientation == UIInterfaceOrientationLandscapeLeft
                            ? -M_PI_2 : M_PI_2))) return;
        NSNumber *told = objc_getAssociatedObject(pendingController,
            LC32FullScreenRootlessControllerOrientationKey);
        // Told already; its renderer has not reallocated yet.
        if(told && told.integerValue == orientation) return;
        SEL should = @selector(shouldAutorotateToInterfaceOrientation:);
        if(LC32GetGuestExecutableSDKVersion() < 0x60000 &&
                [pendingController respondsToSelector:should] &&
                !((BOOL (*)(id, SEL, UIInterfaceOrientation))objc_msgSend)(
                    pendingController, should, orientation)) return;
        const UIInterfaceOrientation from = told
            ? (UIInterfaceOrientation)told.integerValue
            : UIInterfaceOrientationPortrait;
        fprintf(stderr, "LC32: %s was turned without rotation callbacks; "
            "sending them so its renderer resizes\n",
            object_getClassName(pendingController));
        objc_setAssociatedObject(pendingController,
            LC32FullScreenRootlessControllerOrientationKey, @(orientation),
            OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [pendingController willRotateToInterfaceOrientation:orientation
                                                   duration:0];
        [pendingController didRotateFromInterfaceOrientation:from];
    });
}

void LC32RotateFullScreenRootlessController(
        UIWindow *window, UIInterfaceOrientation orientation,
        bool fullScreen, bool allowDuringLaunch) {
    /* iPhone OS delivered the launch rotation after startup; Unity resizes
     * its surface on didRotate only once rendering has begun. */
    if(!allowDuringLaunch && !LC32CanQueryGuestOrientation()) return;
    if(allowDuringLaunch && (!pthread_main_np() ||
            LC32SuppressGuestOrientationQuery ||
            !Dynarmic_guest_thread_is_registered())) return;
    UIView *view = LC32NativeViewSubviews(window).firstObject;
    UIResponder *next = view.nextResponder;
    if(!view || ![next isKindOfClass:UIViewController.class] ||
            !LC32ObjectUsesGuestClass(next)) return;
    UIViewController *controller = (UIViewController *)next;
    if(fullScreen && LC32HoldsRendererLaunchRotation(view, controller)) {
        LC32LogHeldRendererLaunchRotation(controller);
        return;
    }
    const CGAffineTransform target = CGAffineTransformMakeRotation(
        orientation == UIInterfaceOrientationLandscapeLeft ? -M_PI_2 : M_PI_2);
    const CGAffineTransform current = LC32NativeViewTransform(view);
    if(LC32TransformNearlyEquals(current, target)) {
        if(fullScreen && LC32RendererMissedLandscapeTurn(view))
            LC32RepairMissedLandscapeTurnLater(window, view, controller,
                orientation);
        return;
    }
    // Only from the untouched portrait view or the other landscape side.
    if(!LC32TransformNearlyEquals(current, CGAffineTransformIdentity) &&
            !LC32TransformNearlyEquals(current, CGAffineTransformInvert(target)))
        return;
    SEL should = @selector(shouldAutorotateToInterfaceOrientation:);
    if(LC32GetGuestExecutableSDKVersion() < 0x60000 &&
            [controller respondsToSelector:should]) {
        LC32GuestOrientationQueryScope queryScope;
        if(!((BOOL (*)(id, SEL, UIInterfaceOrientation))objc_msgSend)(
                controller, should, orientation)) return;
    }
    NSNumber *previous = objc_getAssociatedObject(
        controller, LC32FullScreenRootlessControllerOrientationKey);
    const UIInterfaceOrientation from = previous
        ? (UIInterfaceOrientation)previous.integerValue
        : UIInterfaceOrientationPortrait;
    objc_setAssociatedObject(controller,
        LC32FullScreenRootlessControllerOrientationKey, @(orientation),
        OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [UIView performWithoutAnimation:^{
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        @try {
            [controller willRotateToInterfaceOrientation:orientation duration:0];
            if(LC32NativeViewSuperview(view) == window &&
                    view.nextResponder == controller) {
                const CGRect windowBounds = LC32NativeViewBounds(window);
                LC32NativeSetViewTransform(view, target);
                LC32NativeSetViewBounds(view, CGRectMake(0, 0,
                    windowBounds.size.height, windowBounds.size.width));
                LC32NativeSetViewCenter(view, CGPointMake(
                    CGRectGetMidX(windowBounds), CGRectGetMidY(windowBounds)));
            }
        } @finally {
            [CATransaction commit];
        }
    }];
    if(allowDuringLaunch && Dynarmic_guest_thread_is_registered() &&
            LC32NativeViewSuperview(view) == window &&
            view.nextResponder == controller) {
        LC32NativeSetViewNeedsLayout(view);
        LC32NativeLayoutViewIfNeeded(view);
    }
    [controller didRotateFromInterfaceOrientation:from];
}

/* From makeKeyAndVisible: the scene may still be portrait (or settle on the
 * other landscape side) afterwards, so keep refitting on geometry changes. */
void LC32WatchFullScreenRootlessWindow(UIWindow *window) {
    const UIInterfaceOrientationMask declared =
        LC32GuestInterfacePolicy().declaredOrientations;
    if(!window || !window.guest_selfOrNull ||
            LC32GetGuestExecutableSDKVersion() >= 0x80000 ||
            LC32GuestUsesFixedLandscapePhoneCanvas() ||
            !(declared & UIInterfaceOrientationMaskLandscape) ||
            (declared & (UIInterfaceOrientationMaskPortrait |
                         UIInterfaceOrientationMaskPortraitUpsideDown)))
        return;
    LC32FitFullScreenRootlessWindow(window);
    UIWindowScene *scene = window.windowScene;
    if(scene && !objc_getAssociatedObject(
            scene, LC32FullScreenRootlessObserverKey)) {
        LC32FullScreenRootlessGeometryObserver *observer =
            [LC32FullScreenRootlessGeometryObserver new];
        observer.window = window;
        [scene addObserver:observer forKeyPath:@"effectiveGeometry"
                   options:0 context:nullptr];
        objc_setAssociatedObject(scene, LC32FullScreenRootlessObserverKey,
            observer, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
#if !__has_feature(objc_arc)
        [observer release];
#endif
    }
}

/* UIKit's legacy window-controller transition centers a full-window
 * presented movie (and, on dismissal, the restored renderer) from scene
 * geometry, which no longer matches the turned portrait window. */
void LC32FitViewInFullScreenRootlessWindow(UIView *view) {
    UIWindow *window = LC32NativeViewWindow(view);
    if(!window || LC32NativeViewSuperview(view) != window) return;
    LC32FitFullScreenRootlessWindow(window);
    CALayer *parent = LC32NativeViewLayer(window).superlayer;
    if(!LC32WindowIsFullScreenRootlessHosted(window) && (!parent ||
            !objc_getAssociatedObject(parent, LC32FullScreenRootlessTurnKey)))
        return;
    const CGRect windowBounds = LC32NativeViewBounds(window);
    const CGRect bounds = LC32NativeViewBounds(view);
    const CGSize size = CGRectApplyAffineTransform(
        bounds, LC32NativeViewTransform(view)).size;
    constexpr CGFloat epsilon = 0.5;
    if(fabs(size.width - windowBounds.size.width) > epsilon ||
            fabs(size.height - windowBounds.size.height) > epsilon) return;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    LC32NativeSetViewCenter(view, CGPointMake(
        CGRectGetMidX(windowBounds), CGRectGetMidY(windowBounds)));
    // The movie's AVPlayerView keeps the transition's offset (see above).
    constexpr UIViewAutoresizing fill =
        UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    for(UIView *child in LC32NativeViewSubviews(view)) {
        if(LC32ObjectUsesGuestClass(child) ||
                (LC32NativeViewAutoresizingMask(child) & fill) != fill ||
                !LC32TransformNearlyEquals(LC32NativeViewTransform(child),
                    CGAffineTransformIdentity)) continue;
        LC32NativeSetViewBounds(child, bounds);
        LC32NativeSetViewCenter(child,
            CGPointMake(CGRectGetMidX(bounds), CGRectGetMidY(bounds)));
    }
    [CATransaction commit];
}

extern "C" bool LC32UIKitRootlessStatusBarOrientationFollowsGuest(
    UIWindow *guestKeyWindow);
// GuestSelectorHooks.mm: the landscape side the game last set (0: none).
extern "C" long LC32UIKitGuestRootlessStatusBarSide(void);

/* GuestSelectorHooks.mm, when the game sets a new status bar side while
 * LC32UIKitRootlessStatusBarOrientationFollowsGuest holds: turn its
 * window to that side (LC32FitLegacyDirectWindowLayers). */
extern "C" void LC32UIKitGuestStatusBarSideChanged(UIWindow *keyWindow) {
    if(!keyWindow) return;
    UIWindow *window = [keyWindow retain];
    dispatch_async(dispatch_get_main_queue(), ^{
        LC32FitLegacyDirectWindowLayers(window);
        [window release];
    });
}

bool LC32FitLegacyDirectWindowLayers(UIWindow *window) {
    if(!window) return false;

    NSNumber *directRootState = objc_getAssociatedObject(
        window, LC32HideLegacyDirectGuestWindowRootKey);
    NSValue *savedTransform = objc_getAssociatedObject(
        window, LC32LegacyDirectWindowSublayerTransformKey);
    CALayer *windowLayer = LC32NativeViewLayer(window);
    UIViewController *nativeRoot = LC32NativeWindowRootViewController(window);
    const bool rootlessPhoneCanvas = LC32WindowUsesRootlessPhoneCanvas(window);
    if(rootlessPhoneCanvas) LC32PreserveRootlessRendererAutoresizing(window);
    else LC32RestoreRootlessRendererAutoresizing(window);
    const bool ownsWindowPlacement = LC32ReconcileRootlessWindowPlacement(
        window, windowLayer, !rootlessPhoneCanvas);
    if(!directRootState.boolValue && !rootlessPhoneCanvas) {
        LC32RestoreLegacyDirectWindowSublayerTransform(
            window, windowLayer, savedTransform);
        return false;
    }

    /* This path emulates the pre-scene UIWindow compositor for main-nib
     * games whose renderer and hidden bookkeeping root are direct siblings,
     * or rootless engines with a nested, fixed portrait drawable.
     * Changing UIView geometry or reparenting either object synchronously
     * invokes the guest EAGLView's layoutSubviews before engine-owned state
     * is initialized. A parent-layer transform changes presentation and
     * coordinate conversion without invalidating that 320x480 drawable. */
    if(!windowLayer) return true;
    if(rootlessPhoneCanvas && LC32ObjectUsesGuestClass(windowLayer))
        return true;
    static const bool isCoreSimulator =
        getenv("SIMULATOR_UDID") != nullptr ||
        getenv("SIMULATOR_DEVICE_NAME") != nullptr;
    if(!isCoreSimulator && !rootlessPhoneCanvas) {
        LC32RestoreLegacyDirectWindowSublayerTransform(
            window, windowLayer, savedTransform);
        return true;
    }

    NSValue *appliedValue = objc_getAssociatedObject(
        window, LC32LegacyDirectWindowAppliedSublayerTransformKey);
    if(savedTransform && appliedValue) {
        CATransform3D originalTransform;
        CATransform3D appliedTransform;
        [savedTransform getValue:&originalTransform
                            size:sizeof(originalTransform)];
        [appliedValue getValue:&appliedTransform
                          size:sizeof(appliedTransform)];
        const CATransform3D currentTransform = windowLayer.sublayerTransform;
        if(!CATransform3DEqualToTransform(
                currentTransform, originalTransform) &&
                !CATransform3DEqualToTransform(
                    currentTransform, appliedTransform)) {
            /* UIKit or another owner replaced our compositor transform.
             * Preserve it and discard the stale restore point instead of
             * overwriting it on this pass or during later cleanup. */
            objc_setAssociatedObject(
                window, LC32LegacyDirectWindowSublayerTransformKey,
                nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            objc_setAssociatedObject(
                window,
                LC32LegacyDirectWindowAppliedSublayerTransformKey,
                nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            savedTransform = nil;
        }
    }
    const CGRect windowBounds = windowLayer.bounds;
    /* With native legacy rotation (the host reports the guest's pre-iOS-8
     * SDK) UIKit keeps the window portrait and turns only root views, as
     * iOS 7 did. A rootless renderer then rotates inside its own portrait
     * surface, so the old compositor only scaled and centered it. */
    const bool portraitRootlessWindow = rootlessPhoneCanvas &&
        LC32NativeLegacyRotationEnabled() &&
        windowBounds.size.height > windowBounds.size.width;
    const CATransform3D allowedWindowTransform = ownsWindowPlacement
        ? windowLayer.transform : CATransform3DIdentity;
    const bool alreadyHasNativeCompositor =
        (!ownsWindowPlacement && !LC32TransformNearlyEquals(
            LC32NativeViewTransform(window), CGAffineTransformIdentity)) ||
        (rootlessPhoneCanvas &&
         LC32LegacyWindowHasAncestorCompositor(
             windowLayer, allowedWindowTransform,
             portraitRootlessWindow)) ||
        (!savedTransform &&
         !CATransform3DIsIdentity(windowLayer.sublayerTransform));
    if(alreadyHasNativeCompositor ||
            (!(windowBounds.size.width > windowBounds.size.height) &&
             !portraitRootlessWindow)) {
        LC32ReconcileRootlessWindowPlacement(window, windowLayer, true);
        LC32RestoreLegacyDirectWindowSublayerTransform(
            window, windowLayer, savedTransform);
        return true;
    }

    Class eaglLayerClass = NSClassFromString(@"CAEAGLLayer");
    CALayer *portraitRenderer = nil;
    if(rootlessPhoneCanvas && eaglLayerClass) {
        unsigned remainingLayers = 1024;
        for(CALayer *layer in windowLayer.sublayers) {
            if(!LC32FindLegacyNestedPortraitRenderer(layer, eaglLayerClass,
                    true, 0, remainingLayers, portraitRenderer)) {
                LC32ReconcileRootlessWindowPlacement(window, windowLayer, true);
                LC32RestoreLegacyDirectWindowSublayerTransform(
                    window, windowLayer, savedTransform);
                return true;
            }
        }
        if(!portraitRenderer) {
            portraitRenderer = LC32FindLegacyDirectPortraitViewLayer(
                window, nativeRoot);
        }
        if(!portraitRenderer) {
            portraitRenderer = LC32FindLegacyDirectQuarterTurnedCanvasLayer(
                window, nativeRoot);
        }
    } else {
        for(CALayer *layer in windowLayer.sublayers) {
            if(eaglLayerClass && [layer isKindOfClass:eaglLayerClass]) {
                const CGRect bounds = layer.bounds;
                if(fabs(bounds.size.width - LC32GuestPhoneCanvasShortEdge()) < 0.5 &&
                        fabs(bounds.size.height -
                            LC32GuestPhoneCanvasLongEdge()) < 0.5) {
                    if(portraitRenderer) {
                        LC32RestoreLegacyDirectWindowSublayerTransform(
                            window, windowLayer, savedTransform);
                        return true;
                    }
                    portraitRenderer = layer;
                }
            }
        }
    }
    const bool quarterTurnedRenderer = rootlessPhoneCanvas &&
        LC32LegacyLayerIsQuarterTurnedPortraitCanvas(portraitRenderer);
    if(!portraitRenderer || (!quarterTurnedRenderer &&
            !LC32TransformNearlyEquals(
                portraitRenderer.affineTransform,
                CGAffineTransformIdentity))) {
        LC32ReconcileRootlessWindowPlacement(window, windowLayer, true);
        LC32RestoreLegacyDirectWindowSublayerTransform(
            window, windowLayer, savedTransform);
        return true;
    }

    /* A game that tells UIApplication its side (status bar setter,
     * LC32UIKitRootlessStatusBarOrientationFollowsGuest) is assumed to draw
     * for that side and read it back for touches: turn its canvas to it
     * (a game that set a side only for a movie or the status bar and kept
     * drawing for another would now show upside down; none is known).
     * Starfront sets the side it reads from the device; left on its
     * Info.plist side, its window drew upside down or took mirrored taps
     * when held the other way. Top Gear Stunt School (landscape window,
     * no Info.plist side) does the same; its canvas stayed on the first
     * listed side, so it showed upside down on the other one. */
    const UIInterfaceOrientation sceneSide =
        window.windowScene.interfaceOrientation;
    const long gameSide = rootlessPhoneCanvas &&
            LC32UIKitRootlessStatusBarOrientationFollowsGuest(window)
        ? LC32UIKitGuestRootlessStatusBarSide() : 0;
    const bool sceneLockedToOneLandscapeSide =
        UIInterfaceOrientationIsLandscape(sceneSide) &&
        (LC32GuestInterfacePolicy().declaredOrientations &
         UIInterfaceOrientationMaskLandscape) !=
            UIInterfaceOrientationMaskLandscape;
    const UIInterfaceOrientation rendererSide = quarterTurnedRenderer
        ? (sceneLockedToOneLandscapeSide
            ? sceneSide
            : (portraitRenderer.affineTransform.b > 0
                ? UIInterfaceOrientationLandscapeRight
                : UIInterfaceOrientationLandscapeLeft))
        : UIInterfaceOrientationUnknown;
    const UIInterfaceOrientation orientation =
        rendererSide != UIInterfaceOrientationUnknown
            ? rendererSide
        : UIInterfaceOrientationIsLandscape((UIInterfaceOrientation)gameSide)
            ? (UIInterfaceOrientation)gameSide
        : (rootlessPhoneCanvas && !directRootState.boolValue)
            ? LC32LegacyTargetOrientation(nativeRoot)
        : LC32GuestInterfacePolicy().preferredOrientation;
    CGFloat angle;
    if(portraitRootlessWindow) {
        angle = 0;
    } else if(orientation == UIInterfaceOrientationLandscapeLeft) {
        angle = M_PI_2;
    } else if(orientation == UIInterfaceOrientationLandscapeRight) {
        angle = -M_PI_2;
    } else {
        LC32ReconcileRootlessWindowPlacement(window, windowLayer, true);
        LC32RestoreLegacyDirectWindowSublayerTransform(
            window, windowLayer, savedTransform);
        return true;
    }

    if(!savedTransform) {
        const CATransform3D originalTransform =
            windowLayer.sublayerTransform;
        savedTransform = [NSValue value:&originalTransform
                           withObjCType:@encode(CATransform3D)];
        objc_setAssociatedObject(
            window, LC32LegacyDirectWindowSublayerTransformKey,
            savedTransform, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }

    const CGSize logicalSize = {LC32GuestPhoneCanvasShortEdge(), LC32GuestPhoneCanvasLongEdge()};
    const CGSize turnedSize = portraitRootlessWindow ? logicalSize
        : CGSizeMake(logicalSize.height, logicalSize.width);
    const CGFloat scale = MIN(
        windowBounds.size.width / turnedSize.width,
        windowBounds.size.height / turnedSize.height);
    if(!(scale > 0) || !isfinite(scale)) return true;

    CGAffineTransform transform = CGAffineTransformScale(
        CGAffineTransformMakeRotation(angle), scale, scale);
    const CGPoint layerAnchor = windowLayer.anchorPoint;
    const CGPoint anchor = {
        windowBounds.origin.x +
            layerAnchor.x * windowBounds.size.width,
        windowBounds.origin.y +
            layerAnchor.y * windowBounds.size.height,
    };
    const CGPoint viewportCenter = {
        CGRectGetMidX(windowBounds), CGRectGetMidY(windowBounds),
    };
    const CGPoint canvasCenter = {
        logicalSize.width * 0.5, logicalSize.height * 0.5,
    };
    const CGFloat anchorDeltaX = anchor.x - canvasCenter.x;
    const CGFloat anchorDeltaY = anchor.y - canvasCenter.y;
    transform.tx = viewportCenter.x - anchor.x +
        transform.a * anchorDeltaX + transform.c * anchorDeltaY;
    transform.ty = viewportCenter.y - anchor.y +
        transform.b * anchorDeltaX + transform.d * anchorDeltaY;

    const CATransform3D desiredTransform =
        CATransform3DMakeAffineTransform(transform);
    if(!CATransform3DEqualToTransform(
            windowLayer.sublayerTransform, desiredTransform)) {
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        windowLayer.sublayerTransform = desiredTransform;
        [CATransaction commit];
    }
    NSValue *desiredValue = [NSValue value:&desiredTransform
                               withObjCType:@encode(CATransform3D)];
    objc_setAssociatedObject(
        window, LC32LegacyDirectWindowAppliedSublayerTransformKey,
        desiredValue, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    /* Bars beside the scaled 320x480/568 GL canvas show the guest window's
     * own background (white in MainWindow.nib archives such as Real Racing). */
    LC32BlackenWindowBackground(window);
    /* A scene-sized window stands in for the turned portrait panel of iOS 7:
     * it follows the scene's side, and the game flips its own picture for
     * the other side (9mm). So does a window at the fixed canvas size when
     * the game names no side, neither in its Info.plist nor at run time:
     * Modern Combat 3 draws for the side the phone is held, and turning its
     * window to its first listed side showed it upside down (or sideways)
     * when launched held the other way. A game pinned to its launch side
     * (LC32UIKitGuestFixedCanvasDeviceOrientation) keeps that side. */
    const bool sceneSized = portraitRootlessWindow &&
        LC32WindowHasScenePortraitSize(window, windowLayer);
    const bool guestChoseSide = LC32MaskForInterfaceOrientation(
        (UIInterfaceOrientation)LC32LegacyRequestedOrientation.load(
            std::memory_order_relaxed)) != 0 ||
        LC32MaskForInterfaceOrientation(
            LC32GuestInterfacePolicy().preferredOrientation) != 0;
    const bool canvasSized = portraitRootlessWindow && !guestChoseSide &&
        LC32WindowHasGuestPortraitCanvasSize(windowLayer);
    const bool followsScene = !quarterTurnedRenderer &&
        (sceneSized || canvasSized) &&
        !LC32ObjectUsesGuestClass(window) &&
        UIInterfaceOrientationIsLandscape(sceneSide) &&
        !LC32UIKitGuestFixedCanvasDeviceOrientation(nullptr);
    const bool ancestorsTurned = portraitRootlessWindow &&
        LC32LegacyWindowAncestorsSwapAxes(windowLayer);
    if(rootlessPhoneCanvas && !portraitRootlessWindow) {
        LC32FitRootlessWindowPlacement(window, windowLayer);
    } else if(portraitRootlessWindow &&
            (((followsScene || quarterTurnedRenderer) &&
              sceneSized && ancestorsTurned) ||
             LC32RootlessWindowNeedsTurnedPlacement(window, windowLayer))) {
        /* With UIKit's layers still turned for another side, the fit adds
         * the half turn they lack, or removes ours when they match. */
        const CGAffineTransform before = LC32NativeViewTransform(window);
        /* orientation is the side the game set, if it set one (gameSide);
         * the window turns to it. */
        LC32FitTurnedRootlessWindowPlacement(window, windowLayer,
            followsScene ? sceneSide : orientation);
        /* A presentation counter-turned against our previous turn would now
         * show upside down; fit it against the new one. */
        if((sceneSized || canvasSized || gameSide || quarterTurnedRenderer) &&
                !LC32TransformNearlyEquals(
                    before, LC32NativeViewTransform(window)))
            LC32FitPresentedViewsInTurnedRootlessWindow(window, 0);
    } else if(ownsWindowPlacement && ancestorsTurned) {
        /* UIKit turned the window's layers for the scene again (or the
         * window left the scene size inside them): our own turn would now
         * be applied twice. */
        LC32ReconcileRootlessWindowPlacement(window, windowLayer, true);
    }
    if(portraitRootlessWindow)
        LC32FitPresentedViewsInTurnedRootlessWindow(window, 0);
    return true;
}

/* A landscape game inside the portrait canvas whose controller accepts only
 * one landscape side (NOM5: RootController takes LandscapeRight only) was
 * fixed to that side on iPhone OS, so it showed upside down whenever the
 * phone was held the other way. When the phone is held on the refused side,
 * turn the whole canvas a half turn instead; the guest keeps its own side and
 * touch conversion follows the native window transform. */
static std::atomic<int> LC32PortraitCanvasGuestSide{0};    // turned side or 0
static std::atomic<bool> LC32PortraitCanvasSingleSide{false};
static std::atomic<int> LC32PortraitCanvasHeldSide{0};     // held side or 0
static std::atomic<bool> LC32PortraitCanvasHalfTurnApplied{false};

void LC32FitPortraitPhoneCanvasWindow(UIWindow *window);

static void LC32UpdatePortraitCanvasHalfTurn(void) {
    const int guest = LC32PortraitCanvasGuestSide.load(std::memory_order_acquire);
    const int held = LC32PortraitCanvasHeldSide.load(std::memory_order_acquire);
    const bool wanted = LC32PortraitCanvasSingleSide.load(
        std::memory_order_acquire) && guest != 0 && held != 0 && held != guest;
    if(LC32PortraitCanvasHalfTurnApplied.exchange(
            wanted, std::memory_order_acq_rel) == wanted) return;
    fprintf(stderr, "LC32: portrait canvas %s (phone held at %d, game at %d)\n",
        wanted ? "turned a half turn" : "upright again", held, guest);
    for(UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if(![scene isKindOfClass:UIWindowScene.class]) continue;
        for(UIWindow *window in ((UIWindowScene *)scene).windows)
            LC32FitPortraitPhoneCanvasWindow(window);
    }
}

/* Only definite landscape readings move the held side: a phone laid flat or
 * raised upright keeps the side it was turned to. */
static void LC32NotePortraitCanvasDeviceSide(void) {
    const UIDeviceOrientation device = UIDevice.currentDevice.orientation;
    if(device != UIDeviceOrientationLandscapeLeft &&
            device != UIDeviceOrientationLandscapeRight) return;
    LC32PortraitCanvasHeldSide.store(device == UIDeviceOrientationLandscapeLeft
        ? UIInterfaceOrientationLandscapeRight
        : UIInterfaceOrientationLandscapeLeft, std::memory_order_release);
}

/* Fixed portrait phone canvas: iOS letterboxed these apps into a 320x480
 * screen. Keep each guest window exactly that size (a main-nib window marked
 * full-screen is otherwise sized to the scene by native UIKit) and scale the
 * native window to aspect-fit the scene, so drawing and hit-testing stay in
 * the guest's 320x480 coordinates. */
/* Pre-iOS-8 UIKit sizes a window's root controller view from the physical
 * screen (an internal call our guest screen hooks do not see), so a root
 * installed after the canvas fit came out 402x874 inside the 320x568
 * canvas (Nuts! under LC32_ASPECT=original) and drew past its right and
 * bottom edges. Pull an upright root view that covers more than the canvas
 * back to it; turned roots (Zenonia 3), landscape-shaped ones and smaller
 * ones (Dungeon Raid's application frame) are left alone. */
static void LC32FitPortraitPhoneCanvasRootView(UIWindow *window,
                                              CGSize canvas) {
    UIViewController *root = LC32NativeWindowRootViewController(window);
    UIView *rootView = nil;
    if(!root || !LC32ObjectUsesGuestClass(root) ||
            !LC32NativeViewIfLoaded(root, &rootView) || !rootView ||
            LC32NativeViewSuperview(rootView) != window) {
        return;
    }
    const CGAffineTransform transform = LC32NativeViewTransform(rootView);
    if(!CGAffineTransformIsIdentity(transform) &&
            !LC32TransformNearlyEquals(
                transform, CGAffineTransformMakeScale(-1, -1))) {
        return;
    }
    // Only a root that covers the whole canvas and more (a screen-sized
    // root); a landscape-shaped root the game turns itself is left alone.
    constexpr CGFloat epsilon = 0.5;
    const CGRect bounds = LC32NativeViewBounds(rootView);
    if(bounds.size.width < canvas.width - epsilon ||
            bounds.size.height < canvas.height - epsilon ||
            (bounds.size.width <= canvas.width + epsilon &&
             bounds.size.height <= canvas.height + epsilon)) {
        return;
    }
    LC32NativeSetViewBounds(rootView, CGRectMake(bounds.origin.x,
        bounds.origin.y, canvas.width, canvas.height));
    LC32NativeSetViewCenter(rootView,
        CGPointMake(canvas.width / 2, canvas.height / 2));
    static std::atomic<bool> logged{false};
    if(!logged.exchange(true)) {
        fprintf(stderr, "LC32: portrait canvas root view %.0fx%.0f -> "
            "%.0fx%.0f\n", bounds.size.width, bounds.size.height,
            canvas.width, canvas.height);
    }
}

void LC32FitPortraitPhoneCanvasWindow(UIWindow *window) {
    if(!window || !window.guest_selfOrNull || !window.windowScene ||
            LC32ObjectUsesGuestClass(window) ||
            !LC32GuestUsesFixedPortraitPhoneCanvas()) return;
    const CGSize canvas = {LC32GuestPhoneCanvasShortEdge(), LC32GuestPhoneCanvasLongEdge()};
    const CGRect scene = LC32WindowSceneBounds(window);
    if(!(scene.size.width > 0) || !(scene.size.height > 0)) return;
    const CGFloat scale = MIN(scene.size.width / canvas.width,
                              scene.size.height / canvas.height);
    if(!(scale > 0) || !isfinite(scale)) return;
    CGAffineTransform target = CGAffineTransformMakeScale(scale, scale);
    if(LC32PortraitCanvasHalfTurnApplied.load(std::memory_order_acquire))
        target = CGAffineTransformMakeScale(-scale, -scale);
    const CGPoint center = {CGRectGetMidX(scene), CGRectGetMidY(scene)};
    const CGRect bounds = LC32NativeViewBounds(window);
    if(CGSizeEqualToSize(bounds.size, canvas) &&
            CGAffineTransformEqualToTransform(
                LC32NativeViewTransform(window), target) &&
            CGPointEqualToPoint(LC32NativeViewCenter(window), center)) {
        LC32FitPortraitPhoneCanvasRootView(window, canvas);
        return;
    }
    [UIView performWithoutAnimation:^{
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        @try {
            if(!CGSizeEqualToSize(bounds.size, canvas)) {
                LC32NativeSetViewBounds(window,
                    CGRectMake(bounds.origin.x, bounds.origin.y,
                               canvas.width, canvas.height));
            }
            LC32NativeSetViewTransform(window, target);
            LC32NativeSetViewCenter(window, center);
            // After the window: shrinking a window UIKit had stretched (320x696)
            // also shrinks an autoresizing root by the same amount.
            LC32FitPortraitPhoneCanvasRootView(window, canvas);
        } @finally {
            [CATransaction commit];
        }
    }];
}

/* UIKit's legacy backing setup (_updateTransformLayer ->
 * _configureRootLayer:) re-frames the window to the scene in its own,
 * already scaled coordinates: 320x695 instead of 320x480. Launch-time native
 * rotation runs once the guest's launch work finishes, which can be after the
 * timed re-fits above (Dungeon Raid: several seconds of OpenFeint/PlayHaven
 * set-up), leaving a 320x480 GL picture at the bottom of a taller drawable.
 * Re-fit after UIKit is done with the window. */
/* True when LC32RotatePortraitPhoneCanvasController turns this window's
 * controller inside the 320x480 canvas itself (the first subview's guest
 * controller refuses portrait but accepts a landscape side). UIKit's
 * rotatable-client turn of that controller would lay it out scene-sized, past
 * the canvas (LegacyRotation.mm, UpdateWindow). Other controllers keep it. */
extern "C" bool LC32UIKitPortraitCanvasTurnsController(
        UIWindow *window, UIViewController *controller) {
    if(!window || !controller || !window.guest_selfOrNull ||
            LC32GetGuestExecutableSDKVersion() >= 0x60000 ||
            !LC32GuestUsesFixedPortraitPhoneCanvas() ||
            LC32NativeViewSubviews(window).firstObject.nextResponder != controller ||
            !LC32ObjectUsesGuestClass(controller)) return false;
    SEL should = @selector(shouldAutorotateToInterfaceOrientation:);
    if(![controller respondsToSelector:should]) return false;
    auto accepts = [&](UIInterfaceOrientation orientation) {
        LC32GuestOrientationQueryScope queryScope;
        return ((BOOL (*)(id, SEL, UIInterfaceOrientation))objc_msgSend)(
            controller, should, orientation) != NO;
    };
    return !accepts(UIInterfaceOrientationPortrait) &&
        (accepts(UIInterfaceOrientationLandscapeRight) ||
         accepts(UIInterfaceOrientationLandscapeLeft));
}

extern "C" bool LC32UIKitFixedPortraitPhoneCanvasSize(CGSize *size) {
    if(!LC32GuestUsesFixedPortraitPhoneCanvas()) return false;
    if(size) {
        *size = CGSizeMake(LC32GuestPhoneCanvasShortEdge(),
                           LC32GuestPhoneCanvasLongEdge());
    }
    return true;
}

extern "C" void LC32RefitPortraitPhoneCanvasWindowNow(UIWindow *window) {
    if(!window || !window.guest_selfOrNull ||
            !LC32GuestUsesFixedPortraitPhoneCanvas()) return;
    static thread_local bool refitting = false;
    if(refitting) return;
    refitting = true;
    @try {
        LC32FitPortraitPhoneCanvasWindow(window);
    } @finally {
        refitting = false;
    }
}

extern "C" void LC32RefitPortraitPhoneCanvasWindowLater(UIWindow *window) {
    if(!window || !window.guest_selfOrNull ||
            !LC32GuestUsesFixedPortraitPhoneCanvas()) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        LC32FitPortraitPhoneCanvasWindow(window);
    });
}

/* iPhone OS turned a portrait app's first window subview whenever its
 * controller accepted the device's landscape side. Landscape-only games
 * without a plist orientation (Zenonia 3) rely on that while their scene
 * here stays portrait, so turn the controller inside the canvas: to the side
 * the phone was last held at, else landscape right. A flat or upright phone
 * keeps the side (iPhone OS did not turn for face up either). */
static void LC32NotePortraitCanvasGuestSide(UIView *view, bool singleSide) {
    const CGAffineTransform t = view ? LC32NativeViewTransform(view)
                                     : CGAffineTransformIdentity;
    const int side =
        LC32TransformNearlyEquals(t, CGAffineTransformMakeRotation(M_PI_2))
        ? UIInterfaceOrientationLandscapeRight
        : LC32TransformNearlyEquals(t, CGAffineTransformMakeRotation(-M_PI_2))
        ? UIInterfaceOrientationLandscapeLeft : 0;
    LC32PortraitCanvasGuestSide.store(side, std::memory_order_release);
    LC32PortraitCanvasSingleSide.store(singleSide && side != 0,
        std::memory_order_release);
    LC32UpdatePortraitCanvasHalfTurn();
}

void LC32RotatePortraitPhoneCanvasController(
        UIWindow *window, bool allowDuringLaunch = false) {
    if(LC32GetGuestExecutableSDKVersion() >= 0x60000 ||
            !LC32GuestUsesFixedPortraitPhoneCanvas()) return;
    if(!allowDuringLaunch && !LC32CanQueryGuestOrientation()) return;
    if(allowDuringLaunch && (!pthread_main_np() ||
            LC32SuppressGuestOrientationQuery ||
            !Dynarmic_guest_thread_is_registered())) return;
    UIView *view = LC32NativeViewSubviews(window).firstObject;
    UIResponder *next = view.nextResponder;
    if(![next isKindOfClass:UIViewController.class] ||
            !LC32ObjectUsesGuestClass(next)) return;
    SEL should = @selector(shouldAutorotateToInterfaceOrientation:);
    auto accepts = [&](UIInterfaceOrientation orientation) {
        LC32GuestOrientationQueryScope queryScope;
        return ((BOOL (*)(id, SEL, UIInterfaceOrientation))objc_msgSend)(
            next, should, orientation) != NO;
    };
    LC32NotePortraitCanvasDeviceSide();
    if(![next respondsToSelector:should] ||
            accepts(UIInterfaceOrientationPortrait)) {
        LC32NotePortraitCanvasGuestSide(view, false);
        return;
    }
    const LC32GuestUIKitPolicy &policy = LC32GuestInterfacePolicy();
    const bool right = (!policy.constrainsControllerOrientations ||
            (policy.declaredOrientations &
                UIInterfaceOrientationMaskLandscapeRight)) &&
        accepts(UIInterfaceOrientationLandscapeRight);
    const bool left = (!policy.constrainsControllerOrientations ||
            (policy.declaredOrientations &
                UIInterfaceOrientationMaskLandscapeLeft)) &&
        accepts(UIInterfaceOrientationLandscapeLeft);
    if(!right && !left) {
        LC32NotePortraitCanvasGuestSide(view, false);
        return;
    }
    UIInterfaceOrientation side =
        LC32PortraitCanvasHeldSide.load(std::memory_order_acquire) ==
            UIInterfaceOrientationLandscapeLeft
        ? UIInterfaceOrientationLandscapeLeft
        : UIInterfaceOrientationLandscapeRight;
    if(!(side == UIInterfaceOrientationLandscapeRight ? right : left)) {
        side = side == UIInterfaceOrientationLandscapeRight
            ? UIInterfaceOrientationLandscapeLeft
            : UIInterfaceOrientationLandscapeRight;
    }
    // The last question iPhone OS asked was about the side it turned to.
    (void)accepts(side);
    if(LC32NativeViewSubviews(window).firstObject != view ||
            view.nextResponder != next) return;
    LC32RotateFullScreenRootlessController(window, side, false,
        allowDuringLaunch);
    LC32NotePortraitCanvasGuestSide(view, !(right && left));
}

bool LC32PhoneCanvasHasLockedPortraitGLRoot(
    UIView *contentView, bool allowProbe);

/* Pre-iOS-6 UIKit synchronously rotated a rootless window's first-subview
 * controller during makeKeyAndVisible and laid its view out. Cocos2d games
 * without a plist orientation (RoomBreak 4) cache CCDirector.winSize right
 * after makeKeyAndVisible; waiting for the post-launch gate leaves winSize
 * portrait (320x480) after EAGLView later turns to 480x320, offsetting every
 * sprite. Match LC32LegacyGLRootTurnsLandscape: only for a pre-iOS-6 rootless
 * GL-view controller on the fixed portrait canvas, outside nib load. */
static void LC32RotatePortraitPhoneCanvasGLRootAtLaunch(UIWindow *window) {
    static Class eaglLayerClass = NSClassFromString(@"CAEAGLLayer");
    static bool rotating = false;
    if(rotating || !window || !window.guest_selfOrNull ||
            !LC32GuestUsesFixedPortraitPhoneCanvas() ||
            !(LC32AsksLandscapeGLRoot() || LC32GameProfileLandscapeGLRoot()) ||
            LC32GetGuestExecutableSDKVersion() >= 0x60000 ||
            LC32NativeWindowRootViewController(window)) return;
    const CGRect windowBounds = LC32NativeViewBounds(window);
    if(!(windowBounds.size.width > 0) ||
            !(windowBounds.size.width < windowBounds.size.height)) return;
    UIView *view = LC32NativeViewSubviews(window).firstObject;
    if(!view || ![LC32NativeViewLayer(view) isKindOfClass:eaglLayerClass] ||
            !LC32TransformNearlyEquals(
                LC32NativeViewTransform(view), CGAffineTransformIdentity) ||
            LC32PhoneCanvasHasLockedPortraitGLRoot(view, false))
        return;
    UIResponder *next = view.nextResponder;
    if(![next isKindOfClass:UIViewController.class] ||
            !LC32ObjectUsesGuestClass(next) ||
            !LC32GuestClassHierarchyDefinesSelector(
                object_getClass(next),
                @selector(shouldAutorotateToInterfaceOrientation:)))
        return;
    rotating = true;
    @try {
        LC32RotatePortraitPhoneCanvasController(window, true);
    } @finally {
        rotating = false;
    }
}

extern "C" bool LC32NativeLegacyRotationUsesLegacyPolicy(Class cls);

/* Same synchronous launch-time rotation on the classic 768x1024 iPad screen:
 * pre-iOS-6 cocos2d games without a plist orientation (RoomBreak 4) cache
 * CCDirector.winSize and detect iPad layout (winSize == 1024x768) right
 * after makeKeyAndVisible. Hold the turned view in the classic 1024x768
 * coordinate space (center 384,512) rather than the scene-sized window. */
static void LC32RotateClassicIPadGLRootAtLaunch(UIWindow *window,
                                                bool layoutView = true) {
    static Class eaglLayerClass = NSClassFromString(@"CAEAGLLayer");
    static bool rotating = false;
    if(rotating || !window || !window.guest_selfOrNull ||
            !LC32GuestUsesClassicIPadScreen() ||
            !(LC32AsksLandscapeGLRoot() || LC32GameProfileLandscapeGLRoot()) ||
            LC32GetGuestExecutableSDKVersion() >= 0x60000 ||
            LC32NativeWindowRootViewController(window) ||
            !pthread_main_np() || LC32SuppressGuestOrientationQuery ||
            !Dynarmic_guest_thread_is_registered()) return;
    LC32FitClassicIPadSceneWindow(window);
    const CGRect windowBounds = LC32NativeViewBounds(window);
    if(!(windowBounds.size.width > 0) ||
            !(windowBounds.size.width < windowBounds.size.height)) return;
    constexpr CGFloat epsilon = 0.5;
    const bool canvasSized = fabs(windowBounds.size.width - 768) < epsilon &&
        fabs(windowBounds.size.height - 1024) < epsilon;
    if(!canvasSized && !objc_getAssociatedObject(
            window, LC32ClassicIPadContentScaleKey)) return;
    UIView *view = LC32NativeViewSubviews(window).firstObject;
    if(!view || ![LC32NativeViewLayer(view) isKindOfClass:eaglLayerClass] ||
            !LC32TransformNearlyEquals(
                LC32NativeViewTransform(view), CGAffineTransformIdentity) ||
            LC32PhoneCanvasHasLockedPortraitGLRoot(view, false))
        return;
    UIResponder *next = view.nextResponder;
    Class controllerClass = next ? object_getClass(next) : Nil;
    if(![next isKindOfClass:UIViewController.class] ||
            !LC32ObjectUsesGuestClass(next) ||
            !LC32NativeLegacyRotationUsesLegacyPolicy(controllerClass))
        return;
    SEL should = @selector(shouldAutorotateToInterfaceOrientation:);
    auto accepts = [&](UIInterfaceOrientation orientation) {
        LC32GuestOrientationQueryScope queryScope;
        return ((BOOL (*)(id, SEL, UIInterfaceOrientation))objc_msgSend)(
            next, should, orientation) != NO;
    };
    rotating = true;
    @try {
        if(accepts(UIInterfaceOrientationPortrait) ||
                accepts(UIInterfaceOrientationPortraitUpsideDown)) return;
        const LC32GuestUIKitPolicy &policy = LC32GuestInterfacePolicy();
        bool constrains = policy.constrainsControllerOrientations;
        UIInterfaceOrientationMask declared = policy.declaredOrientations;
        if(const char *guestExecutable = getenv("LC32_GUEST_EXECUTABLE");
                guestExecutable && guestExecutable[0]) {
            NSString *path = [NSString stringWithUTF8String:guestExecutable];
            NSDictionary *info = [NSBundle bundleWithPath:
                path.stringByDeletingLastPathComponent].infoDictionary;
            id ipadNames = info[@"UISupportedInterfaceOrientations~ipad"];
            if([ipadNames isKindOfClass:NSArray.class] &&
                    [(NSArray *)ipadNames count] != 0) {
                UIInterfaceOrientationMask ipadMask = 0;
                for(id value in (NSArray *)ipadNames) {
                    if(![value isKindOfClass:NSString.class]) continue;
                    ipadMask |= LC32MaskForInterfaceOrientation(
                        LC32InterfaceOrientationFromName(value));
                }
                if(ipadMask) {
                    constrains = true;
                    declared = ipadMask;
                }
            }
        }
        const bool right = (!constrains ||
                (declared & UIInterfaceOrientationMaskLandscapeRight)) &&
            accepts(UIInterfaceOrientationLandscapeRight);
        const bool left = (!constrains ||
                (declared & UIInterfaceOrientationMaskLandscapeLeft)) &&
            accepts(UIInterfaceOrientationLandscapeLeft);
        if(!right && !left) return;
        UIWindowScene *scene = window.windowScene;
        const UIInterfaceOrientation sceneSide = scene
            ? scene.interfaceOrientation : UIInterfaceOrientationUnknown;
        UIInterfaceOrientation side = UIInterfaceOrientationUnknown;
        if(sceneSide == UIInterfaceOrientationLandscapeRight && right) {
            side = UIInterfaceOrientationLandscapeRight;
        } else if(sceneSide == UIInterfaceOrientationLandscapeLeft && left) {
            side = UIInterfaceOrientationLandscapeLeft;
        } else if(policy.preferredOrientation ==
                UIInterfaceOrientationLandscapeLeft && left) {
            side = UIInterfaceOrientationLandscapeLeft;
        } else if(policy.preferredOrientation ==
                UIInterfaceOrientationLandscapeRight && right) {
            side = UIInterfaceOrientationLandscapeRight;
        } else {
            side = right ? UIInterfaceOrientationLandscapeRight
                         : UIInterfaceOrientationLandscapeLeft;
        }
        // The last question iPhone OS asked was about the side it turned to.
        (void)accepts(side);
        if(LC32NativeViewSubviews(window).firstObject != view ||
                view.nextResponder != next) return;
        UIViewController *controller = (UIViewController *)next;
        const CGAffineTransform target = CGAffineTransformMakeRotation(
            side == UIInterfaceOrientationLandscapeLeft ? -M_PI_2 : M_PI_2);
        objc_setAssociatedObject(controller,
            LC32FullScreenRootlessControllerOrientationKey, @(side),
            OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [UIView performWithoutAnimation:^{
            [CATransaction begin];
            [CATransaction setDisableActions:YES];
            @try {
                [controller willRotateToInterfaceOrientation:side duration:0];
                if(LC32NativeViewSuperview(view) == window &&
                        view.nextResponder == controller) {
                    LC32NativeSetViewTransform(view, target);
                    LC32NativeSetViewBounds(view, CGRectMake(0, 0, 1024, 768));
                    LC32NativeSetViewCenter(view, CGPointMake(384, 512));
                    objc_setAssociatedObject(view, LC32ClassicIPadRootCanvasKey,
                        [NSValue valueWithCGSize:CGSizeMake(1024, 768)],
                        OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                    objc_setAssociatedObject(view,
                        LC32ClassicIPadRestoredSizeKey, nil,
                        OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                }
            } @finally {
                [CATransaction commit];
            }
        }];
        if(layoutView && Dynarmic_guest_thread_is_registered() &&
                LC32NativeViewSuperview(view) == window &&
                view.nextResponder == controller) {
            LC32NativeSetViewNeedsLayout(view);
            LC32NativeLayoutViewIfNeeded(view);
        }
        [controller didRotateFromInterfaceOrientation:
            UIInterfaceOrientationPortrait];
    } @finally {
        rotating = false;
    }
}

/* The gate is open: ask phone-canvas roots on a fixed landscape canvas
 * whether they allow landscape only (LC32LegacyRootControllerTurnsLandscape),
 * refit portrait-canvas roots that do, and publish their narrower orientation
 * mask to the container so tilting upright after a sideways launch does not
 * rotate the scene to portrait. */
static bool LC32LegacyRootControllerTurnsLandscape(
    UIViewController *controller, UIView *contentView);
static void LC32TurnLandscapeOnlyRootCanvasesAfterStartup(void) {
    if(!LC32GuestUsesFixedLandscapePhoneCanvas()) return;
    for(UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if(![scene isKindOfClass:UIWindowScene.class]) continue;
        for(UIWindow *window in ((UIWindowScene *)scene).windows) {
            if(!window.guest_selfOrNull) continue;
            LC32LegacyIPadContainerController *container =
                LC32LegacyContainerForWindow(window);
            if(!container || !container.isViewLoaded ||
                    !LC32GeometryModePreservesPhoneCanvas(
                        container.geometryMode))
                continue;
            UIViewController *content = container.guestContentController;
            UIView *contentView = nil;
            if(!content || !LC32NativeViewIfLoaded(content, &contentView) ||
                    !contentView ||
                    !LC32LegacyRootControllerTurnsLandscape(content, contentView))
                continue;
            if(container.geometryMode ==
                    LC32LegacyIPadGeometryModePreservePhonePortraitCanvas) {
                [container fitGuestContentForViewport:container.view.bounds
                    hostOrientation:UIInterfaceOrientationUnknown];
            }
            if(@available(iOS 16.0, *)) {
                if(!LC32WindowIsPortraitHosted(window)) {
                    [container setNeedsUpdateOfSupportedInterfaceOrientations];
                }
            }
        }
    }
}

/* Startup holds guest orientation queries back until the launch work is done,
 * which can outlast the timed attempts from makeKeyAndVisible (NOM5 blocks
 * in network set-up), so the root stayed unturned until the phone turned. */
static void LC32RotatePortraitPhoneCanvasControllersAfterStartup(void) {
    if(!LC32GuestUsesFixedPortraitPhoneCanvas()) return;
    for(UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if(![scene isKindOfClass:UIWindowScene.class]) continue;
        for(UIWindow *window in ((UIWindowScene *)scene).windows) {
            if(!window.guest_selfOrNull) continue;
            LC32FitPortraitPhoneCanvasWindow(window);
            LC32RotatePortraitPhoneCanvasController(window);
        }
    }
}

void LC32WatchPortraitPhoneCanvasWindow(UIWindow *window) {
    if(!LC32GuestUsesFixedPortraitPhoneCanvas()) return;
    static NSHashTable<UIWindow *> *windows;
    if(!windows) {
        windows = [NSHashTable weakObjectsHashTable];
#if !__has_feature(objc_arc)
        [windows retain];
#endif
        [UIDevice.currentDevice beginGeneratingDeviceOrientationNotifications];
        [NSNotificationCenter.defaultCenter
            addObserverForName:UIDeviceOrientationDidChangeNotification
            object:nil queue:NSOperationQueue.mainQueue
            usingBlock:^(NSNotification *) {
                for(UIWindow *watched in windows.allObjects) {
                    LC32RotatePortraitPhoneCanvasController(watched);
                }
            }];
    }
    [windows addObject:window];
}

void LC32ScheduleRootlessWindowLayerLayout(UIWindow *window) {
    if(!LC32WindowUsesRootlessPhoneCanvas(window) ||
            objc_getAssociatedObject(
                window, LC32LegacyWindowLayersLayoutPendingKey)) return;
    objc_setAssociatedObject(window, LC32LegacyWindowLayersLayoutPendingKey,
        @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    /* Early engines add their renderer to an existing nested canvas after
     * the initial makeKeyAndVisible/orientation calls. Coalesce insertions
     * and inspect the settled native layer hierarchy without forcing guest
     * layout or scanning on display frames/global UIView layout callbacks. */
    dispatch_async(dispatch_get_main_queue(), ^{
        objc_setAssociatedObject(window, LC32LegacyWindowLayersLayoutPendingKey,
            nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        LC32FitLegacyDirectWindowLayers(window);
    });
}

/* LegacyRotation.mm, after UIKit rebuilt the transform layers of a window
 * without a guest controller. It drops the quarter turn 9mm's window got while
 * its logo movie was the root. A device turn is followed by a refit, but UIKit
 * also rebuilds them when the player comes back to the game, and the picture
 * then stood sideways and cut off until the phone was turned. */
extern "C" void LC32UIKitWindowLayersRebuilt(UIWindow *window) {
    if(pthread_main_np()) LC32ScheduleRootlessWindowLayerLayout(window);
}

static char LC32PhoneCanvasGeometryGuessKey;

/* Controls laid out past the portrait width of a 320-wide root (Zenonia 5's
 * cocos2d buttons at x=448) show it expects UIKit to turn it to landscape,
 * even when the root is the GL view itself. */
bool LC32PhoneCanvasContentHasLandscapeLayout(UIView *contentView) {
    const CGRect bounds = LC32NativeViewBounds(contentView);
    const CGFloat canvasLong = LC32GuestPhoneCanvasLongEdge();
    constexpr CGFloat epsilon = 0.5;
    if(fabs(bounds.size.width - LC32GuestPhoneCanvasShortEdge()) >= epsilon) return false;
    for(UIView *child in LC32NativeViewSubviews(contentView)) {
        const CGSize size = LC32NativeViewBounds(child).size;
        const CGPoint center = LC32NativeViewCenter(child);
        const CGRect frame = CGRectMake(center.x - size.width * 0.5,
            center.y - size.height * 0.5, size.width, size.height);
        if(CGRectGetMaxX(frame) > LC32GuestPhoneCanvasShortEdge() + epsilon &&
                CGRectGetMinX(frame) < canvasLong &&
                CGRectGetMaxY(frame) <= LC32GuestPhoneCanvasShortEdge() + epsilon) {
            return true;
        }
    }
    return false;
}

/* A full-size, unturned portrait GL child (Star Battalion's EAGLView under
 * a plain controller view) fixes the drawable contract: the engine rotates
 * in its projection. Landscape overlays added later (Game Center, movies,
 * Gameloft online views) must not turn that canvas into a landscape one. */
bool LC32PhoneCanvasHasPortraitGLChild(UIView *contentView) {
    static Class eaglLayerClass = NSClassFromString(@"CAEAGLLayer");
    const CGSize size = LC32NativeViewBounds(contentView).size;
    if(!(size.width < size.height)) return false;
    for(UIView *child in LC32NativeViewSubviews(contentView)) {
        if([LC32NativeViewLayer(child) isKindOfClass:eaglLayerClass] &&
                CGSizeEqualToSize(LC32NativeViewBounds(child).size, size) &&
                LC32TransformNearlyEquals(LC32NativeViewTransform(child),
                                          CGAffineTransformIdentity)) {
            return true;
        }
    }
    return false;
}

static char LC32LockedPortraitGLRootKey;
/* Set on a GL root when LC32LegacyPhoneCanvasGeometryMode chose the portrait
 * canvas only because its -setTransform: verdict was still unknown. */
static char LC32LockedPortraitGLRootFallbackKey;

/* GL roots whose -setTransform: verdict could not be probed yet (see
 * LC32PhoneCanvasHasLockedPortraitGLRoot). Main thread only; compared by
 * pointer so adding one never calls a guest -hash/-isEqual:. */
static NSHashTable<UIView *> *LC32PendingLockedPortraitGLRoots;
static CFRunLoopObserverRef LC32PendingLockedPortraitGLRootObserver;
bool LC32PhoneCanvasHasLockedPortraitGLRoot(
    UIView *contentView, bool allowProbe);

/* True once for a root whose portrait canvas came from the unknown-verdict
 * fallback and whose probe has since found that it forwards rotations: its
 * container should classify it again. Clears the fallback mark once the
 * verdict is known either way. */
static bool LC32PhoneCanvasLockedPortraitGLRootFallbackResolved(UIView *view) {
    if(!view || !objc_getAssociatedObject(
            view, &LC32LockedPortraitGLRootFallbackKey)) {
        return false;
    }
    NSNumber *verdict =
        objc_getAssociatedObject(view, &LC32LockedPortraitGLRootKey);
    if(!verdict) return false;
    objc_setAssociatedObject(view, &LC32LockedPortraitGLRootFallbackKey,
        nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return !verdict.boolValue;
}

static void LC32ProbePendingLockedPortraitGLRoots(void) {
    NSArray<UIView *> *views =
        LC32PendingLockedPortraitGLRoots.allObjects;
    [LC32PendingLockedPortraitGLRoots removeAllObjects];
    for(UIView *view in views) {
        /* A root the game already took off its window is probed again if
         * it is installed again. */
        if(!LC32NativeViewWindow(view)) continue;
        if(LC32PhoneCanvasHasLockedPortraitGLRoot(view, true)) continue;
        /* Refit only on a known forwarding verdict; an inconclusive probe
         * (the root is turned) waits for a later install or layout. */
        NSNumber *verdict =
            objc_getAssociatedObject(view, &LC32LockedPortraitGLRootKey);
        if(!verdict || verdict.boolValue || !objc_getAssociatedObject(
                view, &LC32LockedPortraitGLRootFallbackKey)) {
            continue;
        }
        /* The install-time fallback kept this root on the portrait canvas;
         * it forwards the turn after all, so let its container classify it
         * as any other GL root. A container not in a scene yet does so on
         * its next layout (-fitGuestContentForViewport:hostOrientation:). */
        for(UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
            if(![scene isKindOfClass:UIWindowScene.class]) continue;
            for(UIWindow *window in ((UIWindowScene *)scene).windows) {
                LC32LegacyIPadContainerController *container =
                    LC32LegacyContainerForWindow(window);
                if([container isGuestContentView:view]) {
                    [container refitAfterLockedPortraitGLRootProbe];
                }
            }
        }
    }
}

/* Probe deferred roots at the first idle of the outermost main run loop
 * once guest orientation callbacks are allowed: the boundary the startup
 * gate (LC32_UIKit_UIApplicationMain) uses for the renderer's first turn. */
static void LC32ScheduleLockedPortraitGLRootProbe(UIView *view) {
    if(!view) return;
    if(!pthread_main_np()) {
        /* The copied block keeps the view alive until main adds it to the
         * weak table. */
        dispatch_async(dispatch_get_main_queue(), ^{
            LC32ScheduleLockedPortraitGLRootProbe(view);
        });
        return;
    }
    if(objc_getAssociatedObject(view, &LC32LockedPortraitGLRootKey)) return;
    if(!LC32PendingLockedPortraitGLRoots) {
        LC32PendingLockedPortraitGLRoots = [[NSHashTable alloc]
            initWithOptions:NSPointerFunctionsWeakMemory |
                NSPointerFunctionsObjectPointerPersonality
                   capacity:1];
    }
    [LC32PendingLockedPortraitGLRoots addObject:view];
    if(LC32PendingLockedPortraitGLRootObserver) return;
    LC32PendingLockedPortraitGLRootObserver =
        CFRunLoopObserverCreateWithHandler(kCFAllocatorDefault,
            kCFRunLoopBeforeWaiting, true, LONG_MAX,
            ^(CFRunLoopObserverRef observer, CFRunLoopActivity) {
                if(LC32GuestCallbackDepth() >
                        LC32GuestOrientationStartupCallbackDepth ||
                        !LC32CanQueryGuestOrientation()) {
                    return;
                }
                CFRunLoopObserverInvalidate(observer);
                CFRelease(observer);
                LC32PendingLockedPortraitGLRootObserver = nullptr;
                LC32ProbePendingLockedPortraitGLRoots();
            });
    CFRunLoopAddObserver(CFRunLoopGetMain(),
        LC32PendingLockedPortraitGLRootObserver, kCFRunLoopCommonModes);
}

/* A guest CAEAGLLayer root view whose guest class hierarchy overrides
 * -setTransform: and actually rejects a rotation (PopCap's GameView in
 * Zuma's Revenge, an empty override, and LC32PhoneProjectionRenderer in the
 * phone canvas test) owns its own GL projection inside a portrait drawable.
 * The verdict comes from calling that override once, so only probe when
 * guest orientation callbacks are allowed (after the startup gate, on a
 * registered main thread, not from a suppressed native callback) and
 * allowProbe is set (install time, not host layout). Otherwise answer
 * "locked" without caching it and probe at the next safe idle, which
 * refits the container if the root turned out to forward the rotation. */
bool LC32PhoneCanvasHasLockedPortraitGLRoot(
        UIView *contentView, bool allowProbe) {
    static Class eaglLayerClass = NSClassFromString(@"CAEAGLLayer");
    if(!contentView ||
            ![LC32NativeViewLayer(contentView) isKindOfClass:eaglLayerClass]) {
        return false;
    }
    if(NSNumber *cached = objc_getAssociatedObject(
            contentView, &LC32LockedPortraitGLRootKey)) {
        return cached.boolValue;
    }
    Class guestClass = nil;
    Class nativeSuper = UIView.class;
    for(Class cls = object_getClass(contentView); cls && cls != UIView.class;
            cls = class_getSuperclass(cls)) {
        if([(id)cls isGuestClass]) {
            if(!guestClass) guestClass = cls;
        } else if(guestClass) {
            nativeSuper = cls;
            break;
        }
    }
    if(!guestClass ||
            class_getMethodImplementation(guestClass, @selector(setTransform:)) ==
                class_getMethodImplementation(nativeSuper, @selector(setTransform:))) {
        return false;
    }
    if(!allowProbe || !pthread_main_np() ||
            !LC32CanQueryGuestOrientation()) {
        /* Probing is unavailable (startup, off-main root assignment or host
         * layout). Stay conservative without caching so a rotation-rejecting
         * GL root keeps its portrait drawable, and retry when it is safe. */
        LC32ScheduleLockedPortraitGLRootProbe(contentView);
        return true;
    }
    const CGAffineTransform original = LC32NativeViewTransform(contentView);
    if(!LC32TransformNearlyEquals(original, CGAffineTransformIdentity)) {
        return false;
    }
    static bool probing = false;
    /* A layout the override itself triggers must not promote the root to
     * the landscape canvas before the verdict exists. */
    if(probing) return true;
    bool rejected = false;
    probing = true;
    @try {
        const CGAffineTransform probe =
            CGAffineTransformMake(0, 1, -1, 0, 0, 0);
        ((void (*)(id, SEL, CGAffineTransform))objc_msgSend)(
            contentView, @selector(setTransform:), probe);
        rejected = LC32TransformNearlyEquals(
            LC32NativeViewTransform(contentView), original);
        if(!rejected) {
            ((void (*)(id, SEL, CGAffineTransform))objc_msgSend)(
                contentView, @selector(setTransform:), original);
            if(!LC32TransformNearlyEquals(
                    LC32NativeViewTransform(contentView), original)) {
                LC32NativeSetViewTransform(contentView, original);
            }
        }
    } @finally {
        probing = false;
    }
    objc_setAssociatedObject(contentView, &LC32LockedPortraitGLRootKey,
        @(rejected), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return rejected;
}

bool LC32PhoneCanvasGeometryModeWasGuessed(UIViewController *controller) {
    return controller && objc_getAssociatedObject(
        controller, &LC32PhoneCanvasGeometryGuessKey) != nil;
}

/* The container's canvas mode from before a movie root replaced its content
 * (see LC32_UIKit_SetWindowRootViewController). */
static char LC32PreMovieGeometryModeKey;

/* A full-screen movie controller (or a guest subclass of one) that the game
 * makes its window root. */
bool LC32ControllerIsMoviePlayer(UIViewController *controller) {
    static Class movieController;
    if(!movieController)
        movieController = NSClassFromString(@"MPMoviePlayerViewController");
    return controller && movieController &&
        [controller isKindOfClass:movieController];
}

/* iOS 6+ turned a landscape-only navigation root and laid its pages out at
 * 568x320. The navigation view's own children are UIKit's full-size transition
 * views, so the child checks in LC32LegacyPhoneCanvasGeometryMode take them for
 * a portrait drawable (DOOM Classic's 568x320 menu pages then showed unturned
 * and cut off). */
bool LC32NavigationRootTurnsLandscape(UIViewController *controller) {
    const LC32GuestUIKitPolicy &policy = LC32GuestInterfacePolicy();
    return [controller isKindOfClass:UINavigationController.class] &&
        LC32GuestUsesFixedLandscapePhoneCanvas() &&
        LC32GetGuestExecutableSDKVersion() >= 0x60000 &&
        policy.constrainsControllerOrientations &&
        !(policy.declaredOrientations &
          (UIInterfaceOrientationMaskPortrait |
           UIInterfaceOrientationMaskPortraitUpsideDown));
}

/* @YES or @NO once a controller was asked; see below. */
static char LC32LegacyGLRootTurnsLandscapeKey;
/* Unity 3's controller, or a subclass (Unity 3.5's UnityViewController_IOS6). */
static bool LC32IsUnityViewController(UIViewController *controller) {
    for(Class cls = object_getClass(controller);
            cls && cls != UIViewController.class;
            cls = class_getSuperclass(cls)) {
        if(strcmp(class_getName(cls), "UnityViewController") == 0) return true;
    }
    return false;
}

/* Unity 4+'s controller base (e.g. UnityDefaultViewController). Its
 * onForcedOrientation: calls OrientView(_rootView, orient), setting a ±90°
 * transform on UnityView for pre-iOS-8 portrait window coordinates. */
static bool LC32IsUnityViewControllerBase(UIViewController *controller) {
    for(Class cls = object_getClass(controller);
            cls && cls != UIViewController.class;
            cls = class_getSuperclass(cls)) {
        if(strcmp(class_getName(cls), "UnityViewControllerBase") == 0)
            return true;
    }
    return false;
}

/* Unity's own launch/forced view turn must be replaced (see unityViewTurn in
 * LC32GameProfile.h): by its profile, or automatically while a Unity 3
 * (UnityViewController) or Unity 4+ (UnityViewControllerBase) controller owns
 * a fixed landscape phone canvas. */
static bool LC32UIKitReplacesUnityViewTurn(
        LC32LegacyIPadContainerController *container) {
    if(LC32GameProfileUnityViewTurn()) return true;
    return container &&
        LC32AllowsAutomaticUnityViewTurn() &&
        LC32GuestUsesFixedLandscapePhoneCanvas() &&
        container.geometryMode ==
            LC32LegacyIPadGeometryModePreservePhoneLandscapeCanvas &&
        (LC32IsUnityViewController(container.guestContentController) ||
         LC32IsUnityViewControllerBase(container.guestContentController));
}

/* Before iOS 6, UIKit asked the root's controller which sides it accepts as
 * soon as the window showed its view, and turned and resized that view to the
 * launch side, also when it was the GL view itself. An engine that draws its
 * landscape picture unturned relies on that (RAGE HD, Prince of Persia
 * Classic, Ancient War) and answers landscape only. One that turns the picture
 * in its projection keeps the old default answer, portrait only, by not
 * implementing the method (DOOM Resurrection), or refuses landscape too.
 *
 * The answer is needed before the first drawable allocation, so this does not
 * wait for LC32CanQueryGuestOrientation; the canvas is chosen when old UIKit
 * asked as well (root assignment, makeKeyAndVisible, a main-nib window's
 * addSubview:, or the end of launch for a main-nib window). Asking can change
 * the engine's state (RAGE HD recalibrates its accelerometer), so ask only
 * once, the launch side last. */
bool LC32LegacyGLRootTurnsLandscape(UIViewController *controller,
                                    UIView *contentView,
                                    bool cacheRefusal = true) {
    static Class eaglLayerClass = NSClassFromString(@"CAEAGLLayer");
    const SEL should = @selector(shouldAutorotateToInterfaceOrientation:);
    const LC32GuestUIKitPolicy &policy = LC32GuestInterfacePolicy();
    if(!LC32AsksLandscapeGLRoot() ||
            !LC32GuestUsesFixedLandscapePhoneCanvas() ||
            LC32GetGuestExecutableSDKVersion() >= 0x60000 ||
            (policy.declaredOrientations &
             (UIInterfaceOrientationMaskPortrait |
              UIInterfaceOrientationMaskPortraitUpsideDown)) ||
            ![LC32NativeViewLayer(contentView) isKindOfClass:eaglLayerClass] ||
            !LC32ObjectUsesGuestClass(controller) ||
            !LC32GuestClassHierarchyDefinesSelector(
                object_getClass(controller), should)) return false;
    NSNumber *answer = objc_getAssociatedObject(
        controller, &LC32LegacyGLRootTurnsLandscapeKey);
    if(!answer) {
        static bool asking = false;
        if(asking || !pthread_main_np() || LC32SuppressGuestOrientationQuery ||
                !Dynarmic_guest_thread_is_registered()) return false;
        /* The launch side; a plist with only a list names none. */
        const UIInterfaceOrientationMask declared = policy.declaredOrientations;
        UIInterfaceOrientation side = policy.preferredOrientation;
        if(!UIInterfaceOrientationIsLandscape(side)) {
            side = declared & UIInterfaceOrientationMaskLandscapeRight
                ? UIInterfaceOrientationLandscapeRight
                : UIInterfaceOrientationLandscapeLeft;
        }
        BOOL portrait, landscape;
        asking = true;
        @try {
            LC32GuestOrientationQueryScope queryScope;
            using Accepts = BOOL (*)(id, SEL, UIInterfaceOrientation);
            const Accepts accepts = reinterpret_cast<Accepts>(objc_msgSend);
            portrait = accepts(controller, should,
                UIInterfaceOrientationPortrait);
            landscape = !portrait && accepts(controller, should, side);
            const UIInterfaceOrientation other =
                side == UIInterfaceOrientationLandscapeRight
                    ? UIInterfaceOrientationLandscapeLeft
                    : UIInterfaceOrientationLandscapeRight;
            if(!portrait && !landscape &&
                    (declared & LC32MaskForInterfaceOrientation(other))) {
                side = other;
                landscape = accepts(controller, should, side);
            }
        } @finally {
            asking = false;
        }
        answer = @(landscape);
        /* During a main-nib window's addSubview:, a game whose engine is not
         * initialized yet may refuse every orientation and only accept
         * landscape once didFinishLaunching finishes. Leave that refusal
         * uncached so post-launch adoption can ask again. */
        if(cacheRefusal || portrait || landscape) {
            objc_setAssociatedObject(controller,
                &LC32LegacyGLRootTurnsLandscapeKey, answer,
                OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        fprintf(stderr, "LC32: GL root controller %s %s\n",
            object_getClassName(controller),
            portrait ? "accepts portrait; not turned"
                : landscape ? "accepts landscape only; turned"
                : "refuses portrait and landscape; not turned");
    }
    /* A view that blocks UIKit's turn kept its portrait drawable. */
    if(!answer.boolValue ||
            LC32PhoneCanvasHasLockedPortraitGLRoot(contentView, true))
        return false;
    return true;
}

/* @YES or @NO once a controller was asked; see below. */
static char LC32LegacyRootControllerTurnsLandscapeKey;
/* Landscape-only orientation mask resolved by
 * LC32LegacyRootControllerTurnsLandscape, preserved across repeated
 * LC32ApplyLegacyWindowPolicy calls (e.g. a second makeKeyAndVisible). */
static char LC32LegacyRootControllerLandscapeMaskKey;

/* The constant a guest method returns when its code is nothing else: Thumb
 * `movs r0, #imm8; bx lr` or ARM `mov r0, #imm; bx lr` (Battleship Craft's
 * -supportedInterfaceOrientations is `movs r0, #0x18; bx lr`). Only the guest
 * runtime's method lookup runs; no game code. */
static bool LC32GuestMethodReturnsConstant(Class cls, SEL selector,
                                           u32 &value) {
    if(!cls || !Dynarmic_guest_thread_is_registered()) return false;
    const u32 guestClass = [(id)cls guest_self];
    if(!guestClass) return false;
    const u32 method = guest_class_getInstanceMethod(
        guestClass, guest_sel_registerName(sel_getName(selector)));
    u32 imp = 0;
    /* struct objc_method_32 { name, types, imp }. */
    if(!method || !read_guest_memory_with_permissions(
            u64(method) + 8, &imp, sizeof(imp), PROT_READ) || !imp)
        return false;
    if(imp & 1) {
        uint16_t code[2];
        if(!read_guest_memory_with_permissions(imp & ~1u, code, sizeof(code),
                PROT_READ | PROT_EXEC) ||
                (code[0] & 0xff00) != 0x2000 || code[1] != 0x4770)
            return false;
        value = code[0] & 0xff;
        return true;
    }
    u32 code[2];
    if((imp & 3) || !read_guest_memory_with_permissions(imp, code, sizeof(code),
            PROT_READ | PROT_EXEC) ||
            (code[0] & 0xfffff000) != 0xe3a00000 || code[1] != 0xe12fff1e)
        return false;
    const u32 rotate = ((code[0] >> 8) & 0xf) * 2;
    const u32 imm8 = code[0] & 0xff;
    value = rotate ? (imm8 >> rotate) | (imm8 << (32 - rotate)) : imm8;
    return true;
}

/* From iOS 6 the window's root controller, not the plist, picks the side:
 * UIKit turned a root whose -supportedInterfaceOrientations allows landscape
 * only, even when the plist also lists portrait. Battleship Craft (SDK 6.1,
 * plist landscape + portrait, BSRootViewController answers 0x18) lays its
 * menu out at 480x320 around a full-size GL ocean view; the content checks
 * below took that autoresized ocean view for a portrait drawable that rotates
 * in its own projection, so the menu stood upright on a 320-wide canvas
 * (three 137-point buttons overlapping) and its landscape-only presented
 * controllers came out squeezed. A plist with landscape only is left to the
 * existing checks; a GL root that blocks UIKit's turn stays portrait.
 *
 * Unlike the pre-iOS-6 rule above, this honours the startup gate (an iOS 6+
 * engine may answer from state its deferred setup creates). A method that
 * only returns a constant is read from its code instead, so the root gets the
 * landscape canvas before its first frame (Battleship Craft allocates its GL
 * storage once and never resizes it). Any other root installed during launch
 * keeps the content checks' canvas; once the gate opens,
 * LC32TurnLandscapeOnlyRootCanvasesAfterStartup asks, and the container's
 * next fit moves it to the landscape canvas from the cached answer. */
static bool LC32LegacyRootControllerTurnsLandscape(
        UIViewController *controller, UIView *contentView) {
    const SEL supported = @selector(supportedInterfaceOrientations);
    const LC32GuestUIKitPolicy &policy = LC32GuestInterfacePolicy();
    constexpr UIInterfaceOrientationMask portraitMask =
        UIInterfaceOrientationMaskPortrait |
        UIInterfaceOrientationMaskPortraitUpsideDown;
    if(!controller || !LC32GuestUsesFixedLandscapePhoneCanvas() ||
            LC32GetGuestExecutableSDKVersion() < 0x60000 ||
            !(policy.declaredOrientations & portraitMask) ||
            !(policy.declaredOrientations &
              UIInterfaceOrientationMaskLandscape) ||
            !LC32ObjectUsesGuestClass(controller) ||
            !LC32GuestClassHierarchyDefinesSelector(
                object_getClass(controller), supported)) return false;
    NSNumber *answer = objc_getAssociatedObject(
        controller, &LC32LegacyRootControllerTurnsLandscapeKey);
    if(!answer) {
        static bool asking = false;
        /* A layout pass (suppressed) only reads the cached verdict: even the
         * guest runtime's method lookup stays out of it. */
        if(asking || !pthread_main_np() || LC32SuppressGuestOrientationQuery)
            return false;
        UIInterfaceOrientationMask mask = 0;
        u32 constant = 0;
        const bool fromCode = LC32GuestMethodReturnsConstant(
            object_getClass(controller), supported, constant);
        if(fromCode) {
            mask = constant;
        } else {
            if(!LC32CanQueryGuestOrientation()) return false;
            asking = true;
            @try {
                LC32GuestOrientationQueryScope queryScope;
                using Supported = NSUInteger (*)(id, SEL);
                mask = (UIInterfaceOrientationMask)
                    reinterpret_cast<Supported>(objc_msgSend)(
                        controller, supported);
            } @finally {
                asking = false;
            }
        }
        mask &= policy.declaredOrientations;
        const bool landscapeOnly = mask && !(mask & portraitMask);
        answer = @(landscapeOnly);
        objc_setAssociatedObject(controller,
            &LC32LegacyRootControllerTurnsLandscapeKey, answer,
            OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        if(landscapeOnly) {
            objc_setAssociatedObject(controller,
                &LC32LegacyRootControllerLandscapeMaskKey, @(mask),
                OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            objc_setAssociatedObject(controller, LC32LegacyOrientationMaskKey,
                @(mask), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        fprintf(stderr, "LC32: root controller %s supports 0x%lx%s%s\n",
            object_getClassName(controller), (unsigned long)mask,
            fromCode ? " (constant in its code)" : "",
            landscapeOnly ? "; landscape only, turned" : "");
    }
    return answer.boolValue && !(contentView &&
        LC32PhoneCanvasHasLockedPortraitGLRoot(contentView, true));
}

static char LC32ModernIPadRootConstantPolicyKey;

/* On iPadOS, a multitasking host ignores -shouldAutorotate and
 * -supportedInterfaceOrientations on SDK 6-7 guest root controllers, rotating
 * portrait-locked OpenGL renderers sideways (e.g. Machines at War 3, whose
 * MainViewController returns constant NO / 0 while EAGLView allocates a
 * portrait 768x1024 drawable and rotates its own projection from UIDevice).
 * Keep such a constant-policy root in portrait when the guest's effective
 * plist policy permits portrait and the controller's constant policy excludes
 * the requested orientation. Cached per guest class; non-constant (dynamic)
 * policies are left untouched. */
extern "C" bool LC32UIKitModernIPadRootKeepsPortrait(
        UIWindow *window, UIViewController *controller,
        UIInterfaceOrientation orientation) {
#if LC32_UIKIT_COMPATIBILITY
    if(!pthread_main_np() || !window || !controller ||
            orientation == UIInterfaceOrientationPortrait ||
            !LC32MaskForInterfaceOrientation(orientation))
        return false;
    const uint32_t sdk = LC32GetGuestExecutableSDKVersion();
    if(sdk < 0x60000 || sdk >= 0x80000 ||
            !LC32NativeLegacyRotationEnabled() ||
            LC32IsKeyboardWindow(window))
        return false;
    const LC32LegacyCanvasPolicy &canvas = LC32GuestLegacyCanvasPolicy();
    if(!canvas.padHost || canvas.phoneCanvasHost) return false;
    if(!LC32ObjectUsesGuestClass(controller)) return false;
    const UIInterfaceOrientationMask declared =
        LC32GuestInterfacePolicy().declaredOrientations;
    if(!(declared & UIInterfaceOrientationMaskPortrait)) return false;

    const Class cls = object_getClass(controller);
    NSNumber *cached = objc_getAssociatedObject(
        (id)cls, &LC32ModernIPadRootConstantPolicyKey);
    long long policyValue = -1;
    if(cached) {
        policyValue = cached.longLongValue;
    } else {
        if(LC32SuppressGuestOrientationQuery ||
                !Dynarmic_guest_thread_is_registered())
            return false;
        const SEL supportedSel = @selector(supportedInterfaceOrientations);
        const SEL shouldSel = @selector(shouldAutorotate);
        u32 constant = 0;
        if(LC32GuestClassHierarchyDefinesSelector(cls, supportedSel)) {
            if(LC32GuestMethodReturnsConstant(cls, supportedSel, constant)) {
                if(constant == 0) {
                    policyValue = 0;
                } else if(constant & UIInterfaceOrientationMaskPortrait) {
                    policyValue = (long long)constant;
                }
            }
        } else if((declared & ~UIInterfaceOrientationMaskPortrait) == 0 &&
                LC32GuestClassHierarchyDefinesSelector(cls, shouldSel) &&
                LC32GuestMethodReturnsConstant(cls, shouldSel, constant) &&
                constant == 0) {
            policyValue = 0;
        }
        objc_setAssociatedObject((id)cls,
            &LC32ModernIPadRootConstantPolicyKey, @(policyValue),
            OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    if(policyValue < 0) return false;
    if(policyValue == 0) return true;
    const UIInterfaceOrientationMask mask =
        (UIInterfaceOrientationMask)policyValue;
    return (mask & LC32MaskForInterfaceOrientation(orientation)) == 0;
#else
    (void)window;
    (void)controller;
    (void)orientation;
    return false;
#endif
}

LC32LegacyIPadGeometryMode LC32LegacyPhoneCanvasGeometryMode(
        UIViewController *controller) {
    if(LC32ControllerIsMoviePlayer(controller)) {
        /* 9mm plays its Gameloft logo by making its MPMoviePlayerViewController
         * subclass the window root. iOS 7 turned that root to landscape like
         * any other; it has no portrait drawable of its own, so the portrait
         * GL canvas would show the landscape movie letterboxed and sideways. */
        objc_setAssociatedObject(controller, &LC32PhoneCanvasGeometryGuessKey,
            nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        return LC32LegacyIPadGeometryModePreservePhoneLandscapeCanvas;
    }
    if(LC32NavigationRootTurnsLandscape(controller)) {
        objc_setAssociatedObject(controller, &LC32PhoneCanvasGeometryGuessKey,
            nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        return LC32LegacyIPadGeometryModePreservePhoneLandscapeCanvas;
    }
    UIView *contentView = nil;
    const bool loaded =
        LC32NativeViewIfLoaded(controller, &contentView) && contentView;
    objc_setAssociatedObject(controller, &LC32PhoneCanvasGeometryGuessKey,
        loaded ? nil : @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    if(loaded && LC32GameProfileLandscapeGLRoot()) {
        /* iOS 4 turned and resized a landscape-only root controller's view
         * even when it was the GL view itself (as iOS 6+ does below). RAGE
         * HD draws a 480x320 picture unturned and relies on that; other
         * old GL roots rotate in their projection instead, so without this
         * per-game opt-in the controller is asked (below). */
        static Class eaglLayerClass = NSClassFromString(@"CAEAGLLayer");
        if([LC32NativeViewLayer(contentView) isKindOfClass:eaglLayerClass] &&
                !(LC32GuestInterfacePolicy().declaredOrientations &
                  (UIInterfaceOrientationMaskPortrait |
                   UIInterfaceOrientationMaskPortraitUpsideDown))) {
            return LC32LegacyIPadGeometryModePreservePhoneLandscapeCanvas;
        }
    }
    if(loaded && LC32LegacyGLRootTurnsLandscape(controller, contentView))
        return LC32LegacyIPadGeometryModePreservePhoneLandscapeCanvas;
    if(loaded && LC32LegacyRootControllerTurnsLandscape(controller, contentView))
        return LC32LegacyIPadGeometryModePreservePhoneLandscapeCanvas;
    if(loaded) {
        const CGRect bounds = LC32NativeViewBounds(contentView);
        const CGFloat shortEdge = MIN(
            bounds.size.width, bounds.size.height);
        const CGFloat longEdge = MAX(
            bounds.size.width, bounds.size.height);
        constexpr CGFloat epsilon = 0.5;
        static Class eaglLayerClass = NSClassFromString(@"CAEAGLLayer");
        const bool isEAGLRoot =
            [LC32NativeViewLayer(contentView) isKindOfClass:eaglLayerClass];
        /* A 568h SDK 6+ game's MainWindow.nib often still archives its
         * EAGLView at the iPhone 4 320x480 size (Real Racing 2 1.13.03);
         * match it so rotatedGLRoot still classifies it as landscape. */
        if(fabs(shortEdge - LC32GuestPhoneCanvasShortEdge()) < epsilon &&
                (fabs(longEdge - LC32GuestPhoneCanvasLongEdge()) < epsilon ||
                 (isEAGLRoot && fabs(longEdge - 480.0) < epsilon))) {
            /* The GL surface may be the controller's view itself or an
             * unturned child covering it (Star Battalion's nib wraps its
             * EAGLView in a plain controller view). */
            const bool portraitGLChild =
                LC32PhoneCanvasHasPortraitGLChild(contentView);
            const bool lockedPortraitGLRoot =
                bounds.size.width < bounds.size.height &&
                LC32TransformNearlyEquals(
                    LC32NativeViewTransform(contentView),
                    CGAffineTransformIdentity) &&
                LC32PhoneCanvasHasLockedPortraitGLRoot(contentView, true);
            const bool portraitGLSurface = portraitGLChild || isEAGLRoot;
            /* iOS 6 turned and resized a landscape-only root even when it
             * is the GL view itself (Zenonia 5's cocos2d EAGLView), before
             * the engine sized its framebuffer at makeKeyAndVisible. A guest
             * GL view that overrides -setTransform: blocks UIKit's rotation
             * and keeps a portrait drawable instead. */
            const bool rotatedGLRoot =
                isEAGLRoot &&
                !lockedPortraitGLRoot &&
                LC32GetGuestExecutableSDKVersion() >= 0x60000 &&
                !(LC32GuestInterfacePolicy().declaredOrientations &
                  (UIInterfaceOrientationMaskPortrait |
                   UIInterfaceOrientationMaskPortraitUpsideDown));
            const bool landscapeLayout = rotatedGLRoot ||
                (!portraitGLChild && !lockedPortraitGLRoot &&
                 LC32PhoneCanvasContentHasLandscapeLayout(contentView));
            if(LC32GuestUsesFixedLandscapePhoneCanvas() &&
                    bounds.size.width < bounds.size.height &&
                    LC32TransformNearlyEquals(
                        LC32NativeViewTransform(contentView),
                        CGAffineTransformIdentity) &&
                    portraitGLSurface && !landscapeLayout) {
                /* An unturned portrait GL surface can rotate in the engine's
                 * projection matrix. Preserve it before the first drawable
                 * allocation; some old renderers never reallocate storage.
                 * Matching only the short/long edges loses this contract. */
                if(lockedPortraitGLRoot && !objc_getAssociatedObject(
                        contentView, &LC32LockedPortraitGLRootKey)) {
                    /* Only the unknown -setTransform: verdict decided this;
                     * the deferred probe may still turn it landscape. */
                    objc_setAssociatedObject(contentView,
                        &LC32LockedPortraitGLRootFallbackKey, @YES,
                        OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                }
                return LC32LegacyIPadGeometryModePreservePhonePortraitCanvas;
            }
            /* Old applications often follow setRootViewController: with a
             * redundant addSubview:. Modern controller containment makes
             * that reparent invalid, so normalize either archived ordering
             * to the landscape canvas which that second call established. */
            return LC32LegacyIPadGeometryModePreservePhoneLandscapeCanvas;
        }
        if(LC32GuestUsesFixedLandscapePhoneCanvas()) {
            /* UIKit may already have sized the root to the scene. Its
             * children still show which drawable the game built: a
             * landscape 480x320 view (Zenonia 2's title UI) expects iOS 4
             * to have turned the root, a portrait 320x480 GL child
             * (Grabatron) rotates in its own projection. */
            constexpr CGFloat epsilon = 0.5;
            const CGFloat canvasLong = LC32GuestPhoneCanvasLongEdge();
            for(UIView *child in LC32NativeViewSubviews(contentView)) {
                const CGSize size = LC32NativeViewBounds(child).size;
                if(fabs(size.width - canvasLong) < epsilon &&
                        fabs(size.height - LC32GuestPhoneCanvasShortEdge()) < epsilon) {
                    return LC32LegacyIPadGeometryModePreservePhoneLandscapeCanvas;
                }
                if(fabs(size.width - LC32GuestPhoneCanvasShortEdge()) < epsilon &&
                        fabs(size.height - canvasLong) < epsilon) {
                    return LC32LegacyIPadGeometryModePreservePhonePortraitCanvas;
                }
            }
        }
    }
    return LC32GuestUsesFixedLandscapePhoneCanvas()
        ? LC32LegacyIPadGeometryModePreservePhonePortraitCanvas
        : LC32LegacyIPadGeometryModePreservePhoneLandscapeCanvas;
}

bool LC32UsesClassicFullScreenViewport(UIWindow *window) {
    UIScreen *screen = window.screen ?: UIScreen.mainScreen;
    const CGRect screenBounds = screen.bounds;
    const CGFloat screenShortEdge = MIN(
        screenBounds.size.width, screenBounds.size.height);
    return (LC32GuestNeedsLegacyIPadCanvas() ||
            LC32GuestUsesFixedLandscapePhoneCanvas()) &&
           LC32GuestInterfacePolicy().statusBarHidden &&
           screenShortEdge > 0 && screenShortEdge < 600;
}

CGRect LC32LegacyViewportInView(UIWindow *window, UIView *view) {
    const CGRect fallback = LC32NativeViewBounds(view);
    if(!window || !view || !window.windowScene) return fallback;
    CGRect classicBounds, classicScene;
    if(LC32GetClassicWindowGeometry(window, &classicBounds, &classicScene))
        return [view convertRect:classicBounds fromView:window];

    id<UICoordinateSpace> sourceSpace = nil;
    CGRect sourceBounds = CGRectZero;
    UIScreen *screen = window.screen ?: UIScreen.mainScreen;
    const CGRect screenBounds = screen.bounds;
    if(LC32UsesClassicFullScreenViewport(window)) {
        /* Full-screen legacy games draw behind modern safe-area insets. The
         * compatibility root is translated relative to UIScreen, so convert
         * the complete display rect instead of copying its origin and size. */
        sourceSpace = screen.coordinateSpace;
        sourceBounds = screenBounds;
    } else {
        UIWindowScene *scene = window.windowScene;
        if(@available(iOS 26.0, *)) {
            sourceSpace = (id<UICoordinateSpace>)LC32ObjectProperty(
                scene.effectiveGeometry, "coordinateSpace");
        }
        if(!sourceSpace) sourceSpace = scene.coordinateSpace;
        sourceBounds = sourceSpace.bounds;
    }
    if(!sourceSpace || !(sourceBounds.size.width > 0) ||
            !(sourceBounds.size.height > 0)) {
        return fallback;
    }

    const CGRect viewport = [view convertRect:sourceBounds
                           fromCoordinateSpace:sourceSpace];
    return isfinite(viewport.origin.x) && isfinite(viewport.origin.y) &&
           isfinite(viewport.size.width) &&
           isfinite(viewport.size.height) &&
           viewport.size.width > 0 && viewport.size.height > 0
        ? viewport : fallback;
}

UIInterfaceOrientation LC32WindowSceneOrientation(
        UIWindow *window, CGRect sceneBounds) {
    UIWindowScene *scene = window.windowScene;
    UIInterfaceOrientation orientation = UIInterfaceOrientationUnknown;
    if(@available(iOS 26.0, *)) {
        orientation = scene.effectiveGeometry.interfaceOrientation;
    }
    if(orientation == UIInterfaceOrientationUnknown) {
        orientation = scene.interfaceOrientation;
    }
    if(LC32MaskForInterfaceOrientation(orientation)) {
        if([window isKeyWindow]) {
            LC32CacheSettledLegacyOrientation(window, orientation);
        }
    } else {
        orientation = LC32SettledLegacyOrientation(
            window, UIInterfaceOrientationMaskAll);
    }
    (void)sceneBounds;
    return orientation;
}

/* A main-nib window is still 320x480 when the container is installed. UIKit
 * sizes the root view to the scene first, so growing the window afterwards
 * adds the same delta again through the root view's flexible autoresizing
 * (Star Battalion: 1268x484), and the canvas is centered off-screen. Under
 * legacy rotation the (possibly quarter-turned) root view must exactly cover
 * the window. */
static void LC32CoverLegacyWindowWithRootView(UIWindow *window,
                                              UIView *rootView) {
    if(!LC32NativeLegacyRotationEnabled() || !rootView) return;
    const CGRect windowBounds = LC32NativeViewBounds(window);
    CGSize rootSize = windowBounds.size;
    if(fabs(LC32NativeViewTransform(rootView).b) > 0.5) {
        rootSize = CGSizeMake(rootSize.height, rootSize.width);
    }
    if(CGSizeEqualToSize(LC32NativeViewBounds(rootView).size, rootSize))
        return;
    LC32NativeSetViewBounds(rootView,
        CGRectMake(0, 0, rootSize.width, rootSize.height));
    LC32NativeSetViewCenter(rootView, CGPointMake(
        CGRectGetMidX(windowBounds), CGRectGetMidY(windowBounds)));
}

/* A landscape scene is shown one of two ways: by a landscape window, or, once
 * UIKit's legacy backing (_updateTransformLayer) has run, by a portrait window
 * under a quarter-turned layer with the root view turned back inside it. A
 * refit outside a rotation (the game coming back from the home screen) must
 * keep the second arrangement: a landscape window there showed the game
 * sideways and cut off until the next turn (Time Tangle, Honkai Gakuen). */
static CGRect LC32PhoneCanvasWindowFrame(UIWindow *window, UIView *rootView,
                                         CGRect sceneFrame) {
    if(LC32NativeLegacyRotationEnabled() && rootView &&
            sceneFrame.size.width > sceneFrame.size.height &&
            fabs(LC32NativeViewTransform(rootView).b) > 0.5 &&
            LC32LegacyWindowAncestorsSwapAxes(LC32NativeViewLayer(window))) {
        sceneFrame.size = CGSizeMake(
            sceneFrame.size.height, sceneFrame.size.width);
    }
    return sceneFrame;
}

/* The canvas container's black view covers the whole window, so the guest
 * window's own background (white from RAGE HD's MainWindow.nib) never shows
 * until a full-screen presentation takes the container off screen: then it
 * fills the letterbox around the 480x320 presented view (RAGE HD's intro
 * movie controller). On iPhone OS the presentation covered the whole screen.
 * Refits run during presentations, so a later guest change is undone too.
 * A container cleared for sibling renderers (see above) lets the window
 * colour show inside the canvas, so that layout keeps the guest's colour. */
static void LC32BlackenPhoneCanvasWindowBackdrop(
        UIWindow *window, LC32LegacyIPadContainerController *container) {
    if(!window || !container.isViewLoaded ||
            ![container.view.backgroundColor isEqual:UIColor.blackColor])
        return;
    LC32BlackenWindowBackground(window);
}

/* UIKit's legacy presentation path (UIWindowController, guest SDK < 8) turns
 * a full-screen presented view a quarter and centres it from its own idea of
 * the window. When the scene is already landscape as the presentation starts
 * (the phone held sideways at launch), that centre comes out mirrored,
 * (673,437) instead of (201,437) in an 874x402 scene, and RAGE HD's intro
 * movie played entirely off screen. Centre such views on the scene's centre
 * converted into the window, which is (201,437) for both launch sides (the
 * screen space and LC32LegacyViewportInView give (-35,201) here). Native
 * getters keep this refit path out of guest code. */
static bool LC32TransformIsQuarterTurn(CGAffineTransform transform) {
    return LC32TransformNearlyEquals(transform,
               CGAffineTransformMake(0, 1, -1, 0, 0, 0)) ||
           LC32TransformNearlyEquals(transform,
               CGAffineTransformMake(0, -1, 1, 0, 0, 0));
}

static bool LC32ExtractScaledOrthogonalTransform(
        CGAffineTransform transform,
        CGAffineTransform *unitRotationOut,
        bool *isQuarterTurnOut,
        CGFloat *scaleOut) {
    if(fabs(transform.tx) > 0.5 || fabs(transform.ty) > 0.5) return false;
    const CGFloat scale = hypot(transform.a, transform.b);
    if(!(scale > 0.1) || !isfinite(scale)) return false;
    const CGAffineTransform unit = CGAffineTransformMake(
        transform.a / scale, transform.b / scale,
        transform.c / scale, transform.d / scale, 0, 0);
    const bool quarter = LC32TransformIsQuarterTurn(unit);
    const bool upright =
        LC32TransformNearlyEquals(unit, CGAffineTransformIdentity) ||
        LC32TransformNearlyEquals(unit, CGAffineTransformMake(-1, 0, 0, -1, 0, 0));
    if(!quarter && !upright) return false;
    if(unitRotationOut) {
        if(quarter) {
            *unitRotationOut = unit.b > 0
                ? CGAffineTransformMake(0, 1, -1, 0, 0, 0)
                : CGAffineTransformMake(0, -1, 1, 0, 0, 0);
        } else {
            *unitRotationOut = unit.a > 0
                ? CGAffineTransformIdentity
                : CGAffineTransformMake(-1, 0, 0, -1, 0, 0);
        }
    }
    if(isQuarterTurnOut) *isQuarterTurnOut = quarter;
    if(scaleOut) *scaleOut = scale;
    return true;
}

static bool LC32TransformIsQuarterTurnOrScaled(CGAffineTransform transform) {
    bool quarter = false;
    return LC32ExtractScaledOrthogonalTransform(
               transform, nullptr, &quarter, nullptr) && quarter;
}

/* The controller that owns `child` when it is presented full screen
 * (settled only unless `allowInFlight` is true); nil otherwise. */
static id LC32FullScreenPresentedController(UIView *child, bool allowInFlight) {
    using ObjectGetter = id (*)(id, SEL);
    using FlagGetter = BOOL (*)(id, SEL);
    using StyleGetter = UIModalPresentationStyle (*)(id, SEL);
    static ObjectGetter nextResponder = reinterpret_cast<ObjectGetter>(
        class_getMethodImplementation(UIView.class, @selector(nextResponder)));
    static ObjectGetter parent = reinterpret_cast<ObjectGetter>(
        class_getMethodImplementation(UIViewController.class,
            @selector(parentViewController)));
    static ObjectGetter presenting = reinterpret_cast<ObjectGetter>(
        class_getMethodImplementation(UIViewController.class,
            @selector(presentingViewController)));
    static FlagGetter beingPresented = reinterpret_cast<FlagGetter>(
        class_getMethodImplementation(UIViewController.class,
            @selector(isBeingPresented)));
    static FlagGetter beingDismissed = reinterpret_cast<FlagGetter>(
        class_getMethodImplementation(UIViewController.class,
            @selector(isBeingDismissed)));
    static StyleGetter presentationStyle = reinterpret_cast<StyleGetter>(
        class_getMethodImplementation(UIViewController.class,
            @selector(modalPresentationStyle)));
    id next = child ? nextResponder(child, @selector(nextResponder)) : nil;
    if(!next || !LC32ClassIsUIViewController(object_getClass(next)) ||
            parent(next, @selector(parentViewController)) ||
            !presenting(next, @selector(presentingViewController)) ||
            (!allowInFlight &&
                (beingPresented(next, @selector(isBeingPresented)) ||
                 beingDismissed(next, @selector(isBeingDismissed)))) ||
            presentationStyle(next, @selector(modalPresentationStyle)) !=
                UIModalPresentationFullScreen)
        return nil;
    return next;
}

/* The controller that owns `child` (a direct subview of a window) when it
 * is presented full screen and its presentation has settled; nil otherwise. */
static id LC32SettledFullScreenPresentedController(UIView *child) {
    return LC32FullScreenPresentedController(child, false);
}

/* Under a fixed phone canvas (LC32_ASPECT=original/3:2/wide/4:3), UIWindow is
 * native scene-sized and LC32LegacyIPadContainerController fits the root
 * controller inside its scaled _canvasView. When a guest presents a
 * full-screen guest controller (e.g. Battleship Craft's BSNavigationController
 * and BSMissionViewController), UIKit's legacy UIWindowController places its
 * view directly in UIWindow at full native scene bounds (852x393) and unit
 * scale, losing the configured phone aspect ratio. Fit such guest views to the
 * same fixed phone canvas bounds, uniform scale, clipping, and scene centre.
 * Native system controllers (movie players, Game Center, mail) stay untouched
 * here so their existing placement/centering paths continue unchanged. */
static bool LC32FitPresentedGuestViewOnPhoneCanvas(
        UIWindow *window, UIView *view, bool allowInFlight, bool updateCenter,
        UIView *ancestorStart = nil) {
    if(!window || !view ||
            !(LC32GuestUsesFixedLandscapePhoneCanvas() ||
              LC32GuestUsesFixedPortraitPhoneCanvas()))
        return false;
    LC32LegacyIPadContainerController *container =
        LC32LegacyContainerForWindow(window);
    UIWindowScene *scene = window.windowScene;
    if(!container || !scene ||
            !LC32GeometryModePreservesPhoneCanvas(container.geometryMode))
        return false;
    if(view == container.viewIfLoaded) return false;
    id next = LC32FullScreenPresentedController(view, allowInFlight);
    if(!next || !LC32ObjectUsesGuestClass(next) ||
            LC32ControllerIsMoviePlayer((UIViewController *)next))
        return false;
    const CGRect windowBounds = LC32NativeViewBounds(window);
    const CGRect sceneBounds = scene.coordinateSpace.bounds;
    if(!(windowBounds.size.width > 0) || !(windowBounds.size.height > 0) ||
            !(sceneBounds.size.width > 0) || !(sceneBounds.size.height > 0))
        return false;

    CGAffineTransform unitRotation = CGAffineTransformIdentity;
    bool isQuarterTurn = false;
    if(!LC32ExtractScaledOrthogonalTransform(
            LC32NativeViewTransform(view), &unitRotation, &isQuarterTurn,
            nullptr))
        return false;

    const CGFloat shortEdge = LC32GuestPhoneCanvasShortEdge();
    const CGFloat longEdge = LC32GuestPhoneCanvasLongEdge();
    if(!(shortEdge > 0) || !(longEdge > 0)) return false;

    UIView *superview = LC32NativeViewSuperview(view) ?: ancestorStart;
    bool ancestorQuarter = false;
    CGFloat ancestorScale = 1;
    bool reachedWindow = (superview == window);
    for(UIView *ancestor = superview; ancestor && ancestor != window;
            ancestor = LC32NativeViewSuperview(ancestor)) {
        bool q = false;
        CGFloat s = 1;
        if(!LC32ExtractScaledOrthogonalTransform(
                LC32NativeViewTransform(ancestor), nullptr, &q, &s))
            return false;
        if(q) ancestorQuarter = !ancestorQuarter;
        ancestorScale *= s;
        if(LC32NativeViewSuperview(ancestor) == window) reachedWindow = true;
    }
    if(!reachedWindow || !(ancestorScale > 0) || !isfinite(ancestorScale))
        return false;

    const bool effectiveQuarter = isQuarterTurn != ancestorQuarter;
    const bool windowIsLandscape =
        windowBounds.size.width > windowBounds.size.height;
    const bool viewIsLandscape =
        effectiveQuarter ? !windowIsLandscape : windowIsLandscape;
    const CGSize logicalSize = viewIsLandscape
        ? CGSizeMake(longEdge, shortEdge)
        : CGSizeMake(shortEdge, longEdge);
    const CGSize transformedSize = effectiveQuarter
        ? CGSizeMake(logicalSize.height, logicalSize.width)
        : logicalSize;
    const CGFloat scale = MIN(
        windowBounds.size.width / transformedSize.width,
        windowBounds.size.height / transformedSize.height) / ancestorScale;
    if(!(scale > 0) || !isfinite(scale)) return false;

    const CGRect desiredBounds = CGRectMake(
        0, 0, logicalSize.width, logicalSize.height);
    const CGAffineTransform desiredTransform =
        CGAffineTransformScale(unitRotation, scale, scale);

    CGPoint desiredCenter = LC32NativeViewCenter(view);
    bool haveCenter = false;
    if(updateCenter && superview) {
        const CGPoint windowTarget = [window convertPoint:CGPointMake(
                CGRectGetMidX(sceneBounds), CGRectGetMidY(sceneBounds))
            fromCoordinateSpace:scene.coordinateSpace];
        if(isfinite(windowTarget.x) && isfinite(windowTarget.y)) {
            const CGPoint converted = superview == window
                ? windowTarget
                : [superview convertPoint:windowTarget fromView:window];
            if(isfinite(converted.x) && isfinite(converted.y)) {
                desiredCenter = converted;
                haveCenter = true;
            }
        }
    }

    using BoolGetter = BOOL (*)(id, SEL);
    using BoolSetter = void (*)(id, SEL, BOOL);
    static BoolGetter nativeClipsToBounds = reinterpret_cast<BoolGetter>(
        class_getMethodImplementation(UIView.class, @selector(clipsToBounds)));
    static BoolSetter nativeSetClipsToBounds = reinterpret_cast<BoolSetter>(
        class_getMethodImplementation(
            UIView.class, @selector(setClipsToBounds:)));

    const CGRect currentBounds = LC32NativeViewBounds(view);
    const CGAffineTransform currentTransform = LC32NativeViewTransform(view);
    const CGPoint currentCenter = LC32NativeViewCenter(view);
    const BOOL currentClips = nativeClipsToBounds(view, @selector(clipsToBounds));
    const bool sizeChanged =
        fabs(currentBounds.size.width - desiredBounds.size.width) > 0.5 ||
        fabs(currentBounds.size.height - desiredBounds.size.height) > 0.5;
    const bool transformChanged =
        !LC32TransformNearlyEquals(currentTransform, desiredTransform);
    const bool centerChanged = haveCenter &&
        (fabs(currentCenter.x - desiredCenter.x) > 0.5 ||
         fabs(currentCenter.y - desiredCenter.y) > 0.5);
    if(!sizeChanged && !transformChanged && !centerChanged && currentClips)
        return true;

    [UIView performWithoutAnimation:^{
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        LC32NativeSetViewTransform(view, CGAffineTransformIdentity);
        LC32NativeSetViewBounds(view, desiredBounds);
        if(haveCenter) LC32NativeSetViewCenter(view, desiredCenter);
        LC32NativeSetViewTransform(view, desiredTransform);
        if(!currentClips) {
            nativeSetClipsToBounds(view, @selector(setClipsToBounds:), YES);
        }
        [CATransaction commit];
    }];
    if(sizeChanged) {
        LC32NativeSetViewNeedsLayout(view);
        fprintf(stderr, "LC32: presented %s fitted to phone canvas "
            "(%.0fx%.0f -> %.0fx%.0f, scale %.2f)\n",
            object_getClassName(next),
            currentBounds.size.width, currentBounds.size.height,
            desiredBounds.size.width, desiredBounds.size.height, scale);
    }
    return true;
}

static void LC32CenterPresentedViewsOnPhoneCanvas(UIWindow *window) {
    LC32LegacyIPadContainerController *container =
        LC32LegacyContainerForWindow(window);
    UIWindowScene *scene = window.windowScene;
    if(!container || !scene ||
            !LC32GeometryModePreservesPhoneCanvas(container.geometryMode))
        return;
    const CGRect sceneBounds = scene.coordinateSpace.bounds;
    if(!(sceneBounds.size.width > 0) || !(sceneBounds.size.height > 0)) return;
    const CGPoint target = [window convertPoint:CGPointMake(
            CGRectGetMidX(sceneBounds), CGRectGetMidY(sceneBounds))
        fromCoordinateSpace:scene.coordinateSpace];
    if(!isfinite(target.x) || !isfinite(target.y)) return;

    UIView *containerView = container.isViewLoaded ? container.view : nil;
    for(UIView *child in LC32NativeViewSubviews(window)) {
        if(child == containerView) continue;
        if(LC32FitPresentedGuestViewOnPhoneCanvas(
                window, child, /*allowInFlight=*/false, /*updateCenter=*/true))
            continue;
        if(!LC32TransformIsQuarterTurn(LC32NativeViewTransform(child)))
            continue;
        id next = LC32SettledFullScreenPresentedController(child);
        if(!next) continue;
        const CGPoint center = LC32NativeViewCenter(child);
        if(fabs(center.x - target.x) < 0.5 && fabs(center.y - target.y) < 0.5)
            continue;
        LC32NativeSetViewCenter(child, target);
        fprintf(stderr, "LC32: presented %s centred on the phone canvas "
            "(%.0f,%.0f -> %.0f,%.0f)\n", object_getClassName(next),
            center.x, center.y, target.x, target.y);
    }
}

/* The window's size, either way round. */
static bool LC32SizeMatchesWindow(CGSize size, CGSize window) {
    auto near = [](CGFloat a, CGFloat b) { return fabs(a - b) < 0.5; };
    return (near(size.width, window.width) && near(size.height, window.height)) ||
           (near(size.width, window.height) && near(size.height, window.width));
}

/* LegacyRotation.mm's -[UIWindow _setRotatableClient:toOrientation:...]
 * hook. When the scene turns, UIKit rotates the window's rotation client (the
 * canvas container, which presented the controller) and lays out a
 * full-screen controller it presented as a window-sized view for the new
 * side: -[UIViewController window:willAnimateRotationToInterfaceOrientation:
 * duration:] sets the window's bounds and the rotation block the transform,
 * upright for the portrait pass UIKit makes while the scene turns landscape.
 * On a fixed phone canvas such a view keeps the quarter turn the legacy
 * presentation gave it, like the canvas root, and the size the app gave it.
 * RAGE HD launched with the phone upright and turned island-left in its first
 * seconds (iOS 27; the iOS 26 simulator too when turned that early): its
 * intro movie view became upright 402x874 and the app's 480x320 movie in its
 * corner played sideways on the island side, or, after a second pass, turned
 * 874x402 with the movie in its top left corner. When UIKit leaves such a
 * view window-sized, put back the bounds it had before the call, and its
 * quarter turn unless UIKit gave it one itself (the other landscape side).
 * Sizes a guest sets from its own rotation callbacks stay. The centre is
 * re-fitted afterwards. */
namespace {
struct LC32SavedPresentedGeometry {
    UIView *view;
    id controller;
    CGRect bounds;
    CGPoint center;
    CGAffineTransform transform;
    NSDictionary<NSString *, CAAnimation *> *animations;
};

void LC32RestorePresentedPhoneCanvasGeometry(
        const LC32SavedPresentedGeometry &saved, bool keepTransform) {
    UIView *view = saved.view;
    CGAffineTransform transform = keepTransform
        ? LC32NativeViewTransform(view) : saved.transform;
    if(keepTransform) {
        CGAffineTransform unitRotation = CGAffineTransformIdentity;
        CGFloat savedScale = 1;
        if(LC32ExtractScaledOrthogonalTransform(
                saved.transform, nullptr, nullptr, &savedScale) &&
                LC32ExtractScaledOrthogonalTransform(
                    transform, &unitRotation, nullptr, nullptr)) {
            transform = CGAffineTransformScale(
                unitRotation, savedScale, savedScale);
        }
    }
    [UIView performWithoutAnimation:^{
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        LC32NativeSetViewTransform(view, CGAffineTransformIdentity);
        LC32NativeSetViewBounds(view, saved.bounds);
        LC32NativeSetViewCenter(view, saved.center);
        LC32NativeSetViewTransform(view, transform);
        /* Drop what the rotation animates toward its window-sized layout:
         * only animations it added or replaced, and its turn only when that
         * turn is undone here. */
        CALayer *layer = LC32NativeViewLayer(view);
        for(NSString *key in layer.animationKeys) {
            const bool geometry = [key hasPrefix:@"bounds"] ||
                [key hasPrefix:@"position"] ||
                (!keepTransform && [key hasPrefix:@"transform"]);
            if(geometry && [layer animationForKey:key] !=
                    [saved.animations objectForKey:key])
                [layer removeAnimationForKey:key];
        }
        [CATransaction commit];
    }];
}
}  // namespace

extern "C" void LC32UIKitKeepPresentedPhoneCanvasTurn(
        UIWindow *window, UIViewController *client, void (^rotate)(void)) {
    LC32SavedPresentedGeometry saved[4];
    int count = 0;
    LC32LegacyIPadContainerController *container =
        window && client && LC32NativeLegacyRotationEnabled()
            ? LC32LegacyContainerForWindow(window) : nil;
    if(container &&
            LC32GeometryModePreservesPhoneCanvas(container.geometryMode)) {
        UIView *containerView = container.viewIfLoaded;
        for(UIView *child in LC32NativeViewSubviews(window)) {
            if(count == 4) break;
            const CGAffineTransform transform = LC32NativeViewTransform(child);
            if(child == containerView ||
                    !LC32TransformIsQuarterTurnOrScaled(transform))
                continue;
            id controller = LC32SettledFullScreenPresentedController(child);
            // UIKit lays the view out when rotating it or its presenter.
            if(!controller || (client != container && client != controller))
                continue;
            CALayer *layer = LC32NativeViewLayer(child);
            NSMutableDictionary<NSString *, CAAnimation *> *animations =
                [NSMutableDictionary dictionary];
            for(NSString *key in layer.animationKeys) {
                CAAnimation *animation = [layer animationForKey:key];
                if(animation) animations[key] = animation;
            }
#if !__has_feature(objc_arc)
            [child retain];
            [controller retain];
            [animations retain];
#endif
            saved[count++] = {child, controller, LC32NativeViewBounds(child),
                LC32NativeViewCenter(child), transform, animations};
        }
    }
    bool recenter = false;
    @try {
        rotate();
        for(int i = 0; i < count; i++) {
            UIView *view = saved[i].view;
            if(LC32NativeViewSuperview(view) != window ||
                    LC32LegacyContainerForWindow(window) != container ||
                    LC32SettledFullScreenPresentedController(view) !=
                        saved[i].controller)
                continue;
            const CGRect laidOut = LC32NativeViewBounds(view);
            const CGAffineTransform laidOutTransform =
                LC32NativeViewTransform(view);
            const bool turnedByUIKit =
                LC32TransformIsQuarterTurnOrScaled(laidOutTransform);
            const CGPoint center = LC32NativeViewCenter(view);
            if(fabs(center.x - saved[i].center.x) > 0.5 ||
                    fabs(center.y - saved[i].center.y) > 0.5)
                recenter = true;
            CGFloat savedScale = 1, laidOutScale = 1;
            const bool sameScale =
                LC32ExtractScaledOrthogonalTransform(
                    saved[i].transform, nullptr, nullptr, &savedScale) &&
                LC32ExtractScaledOrthogonalTransform(
                    laidOutTransform, nullptr, nullptr, &laidOutScale) &&
                fabs(savedScale - laidOutScale) < 0.01;
            if(CGSizeEqualToSize(laidOut.size, saved[i].bounds.size) &&
                    turnedByUIKit && sameScale)
                continue;
            // Only UIKit's own window-sized layout (or scale-dropping turn) is undone.
            if(!LC32SizeMatchesWindow(laidOut.size,
                    LC32NativeViewBounds(window).size) &&
                    !(CGSizeEqualToSize(laidOut.size, saved[i].bounds.size) &&
                      turnedByUIKit && !sameScale))
                continue;
            LC32RestorePresentedPhoneCanvasGeometry(saved[i], turnedByUIKit);
            recenter = true;
            fprintf(stderr, "LC32: kept the presented view of %s on the phone "
                "canvas (UIKit laid it out %.0fx%.0f %s; back to %.0fx%.0f, "
                "turned)\n", object_getClassName(saved[i].controller),
                laidOut.size.width, laidOut.size.height,
                turnedByUIKit ? "turned" : "upright",
                saved[i].bounds.size.width, saved[i].bounds.size.height);
        }
    } @finally {
#if !__has_feature(objc_arc)
        for(int i = 0; i < count; i++) {
            [saved[i].view release];
            [saved[i].controller release];
            [saved[i].animations release];
        }
#endif
    }
    if(recenter) {
        // After the scene turn has updated the window.
        dispatch_async(dispatch_get_main_queue(), ^{
            LC32CenterPresentedViewsOnPhoneCanvas(window);
        });
    }
}

void LC32ScaleLegacyIPadWindow(UIWindow *window) {
    /* UIKit owns keyboard, alert, and text-effects windows in the same
     * process. Virtualize only a UIWindow paired with a guest object. */
    if(!window || !window.guest_selfOrNull) return;
    if(LC32FitLegacyDirectWindowLayers(window)) return;
    if(LC32FitRootlessIPadWindow(window)) return;
    LC32LegacyIPadContainerController *container =
        LC32LegacyContainerForWindow(window);
    if(container && container.geometryMode ==
            LC32LegacyIPadGeometryModeReflowRootController &&
            LC32GuestUsesFixedLandscapeIPadCanvas() &&
            LC32WindowNeedsLegacyIPadContainer(window)) {
        const UIInterfaceOrientation orientation =
            LC32LegacyTargetOrientation(container.guestContentController);
        if(UIInterfaceOrientationIsLandscape(orientation)) {
            /* The host otherwise retains the archived 768x1024 UIWindow and
             * exposes only its bottom scene-height strip.  This inferred-iPad
             * class uses a fixed landscape GL drawable, so give UIKit the
             * native legacy frame before the renderer locks its surface. */
            CGRect canvasFrame = CGRectMake(0, 0, 1024, 768);
            const CGRect sceneBounds = LC32WindowSceneBounds(window);
            if(sceneBounds.size.width > 0 && sceneBounds.size.height > 0) {
                canvasFrame.origin.y =
                    (MIN(sceneBounds.size.width, sceneBounds.size.height) -
                     canvasFrame.size.height) * 0.5;
            }
            LC32NativeSetWindowFrame(window, canvasFrame);
            const CGRect viewportBounds = {
                CGPointZero,
                canvasFrame.size,
            };
            [container fitGuestContentForViewport:viewportBounds
                hostOrientation:orientation];
            return;
        }
    }
    if(container && container.geometryMode ==
            LC32LegacyIPadGeometryModePreservePhonePortraitCanvas) {
        UIScreen *screen = window.screen ?: UIScreen.mainScreen;
        CGRect viewportBounds = screen.bounds;
        LC32ClassicScreenGeometry savedScreen;
        if(LC32GetClassicScreenGeometry(screen, &savedScreen)) viewportBounds = savedScreen.bounds;
        if(!(viewportBounds.size.width > 0) ||
                !(viewportBounds.size.height > 0)) {
            viewportBounds = LC32WindowSceneBounds(window);
        }
        const UIInterfaceOrientation orientation =
            LC32WindowSceneOrientation(window, viewportBounds);
        if(UIInterfaceOrientationIsLandscape(orientation) &&
                viewportBounds.size.width < viewportBounds.size.height) {
            viewportBounds.size = CGSizeMake(
                viewportBounds.size.height, viewportBounds.size.width);
        }
        LC32NativeSetWindowFrame(window, LC32PhoneCanvasWindowFrame(
            window, container.view, viewportBounds));
        LC32CoverLegacyWindowWithRootView(window, container.view);
        const CGRect viewport = LC32LegacyViewportInView(
            window, container.view);
        [container fitGuestContentForViewport:viewport
            hostOrientation:orientation];
        LC32BlackenPhoneCanvasWindowBackdrop(window, container);
        LC32CenterPresentedViewsOnPhoneCanvas(window);
        return;
    }
    if(container && container.geometryMode ==
            LC32LegacyIPadGeometryModePreservePhoneLandscapeCanvas) {
        CGRect sceneBounds = LC32WindowSceneBounds(window);
        const UIInterfaceOrientation orientation =
            LC32WindowSceneOrientation(window, sceneBounds);
        if(UIInterfaceOrientationIsLandscape(orientation) &&
                sceneBounds.size.width < sceneBounds.size.height) {
            sceneBounds.size = CGSizeMake(
                sceneBounds.size.height, sceneBounds.size.width);
        }
        LC32NativeSetWindowFrame(window, LC32PhoneCanvasWindowFrame(
            window, container.view, sceneBounds));
        LC32CoverLegacyWindowWithRootView(window, container.view);
        const CGRect viewport = LC32LegacyViewportInView(
            window, container.view);
        [container fitGuestContentForViewport:viewport
            hostOrientation:orientation];
        LC32BlackenPhoneCanvasWindowBackdrop(window, container);
        LC32CenterPresentedViewsOnPhoneCanvas(window);
        return;
    }
    if(!LC32GuestNeedsLegacyIPadCanvas()) return;

    if(container && !LC32WindowNeedsLegacyIPadContainer(window)) {
        /* Scene resizing can leave classic mode at runtime. Unwrap promptly
         * instead of retaining a scaled compatibility hierarchy in a native
         * iPad viewport. The mode is irrelevant once no container is needed. */
        LC32InstallGuestWindowRootViewController(window,
            container.guestContentController,
            LC32LegacyIPadGeometryModeReflowRootController);
        return;
    }
    if(!container && LC32WindowNeedsLegacyIPadContainer(window)) {
        UIViewController *guestRoot =
            LC32GuestWindowRootViewController(window);
        if(LC32ObjectUsesGuestClass(guestRoot)) {
            /* Reaching this path means the guest never used the bridged
             * rootViewController setter. Preserve its pre-iOS-4 portrait
             * canvas and reproduce the legacy compositor rotation. */
            LC32InstallGuestWindowRootViewController(window, guestRoot,
                LC32LegacyIPadGeometryModePreservePortraitCanvas);
            return;
        }
    }
    if(!container) return;

    /* A pre-controller guest can construct its UIWindow and root view from
     * the virtual 768x1024 UIScreen bounds before a scene is attached. Keep
     * those guest-visible bounds intact, but fit the native child canvas to
     * the settled scene instead of the oversized archived root. */
    const CGRect sceneBounds = LC32WindowSceneBounds(window);
    const CGRect viewport = LC32LegacyViewportInView(
        window, container.view);
    [container fitGuestContentForViewport:viewport
        hostOrientation:LC32WindowSceneOrientation(
            window, sceneBounds)];
}

bool LC32ObjectUsesGuestClass(id object) {
    return object && [(id)object_getClass(object) isGuestClass];
}

bool LC32TransformNearlyEquals(
        CGAffineTransform left, CGAffineTransform right) {
    constexpr CGFloat epsilon = 0.0001;
    return fabs(left.a - right.a) < epsilon &&
           fabs(left.b - right.b) < epsilon &&
           fabs(left.c - right.c) < epsilon &&
           fabs(left.d - right.d) < epsilon &&
           fabs(left.tx - right.tx) < epsilon &&
           fabs(left.ty - right.ty) < epsilon;
}

bool LC32LayerContainsRenderer(CALayer *layer) {
    static Class eaglLayer = NSClassFromString(@"CAEAGLLayer");
    static Class metalLayer = NSClassFromString(@"CAMetalLayer");
    if((eaglLayer && [layer isKindOfClass:eaglLayer]) ||
            (metalLayer && [layer isKindOfClass:metalLayer])) return true;
    for(CALayer *child in layer.sublayers) {
        if(LC32LayerContainsRenderer(child)) return true;
    }
    return false;
}

UIInterfaceOrientation LC32LegacyRootWindowGeometry(
        UIView *view, bool requireGuestLandscapeBounds,
        UIWindow *installingWindow, UIViewController *installingRoot) {
    const u32 sdk = LC32GetGuestExecutableSDKVersion();
    if(!sdk || sdk >= 0x80000) return UIInterfaceOrientationUnknown;
    UIView *superview = LC32NativeViewSuperview(view);
    UIWindow *window = installingWindow;
    if(window) {
        if(superview && superview != window) return UIInterfaceOrientationUnknown;
    } else {
        if(![superview isKindOfClass:UIWindow.class])
            return UIInterfaceOrientationUnknown;
        window = (UIWindow *)superview;
    }
    if(!view.guest_selfOrNull || !window.guest_selfOrNull ||
            LC32GuestUsesFixedLandscapePhoneCanvas() ||
            LC32GuestNeedsLegacyIPadCanvas()) return UIInterfaceOrientationUnknown;
    if(LC32LegacyContainerForWindow(window)) return UIInterfaceOrientationUnknown;
    UIViewController *root = installingRoot ?: LC32NativeWindowRootViewController(window);
    UIView *rootView = nil;
    if(!LC32ObjectUsesGuestClass(root) ||
            !LC32NativeViewIfLoaded(root, &rootView) || rootView != view)
        return UIInterfaceOrientationUnknown;
    /* This contract belongs to renderer-backed roots which size their own
     * drawable. Ordinary UIKit roots and overlays retain their existing
     * geometry behavior, even when they contain a transformed subview. */
    CALayer *layer = LC32NativeViewLayer(view);
    static Class eaglLayer = NSClassFromString(@"CAEAGLLayer");
    static Class metalLayer = NSClassFromString(@"CAMetalLayer");
    if(!((eaglLayer && [layer isKindOfClass:eaglLayer]) ||
            (metalLayer && [layer isKindOfClass:metalLayer])))
        return UIInterfaceOrientationUnknown;
    if(!LC32TransformNearlyEquals(LC32NativeViewTransform(window),
            CGAffineTransformIdentity) || !CATransform3DIsIdentity(
                LC32NativeViewLayer(window).sublayerTransform))
        return UIInterfaceOrientationUnknown;

    const CGRect viewport = LC32NativeViewBounds(window);
    const CGRect bounds = LC32NativeViewBounds(view);
    UIInterfaceOrientation orientation =
        LC32WindowSceneOrientation(window, viewport);
    if(!UIInterfaceOrientationIsLandscape(orientation) &&
            viewport.size.width > viewport.size.height && [window isKeyWindow]) {
        /* UIWindow can already have its final landscape geometry while
         * UIWindowScene still reports the launch-time portrait orientation.
         * Its identity transform was checked above; use the app's accepted
         * landscape side only for this already-turned primary window. */
        const UIInterfaceOrientation current =
            UIApplication.sharedApplication.statusBarOrientation;
        NSNumber *cached = objc_getAssociatedObject(root, LC32LegacyOrientationMaskKey);
        const UIInterfaceOrientationMask mask = cached
            ? (UIInterfaceOrientationMask)cached.unsignedLongLongValue
            : LC32GuestInterfacePolicy().declaredOrientations;
        if(UIInterfaceOrientationIsLandscape(current) &&
                (LC32MaskForInterfaceOrientation(current) & mask))
            orientation = current;
    }
    if(!UIInterfaceOrientationIsLandscape(orientation) ||
            !(viewport.size.width > viewport.size.height) ||
            !(viewport.size.height > 0)) return UIInterfaceOrientationUnknown;
    const CGAffineTransform oldWindowTurn =
        orientation == UIInterfaceOrientationLandscapeRight
            ? CGAffineTransformMake(0, 1, -1, 0, 0, 0)
            : CGAffineTransformMake(0, -1, 1, 0, 0, 0);
    if(!LC32TransformNearlyEquals(LC32NativeViewTransform(view), oldWindowTurn))
        return UIInterfaceOrientationUnknown;
    constexpr CGFloat epsilon = 0.5;
    const bool landscapeBounds =
        fabs(bounds.size.width - viewport.size.width) < epsilon &&
        fabs(bounds.size.height - viewport.size.height) < epsilon;
    const bool resizedByUIKit = !requireGuestLandscapeBounds &&
        fabs(bounds.size.width - viewport.size.height) < epsilon &&
        fabs(bounds.size.height - viewport.size.width) < epsilon;
    using GetCenter = CGPoint (*)(id, SEL);
    static GetCenter getCenter = reinterpret_cast<GetCenter>(
        class_getMethodImplementation(UIView.class, @selector(center)));
    const CGPoint center = getCenter(view, @selector(center));
    const bool windowCenter =
        fabs(center.x - viewport.size.width * 0.5) < epsilon &&
        fabs(center.y - viewport.size.height * 0.5) < epsilon;
    const bool portraitCenter =
        fabs(center.x - viewport.size.height * 0.5) < epsilon &&
        fabs(center.y - viewport.size.width * 0.5) < epsilon;
    if(!isfinite(viewport.size.width) || !isfinite(viewport.size.height) ||
            !(fabs(viewport.origin.x) < epsilon) ||
            !(fabs(viewport.origin.y) < epsilon) ||
            !(fabs(bounds.origin.x) < epsilon) ||
            !(fabs(bounds.origin.y) < epsilon) ||
            !(landscapeBounds || resizedByUIKit) ||
            !(windowCenter || portraitCenter)) return UIInterfaceOrientationUnknown;
    return orientation;
}

void LC32FitLegacyControllerRoot(UIView *view) {
    NSNumber *recorded = objc_getAssociatedObject(
        view, LC32LegacyRootWindowGeometryKey);
    if(!recorded) return;
    const NSInteger geometry = recorded.integerValue;
    objc_setAssociatedObject(view, LC32LegacyRootWindowGeometryKey,
        nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    if(LC32LegacyRootWindowGeometry(view, false) != geometry) return;
    /* A pre-iOS-8 controller can explicitly rotate a landscape bounds rect
     * into the old portrait window. Modern UIWindow has already rotated;
     * its next root layout would transpose those bounds a second time.
     * Only act after observing that exact guest-authored landscape shape,
     * never infer it from an intentionally portrait rendering surface. */
    const CGRect viewport = LC32NativeViewBounds(LC32NativeViewSuperview(view));
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    LC32NativeSetViewTransform(view, CGAffineTransformIdentity);
    LC32NativeSetViewBounds(view, viewport);
    LC32NativeSetViewCenter(view, CGPointMake(
        CGRectGetMidX(viewport), CGRectGetMidY(viewport)));
    [CATransaction commit];
}

void LC32FitLegacyControllerOverlay(UIView *view) {
    UIView *superview = LC32NativeViewSuperview(view);
    if(![superview isKindOfClass:UIWindow.class]) return;
    UIWindow *window = (UIWindow *)superview;
    if(!view.guest_selfOrNull || !window.guest_selfOrNull ||
            LC32LegacyContainerForWindow(window)) return;

    /* Only an independently added controller root uses this old window
     * contract. Ordinary rotated views, contained controllers, and the game
     * root/drawable must retain their application-authored transforms. */
    using NextResponder = UIResponder *(*)(id, SEL);
    static NextResponder nextResponder = reinterpret_cast<NextResponder>(
        class_getMethodImplementation(UIView.class, @selector(nextResponder)));
    UIResponder *owner = nextResponder(view, @selector(nextResponder));
    if(![owner isKindOfClass:UIViewController.class] ||
            !LC32ObjectUsesGuestClass(owner)) return;
    UIViewController *controller = (UIViewController *)owner;
    UIView *controllerView = nil;
    using GetController = UIViewController *(*)(id, SEL);
    static GetController getParent = reinterpret_cast<GetController>(
        class_getMethodImplementation(UIViewController.class,
            @selector(parentViewController)));
    static GetController getPresenter = reinterpret_cast<GetController>(
        class_getMethodImplementation(UIViewController.class,
            @selector(presentingViewController)));
    if(controller == LC32NativeWindowRootViewController(window) ||
            getParent(controller, @selector(parentViewController)) ||
            getPresenter(controller, @selector(presentingViewController)) ||
            !LC32NativeViewIfLoaded(controller, &controllerView) ||
            controllerView != view) return;

    CALayer *windowLayer = LC32NativeViewLayer(window);
    if(!LC32TransformNearlyEquals(LC32NativeViewTransform(window),
                CGAffineTransformIdentity) ||
            !CATransform3DIsIdentity(windowLayer.sublayerTransform)) return;

    const CGRect windowBounds = LC32NativeViewBounds(window);
    const CGRect bounds = LC32NativeViewBounds(view);
    const UIInterfaceOrientation orientation =
        LC32WindowSceneOrientation(window, windowBounds);
    if(!UIInterfaceOrientationIsLandscape(orientation) ||
            !(windowBounds.size.width > windowBounds.size.height) ||
            !(windowBounds.size.height > 0)) return;

    const CGAffineTransform oldWindowTurn =
        /* This is the view's old portrait-to-window transform, not the
         * inverse compositor transform used by the fixed-canvas adapters. */
        orientation == UIInterfaceOrientationLandscapeRight
            ? CGAffineTransformMake(0, 1, -1, 0, 0, 0)
            : CGAffineTransformMake(0, -1, 1, 0, 0, 0);
    if(!LC32TransformNearlyEquals(
            LC32NativeViewTransform(view), oldWindowTurn)) return;

    using GetCenter = CGPoint (*)(id, SEL);
    static GetCenter getCenter = reinterpret_cast<GetCenter>(
        class_getMethodImplementation(UIView.class, @selector(center)));
    const CGPoint center = getCenter(view, @selector(center));
    constexpr CGFloat epsilon = 0.5;
    /* Pre-iOS-8 helpers rotate an already-landscape bounds rect and place it
     * at the portrait screen midpoint. This exact full-screen shape rules
     * out partial overlays, deliberate scaling, and transition offsets. */
    if(!isfinite(windowBounds.origin.x) || !isfinite(windowBounds.origin.y) ||
            !isfinite(windowBounds.size.width) ||
            !isfinite(windowBounds.size.height) ||
            !isfinite(bounds.origin.x) || !isfinite(bounds.origin.y) ||
            !isfinite(bounds.size.width) || !isfinite(bounds.size.height) ||
            !isfinite(center.x) || !isfinite(center.y) ||
            fabs(windowBounds.origin.x) >= epsilon ||
            fabs(windowBounds.origin.y) >= epsilon ||
            fabs(bounds.origin.x) >= epsilon ||
            fabs(bounds.origin.y) >= epsilon ||
            fabs(bounds.size.width - windowBounds.size.width) >= epsilon ||
            fabs(bounds.size.height - windowBounds.size.height) >= epsilon ||
            fabs(center.x - windowBounds.size.height * 0.5) >= epsilon ||
            fabs(center.y - windowBounds.size.width * 0.5) >= epsilon ||
            LC32LayerContainsRenderer(LC32NativeViewLayer(view))) return;

    /* The scene has already performed this turn. Preserve the controller's
     * bounds and every descendant transform; only remove the duplicate
     * window-space turn/translation. Native setters cannot enter guest
     * geometry overrides from this deferred native main-thread callback. */
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    LC32NativeSetViewTransform(view, CGAffineTransformIdentity);
    LC32NativeSetViewCenter(view, CGPointMake(
        CGRectGetMidX(windowBounds), CGRectGetMidY(windowBounds)));
    [CATransaction commit];
}

UIViewController *LC32ActiveOrientationController(
        UIViewController *controller) {
    while(controller) {
        if(controller.presentedViewController) {
            controller = controller.presentedViewController;
            continue;
        }
        /* A guest root controller implements the legacy rotation policy
         * itself. Only descend through native UIKit containers. */
        if(LC32ObjectUsesGuestClass(controller)) return controller;
        if([controller isKindOfClass:UINavigationController.class]) {
            UIViewController *visible =
                ((UINavigationController *)controller).visibleViewController;
            if(visible) {
                controller = visible;
                continue;
            }
        }
        if([controller isKindOfClass:UITabBarController.class]) {
            UIViewController *selected =
                ((UITabBarController *)controller).selectedViewController;
            if(selected) {
                controller = selected;
                continue;
            }
        }
        return controller;
    }
    return nil;
}

UIInterfaceOrientationMask LC32SupportedOrientationsForController(
        UIViewController *controller) {
    const LC32GuestUIKitPolicy &policy = LC32GuestInterfacePolicy();
    if(!controller || !LC32ObjectUsesGuestClass(controller)) {
        return policy.declaredOrientations;
    }
    if(LC32GuestUsesFixedLandscapePhoneCanvas()) {
        const UIInterfaceOrientation requested = (UIInterfaceOrientation)
            LC32LegacyRequestedOrientation.load(std::memory_order_relaxed);
        const UIInterfaceOrientationMask requestedMask =
            LC32MaskForInterfaceOrientation(requested);
        if(LC32LegacyLandscapeSidesWidened.load(std::memory_order_relaxed)) {
            return policy.declaredOrientations;
        }
        if(requestedMask & UIInterfaceOrientationMaskLandscape) {
            /* The bundle side is only a safe launch-time fallback. Once the
             * initialized renderer explicitly requests a landscape side,
             * keep the native wrapper and scene on that exact side. */
            return requestedMask;
        }
        if(NSNumber *landscapeMask = objc_getAssociatedObject(
                controller, &LC32LegacyRootControllerLandscapeMaskKey)) {
            return (UIInterfaceOrientationMask)
                landscapeMask.unsignedLongLongValue;
        }
        /* Renderer-era shouldAutorotate implementations can consult GL state
         * which is not initialized while UIKit installs the root. */
        return policy.declaredOrientations;
    }

    NSNumber *cached = objc_getAssociatedObject(
        controller, LC32LegacyOrientationMaskKey);
    if(!LC32CanQueryGuestOrientation()) {
        return cached ? (UIInterfaceOrientationMask)cached.unsignedLongLongValue
                      : policy.declaredOrientations;
    }

    const Class cls = object_getClass(controller);
    if(!LC32GuestClassHierarchyDefinesSelector(
            cls, @selector(supportedInterfaceOrientations))) {
        return policy.declaredOrientations;
    }
    using SupportedOrientations =
        UIInterfaceOrientationMask (*)(id, SEL);
    LC32GuestOrientationQueryScope queryScope;
    UIInterfaceOrientationMask mask =
        reinterpret_cast<SupportedOrientations>(objc_msgSend)(
            controller, @selector(supportedInterfaceOrientations));
    if(!mask) mask = policy.declaredOrientations;
    objc_setAssociatedObject(controller, LC32LegacyOrientationMaskKey,
        @(mask), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return mask;
}

void LC32ApplyLegacyWindowPolicy(UIWindow *window) {
    if(!window || !window.guest_selfOrNull) return;
    if(!pthread_main_np()) {
        dispatch_async(dispatch_get_main_queue(), ^{
            const bool previous = LC32SuppressGuestOrientationQuery;
            LC32SuppressGuestOrientationQuery = true;
            LC32ApplyLegacyWindowPolicy(window);
            LC32SuppressGuestOrientationQuery = previous;
        });
        return;
    }

    UIViewController *rootController =
        LC32NativeWindowRootViewController(window);
    UIViewController *guestRootController =
        LC32GuestWindowRootViewController(window);
    UIViewController *orientationController =
        LC32ActiveOrientationController(guestRootController);

    const LC32GuestUIKitPolicy &policy = LC32GuestInterfacePolicy();
    UIWindowScene *scene = window.windowScene;
    const CGRect sceneBounds = scene
        ? LC32WindowSceneBounds(window) : CGRectZero;
    const UIInterfaceOrientation current = scene
        ? LC32WindowSceneOrientation(window, sceneBounds)
        : UIInterfaceOrientationUnknown;
    const UIInterfaceOrientationMask currentMask =
        LC32MaskForInterfaceOrientation(current);
    UIInterfaceOrientation requested = (UIInterfaceOrientation)
        LC32LegacyRequestedOrientation.load(std::memory_order_relaxed);
    UIInterfaceOrientationMask requestedMask =
        LC32MaskForInterfaceOrientation(requested);
    const UIInterfaceOrientationMask legacyAxis =
        UIInterfaceOrientationIsLandscape(policy.preferredOrientation)
            ? UIInterfaceOrientationMaskLandscape
            : UIInterfaceOrientationMaskPortrait |
              UIInterfaceOrientationMaskPortraitUpsideDown;
    const bool observesLegacyLaunchAxis =
        policy.usesLegacyInitialOrientation && !requestedMask &&
        (currentMask & legacyAxis);

    LC32DecidePortraitHostedLandscape(window, current);
    if(LC32WindowIsPortraitHosted(window)) {
        [rootController setNeedsStatusBarAppearanceUpdate];
        if(@available(iOS 16.0, *)) {
            [rootController setNeedsUpdateOfSupportedInterfaceOrientations];
            static const void *observerKey = &observerKey;
            if(scene && !objc_getAssociatedObject(scene, observerKey)) {
                LC32PortraitHostGeometryObserver *observer =
                    [LC32PortraitHostGeometryObserver new];
                observer.window = window;
                [scene addObserver:observer forKeyPath:@"effectiveGeometry"
                           options:0 context:nullptr];
                objc_setAssociatedObject(scene, observerKey, observer,
                    OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                LC32WatchPortraitHostDeviceTurns(window);
#if !__has_feature(objc_arc)
                [observer release];
#endif
            }
            if(scene && !(currentMask & UIInterfaceOrientationMaskPortrait)) {
                /* Ask after UIKit has picked up the portrait-only mask. */
                dispatch_async(dispatch_get_main_queue(), ^{
                    UIWindowSceneGeometryPreferencesIOS *preferences =
                        [[UIWindowSceneGeometryPreferencesIOS alloc]
                            initWithInterfaceOrientations:
                                UIInterfaceOrientationMaskPortrait];
                    [scene requestGeometryUpdateWithPreferences:preferences
                        errorHandler:^(NSError *error) {
                            fprintf(stderr, "LC32: portrait-hosted scene "
                                "orientation update failed: %s\n",
                                error.localizedDescription.UTF8String ?:
                                    "unknown error");
                        }];
#if !__has_feature(objc_arc)
                    [preferences release];
#endif
                });
            }
        }
        if(scene && (currentMask & UIInterfaceOrientationMaskPortrait) &&
                [rootController isKindOfClass:
                    LC32LegacyWindowRootController.class] &&
                !(LC32PortraitHostFollowsLandscapeDevice(window) &&
                  LC32PortraitHostDeviceIsSideways(window))) {
            /* If the synthetic root was attached before portrait-hosting was
             * decided (e.g. before the window joined a scene or got its canvas
             * bounds), UIKit already turned the window and its transform layer
             * to landscape inside this portrait scene. Sync it back now so the
             * portrait-hosted placement does not sit inside a rotated layer. */
            static SEL getOrientation =
                sel_registerName("_windowInterfaceOrientation");
            static SEL updateOrientation =
                sel_registerName("_updateToInterfaceOrientation:duration:force:");
            if([window respondsToSelector:getOrientation] &&
                    [window respondsToSelector:updateOrientation]) {
                const UIInterfaceOrientation windowOrientation =
                    ((UIInterfaceOrientation (*)(id, SEL))objc_msgSend)(
                        window, getOrientation);
                if(UIInterfaceOrientationIsLandscape(windowOrientation)) {
                    ((void (*)(id, SEL, UIInterfaceOrientation,
                        NSTimeInterval, BOOL))objc_msgSend)(
                            window, updateOrientation,
                            UIInterfaceOrientationPortrait, 0, NO);
                }
            }
        }
        return;
    }

    UIInterfaceOrientationMask orientations =
        LC32SupportedOrientationsForController(orientationController);
    if(!orientations) {
        orientations = policy.declaredOrientations;
    }
    /* CoreSimulator can expose the opposite provisional landscape side while
     * the key window is being attached. A fixed phone canvas has one exact
     * selected side, so widening that mask would let the native wrapper choose
     * the simulator side and display the guest output upside down. */
    const bool fixedPhoneOrientationConflictsWithCurrent =
        LC32GuestUsesFixedLandscapePhoneCanvas() && currentMask &&
        (orientations == UIInterfaceOrientationMaskLandscapeLeft ||
         orientations == UIInterfaceOrientationMaskLandscapeRight) &&
        !(orientations & currentMask);
    if(observesLegacyLaunchAxis && (orientations & legacyAxis) &&
            !fixedPhoneOrientationConflictsWithCurrent) {
        /* UIInterfaceOrientation selected an initial side, not a permanent
         * supported-orientation mask. If this active controller still uses
         * the same axis, retain the scene's settled side alongside its raw
         * policy. This prevents a late 180-degree flip without affecting a
         * later controller which deliberately switches axes. */
        LC32CacheSettledLegacyOrientation(window, current);
        LC32CacheSettledLegacyOrientation(rootController, current);
        LC32CacheSettledLegacyOrientation(guestRootController, current);
        LC32CacheSettledLegacyOrientation(orientationController, current);
        orientations |= currentMask;
    }
    if(orientationController) {
        objc_setAssociatedObject(orientationController,
            LC32LegacyOrientationMaskKey, @(orientations),
            OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }

    if(@available(iOS 16.0, *)) {
        [orientationController setNeedsUpdateOfSupportedInterfaceOrientations];
    }
    [rootController setNeedsStatusBarAppearanceUpdate];

    if(!scene) return;
    /* Before makeKeyAndVisible, a scene can report a provisional landscape
     * side. Let UIKit settle it before applying a legacy initial-orientation
     * hint; an explicit guest status-bar request remains authoritative. */
    if(policy.usesLegacyInitialOrientation && ![window isKeyWindow] &&
            !requestedMask) {
        return;
    }
    UIInterfaceOrientationMask geometryOrientations =
        requestedMask & orientations ? requestedMask : orientations;
    /* A legacy controller which accepts exactly one orientation is a more
     * precise local policy than a permissive Info.plist. Do not publish this
     * inference into the process-wide explicit-request state. */
    if(!requestedMask && geometryOrientations &&
            !(geometryOrientations & (geometryOrientations - 1))) {
        requested = LC32FirstOrientationInMask(geometryOrientations);
        requestedMask = LC32MaskForInterfaceOrientation(requested);
        geometryOrientations = requestedMask;
    }
    if(LC32MaskForInterfaceOrientation(current) & geometryOrientations) {
        return;
    }

    if(@available(iOS 16.0, *)) {
        UIWindowSceneGeometryPreferencesIOS *preferences =
            [[UIWindowSceneGeometryPreferencesIOS alloc]
                initWithInterfaceOrientations:geometryOrientations];
        [scene requestGeometryUpdateWithPreferences:preferences
            errorHandler:^(NSError *error) {
                fprintf(stderr,
                    "LC32: legacy scene orientation update failed: %s\n",
                    error.localizedDescription.UTF8String ?: "unknown error");
            }];
#if !__has_feature(objc_arc)
        [preferences release];
#endif
    } else {
        [UIViewController attemptRotationToDeviceOrientation];
    }
}

UIViewController *LC32OwningViewController(UIView *view) {
    for(UIResponder *responder = view; responder;
            responder = responder.nextResponder) {
        if([responder isKindOfClass:UIViewController.class]) {
            return (UIViewController *)responder;
        }
        if([responder isKindOfClass:UIWindow.class]) break;
    }
    for(UIView *subview in [view.subviews reverseObjectEnumerator]) {
        UIViewController *controller = LC32OwningViewController(subview);
        if(controller) return controller;
    }
    return nil;
}

id LC32ObjectProperty(id object, const char *name) {
    SEL selector = sel_registerName(name);
    if(!object || ![object respondsToSelector:selector]) return nil;
    @try {
        return ((id (*)(id, SEL))objc_msgSend)(object, selector);
    } @catch(NSException *exception) {
        if(LC32IsGuestCrashException(exception)) @throw;
        return nil;
    }
}

/* Set while the launch delegate runs and the adoption pass after it is still
 * to come. */
bool LC32LaunchAdoptionPending = false;
static char LC32AdoptedMovieRootKey;
static char LC32AdoptedMovieReleasePendingKey;

bool LC32InstallLegacyDirectSubviewRoot(UIWindow *window) {
    if(!window || LC32NativeWindowRootViewController(window)) return false;

    const NSUInteger existingSubviewCount = window.subviews.count;
    if(!existingSubviewCount) return false;

    LC32PreserveRootlessRendererAutoresizing(window, true);
    /* Decide portrait-hosted landscape before assigning the synthetic root so
     * UIKit sees a portrait-only supportedInterfaceOrientations mask during
     * setRootViewController: instead of turning _UIWindowTransformLayer to
     * landscape inside an already-portrait scene (Spore Origins). */
    if(window.windowScene) {
        const UIInterfaceOrientation current =
            LC32WindowSceneOrientation(window, LC32WindowSceneBounds(window));
        LC32DecidePortraitHostedLandscape(window, current, true);
    }

    UIViewController *controller =
        [[LC32LegacyWindowRootController alloc] initWithNibName:nil
                                                         bundle:nil];
    (void)controller.view;
    LC32NativeSetWindowRootViewController(window, controller);
    const bool installed =
        LC32NativeWindowRootViewController(window) == controller;
    if(installed) {
        /* Assigning a native root normally places its view above existing
         * direct children.  Move only that new implementation detail behind
         * the archived hierarchy so every preexisting child keeps its exact
         * relative order, including any private UIKit overlay. */
        LC32NativeSendSubviewToBack(window, controller.view);
        fprintf(stderr,
            "LC32: installed legacy direct-view window root (%lu subviews)\n",
            (unsigned long)existingSubviewCount);
    } else {
        LC32RestoreRootlessRendererAutoresizing(window);
    }
#if !__has_feature(objc_arc)
    [controller release];
#endif
    return installed;
}

void LC32AdoptLegacyRootViewController(UIWindow *window) {
    if(!window || !window.guest_selfOrNull) return;
    UIViewController *existing =
        LC32NativeWindowRootViewController(window);
    if(existing) {
        if(![existing isKindOfClass:
                LC32LegacyIPadContainerController.class] &&
                LC32ObjectUsesGuestClass(existing)) {
            const bool needsPhoneCanvas =
                LC32WindowNeedsImmediateLegacyPhoneCanvas(window, existing);
            if(LC32WindowNeedsLegacyIPadContainer(window) ||
                    needsPhoneCanvas) {
                LC32InstallGuestWindowRootViewController(window, existing,
                    needsPhoneCanvas
                        ? LC32LegacyPhoneCanvasGeometryMode(existing)
                        : LC32LegacyIPadGeometryModePreservePortraitCanvas);
            }
        }
        LC32ApplyLegacyWindowPolicy(window);
        LC32ScaleLegacyIPadWindow(window);
        return;
    }

    UIViewController *controller = nil;
    for(UIView *subview in [window.subviews reverseObjectEnumerator]) {
        controller = LC32OwningViewController(subview);
        if(controller) break;
    }

    /* When the window already holds direct subviews and none of them is owned
     * by a view controller, install the inert direct-view root behind them
     * instead of guessing an unattached controller from the app delegate.
     * Main-nib games built from Xcode templates can leave an unused controller
     * outlet (such as Inotia 3's UINavigationController with "Root View
     * Controller") wired on the delegate while rendering into a direct
     * EAGLView child of the window. */
    if(!controller && LC32InstallLegacyDirectSubviewRoot(window)) {
        LC32ApplyLegacyWindowPolicy(window);
        LC32ScaleLegacyIPadWindow(window);
        return;
    }

    /* iOS never made up a root controller. An empty window shown during launch
     * by an iOS 6+ game gets its own in the same launch method: Unity 4.3
     * (Honkai Gakuen) shows the window first, then installs its splash
     * controller. The delegate's rootViewController is the in-game one, whose
     * supportedInterfaceOrientations reads engine state created later. The
     * pass after launch still adopts a window that is left without a root. */
    const bool rootStillExpected = LC32LaunchAdoptionPending &&
        LC32GetGuestExecutableSDKVersion() >= 0x60000 &&
        !window.subviews.count;

    id delegate = UIApplication.sharedApplication.delegate;
    UIWindow *delegateWindow = LC32ObjectProperty(delegate, "window");
    if(!controller && !rootStillExpected &&
            (!delegateWindow || delegateWindow == window)) {
        static const char *const candidateProperties[] = {
            "rootViewController", "viewController", "mainViewController",
            "navigationController",
        };
        for(const char *property : candidateProperties) {
            id candidate = LC32ObjectProperty(delegate, property);
            if([candidate isKindOfClass:UIViewController.class]) {
                controller = candidate;
                break;
            }
        }
    }

    if(controller) {
        const bool needsPhoneCanvas =
            LC32WindowNeedsImmediateLegacyPhoneCanvas(window, controller);
        LC32InstallGuestWindowRootViewController(window, controller,
            needsPhoneCanvas
                ? LC32LegacyPhoneCanvasGeometryMode(controller)
                : LC32LegacyIPadGeometryModePreservePortraitCanvas);
        if(LC32ControllerIsMoviePlayer(controller) &&
                LC32GuestWindowRootViewController(window) == controller) {
            objc_setAssociatedObject(window, &LC32AdoptedMovieRootKey, @YES,
                OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        fprintf(stderr, "LC32: adopted legacy root view controller %s\n",
                object_getClassName(controller));
    }
    LC32ApplyLegacyWindowPolicy(window);
}

void LC32AdoptLegacyRootViewControllers(void) {
    UIApplication *application = UIApplication.sharedApplication;
    UIWindow *delegateWindow = LC32ObjectProperty(application.delegate,
                                                   "window");
    if(delegateWindow) {
        LC32AdoptLegacyRootViewController(delegateWindow);
        LC32ScaleLegacyIPadWindow(delegateWindow);
        return;
    }
    for(UIScene *scene in application.connectedScenes) {
        if(![scene isKindOfClass:UIWindowScene.class]) continue;
        for(UIWindow *window in ((UIWindowScene *)scene).windows) {
            LC32AdoptLegacyRootViewController(window);
            LC32ScaleLegacyIPadWindow(window);
        }
    }
}

/* A plist with only UIInterfaceOrientation (or an empty
 * UISupportedInterfaceOrientations array) names the launch side; the
 * controller's rotation policy decides the rest (shouldAutorotateToInterfaceOrientation:
 * before iOS 6, supportedInterfaceOrientations from iOS 6).  Alien Space Retro
 * and Dead Space both accept both landscape sides.  Ask the controller after
 * startup, once the phone is held landscape (on either side), then allow both
 * sides and let UIKit rotate. */
void LC32WidenLegacyLandscapeSides(UIInterfaceOrientation side) {
    const LC32GuestUIKitPolicy &policy = LC32GuestInterfacePolicy();
    const UIInterfaceOrientationMask declared = policy.declaredOrientations;
    const UIInterfaceOrientationMask sideMask =
        LC32MaskForInterfaceOrientation(side);
    const uint32_t sdk = LC32GetGuestExecutableSDKVersion();
    const bool modernFixedPhone = sdk >= 0x60000 && sdk < 0x80000 &&
        LC32GuestUsesFixedLandscapePhoneCanvas();
    if(LC32LegacyLandscapeSidesWidened.load(std::memory_order_relaxed) ||
            !policy.usesLegacyInitialOrientation ||
            !(sideMask & UIInterfaceOrientationMaskLandscape) ||
            (declared & sideMask) ||
            (declared != UIInterfaceOrientationMaskLandscapeLeft &&
             declared != UIInterfaceOrientationMaskLandscapeRight) ||
            (sdk >= 0x60000 && !modernFixedPhone) ||
            LC32PortraitHostedLandscape == LC32PortraitHostState::Hosted ||
            !LC32CanQueryGuestOrientation()) return;
    UIApplication *application = UIApplication.sharedApplication;
    for(UIScene *scene in application.connectedScenes) {
        if(![scene isKindOfClass:UIWindowScene.class]) continue;
        for(UIWindow *window in ((UIWindowScene *)scene).windows) {
            if(!window.guest_selfOrNull) continue;
            LC32LegacyIPadContainerController *container =
                LC32LegacyContainerForWindow(window);
            UIViewController *root = container ?: (UIViewController *)
                LC32NativeWindowRootViewController(window);
            UIViewController *controller = container
                ? container.guestContentController : root;
            if(!controller || !LC32ObjectUsesGuestClass(controller)) continue;
            BOOL accepted = NO;
            if(modernFixedPhone) {
                if(!LC32GuestClassHierarchyDefinesSelector(
                        object_getClass(controller),
                        @selector(supportedInterfaceOrientations)))
                    continue;
                LC32GuestOrientationQueryScope queryScope;
                const UIInterfaceOrientationMask mask =
                    ((UIInterfaceOrientationMask (*)(id, SEL))objc_msgSend)(
                        controller, @selector(supportedInterfaceOrientations));
                accepted = (mask & sideMask) != 0;
            } else {
                if(!LC32GuestClassHierarchyDefinesSelector(
                        object_getClass(controller),
                        @selector(shouldAutorotateToInterfaceOrientation:)))
                    continue;
                LC32GuestOrientationQueryScope queryScope;
                accepted = ((BOOL (*)(id, SEL, UIInterfaceOrientation))
                    objc_msgSend)(controller,
                        @selector(shouldAutorotateToInterfaceOrientation:),
                        side);
            }
            if(!accepted) continue;
            const_cast<LC32GuestUIKitPolicy &>(policy).declaredOrientations =
                declared | sideMask;
            LC32LegacyLandscapeSidesWidened.store(
                true, std::memory_order_relaxed);
            objc_setAssociatedObject(controller, LC32LegacyOrientationMaskKey,
                @(declared | sideMask), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            fprintf(stderr, "LC32: %s accepts landscape side %ld; "
                "allowing both landscape sides\n",
                object_getClassName(controller), (long)side);
            /* The launch-side request (LC32ApplyLegacyWindowPolicy, or the
             * game's own status-bar side) still pins the scene; replace it. */
            NSInteger expected = LC32FirstOrientationInMask(declared);
            LC32LegacyRequestedOrientation.compare_exchange_strong(
                expected, UIInterfaceOrientationUnknown);
            if(@available(iOS 16.0, *)) {
                [root setNeedsUpdateOfSupportedInterfaceOrientations];
                UIWindowSceneGeometryPreferencesIOS *preferences =
                    [[UIWindowSceneGeometryPreferencesIOS alloc]
                        initWithInterfaceOrientations:declared | sideMask];
                [(UIWindowScene *)scene
                    requestGeometryUpdateWithPreferences:preferences
                    errorHandler:^(NSError *error) {
                        fprintf(stderr, "LC32: landscape side update "
                            "failed: %s\n",
                            error.localizedDescription.UTF8String ?:
                                "unknown error");
                    }];
#if !__has_feature(objc_arc)
                [preferences release];
#endif
            }
            [UIViewController attemptRotationToDeviceOrientation];
            /* The legacy window rotation for this device turn was refused
             * before the side was allowed; run it now. */
            dispatch_async(dispatch_get_main_queue(), ^{
                LC32NativeLegacyRotationFollowDevice();
            });
            return;
        }
    }
}

void LC32WatchLegacyLandscapeSides(void) {
    const LC32GuestUIKitPolicy &policy = LC32GuestInterfacePolicy();
    static bool watching = false;
    const uint32_t sdk = LC32GetGuestExecutableSDKVersion();
    const bool modernFixedPhone = sdk >= 0x60000 && sdk < 0x80000 &&
        LC32GuestUsesFixedLandscapePhoneCanvas();
    if(watching || !policy.usesLegacyInitialOrientation ||
            !(policy.declaredOrientations &
              UIInterfaceOrientationMaskLandscape) ||
            (sdk >= 0x60000 && !modernFixedPhone)) return;
    watching = true;
    [UIDevice.currentDevice beginGeneratingDeviceOrientationNotifications];
    void (^check)(void) = ^{
        // Landscape device and interface sides share their raw values.
        const UIDeviceOrientation device = UIDevice.currentDevice.orientation;
        if(UIDeviceOrientationIsLandscape(device)) {
            LC32WidenLegacyLandscapeSides((UIInterfaceOrientation)device);
        }
    };
    [NSNotificationCenter.defaultCenter
        addObserverForName:UIDeviceOrientationDidChangeNotification
        object:nil queue:NSOperationQueue.mainQueue
        usingBlock:^(NSNotification *) { check(); }];
    // Already held on the other side when startup finished.
    check();
    /* Held on the launch side: allow the other side now, while scene and
     * window agree, not in the middle of the first flip. There, the legacy
     * window has already followed the device ahead of the still-pinned
     * scene; the geometry request's interim scene update turns it back,
     * and UIKit drops the scene's own turn during that animation. */
    const UIDeviceOrientation device = UIDevice.currentDevice.orientation;
    if(UIDeviceOrientationIsLandscape(device) &&
            (policy.declaredOrientations & LC32MaskForInterfaceOrientation(
                (UIInterfaceOrientation)device))) {
        LC32WidenLegacyLandscapeSides(
            (UIInterfaceOrientation)device ==
                UIInterfaceOrientationLandscapeLeft
            ? UIInterfaceOrientationLandscapeRight
            : UIInterfaceOrientationLandscapeLeft);
    }
}

/* State of an SDK 8+ phone guest's root controller when its Info.plist lists
 * both portrait and landscape (e.g. Terraria, whose plist lists all four with
 * LandscapeRight first while GLViewController -supportedInterfaceOrientations
 * returns UIInterfaceOrientationMaskLandscape only):
 *   -1 = no guest root controller assigned yet (pre-root launch window)
 *    0 = guest root controller allows portrait (follow the scene)
 *    1 = guest root controller is landscape-only (launch landscape) */
std::atomic<int> LC32SDK8RootLandscapeOnlyState{-1};

bool LC32HostIsPad(void) {
    static const bool pad =
        UIDevice.currentDevice.userInterfaceIdiom == UIUserInterfaceIdiomPad;
    return pad;
}

bool LC32NoteSDK8RootControllerOrientation(
        UIWindow *window, UIViewController *controller) {
#if LC32_UIKIT_COMPATIBILITY
    if(LC32GetGuestExecutableSDKVersion() < 0x80000 ||
            !window || !controller || !window.guest_selfOrNull ||
            window.windowLevel != UIWindowLevelNormal || LC32HostIsPad()) {
        return false;
    }
    const UIInterfaceOrientationMask declared =
        LC32GuestInterfacePolicy().declaredOrientations;
    constexpr UIInterfaceOrientationMask portraitMask =
        UIInterfaceOrientationMaskPortrait |
        UIInterfaceOrientationMaskPortraitUpsideDown;
    if(!(declared & UIInterfaceOrientationMaskLandscape) ||
            !(declared & portraitMask)) return false;
    UIInterfaceOrientationMask mask = 0;
    if(LC32ObjectUsesGuestClass(controller)) {
        const SEL supported = @selector(supportedInterfaceOrientations);
        const Class cls = object_getClass(controller);
        if(LC32GuestClassHierarchyDefinesSelector(cls, supported)) {
            u32 constant = 0;
            if(LC32GuestMethodReturnsConstant(cls, supported, constant)) {
                mask = constant;
            } else if(pthread_main_np() && LC32CanQueryGuestOrientation()) {
                static bool querying = false;
                if(querying) return false;
                querying = true;
                @try {
                    LC32GuestOrientationQueryScope queryScope;
                    using Supported = UIInterfaceOrientationMask (*)(id, SEL);
                    mask = reinterpret_cast<Supported>(objc_msgSend)(
                        controller, supported);
                } @finally {
                    querying = false;
                }
            } else {
                // Preserve provisional launch state until startup completes.
                return false;
            }
        }
    }
    const bool landscapeOnly =
        (mask & UIInterfaceOrientationMaskLandscape) && !(mask & portraitMask);
    const int next = landscapeOnly ? 1 : 0;
    const int previous = LC32SDK8RootLandscapeOnlyState.exchange(
        next, std::memory_order_relaxed);
    if(previous != next && landscapeOnly) {
        fprintf(stderr, "LC32: SDK 8+ root %s supports landscape only (0x%lx) "
            "despite mixed Info.plist; launching landscape\n",
            object_getClassName(controller), (unsigned long)mask);
    }
    return previous != next;
#else
    (void)window;
    (void)controller;
    return false;
#endif
}

extern "C" void LC32UIKitModernCanvasWindowSetRootViewController(
    UIWindow *window);

void LC32NoteSDK8RootControllersAfterStartup(void) {
#if LC32_UIKIT_COMPATIBILITY
    if(LC32GetGuestExecutableSDKVersion() < 0x80000 || LC32HostIsPad() ||
            LC32SDK8RootLandscapeOnlyState.load(std::memory_order_relaxed) >= 0)
        return;
    for(UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if(![scene isKindOfClass:UIWindowScene.class]) continue;
        for(UIWindow *window in ((UIWindowScene *)scene).windows) {
            UIViewController *root = LC32NativeWindowRootViewController(window);
            if(LC32NoteSDK8RootControllerOrientation(window, root)) {
                LC32UIKitModernCanvasWindowSetRootViewController(window);
            }
        }
    }
#endif
}

void LC32FinishGuestOrientationStartupAfterLaunch(void) {
    // FinishLaunching is posted after the launch delegate returns, but that
    // delegate may have queued the renderer's initialization on a zero-delay
    // timer. The first idle boundary lets that startup work run before any
    // compatibility-induced orientation callback. A dispatch_async from
    // makeKeyAndVisible could instead run inside a nested launch run loop.
    CFRunLoopObserverRef observer = CFRunLoopObserverCreateWithHandler(
        kCFAllocatorDefault, kCFRunLoopBeforeWaiting, true, LONG_MAX,
        ^(CFRunLoopObserverRef observer, CFRunLoopActivity) {
            // Deferred initialization can pump a nested run loop too. Only
            // the original UIApplicationMain callback depth is a safe idle.
            if(LC32GuestCallbackDepth() > LC32GuestOrientationStartupCallbackDepth)
                return;
            // BeforeWaiting can precede delivery of an already-signaled
            // timer port. Do not overtake a due zero-delay startup selector.
            CFRunLoopRef runLoop = CFRunLoopGetMain();
            CFStringRef mode = CFRunLoopCopyCurrentMode(runLoop);
            const CFAbsoluteTime nextTimer = mode
                ? CFRunLoopGetNextTimerFireDate(runLoop, mode) : 0;
            if(mode) CFRelease(mode);
            if(nextTimer > 0 && nextTimer <= CFAbsoluteTimeGetCurrent()) return;
            if(!LC32NativeLegacyRotationStartupSceneReady()) return;
            CFRunLoopObserverInvalidate(observer);
            LC32GuestOrientationStartupComplete.store(
                true, std::memory_order_release);
            LC32WatchLegacyLandscapeSides();
            // Recompute rather than permanently caching the Info.plist
            // fallback: initialized controllers can have narrower policies.
            if(LC32NativeLegacyRotationEnabled()) {
                LC32FinishNativeLegacyRotationStartup();
                // Rotation was held back until the renderer is up.
                LC32RefitAllFullScreenRootlessWindows();
                // A full-screen renderer's turn also waits for its first
                // frame (LC32RotateFullScreenRootlessController), but not
                // forever: a game might draw only once turned.
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                        5 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
                    if(LC32GuestPresentedFrame.load(std::memory_order_acquire))
                        return;
                    LC32FullScreenRootlessFrameWaitOver.store(
                        true, std::memory_order_release);
                    LC32RefitAllFullScreenRootlessWindows();
                });
            } else {
                LC32AdoptLegacyRootViewControllers();
            }
            LC32RotatePortraitPhoneCanvasControllersAfterStartup();
            LC32TurnLandscapeOnlyRootCanvasesAfterStartup();
            LC32NoteSDK8RootControllersAfterStartup();
        });
    if(observer) {
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, kCFRunLoopCommonModes);
        CFRelease(observer);
    }
}

void LC32AdoptLegacyPhoneCanvases(UIApplication *application) {
    if(!application) return;
    for(UIScene *scene in application.connectedScenes) {
        if(![scene isKindOfClass:UIWindowScene.class]) continue;
        for(UIWindow *window in ((UIWindowScene *)scene).windows) {
            if(!window.guest_selfOrNull || ![window isKeyWindow]) {
                continue;
            }
            if(objc_getAssociatedObject(
                    window, LC32HideLegacyDirectGuestWindowRootKey)) {
                /* The controller's hidden view is only bookkeeping; the
                 * renderer is a direct UIWindow sibling. Containerizing the
                 * controller would leave that renderer outside the canvas
                 * and let the scene resize its fixed 320x480 surface. */
                LC32ScaleLegacyIPadWindow(window);
                continue;
            }
            LC32LegacyIPadContainerController *container =
                LC32LegacyContainerForWindow(window);
            if(container) {
                if(LC32GeometryModePreservesPhoneCanvas(
                        container.geometryMode)) {
                    LC32ScaleLegacyIPadWindow(window);
                }
                continue;
            }
            UIViewController *guestController =
                LC32GuestWindowRootViewController(window);
            if(!LC32WindowNeedsLegacyPhoneCanvas(
                    window, guestController)) {
                continue;
            }

            /* UIKit asserts if a controller is reparented while it is still
             * completing the application's initial appearance transition.
             * This function runs one turn after didBecomeActive, when that
             * transition is complete. The native container then owns future
             * scene layout while the guest retains its legacy drawable. */
            LC32InstallGuestWindowRootViewController(
                window, guestController,
                LC32LegacyPhoneCanvasGeometryMode(guestController));
            LC32ApplyLegacyWindowPolicy(window);
            dispatch_async(dispatch_get_main_queue(), ^{
                LC32ScaleLegacyIPadWindow(window);
                /* Replacing a live root controller can enqueue one more
                 * UIWindow layout pass after this block. Reassert only the
                 * native scene frame once more; the child canvas is managed
                 * by the compatibility container itself. */
                dispatch_async(dispatch_get_main_queue(), ^{
                    LC32ScaleLegacyIPadWindow(window);
                });
            });
            fprintf(stderr,
                "LC32: isolated legacy phone canvas in landscape scene\n");
        }
    }
}

} // namespace

/* LegacyRotation.mm: legacy controllers (the game's movie player) must keep a
 * hosted full-screen game's scene portrait. */
extern "C" bool LC32FullScreenRootlessHostingActive(void) {
    return LC32FullScreenRootlessHosting.load(std::memory_order_acquire);
}

/* LegacyRotation.mm: its startup gate waits for the scene to reach one of the
 * guest's declared orientations. A portrait-hosted landscape game (Starfront,
 * 9mm, Grabatron, Air Mail) or a fixed portrait phone canvas keeps the scene
 * portrait on purpose, so a portrait scene is already settled for them. */
extern "C" bool LC32UIKitKeepsLegacyScenePortrait(void) {
    return LC32FullScreenRootlessHosting.load(std::memory_order_acquire) ||
        LC32PortraitHostedLandscape == LC32PortraitHostState::Hosted ||
        LC32GuestUsesFixedPortraitPhoneCanvas();
}

/* LegacyRotation.mm: its startup sync must not turn a full-screen rootless
 * renderer before its first frame either (see LC32RotateFullScreenRootless-
 * Controller, which turns it once that frame is up). */
extern "C" bool LC32UIKitHoldsRendererLaunchRotation(
        UIWindow *window, UIViewController *controller) {
    if(!window || !controller || LC32GuestPresentedFrame.load(
            std::memory_order_acquire)) return false;
    UIView *view = LC32NativeViewSubviews(window).firstObject;
    if(!view || view.nextResponder != controller ||
            !LC32HoldsRendererLaunchRotation(view, controller)) return false;
    UIInterfaceOrientation orientation = UIInterfaceOrientationUnknown;
    if(LC32ClassifyFullScreenRootlessWindow(window, orientation) ==
            LC32FullScreenRootlessShape::None) return false;
    LC32LogHeldRendererLaunchRotation(controller);
    return true;
}

/* LegacyRotation.mm: it gave a rootless window's first-subview controller
 * its rotation callbacks for this orientation. */
extern "C" void LC32UIKitNoteRootlessControllerOrientation(
        UIViewController *controller, UIInterfaceOrientation orientation) {
    if(!controller) return;
    objc_setAssociatedObject(controller,
        LC32FullScreenRootlessControllerOrientationKey, @(orientation),
        OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

/* LegacyFrameRate.mm, on every guest presentRenderbuffer: (any thread). The
 * first one releases a full-screen renderer's held launch rotation. */
extern "C" void LC32UIKitNoteGuestPresent(void) {
    if(LC32GuestPresentedFrame.load(std::memory_order_relaxed) ||
            LC32GuestPresentedFrame.exchange(true, std::memory_order_acq_rel))
        return;
    dispatch_async(dispatch_get_main_queue(), ^{
        LC32RefitAllFullScreenRootlessWindows();
    });
}

/* LegacyMoviePlayer.mm: fit the game window again after a movie closed. */
extern "C" void LC32RefitFullScreenRootlessWindowAfterMovie(UIWindow *window) {
    LC32RefitFullScreenRootlessWindowLater(window, "movie");
}

/* LegacyMoviePlayer.mm: a rootless guest window that is the fixed portrait
 * phone canvas a landscape game draws its picture into sideways (N.O.V.A. 2,
 * Brothers in Arms 2), whether UIKit turns the window for a landscape scene
 * or it stays upright in a portrait one. */
extern "C" bool LC32WindowIsLandscapeGamePortraitCanvas(UIWindow *window) {
    if(LC32WindowUsesRootlessPhoneCanvas(window)) {
        return LC32WindowHasGuestPortraitCanvasSize(LC32NativeViewLayer(window));
    }
    if(LC32GetGuestExecutableSDKVersion() < 0x60000 &&
            UIDevice.currentDevice.userInterfaceIdiom ==
                UIUserInterfaceIdiomPhone &&
            !LC32GuestNeedsLegacyIPadCanvas() &&
            LC32WindowKeepsLegacyPortrait(window)) {
        if(LC32WindowHasGuestPortraitCanvasSize(LC32NativeViewLayer(window)))
            return true;
        const CGRect bounds = LC32NativeViewBounds(window);
        return bounds.size.height > bounds.size.width;
    }
    return false;
}

/* LegacyMoviePlayer.mm: iPhone OS 3-5 turned a controller's view placed
 * straight in a rootless window to the landscape side it accepted. Top Gear
 * Stunt School adds its IntroViewController's view to its window that way and
 * puts a 480x320 movie into it. Current UIKit only turns the window's root,
 * so the logos stayed upright in the game's portrait canvas: sideways to the
 * player and cut off at one end of the screen. Give a view holding contentSize
 * (the canvas turned landscape, or the 480x320 screen centred in a larger
 * one) the turn it had. Call again while it is shown; the side can change. */
enum LC32CanvasControllerTurn {  // Also in LegacyMoviePlayer.mm.
    LC32CanvasControllerTurnNone,
    LC32CanvasControllerTurnPending,
    LC32CanvasControllerTurnApplied,
};
extern "C" LC32CanvasControllerTurn LC32TurnControllerViewInGuestCanvas(
        UIView *view, CGSize contentSize) {
    UIView *superview = view ? LC32NativeViewSuperview(view) : nil;
    if(![superview isKindOfClass:UIWindow.class] ||
            LC32GetGuestExecutableSDKVersion() >= 0x60000)
        return LC32CanvasControllerTurnNone;
    UIWindow *window = (UIWindow *)superview;
    const CGSize canvas = {LC32GuestPhoneCanvasShortEdge(),
                           LC32GuestPhoneCanvasLongEdge()};
    const auto contentIs = [&](CGFloat width, CGFloat height) {
        return fabs(contentSize.width - width) < 0.5 &&
            fabs(contentSize.height - height) < 0.5;
    };
    // A renderer keeps its portrait drawable; the game turns its picture.
    if(!LC32WindowUsesRootlessPhoneCanvas(window) ||
            !(contentIs(canvas.height, canvas.width) ||
              contentIs(480, 320)) ||
            LC32LayerContainsRenderer(LC32NativeViewLayer(view)))
        return LC32CanvasControllerTurnNone;
    UIResponder *owner = view.nextResponder;
    if(![owner isKindOfClass:UIViewController.class] ||
            !LC32ObjectUsesGuestClass(owner))
        return LC32CanvasControllerTurnNone;
    UIViewController *controller = (UIViewController *)owner;
    SEL should = @selector(shouldAutorotateToInterfaceOrientation:);
    if(controller.presentingViewController ||
            controller.parentViewController ||
            !LC32GuestClassHierarchyDefinesSelector(
                object_getClass(controller), should))
        return LC32CanvasControllerTurnNone;
    // Only the untouched view, or one still turned as we left it.
    static const void *const appliedKey = &appliedKey;
    NSValue *applied = objc_getAssociatedObject(view, appliedKey);
    const CGAffineTransform current = LC32NativeViewTransform(view);
    if(!LC32TransformNearlyEquals(current, applied
            ? applied.CGAffineTransformValue : CGAffineTransformIdentity))
        return LC32CanvasControllerTurnNone;

    UIInterfaceOrientation side = UIInterfaceOrientationUnknown;
    const CGRect windowBounds = LC32NativeViewBounds(window);
    if(windowBounds.size.width > windowBounds.size.height) {
        /* The canvas is turned inside an upright landscape window
         * (LC32FitLegacyDirectWindowLayers): undo that turn. */
        const CATransform3D turn =
            LC32NativeViewLayer(window).sublayerTransform;
        if(fabs(turn.m12) > 0.01 && fabs(turn.m11) < 0.01)
            side = turn.m12 < 0 ? UIInterfaceOrientationLandscapeRight
                                : UIInterfaceOrientationLandscapeLeft;
    } else {
        /* The player turns a portrait-hosted canvas with the phone; without
         * a sideways reading use the side the game draws for. */
        const UIDeviceOrientation device = UIDevice.currentDevice.orientation;
        const bool hosted = LC32WindowIsPortraitHosted(window);
        if(hosted && UIDeviceOrientationIsLandscape(device)) {
            side = (UIInterfaceOrientation)device;  // Same raw values.
        } else {
            side = (UIInterfaceOrientation)
                LC32UIKitGuestRootlessStatusBarSide();
            if(!UIInterfaceOrientationIsLandscape(side))
                side = hosted ? LC32PortraitHostedLandscapeSide()
                              : LC32LegacyTargetOrientation(nil);
        }
    }
    if(!UIInterfaceOrientationIsLandscape(side) ||
            !LC32CanQueryGuestOrientation())
        return LC32CanvasControllerTurnPending;
    const CGAffineTransform target = CGAffineTransformMakeRotation(
        side == UIInterfaceOrientationLandscapeLeft ? -M_PI_2 : M_PI_2);
    const CGRect bounds = {CGPointZero, contentSize};
    const CGPoint center = {canvas.width * 0.5, canvas.height * 0.5};
    const bool turned = applied && LC32TransformNearlyEquals(current, target);
    if(turned && CGRectEqualToRect(LC32NativeViewBounds(view), bounds) &&
            CGPointEqualToPoint(LC32NativeViewCenter(view), center))
        return LC32CanvasControllerTurnApplied;
    if(!turned) {
        BOOL accepted;
        {
            LC32GuestOrientationQueryScope queryScope;
            accepted = ((BOOL (*)(id, SEL, UIInterfaceOrientation))
                objc_msgSend)(controller, should, side);
        }
        if(!accepted) return applied ? LC32CanvasControllerTurnApplied
                                     : LC32CanvasControllerTurnNone;
    }
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    LC32NativeSetViewAutoresizingMask(view, UIViewAutoresizingNone);
    LC32NativeSetViewTransform(view, target);
    // The app sized its content for the turned view already.
    const BOOL autoresizes = view.autoresizesSubviews;
    view.autoresizesSubviews = NO;
    LC32NativeSetViewBounds(view, bounds);
    view.autoresizesSubviews = autoresizes;
    LC32NativeSetViewCenter(view, center);
    [CATransaction commit];
    objc_setAssociatedObject(view, appliedKey,
        [NSValue valueWithCGAffineTransform:target],
        OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    if(!turned)
        fprintf(stderr, "LC32: %s view turned in the game canvas "
            "(%.0fx%.0f, side %ld)\n", object_getClassName(controller),
            bounds.size.width, bounds.size.height, (long)side);
    return LC32CanvasControllerTurnApplied;
}

/* LegacyMoviePlayer.mm: the landscape phone canvas (the fixed 480x320 screen
 * a landscape game draws into upright) of a canvas container window, or nil.
 * A portrait canvas the game turns in its projection does not count. */
extern "C" UIView *LC32GuestLandscapeCanvasView(UIWindow *window) {
    LC32LegacyIPadContainerController *container =
        window ? LC32LegacyContainerForWindow(window) : nil;
    if(!container ||
            !LC32GeometryModePreservesPhoneCanvas(container.geometryMode))
        return nil;
    UIView *canvas = container.guestCanvasView;
    const CGSize size = canvas.bounds.size;
    return size.width > size.height ? canvas : nil;
}

/* LegacyMoviePlayer.mm restores a movie presenter's view placed straight in
 * such a window, as it does for views embedded in a renderer. */
extern "C" bool LC32ViewIsInTurnedFullScreenRootlessWindow(UIView *view) {
    UIWindow *window = view ? LC32NativeViewWindow(view) : nil;
    CALayer *parent = window ? LC32NativeViewLayer(window).superlayer : nil;
    return parent && LC32NativeViewSuperview(view) == window &&
        (objc_getAssociatedObject(parent, LC32FullScreenRootlessTurnKey) ||
         LC32WindowIsFullScreenRootlessHosted(window));
}

@implementation LC32FullScreenRootlessGeometryObserver
- (void)observeValueForKeyPath:(NSString *)keyPath ofObject:(id)object
                        change:(NSDictionary *)change context:(void *)context {
    UIWindow *window = self.window;
    dispatch_async(dispatch_get_main_queue(), ^{
        LC32FitFullScreenRootlessWindow(window);
    });
}
@end

@implementation LC32PortraitHostGeometryObserver
- (void)observeValueForKeyPath:(NSString *)keyPath ofObject:(id)object
                        change:(NSDictionary *)change context:(void *)context {
    UIWindow *window = self.window;
    dispatch_async(dispatch_get_main_queue(), ^{
        LC32LeavePortraitHostForLandscapeDevice(window);
        if(LC32WindowUsesRootlessPhoneCanvas(window)) {
            LC32ScheduleRootlessWindowLayerLayout(window);
        } else {
            LC32ScaleLegacyIPadWindow(window);
        }
    });
}
@end

extern "C" u32 LC32UIKitLegacyIPadCanvasEnabled(void) {
#if LC32_UIKIT_COMPATIBILITY
    // A narrow iPadOS scene is not an iPhone. Leave native iPad geometry and
    // input alone even in Split View; only virtualize iPad guests on a phone.
    return (LC32UIKitLegacyCompatibilityEnabled() ||
            LC32NativeLegacyRotationEnabled()) &&
        UIDevice.currentDevice.userInterfaceIdiom == UIUserInterfaceIdiomPhone &&
        LC32GuestNeedsLegacyIPadCanvas();
#else
    return 0;
#endif
}

/* Like the iPad canvas, the fixed phone canvas must also be composited when
 * the host reports the guest's pre-iOS-8 SDK: native UIKit then owns legacy
 * rotation, but the scene can still be the physical full screen even with
 * Classic Mode requested. */
extern "C" u32 LC32UIKitNativeFixedPhoneCanvasEnabled(void) {
#if LC32_UIKIT_COMPATIBILITY
    return !LC32UIKitLegacyCompatibilityEnabled() &&
        LC32NativeLegacyRotationEnabled() &&
        LC32GuestLegacyCanvasPolicy().phoneCanvasHost &&
        LC32GuestUsesFixedLandscapePhoneCanvas();
#else
    return 0;
#endif
}

/* Guest-visible UIScreen geometry of the fixed 320x480 (or 320x568) phone
 * canvas. The
 * guest UIKit derives it itself only for phone-only bundles on SDK-clamped
 * hosts; answering at the bridge also covers universal bundles and hosts
 * that report the guest's pre-iOS-8 SDK, whose scene can still be the
 * physical full screen. */
/* Guest-visible UIScreen geometry of the classic iPad screen on an iPad. */
extern "C" bool LC32UIKitClassicIPadScreen(
        CGRect *bounds, CGRect *applicationFrame) {
#if LC32_UIKIT_COMPATIBILITY
    if(!LC32GuestUsesClassicIPadScreen()) return false;
    if(bounds) *bounds = CGRectMake(0, 0, 768, 1024);
    if(applicationFrame) {
        *applicationFrame = LC32GuestInterfacePolicy().statusBarHidden
            ? CGRectMake(0, 0, 768, 1024)
            : CGRectMake(0, 20, 768, 1004);
    }
    return true;
#else
    return false;
#endif
}

/* Long edge of the fixed phone canvas (480, or 568 for tall bundles), for
 * code outside UIKit such as the JIT's per-game code fixes. */
extern "C" double LC32UIKitPhoneCanvasLongEdge(void) {
    return LC32GuestPhoneCanvasLongEdge();
}

extern "C" bool LC32UIKitFixedLandscapePhoneScreen(
        CGRect *bounds, CGRect *applicationFrame) {
#if LC32_UIKIT_COMPATIBILITY
    if(!(LC32UIKitLegacyCompatibilityEnabled() ||
            LC32NativeLegacyRotationEnabled()) ||
            !(LC32GuestUsesFixedLandscapePhoneCanvas() ||
              LC32GuestUsesFixedPortraitPhoneCanvas())) {
        return false;
    }
    const CGFloat longEdge = LC32GuestPhoneCanvasLongEdge();
    if(bounds) *bounds = CGRectMake(0, 0, LC32GuestPhoneCanvasShortEdge(), longEdge);
    if(applicationFrame) {
        *applicationFrame = LC32GuestInterfacePolicy().statusBarHidden
            ? CGRectMake(0, 0, LC32GuestPhoneCanvasShortEdge(), longEdge)
            : CGRectMake(0, 20, LC32GuestPhoneCanvasShortEdge(), longEdge - 20);
    }
    return true;
#else
    return false;
#endif
}

/* iOS 8 made UIScreen bounds interface-oriented and launches a
 * landscape-only app straight into landscape, so its bounds are already
 * landscape in application:didFinishLaunching:. Our scene starts in the
 * launcher's portrait and turns only once the guest's root controller exists,
 * so an SDK 8+ engine that sizes its GL view and drawable from the launch
 * bounds and never reallocates them (Galaxy on Fire 2 HD: empty
 * layoutSubviews) keeps a portrait drawable squeezed into the turned view.
 * True when such a guest must see a portrait screen's landscape extent.
 * Pre-iOS-8 guests expect portrait bounds in every orientation.
 * LC32_LANDSCAPE_LAUNCH_BOUNDS=0 turns this off. */
/* Whether an SDK 8+ guest launches straight into landscape on iOS 8+:
 * - strictly landscape-only Info.plist (all existing cases), or
 * - on iPhone, a mixed portrait+landscape Info.plist whose root controller
 *   supports landscape only (or, before any root controller is installed,
 *   whose Info.plist starts in landscape per LC32BundleLaunchesLandscape).
 * Disabled when LC32_LANDSCAPE_LAUNCH_BOUNDS=0. */
extern "C" bool LC32UIKitSDK8GuestLaunchesLandscape(void) {
#if LC32_UIKIT_COMPATIBILITY
    static const bool disabled = [] {
        const char *value = getenv("LC32_LANDSCAPE_LAUNCH_BOUNDS");
        return value && value[0] == '0';
    }();
    if(disabled || LC32GetGuestExecutableSDKVersion() < 0x80000) return false;
    const UIInterfaceOrientationMask declared =
        LC32GuestInterfacePolicy().declaredOrientations;
    const bool landscape = declared & UIInterfaceOrientationMaskLandscape;
    const bool portrait = declared &
        (UIInterfaceOrientationMaskPortrait |
         UIInterfaceOrientationMaskPortraitUpsideDown);
    if(landscape && !portrait) return true;
    if(!(landscape && portrait)) return false;
    if(LC32HostIsPad()) return false;
    const int rootState =
        LC32SDK8RootLandscapeOnlyState.load(std::memory_order_relaxed);
    if(rootState >= 0) return rootState == 1;
    static const bool bundleLaunchesLandscape =
        LC32BundleLaunchesLandscape(NSBundle.mainBundle);
    return bundleLaunchesLandscape;
#else
    return false;
#endif
}

extern "C" bool LC32UIKitGuestScreenIsLandscapeOnly(void) {
#if LC32_UIKIT_COMPATIBILITY
    if(LC32GetGuestExecutableSDKVersion() < 0x80000 ||
            LC32NativeLegacyRotationEnabled() ||
            LC32GuestUsesFixedLandscapePhoneCanvas() ||
            LC32GuestUsesFixedPortraitPhoneCanvas() ||
            LC32GuestNeedsLegacyIPadCanvas() ||
            LC32UIKitModernPhoneCanvasSize().width > 0) {
        return false;
    }
    return LC32UIKitSDK8GuestLaunchesLandscape();
#else
    return false;
#endif
}

/* Whether the guest's screen is landscape from launch: the full-screen rule
 * above, or a landscape-launching game on the SDK 8+ phone canvas, whose guest
 * bounds ModernPhoneCanvas.mm (CanvasLandscape) keeps landscape from launch
 * under the same LC32_LANDSCAPE_LAUNCH_BOUNDS switch. */
static bool LC32GuestScreenLaunchesLandscape(void) {
#if LC32_UIKIT_COMPATIBILITY
    if(LC32UIKitGuestScreenIsLandscapeOnly()) return true;
    if(LC32UIKitModernPhoneCanvasSize().width <= 0) return false;
    return LC32UIKitSDK8GuestLaunchesLandscape();
#else
    return false;
#endif
}

/*
 * The status bar side matching the landscape launch bounds
 * (LC32LandscapeLaunchExtent, or the phone canvas's landscape axis): while
 * the scene of an SDK 8+ landscape-only guest is still the launcher's
 * portrait, report the landscape side iOS is about to turn it to (the held
 * side, else LandscapeRight like UIKit), so the guest does not decide it was
 * launched in portrait. Unreal Engine 4 reads this once at launch to pick
 * and turn its splash image and never looks again. Gameloft's glitch engine
 * (Gangstar Vegas -correctedBoundsFor:) swaps the screen bounds when the
 * status bar is portrait, so landscape bounds with a portrait status bar
 * gave it a portrait GL viewport on the landscape drawable. 0 once the
 * scene is landscape.
 */
extern "C" long LC32UIKitLandscapeLaunchStatusBarOrientation(void) {
    if(!LC32GuestScreenLaunchesLandscape()) return 0;
    /* Guest selector hooks do not apply to these native calls. */
    if(LC32UIKitGuestScreenIsLandscapeOnly()) {
        /* Full screen: in step with LC32LandscapeLaunchExtent. */
        const CGRect bounds = UIScreen.mainScreen.bounds;
        if(bounds.size.width >= bounds.size.height) return 0;
    } else if(UIInterfaceOrientationIsLandscape(
            UIApplication.sharedApplication.statusBarOrientation)) {
        /* Phone canvas: the guest's bounds are landscape whatever the
         * screen's shape, so only the scene's own side decides. */
        return 0;
    }
    const UIInterfaceOrientationMask declared =
        LC32GuestInterfacePolicy().declaredOrientations;
    UIInterfaceOrientation side = UIInterfaceOrientationUnknown;
    switch(UIDevice.currentDevice.orientation) {
        case UIDeviceOrientationLandscapeLeft:
            side = UIInterfaceOrientationLandscapeRight;
            break;
        case UIDeviceOrientationLandscapeRight:
            side = UIInterfaceOrientationLandscapeLeft;
            break;
        default:
            break;
    }
    if(side == UIInterfaceOrientationUnknown ||
            !(declared & (1UL << side))) {
        side = (declared & UIInterfaceOrientationMaskLandscapeRight)
            ? UIInterfaceOrientationLandscapeRight
            : UIInterfaceOrientationLandscapeLeft;
    }
    static std::atomic<bool> logged{false};
    if(!logged.exchange(true)) {
        fprintf(stderr, "LC32: guest status bar orientation reported as %ld "
            "while the scene is still portrait (landscape-only SDK 8+ "
            "guest)\n", (long)side);
    }
    return (long)side;
}

extern "C" BOOL LC32NativeLegacyRotationCanCallGuest(void) {
    return LC32CanQueryGuestOrientation();
}

extern "C" UIViewController *LC32NativeLegacyRotationContentController(
        UIViewController *controller) {
    if([controller isKindOfClass:LC32LegacyIPadContainerController.class])
        return ((LC32LegacyIPadContainerController *)controller).guestContentController;
    return controller;
}

extern "C" void LC32UIKitDidSetGuestAutoresizingMask(id object) {
    if(!LC32UIKitLegacyCompatibilityEnabled()) return;
    if(!pthread_main_np() || LC32GetGuestExecutableSDKVersion() >= 0x80000 ||
            ![object isKindOfClass:UIView.class]) return;
    LC32LegacyRendererAutoresizingState *state = objc_getAssociatedObject(
        object, LC32LegacyRootlessRendererAutoresizingStateKey);
    if(state) {
        /* This runs only after a guest setter, not our typed native setters.
         * Even an explicit None after detachment relinquishes ownership of
         * the frozen mask. The record retains neither its view nor window. */
        state.yielded = YES;
    }
}

static const void *LC32LegacyCanvasSiblingFitPendingKey =
    &LC32LegacyCanvasSiblingFitPendingKey;

static void LC32ScheduleLegacyCanvasSiblingFit(
        LC32LegacyIPadContainerController *container) {
    if(!container || objc_getAssociatedObject(
            container, LC32LegacyCanvasSiblingFitPendingKey)) {
        return;
    }
    objc_setAssociatedObject(container, LC32LegacyCanvasSiblingFitPendingKey,
        @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    dispatch_async(dispatch_get_main_queue(), ^{
        objc_setAssociatedObject(container,
            LC32LegacyCanvasSiblingFitPendingKey, nil,
            OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [container fitGuestCanvasSiblings];
    });
}

extern "C" void LC32UIKitScheduleLegacyOverlayLayout(
        id object, id addedSubview) {
    if(!addedSubview && pthread_main_np() &&
            LC32GetGuestExecutableSDKVersion() < 0x80000 &&
            LC32GuestUsesFixedLandscapePhoneCanvas() &&
            [object isKindOfClass:UIView.class]) {
        UIView *view = (UIView *)object;
        UIView *superview = LC32NativeViewSuperview(view);
        if([superview isKindOfClass:UIWindow.class]) {
            UIWindow *window = (UIWindow *)superview;
            LC32LegacyIPadContainerController *container =
                window.guest_selfOrNull ? LC32LegacyContainerForWindow(window) : nil;
            if(container && view != container.viewIfLoaded) {
                LC32ScheduleLegacyCanvasSiblingFit(container);
            }
        }
    }
    if(!LC32UIKitLegacyCompatibilityEnabled()) return;
    if(!pthread_main_np() || LC32GetGuestExecutableSDKVersion() >= 0x80000) {
        return;
    }
    if(addedSubview) {
        /* A selector with this name on an unrelated class need not take an
         * object argument. Inspect only the known-valid receiver first. */
        if(![object isKindOfClass:UIView.class]) return;
        if([object isKindOfClass:UIWindow.class]) {
            LC32PreserveRootlessRendererAutoresizing((UIWindow *)object);
        }
        LC32ScheduleRootlessWindowLayerLayout(
            LC32NativeViewWindow((UIView *)object));
        if(![object isKindOfClass:UIWindow.class]) return;
        object = addedSubview;
    }
    if(![object isKindOfClass:UIView.class]) return;
    UIView *view = (UIView *)object;
    if([view isKindOfClass:UIWindow.class]) {
        LC32ScheduleRootlessWindowLayerLayout((UIWindow *)view);
        return;
    }
    if(![LC32NativeViewSuperview(view) isKindOfClass:UIWindow.class]) return;
    const UIInterfaceOrientation rootOrientation =
        LC32LegacyRootWindowGeometry(view, true);
    objc_setAssociatedObject(view, LC32LegacyRootWindowGeometryKey,
        rootOrientation ? @(rootOrientation) : nil,
        OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    if(objc_getAssociatedObject(view, LC32LegacyOverlayLayoutPendingKey)) {
        return;
    }
    objc_setAssociatedObject(view, LC32LegacyOverlayLayoutPendingKey,
        @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    dispatch_async(dispatch_get_main_queue(), ^{
        objc_setAssociatedObject(view, LC32LegacyOverlayLayoutPendingKey,
            nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        LC32FitLegacyControllerRoot(view);
        LC32FitLegacyControllerOverlay(view);
    });
}

extern "C" bool LC32UIKitGetViewDuringGuestLoad(
        id object, id *view) {
    if(![object isKindOfClass:UIViewController.class] ||
            !LC32GuestLoadViewIsActive((UIViewController *)object)) {
        return false;
    }

    UIView *loadedView = nil;
    if(!LC32NativeViewIfLoaded((UIViewController *)object, &loadedView)) {
        return false;
    }
    if(view) *view = loadedView;
    return true;
}

@implementation LC32LegacyWindowRootController

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    /* Scene-driven window resizing can settle after makeKeyAndVisible.
     * Refit presentation from this inert native root without laying out the
     * guest renderer or intercepting ordinary guest view layout. */
    LC32ScheduleRootlessWindowLayerLayout(LC32NativeViewWindow(self.view));
}

- (void)loadView {
    UIView *view = [[UIView alloc] initWithFrame:CGRectZero];
    view.backgroundColor = UIColor.clearColor;
    view.opaque = NO;
    view.userInteractionEnabled = NO;
    view.autoresizingMask = UIViewAutoresizingFlexibleWidth |
                            UIViewAutoresizingFlexibleHeight;
    self.view = view;
#if !__has_feature(objc_arc)
    [view release];
#endif
    // See LC32WindowFollowsFixedCanvasRootPolicy.
    if(LC32UIKitGuestFixedCanvasFollowsRootPolicy())
        LC32InstallLegacyPortraitWindowMask();
}

/* A full-screen presentation (Modern Combat 4's movies) takes this view out
 * of its window, but the orientation answers below are still about it. */
- (UIWindow *)lc32_hostWindow {
    UIWindow *window = LC32NativeViewWindow(self.viewIfLoaded);
    if(window) return window;
    for(UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if(![scene isKindOfClass:UIWindowScene.class]) continue;
        for(UIWindow *candidate in ((UIWindowScene *)scene).windows) {
            if(LC32NativeWindowRootViewController(candidate) == self)
                return candidate;
        }
    }
    return nil;
}

- (UIInterfaceOrientationMask)supportedInterfaceOrientations {
    UIWindow *window = [self lc32_hostWindow];
    if(LC32WindowIsPortraitHosted(window)) {
        /* Upright or flat, the scene stays portrait whatever is presented;
         * held sideways, it may turn and leave hosting
         * (LC32LeavePortraitHostForLandscapeDevice). */
        return LC32PortraitHostFollowsLandscapeDevice(window) &&
                LC32PortraitHostDeviceIsSideways(window)
            ? UIInterfaceOrientationMaskPortrait |
                UIInterfaceOrientationMaskLandscape
            : UIInterfaceOrientationMaskPortrait;
    }
    const UIInterfaceOrientationMask declared =
        LC32GuestInterfacePolicy().declaredOrientations;
    /* The canvas is a landscape screen; a Portrait entry beside both
     * landscape sides (Modern Combat 4) would turn it sideways. */
    if(LC32GuestUsesFixedLandscapePhoneCanvas() &&
            (declared & UIInterfaceOrientationMaskLandscape) ==
                UIInterfaceOrientationMaskLandscape)
        return UIInterfaceOrientationMaskLandscape;
    return declared;
}

- (UIInterfaceOrientation)preferredInterfaceOrientationForPresentation {
    if(LC32WindowIsPortraitHosted([self lc32_hostWindow]))
        return UIInterfaceOrientationPortrait;
    const UIInterfaceOrientationMask mask =
        [self supportedInterfaceOrientations];
    const UIInterfaceOrientation target = LC32LegacyTargetOrientation(self);
    return LC32MaskForInterfaceOrientation(target) & mask
        ? target : LC32FirstOrientationInMask(mask);
}

- (BOOL)prefersStatusBarHidden {
    return LC32GuestInterfacePolicy().statusBarHidden;
}

- (BOOL)shouldAutomaticallyForwardRotationMethods {
    return NO;
}

@end

/* iOS 4 composited a landscape root controller's view over sibling views the
 * game added straight to the 320x480 window (Zenonia 2: a portrait EAGLView
 * that rotates in its projection, under the turned RootController UI). Keep
 * those siblings visible and laid over the same scaled canvas area. */
/* The container's own wrappers must not take touches that iOS 4 delivered to
 * those siblings once the root view stops accepting them. */
@interface LC32LegacyCanvasWrapperView : UIView
@property(nonatomic) BOOL passesTouchesThrough;
@end

@interface UIView (LC32LegacyCanvasAutoresizing)
- (void)_resizeWithOldSuperviewSize:(CGSize)oldSize;
@end

/* Legacy rotation turns a phone canvas container's root view a quarter in a
 * window whose extent flips between the scene's two shapes: UIKit's backing
 * setup (_configureRootLayer:) makes it portrait, the phone canvas refit
 * landscape. Flexible autoresizing applies such a flip to the turned view's
 * frame, and a root that did not cover the window at that moment goes
 * negative and is clamped to zero: RAGE HD's 852x393 root, put back still
 * turned into the landscape window when its skipped intro movie was
 * dismissed, became 1311x0 when the window went portrait (black screen, the
 * game running behind it). iOS 26 UIKit's legacy rotation re-sized the root
 * right afterwards; on an iOS 27 iPhone nothing did. A root view of a turned
 * canvas covers its window instead, as LC32CoverLegacyWindowWithRootView
 * does at each refit. */
static bool LC32CoverWindowWithTurnedCanvasRoot(UIView *rootView) {
    if(!LC32NativeLegacyRotationEnabled()) return false;
    UIView *superview = LC32NativeViewSuperview(rootView);
    if(![superview isKindOfClass:UIWindow.class]) return false;
    UIWindow *window = (UIWindow *)superview;
    LC32LegacyIPadContainerController *container =
        LC32LegacyContainerForWindow(window);
    // Only an exact quarter turn has the window's size swapped.
    const CGAffineTransform transform = LC32NativeViewTransform(rootView);
    if(!container || container.viewIfLoaded != rootView ||
            !LC32GeometryModePreservesPhoneCanvas(container.geometryMode) ||
            (!LC32TransformNearlyEquals(transform,
                CGAffineTransformMake(0, 1, -1, 0, 0, 0)) &&
             !LC32TransformNearlyEquals(transform,
                CGAffineTransformMake(0, -1, 1, 0, 0, 0)))) return false;
    const CGRect windowBounds = LC32NativeViewBounds(window);
    const CGRect bounds = CGRectMake(0, 0,
        windowBounds.size.height, windowBounds.size.width);
    const CGPoint center = CGPointMake(
        CGRectGetMidX(windowBounds), CGRectGetMidY(windowBounds));
    if(!CGRectEqualToRect(LC32NativeViewBounds(rootView), bounds))
        LC32NativeSetViewBounds(rootView, bounds);
    const CGPoint oldCenter = LC32NativeViewCenter(rootView);
    if(fabs(oldCenter.x - center.x) > 0.01 ||
            fabs(oldCenter.y - center.y) > 0.01)
        LC32NativeSetViewCenter(rootView, center);
    return true;
}

/* Pre-iOS-6 games without a rootViewController can launch straight into an
 * intro MPMoviePlayerViewController added via -addSubview:, then remove the
 * movie view and add their EAGLView / menu controller straight to the window
 * (Zombie Farm).  Once the adopted movie view leaves the window, release the
 * empty movie root so re-adoption installs the real game hierarchy instead of
 * stranding its views unscaled in the window corner. */
static void LC32MaybeReleaseAdoptedMovieRoot(UIWindow *window,
                                             UIView *subview) {
    if(!pthread_main_np() || !window || !subview || !window.guest_selfOrNull ||
            !objc_getAssociatedObject(window, &LC32AdoptedMovieRootKey)) {
        return;
    }
    UIViewController *movieRoot = LC32GuestWindowRootViewController(window);
    if(!LC32ControllerIsMoviePlayer(movieRoot)) {
        objc_setAssociatedObject(window, &LC32AdoptedMovieRootKey, nil,
            OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        return;
    }
    UIView *movieView = nil;
    if(!LC32NativeViewIfLoaded(movieRoot, &movieView) || movieView != subview) {
        return;
    }
    static SEL allowsWeak = sel_registerName("allowsWeakReference");
    if(!((BOOL (*)(id, SEL))objc_msgSend)(window, allowsWeak) ||
            !((BOOL (*)(id, SEL))objc_msgSend)(movieRoot, allowsWeak)) {
        return;
    }
    if(objc_getAssociatedObject(window, &LC32AdoptedMovieReleasePendingKey)) {
        return;
    }
    objc_setAssociatedObject(window, &LC32AdoptedMovieReleasePendingKey, @YES,
        OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    dispatch_async(dispatch_get_main_queue(), ^{
        objc_setAssociatedObject(window, &LC32AdoptedMovieReleasePendingKey, nil,
            OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        if(!objc_getAssociatedObject(window, &LC32AdoptedMovieRootKey)) return;
        UIViewController *current = LC32GuestWindowRootViewController(window);
        if(current != movieRoot || !LC32ControllerIsMoviePlayer(current)) {
            objc_setAssociatedObject(window, &LC32AdoptedMovieRootKey, nil,
                OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            return;
        }
        UIView *currentView = nil;
        if(LC32NativeViewIfLoaded(current, &currentView) && currentView &&
                LC32NativeViewWindow(currentView) == window) {
            return;
        }
        if(current.presentedViewController) return;
        objc_setAssociatedObject(window, &LC32AdoptedMovieRootKey, nil,
            OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        /* Inspect remaining direct subviews before clearing rootViewController:
         * UIKit's -[UIWindow setRootViewController:] removes every direct
         * subview owned by a UIViewController (such as Zombie Farm's
         * MainMenu.view and any StatusBar overlay above it).  Walk forward so
         * the base full-screen controller wins over transient overlays added
         * above it, and restore any other evicted direct views afterwards. */
        LC32LegacyIPadContainerController *container =
            LC32LegacyContainerForWindow(window);
        UIView *containerView = container ? container.viewIfLoaded : nil;
        NSArray<UIView *> *existingSubviews =
            [LC32NativeViewSubviews(window) copy];
        UIViewController *nextController = nil;
        UIView *nextView = nil;
        for(UIView *view in existingSubviews) {
            if(view == containerView || view == currentView) continue;
            UIResponder *next = view.nextResponder;
            if([next isKindOfClass:UIViewController.class]) {
                UIViewController *owner = (UIViewController *)next;
                if(owner != current && owner != container) {
                    nextController = owner;
                    nextView = view;
                    break;
                }
            }
        }
        if(!nextController) {
            for(UIView *view in existingSubviews) {
                if(view == containerView || view == currentView) continue;
                UIViewController *owner = LC32OwningViewController(view);
                if(owner && owner != current && owner != container) {
                    nextController = owner;
                    nextView = view;
                    break;
                }
            }
        }
        NSMutableArray<UIView *> *preservedAbove = [NSMutableArray array];
        NSMutableArray<UIView *> *preservedBelow = [NSMutableArray array];
        bool seenNext = false;
        for(UIView *view in existingSubviews) {
            if(view == containerView || view == currentView) continue;
            if(view == nextView) {
                seenNext = true;
                continue;
            }
            if(seenNext) [preservedAbove addObject:view];
            else [preservedBelow addObject:view];
        }
#if !__has_feature(objc_arc)
        [nextController retain];
        [existingSubviews release];
#endif
        fprintf(stderr, "LC32: adopted movie root %s view removed; "
            "re-adopting window%s%s\n", object_getClassName(current),
            nextController ? " with " : "",
            nextController ? object_getClassName(nextController) : "");
        if(container) {
            [container setGuestContentController:nil
                                     geometryMode:container.geometryMode];
            LC32RestoreLegacyCanvasSiblingViews(window);
        }
        LC32NativeSetWindowRootViewController(window, nil);
        if(nextController) {
            const bool needsPhoneCanvas =
                LC32WindowNeedsImmediateLegacyPhoneCanvas(window, nextController);
            LC32InstallGuestWindowRootViewController(window, nextController,
                needsPhoneCanvas
                    ? LC32LegacyPhoneCanvasGeometryMode(nextController)
                    : LC32LegacyIPadGeometryModePreservePortraitCanvas);
            if(LC32ControllerIsMoviePlayer(nextController) &&
                    LC32GuestWindowRootViewController(window) == nextController) {
                objc_setAssociatedObject(window, &LC32AdoptedMovieRootKey, @YES,
                    OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            }
            UIView *newRootView =
                LC32NativeWindowRootViewController(window).viewIfLoaded;
            for(UIView *view in preservedBelow) {
                if(!LC32NativeViewSuperview(view)) {
                    if(newRootView && LC32NativeViewSuperview(newRootView) == window) {
                        [window insertSubview:view belowSubview:newRootView];
                    } else {
                        [window insertSubview:view atIndex:0];
                    }
                }
            }
            for(UIView *view in preservedAbove) {
                UIView *superview = LC32NativeViewSuperview(view);
                if(!superview) {
                    [window addSubview:view];
                } else if(superview == window) {
                    [window bringSubviewToFront:view];
                }
            }
            LC32ApplyLegacyWindowPolicy(window);
            LC32ScaleLegacyIPadWindow(window);
        } else {
            LC32InstallLegacyDirectSubviewRoot(window);
            LC32ApplyLegacyWindowPolicy(window);
            LC32ScaleLegacyIPadWindow(window);
        }
#if !__has_feature(objc_arc)
        [nextController release];
#endif
    });
}

static UIViewController *LC32NativeParentViewController(
        UIViewController *controller) {
    if(!controller) return nil;
    using ParentGetter = UIViewController *(*)(id, SEL);
    static ParentGetter nativeParent = reinterpret_cast<ParentGetter>(
        class_getMethodImplementation(
            UIViewController.class, @selector(parentViewController)));
    return nativeParent(controller, @selector(parentViewController));
}

@implementation LC32LegacyCanvasWrapperView
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    UIView *hit = [super hitTest:point withEvent:event];
    return self.passesTouchesThrough && hit == self ? nil : hit;
}

- (void)willRemoveSubview:(UIView *)subview {
    [super willRemoveSubview:subview];
    UIView *wrapper = LC32NativeViewSuperview(self);
    if([wrapper isKindOfClass:LC32LegacyCanvasWrapperView.class]) {
        UIResponder *responder = wrapper.nextResponder;
        if([responder isKindOfClass:LC32LegacyIPadContainerController.class]) {
            [(LC32LegacyIPadContainerController *)responder
                canvasView:self willRemoveSubview:subview];
        }
    }
    LC32MaybeReleaseAdoptedMovieRoot(LC32NativeViewWindow(self), subview);
}

- (void)_resizeWithOldSuperviewSize:(CGSize)oldSize {
    if(LC32CoverWindowWithTurnedCanvasRoot(self)) return;
    [super _resizeWithOldSuperviewSize:oldSize];
}
@end

struct LC32LegacyCanvasSiblingState {
    CGAffineTransform originalTransform;
    CGPoint originalCenter;
    CGAffineTransform appliedTransform;
    CGPoint appliedCenter;
};
const void *LC32LegacyCanvasSiblingStateKey = &LC32LegacyCanvasSiblingStateKey;

static void LC32RestoreLegacyCanvasSiblingViews(UIWindow *window) {
    if(!window) return;
    for(UIView *view in LC32NativeViewSubviews(window)) {
        NSValue *savedValue = objc_getAssociatedObject(
            view, LC32LegacyCanvasSiblingStateKey);
        if(!savedValue) continue;
        LC32LegacyCanvasSiblingState state;
        [savedValue getValue:&state size:sizeof(state)];
        objc_setAssociatedObject(view, LC32LegacyCanvasSiblingStateKey,
            nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        const CGAffineTransform curTransform = LC32NativeViewTransform(view);
        const CGPoint curCenter = LC32NativeViewCenter(view);
        if(LC32TransformNearlyEquals(curTransform, state.appliedTransform)) {
            LC32NativeSetViewTransform(view, state.originalTransform);
        }
        if(fabs(curCenter.x - state.appliedCenter.x) <= 0.5 &&
                fabs(curCenter.y - state.appliedCenter.y) <= 0.5) {
            LC32NativeSetViewCenter(view, state.originalCenter);
        }
    }
}

static bool LC32ViewHasPresentingController(UIView *view) {
    if(!view) return false;
    using ObjectGetter = id (*)(id, SEL);
    static ObjectGetter nextResponder = reinterpret_cast<ObjectGetter>(
        class_getMethodImplementation(UIView.class, @selector(nextResponder)));
    static ObjectGetter presenting = reinterpret_cast<ObjectGetter>(
        class_getMethodImplementation(UIViewController.class,
            @selector(presentingViewController)));
    id next = nextResponder(view, @selector(nextResponder));
    return next && LC32ClassIsUIViewController(object_getClass(next)) &&
        presenting(next, @selector(presentingViewController)) != nil;
}

static void LC32FitLegacyCanvasSiblingViews(UIView *containerView,
                                            UIView *canvasView) {
    UIWindow *window = containerView.window;
    if(!window || !window.guest_selfOrNull ||
            !LC32GuestUsesFixedLandscapePhoneCanvas()) return;
    const CGRect area = [canvasView convertRect:canvasView.bounds
                                         toView:window];
    const CGFloat canvasShort = LC32GuestPhoneCanvasShortEdge();
    const CGFloat canvasLong = LC32GuestPhoneCanvasLongEdge();
    constexpr CGFloat epsilon = 0.5;
    bool hasSiblings = false;
    NSArray<UIView *> *subviews = LC32NativeViewSubviews(window);
    const NSUInteger containerIndex =
        [subviews indexOfObjectIdenticalTo:containerView];
    for(NSUInteger idx = 0; idx < subviews.count; ++idx) {
        UIView *view = subviews[idx];
        if(view == containerView || !view.guest_selfOrNull) continue;
        const CGSize size = LC32NativeViewBounds(view).size;
        const bool isPortraitCanvas =
            fabs(size.width - canvasShort) < epsilon &&
            fabs(size.height - canvasLong) < epsilon;
        const bool isLandscapeCanvas =
            fabs(size.width - canvasLong) < epsilon &&
            fabs(size.height - canvasShort) < epsilon;
        if(!isPortraitCanvas && !isLandscapeCanvas) continue;

        NSValue *savedValue = objc_getAssociatedObject(
            view, LC32LegacyCanvasSiblingStateKey);
        LC32LegacyCanvasSiblingState state;
        const CGAffineTransform curTransform = LC32NativeViewTransform(view);
        const CGPoint curCenter = LC32NativeViewCenter(view);
        if(savedValue) {
            [savedValue getValue:&state size:sizeof(state)];
            if(!LC32TransformNearlyEquals(curTransform, state.appliedTransform)) {
                state.originalTransform = curTransform;
            }
            if(fabs(curCenter.x - state.appliedCenter.x) > 0.5 ||
                    fabs(curCenter.y - state.appliedCenter.y) > 0.5) {
                state.originalCenter = curCenter;
            }
        } else {
            state.originalTransform = curTransform;
            state.originalCenter = curCenter;
        }

        CGAffineTransform newTransform = CGAffineTransformIdentity;
        if(isPortraitCanvas) {
            const CGFloat scale = area.size.width / size.width;
            if(!(scale > 0) || !isfinite(scale)) continue;
            hasSiblings = true;
            newTransform = CGAffineTransformMakeScale(scale, scale);
        } else {
            /* A quarter-turned landscape sibling (e.g. a 568x320 movie proxy
             * rotated ±90° to fill the 320x568 portrait window, as in Iron
             * Man 3) scales around its own ±90° transform into the fitted
             * canvas area. */
            if(area.size.height <= area.size.width ||
                    LC32ViewHasPresentingController(view) ||
                    !LC32TransformIsQuarterTurn(state.originalTransform) ||
                    fabs(state.originalCenter.x - canvasShort * 0.5) > 1.0 ||
                    fabs(state.originalCenter.y - canvasLong * 0.5) > 1.0) {
                continue;
            }
            const CGFloat scale = MIN(area.size.width / canvasShort,
                                      area.size.height / canvasLong);
            if(!(scale > 0) || !isfinite(scale)) continue;
            if(containerIndex != NSNotFound && idx < containerIndex) {
                hasSiblings = true;
            }
            newTransform = CGAffineTransformScale(
                state.originalTransform, scale, scale);
        }

        const CGPoint newCenter = CGPointMake(
            CGRectGetMidX(area), CGRectGetMidY(area));
        state.appliedTransform = newTransform;
        state.appliedCenter = newCenter;
        objc_setAssociatedObject(view, LC32LegacyCanvasSiblingStateKey,
            [NSValue valueWithBytes:&state
                           objCType:@encode(LC32LegacyCanvasSiblingState)],
            OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        if(!LC32TransformNearlyEquals(curTransform, newTransform) ||
                fabs(curCenter.x - newCenter.x) > 0.01 ||
                fabs(curCenter.y - newCenter.y) > 0.01) {
            [CATransaction begin];
            [CATransaction setDisableActions:YES];
            LC32NativeSetViewTransform(view, newTransform);
            LC32NativeSetViewCenter(view, newCenter);
            [CATransaction commit];
        }
    }
    if(!hasSiblings) return;
    containerView.backgroundColor = UIColor.clearColor;
    for(UIView *wrapper in @[containerView, canvasView]) {
        if([wrapper isKindOfClass:LC32LegacyCanvasWrapperView.class])
            ((LC32LegacyCanvasWrapperView *)wrapper).passesTouchesThrough = YES;
    }
}

@implementation LC32LegacyIPadContainerController

@synthesize guestContentController = _guestContentController;
@synthesize geometryMode = _geometryMode;

- (instancetype)initWithGuestContentController:
        (UIViewController *)controller
                                  geometryMode:
        (LC32LegacyIPadGeometryMode)mode {
    self = [super initWithNibName:nil bundle:nil];
    if(self) {
        _geometryMode = mode;
        if(controller) {
            [self setGuestContentController:controller geometryMode:mode];
        }
    }
    return self;
}

- (void)loadView {
    UIView *view = [[LC32LegacyCanvasWrapperView alloc] initWithFrame:CGRectZero];
    view.backgroundColor = UIColor.blackColor;
    view.clipsToBounds = YES;
    view.autoresizingMask = UIViewAutoresizingFlexibleWidth |
                            UIViewAutoresizingFlexibleHeight;
    self.view = view;

    /* The wrapper is always a native UIView. Transforming a mirrored guest
     * subclass directly can invoke a guest setter from a host scene callback,
     * and also lets UIKit rewrite the guest EAGL view transform during modern
     * rotation. UIView hit testing automatically applies the inverse wrapper
     * transform before delivering touches to the guest hierarchy. */
    UIView *canvas = [[LC32LegacyCanvasWrapperView alloc]
        initWithFrame:CGRectZero];
    canvas.backgroundColor = UIColor.clearColor;
    canvas.clipsToBounds = YES;
    canvas.autoresizingMask = UIViewAutoresizingNone;
    [view addSubview:canvas];
    _canvasView = canvas;
#if !__has_feature(objc_arc)
    [canvas release];
    [view release];
#endif
}

- (void)setGuestContentController:(UIViewController *)controller
                      geometryMode:(LC32LegacyIPadGeometryMode)mode {
    if(controller == _guestContentController) {
        if(_geometryMode != mode) {
            _geometryMode = mode;
            [self fitGuestContentForViewport:self.view.bounds
                hostOrientation:UIInterfaceOrientationUnknown];
        }
        return;
    }

    const NSUInteger generation = ++_guestContentGeneration;
    _guestLayoutPending = NO;
    const BOOL previousUpdating = _updatingGuestContent;
    _updatingGuestContent = YES;
    UIViewController *oldController = _guestContentController;
    UIView *oldView = _guestContentView;
    _guestContentController = nil;
    _guestContentView = nil;
    if(oldController && LC32NativeParentViewController(oldController) == self) {
        [oldController willMoveToParentViewController:nil];
    }
    if(oldView && LC32NativeViewSuperview(oldView) == _canvasView) {
        [oldView removeFromSuperview];
    }
    if(oldController && LC32NativeParentViewController(oldController) == self) {
        [oldController removeFromParentViewController];
    }
#if !__has_feature(objc_arc)
    [oldView release];
    [oldController release];
#endif
    _updatingGuestContent = previousUpdating;
    if(generation != _guestContentGeneration) return;
    _canonicalGuestBounds = CGRectZero;
    _guestRootLayout = CGRectZero;
    _geometryMode = mode;

    if(!controller) return;

    /* Loading is deliberately done while the guest assigns or exposes its
     * root on a registered guest thread. Later refits use only retained views
     * and native UIView IMPs; they never ask the controller to load. */
    (void)self.view;
    /* The guest rootViewController accessor unwraps this native container.
     * Publish the controller before forcing -view so loadView/viewDidLoad can
     * observe the root that the guest just assigned. */
#if !__has_feature(objc_arc)
    _guestContentController = [controller retain];
#else
    _guestContentController = controller;
#endif
    UIView *contentView = controller.view;
    if(generation != _guestContentGeneration ||
            controller != _guestContentController) {
        /* Loading the guest view can synchronously replace the window root.
         * Let that nested install own the container instead of resuming this
         * stale generation and overwriting its controller/view pair. */
        return;
    }
    if(_geometryMode ==
            LC32LegacyIPadGeometryModePreservePhonePortraitCanvas &&
            LC32GuestUsesFixedLandscapePhoneCanvas() &&
            LC32PhoneCanvasGeometryModeWasGuessed(controller)) {
        /* The root was installed before its view existed (Zenonia 4), so
         * the portrait canvas was only a default. Classify the loaded view. */
        const LC32LegacyIPadGeometryMode loadedMode =
            LC32LegacyPhoneCanvasGeometryMode(controller);
        /* Classifying can ask the guest, which can replace the root. */
        if(generation != _guestContentGeneration ||
                controller != _guestContentController) return;
        _geometryMode = loadedMode;
    }
    if(_geometryMode ==
            LC32LegacyIPadGeometryModePreservePhonePortraitCanvas) {
        /* Ensure a replacement controller that inherited portrait mode still
         * caches its rotation-rejection verdict while install-time probing is
         * allowed, so later refits do not promote a locked portrait GL root. */
        (void)LC32PhoneCanvasHasLockedPortraitGLRoot(contentView, true);
    }
    if(generation != _guestContentGeneration ||
            controller != _guestContentController) {
        /* Probing a guest -setTransform: override can synchronously replace the
         * window root; abort this stale install before mutating containment. */
        return;
    }
    CGRect canonicalBounds = LC32NativeViewBounds(contentView);
    const CGFloat shortEdge = MIN(canonicalBounds.size.width,
                                  canonicalBounds.size.height);
    const CGFloat longEdge = MAX(canonicalBounds.size.width,
                                 canonicalBounds.size.height);
    if(_geometryMode ==
            LC32LegacyIPadGeometryModePreservePhonePortraitCanvas) {
        const CGAffineTransform transform =
            LC32NativeViewTransform(contentView);
        const CGAffineTransform landscapeLeftTransform =
            CGAffineTransformMake(0, 1, -1, 0, 0, 0);
        const CGAffineTransform landscapeRightTransform =
            CGAffineTransformMake(0, -1, 1, 0, 0, 0);
        if(LC32TransformNearlyEquals(
                transform, landscapeLeftTransform) ||
                LC32TransformNearlyEquals(
                    transform, landscapeRightTransform)) {
            /* UIKit can already have applied the obsolete root-window turn
             * if this is the post-key fallback. It is redundant once the
             * portrait canvas is a child of the native scene container. */
            LC32NativeSetViewTransform(
                contentView, CGAffineTransformIdentity);
        }
        /* Old phone GL engines commonly allocate a portrait surface from
         * UIScreen.bounds and apply the selected landscape orientation in
         * their projection matrix. Preserve the full surface and reproduce
         * UIKit's old compositor turn on the native wrapper below. */
        canonicalBounds = CGRectMake(
            canonicalBounds.origin.x, canonicalBounds.origin.y,
            LC32GuestPhoneCanvasShortEdge(), LC32GuestPhoneCanvasLongEdge());
    } else if(_geometryMode ==
            LC32LegacyIPadGeometryModePreservePhoneLandscapeCanvas) {
        const CGAffineTransform transform =
            LC32NativeViewTransform(contentView);
        const CGAffineTransform landscapeLeftTransform =
            CGAffineTransformMake(0, 1, -1, 0, 0, 0);
        const CGAffineTransform landscapeRightTransform =
            CGAffineTransformMake(0, -1, 1, 0, 0, 0);
        if(LC32TransformNearlyEquals(
                transform, landscapeLeftTransform) ||
                LC32TransformNearlyEquals(
                    transform, landscapeRightTransform)) {
            /* UIKit may already have applied an obsolete root-window turn.
             * It is redundant once the landscape canvas is a child of the
             * native scene container. */
            LC32NativeSetViewTransform(
                contentView, CGAffineTransformIdentity);
        }
        if(!isfinite(shortEdge) || !isfinite(longEdge) ||
                shortEdge <= 0 || longEdge <= 0 ||
                LC32GuestUsesFixedLandscapePhoneCanvas()) {
            /* A fixed canvas is the guest's whole screen, even when UIKit
             * already sized the root to the scene (Zenonia 2). */
            canonicalBounds = CGRectMake(
                0, 0, LC32GuestPhoneCanvasLongEdge(), LC32GuestPhoneCanvasShortEdge());
        } else {
            /* The runtime probe deliberately matches by short/long edge: the
             * archived root may still be portrait-ordered while carrying the
             * obsolete UIKit quarter-turn cleared above. Once isolated in the
             * native wrapper, store its canonical drawable as 480x320. */
            canonicalBounds.size = CGSizeMake(longEdge, shortEdge);
        }
    } else if(!isfinite(shortEdge) || !isfinite(longEdge) ||
            shortEdge < 700 || longEdge < 900) {
        canonicalBounds = CGRectMake(0, 0, 768, 1024);
    }

#if !__has_feature(objc_arc)
    _guestContentView = [contentView retain];
#else
    _guestContentView = contentView;
#endif
    _canonicalGuestBounds = canonicalBounds;
    fprintf(stderr, "LC32: canvas root %s mode %d (%.0fx%.0f)\n",
        object_getClassName(controller), (int)_geometryMode,
        canonicalBounds.size.width, canonicalBounds.size.height);
    [self addChildViewController:controller];
    [_canvasView addSubview:contentView];
    [controller didMoveToParentViewController:self];
    LC32NativeSetViewAutoresizingMask(contentView, UIViewAutoresizingNone);
    [self fitGuestContentForViewport:self.view.bounds
        hostOrientation:UIInterfaceOrientationUnknown];
    [self scheduleGuestLayout];
    if(LC32GeometryModePreservesPhoneCanvas(_geometryMode) &&
            LC32GuestUsesFixedLandscapePhoneCanvas()) {
        /* Adding controls to the root, or views beside it in the window,
         * lays out nothing here. Look again once launch has populated them
         * for a landscape layout and for siblings to fit. */
        for(double delay : {0.5, 2.0, 5.0}) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                    (int64_t)(delay * NSEC_PER_SEC)),
                dispatch_get_main_queue(), ^{
                    if(generation != _guestContentGeneration) return;
                    [self fitGuestContentForViewport:self.view.bounds
                        hostOrientation:UIInterfaceOrientationUnknown];
                });
        }
    }
}

- (void)fitGuestContentForViewport:(CGRect)viewport
                   hostOrientation:(UIInterfaceOrientation)orientation {
    UIView *contentView = _guestContentView;
    UIView *canvasView = _canvasView;
    if(!contentView || !canvasView || _fittingGuestContent) return;
    /* Layout callbacks can still report the archived 768x1024 root bounds
     * even after the window is attached to a smaller compatibility scene.
     * For settled refits, always prefer that scene's visible extent. The
     * transition callback supplies a concrete future size and is retained as
     * the pre-settlement fallback until its completion runs. */
    if(LC32NativeLegacyRotationEnabled()) {
        // UIKit already turns this root inside the portrait window backing.
        // Scene-space conversion includes that compositor turn a second time.
        viewport = LC32NativeViewBounds(self.view);
    } else if(orientation == UIInterfaceOrientationUnknown) {
        UIWindow *window = self.view.window;
        const bool preservesInferredIPadCanvas =
            _geometryMode ==
                LC32LegacyIPadGeometryModeReflowRootController &&
            LC32GuestUsesFixedLandscapeIPadCanvas() &&
            LC32WindowNeedsLegacyIPadContainer(window);
        if(preservesInferredIPadCanvas) {
            /* UIKit's scene conversion describes the visible phone viewport,
             * but the classic compositor scales this fixed iPad window again.
             * Preserve its 1x canvas here to avoid applying both scales. */
            viewport = LC32NativeViewBounds(self.view);
        } else if(window.windowScene) {
            viewport = LC32LegacyViewportInView(window, self.view);
        }
    }
    if(!(viewport.size.width > 0) || !(viewport.size.height > 0)) {
        viewport = self.view.bounds;
    }
    const CGSize viewportSize = viewport.size;
    if(!(viewportSize.width > 0) || !(viewportSize.height > 0)) return;

    const LC32LegacyIPadGeometryMode modeBeforeFit = _geometryMode;
    _fittingGuestContent = YES;
    if(_geometryMode ==
            LC32LegacyIPadGeometryModePreservePhonePortraitCanvas &&
            LC32PhoneCanvasLockedPortraitGLRootFallbackResolved(contentView)) {
        /* The portrait canvas was only the fallback for a GL root whose
         * -setTransform: could not be probed at install; it forwards the
         * turn, so classify it as at install with the verdict known. The
         * verdict is cached, so this does not call guest code; a controller
         * not asked for its sides by now (a root assigned off the main
         * thread) is not asked from a layout pass either. */
        const bool previousSuppress = LC32SuppressGuestOrientationQuery;
        LC32SuppressGuestOrientationQuery = true;
        UIView *currentView = nil;
        const LC32LegacyIPadGeometryMode mode =
            LC32NativeViewIfLoaded(_guestContentController, &currentView) &&
                currentView == contentView
            ? LC32LegacyPhoneCanvasGeometryMode(_guestContentController)
            : _geometryMode;
        LC32SuppressGuestOrientationQuery = previousSuppress;
        if(mode == LC32LegacyIPadGeometryModePreservePhoneLandscapeCanvas) {
            _geometryMode = mode;
            _canonicalGuestBounds =
                CGRectMake(0, 0, LC32GuestPhoneCanvasLongEdge(), LC32GuestPhoneCanvasShortEdge());
            fprintf(stderr, "LC32: canvas root %s forwards -setTransform:; "
                "mode %d (%.0fx%.0f)\n",
                object_getClassName(_guestContentController),
                (int)_geometryMode, _canonicalGuestBounds.size.width,
                _canonicalGuestBounds.size.height);
        }
    }
    if(_geometryMode ==
            LC32LegacyIPadGeometryModePreservePhonePortraitCanvas &&
            LC32GuestUsesFixedLandscapePhoneCanvas() &&
            !LC32PhoneCanvasHasPortraitGLChild(contentView) &&
            !LC32PhoneCanvasHasLockedPortraitGLRoot(contentView, false) &&
            LC32PhoneCanvasContentHasLandscapeLayout(contentView)) {
        /* Engines that add their controls after the root is installed
         * (Zenonia 5) only now show that the root is a landscape canvas. */
        _geometryMode = LC32LegacyIPadGeometryModePreservePhoneLandscapeCanvas;
        _canonicalGuestBounds =
            CGRectMake(0, 0, LC32GuestPhoneCanvasLongEdge(), LC32GuestPhoneCanvasShortEdge());
    }
    if(_geometryMode ==
            LC32LegacyIPadGeometryModePreservePhonePortraitCanvas &&
            LC32GuestUsesFixedLandscapePhoneCanvas()) {
        /* Answered after startup (see LC32LegacyRootControllerTurnsLandscape);
         * a layout pass only reads the cached verdict. */
        const bool previousSuppress = LC32SuppressGuestOrientationQuery;
        LC32SuppressGuestOrientationQuery = true;
        const bool turns = LC32LegacyRootControllerTurnsLandscape(
            _guestContentController, contentView);
        LC32SuppressGuestOrientationQuery = previousSuppress;
        if(turns) {
            _geometryMode =
                LC32LegacyIPadGeometryModePreservePhoneLandscapeCanvas;
            _canonicalGuestBounds = CGRectMake(0, 0,
                LC32GuestPhoneCanvasLongEdge(), LC32GuestPhoneCanvasShortEdge());
            fprintf(stderr, "LC32: canvas root %s supports landscape only; "
                "mode %d (%.0fx%.0f)\n",
                object_getClassName(_guestContentController),
                (int)_geometryMode, _canonicalGuestBounds.size.width,
                _canonicalGuestBounds.size.height);
        }
    }
    if(modeBeforeFit != _geometryMode &&
            LC32UIKitReplacesUnityViewTurn(self)) {
        [self dropGuestRootQuarterTurn];
    }
    const UIInterfaceOrientation target = LC32NativeLegacyRotationEnabled()
        ? self.interfaceOrientation
        : LC32LegacyTargetOrientation(_guestContentController);
    CGRect canonicalBounds = _canonicalGuestBounds;
    if(!(canonicalBounds.size.width > 0) ||
            !(canonicalBounds.size.height > 0)) {
        canonicalBounds = CGRectMake(0, 0, 768, 1024);
    }

    CGSize logicalSize = canonicalBounds.size;
    CGFloat compositorAngle = 0;
    if(_geometryMode ==
            LC32LegacyIPadGeometryModePreservePhoneLandscapeCanvas) {
        /* This drawable is already landscape. Center it without recreating
         * the portrait-canvas compositor turn, unless nothing turned the
         * root for a portrait-hosted scene: the guest never asked for a
         * landscape status bar (cocos2d in Zenonia 5), so turn it here. */
        if(LC32GuestUsesFixedLandscapePhoneCanvas() &&
                viewportSize.width < viewportSize.height) {
            compositorAngle =
                LC32PortraitHostedLandscapeSide() ==
                    UIInterfaceOrientationLandscapeLeft ? -M_PI_2 : M_PI_2;
        }
    } else if(_geometryMode ==
            LC32LegacyIPadGeometryModeReflowRootController) {
        /* The bridged rootViewController setter is the observable lifecycle
         * boundary between old resize-aware apps and pre-controller window
         * composition. In this mode UIKit historically resized the hierarchy
         * to the requested orientation, so resize-aware engines receive a
         * real 1024x768 EAGL drawable in landscape. The already-oriented scene
         * then displays it with an identity compositor. */
        const CGFloat shortEdge = MIN(logicalSize.width, logicalSize.height);
        const CGFloat longEdge = MAX(logicalSize.width, logicalSize.height);
        logicalSize = UIInterfaceOrientationIsLandscape(target)
            ? CGSizeMake(longEdge, shortEdge)
            : CGSizeMake(shortEdge, longEdge);
    } else {
        /* Pre-controller iPad applications and legacy landscape phone games
         * both keep a portrait drawable. Preserve that contract and recreate
         * the old root compositor on this native wrapper only. */
        switch(target) {
            case UIInterfaceOrientationLandscapeLeft:
                compositorAngle = M_PI_2;
                break;
            case UIInterfaceOrientationLandscapeRight:
                compositorAngle = -M_PI_2;
                break;
            case UIInterfaceOrientationPortraitUpsideDown:
                compositorAngle = M_PI;
                break;
            default:
                break;
        }
    }

    const CGAffineTransform rotation =
        CGAffineTransformMakeRotation(compositorAngle);
    const CGRect transformedBounds = CGRectApplyAffineTransform(
        CGRectMake(0, 0, logicalSize.width, logicalSize.height), rotation);
    const CGFloat transformedWidth = fabs(transformedBounds.size.width);
    const CGFloat transformedHeight = fabs(transformedBounds.size.height);
    CGFloat scale = transformedWidth > 0 && transformedHeight > 0
        ? MIN(viewportSize.width / transformedWidth,
              viewportSize.height / transformedHeight)
        : 0;
    if(_geometryMode ==
            LC32LegacyIPadGeometryModePreservePhoneLandscapeCanvas &&
            !LC32GuestUsesFixedLandscapePhoneCanvas()) {
        /* Only a 480x320 view inside a taller app stays at 1x; a fixed
         * canvas is the guest's whole screen and fills the scene. */
        scale = MIN((CGFloat)1, scale);
    }
    if(scale > 0 && isfinite(scale)) {
        const CGRect desiredContentBounds = CGRectMake(
            canonicalBounds.origin.x, canonicalBounds.origin.y,
            logicalSize.width, logicalSize.height);
        const bool usesGuestRootLayout =
            _guestRootLayout.size.width > 0 &&
            _geometryMode ==
                LC32LegacyIPadGeometryModePreservePhoneLandscapeCanvas;
        const BOOL contentInCanvas =
            LC32NativeViewSuperview(contentView) == canvasView;
        const BOOL contentBoundsChanged = contentInCanvas && !CGSizeEqualToSize(
            LC32NativeViewBounds(contentView).size,
            usesGuestRootLayout ? _guestRootLayout.size
                                : desiredContentBounds.size);

        canvasView.transform = CGAffineTransformIdentity;
        canvasView.bounds = CGRectMake(
            0, 0, logicalSize.width, logicalSize.height);
        canvasView.center = CGPointMake(
            CGRectGetMidX(viewport), CGRectGetMidY(viewport));
        canvasView.transform = CGAffineTransformScale(rotation, scale, scale);

        /* Use UIView's native implementations so a mirrored guest subclass
         * cannot turn a host geometry callback into a nested guest call. Keep
         * any application-authored transform on the content view itself. */
        if(contentInCanvas) {
            CGRect contentBounds = desiredContentBounds;
            CGPoint contentCenter = CGPointMake(
                logicalSize.width * 0.5, logicalSize.height * 0.5);
            if(usesGuestRootLayout) {
                contentBounds.size = _guestRootLayout.size;
                contentCenter = _guestRootLayout.origin;
            }
            LC32NativeSetViewBounds(contentView, contentBounds);
            LC32NativeSetViewCenter(contentView, contentCenter);
            LC32NativeSetViewAutoresizingMask(contentView, UIViewAutoresizingNone);
            if(contentBoundsChanged) {
                LC32NativeSetViewNeedsLayout(contentView);
                [self scheduleGuestLayout];
            }
        }
        if(LC32GeometryModePreservesPhoneCanvas(_geometryMode) &&
                !LC32ControllerIsMoviePlayer(_guestContentController)) {
            LC32FitLegacyCanvasSiblingViews(self.view, canvasView);
        }
    }
    _fittingGuestContent = NO;
}

/* Pre-iOS-8 UIKit turned a landscape root controller's view with a
 * transform, so a frame the game assigns to that view is in the portrait
 * window's coordinates. Tapsonic's TapsonicBaseView pillarboxes its 480-wide
 * screens on a 568-point iPhone with self.frame = {0,44,320,480}. The fixed
 * landscape canvas holds the root unturned: convert such a portrait frame to
 * landscape bounds and center (and keep them across refits). */
- (BOOL)applyGuestRootFrame:(CGRect)frame {
    UIView *contentView = _guestContentView;
    if(!contentView || !_canvasView ||
            _geometryMode !=
                LC32LegacyIPadGeometryModePreservePhoneLandscapeCanvas ||
            !LC32GuestUsesFixedLandscapePhoneCanvas() ||
            !(frame.size.width > 0) ||
            !(frame.size.height > frame.size.width)) {
        return NO;
    }
    const CGFloat longEdge = LC32GuestPhoneCanvasLongEdge();
    const CGFloat shortEdge = LC32GuestPhoneCanvasShortEdge();
    if(frame.size.height > longEdge + 0.5 ||
            frame.size.width > shortEdge + 0.5) {
        return NO;
    }
    const CGPoint portraitCenter = CGPointMake(
        CGRectGetMidX(frame), CGRectGetMidY(frame));
    // LandscapeRight turned the root +90 degrees; LandscapeLeft -90.
    const bool landscapeLeft =
        self.interfaceOrientation == UIInterfaceOrientationLandscapeLeft;
    const CGPoint center = landscapeLeft
        ? CGPointMake(longEdge - portraitCenter.y, portraitCenter.x)
        : CGPointMake(portraitCenter.y, shortEdge - portraitCenter.x);
    _guestRootLayout = CGRectMake(center.x, center.y,
                                  frame.size.height, frame.size.width);
    const CGRect bounds = LC32NativeViewBounds(contentView);
    LC32NativeSetViewBounds(contentView, CGRectMake(
        bounds.origin.x, bounds.origin.y,
        _guestRootLayout.size.width, _guestRootLayout.size.height));
    LC32NativeSetViewCenter(contentView, center);
    return YES;
}

/* Inverse of -applyGuestRootFrame: for guest reads of the landscape canvas
 * root's -frame. Pre-iOS-8 UIKit rotated a landscape root controller's view
 * inside the portrait window, so its -frame was in portrait window coordinates
 * (e.g. 320x568) while its -bounds were landscape (568x320). Engines such as
 * Firemonkeys' PlatformImpl (Need for Speed Most Wanted) size child GL views
 * from (parentView.frame.size.height, parentView.frame.size.width) assuming
 * that portrait -frame; returning the unturned canvas frame swaps the GL view
 * to 320x568 and squeezes it onto the left half of the screen. */
- (BOOL)guestRootFrameFromNativeFrame:(CGRect)frame
                             outFrame:(CGRect *)outFrame {
    UIView *contentView = _guestContentView;
    if(!outFrame || !contentView || !_canvasView ||
            _geometryMode !=
                LC32LegacyIPadGeometryModePreservePhoneLandscapeCanvas ||
            !LC32GuestUsesFixedLandscapePhoneCanvas() ||
            !isfinite(frame.origin.x) || !isfinite(frame.origin.y) ||
            !isfinite(frame.size.width) || !isfinite(frame.size.height) ||
            !(frame.size.height > 0) ||
            !(frame.size.width > frame.size.height)) {
        return NO;
    }
    const CGFloat longEdge = LC32GuestPhoneCanvasLongEdge();
    const CGFloat shortEdge = LC32GuestPhoneCanvasShortEdge();
    if(frame.size.width > longEdge + 0.5 ||
            frame.size.height > shortEdge + 0.5) {
        return NO;
    }
    const CGPoint landscapeCenter = CGPointMake(
        CGRectGetMidX(frame), CGRectGetMidY(frame));
    // Inverse of -applyGuestRootFrame: (LandscapeRight +90 deg, Left -90 deg).
    const bool landscapeLeft =
        self.interfaceOrientation == UIInterfaceOrientationLandscapeLeft;
    const CGPoint portraitCenter = landscapeLeft
        ? CGPointMake(landscapeCenter.y, longEdge - landscapeCenter.x)
        : CGPointMake(shortEdge - landscapeCenter.y, landscapeCenter.x);
    const CGFloat portraitWidth = frame.size.height;
    const CGFloat portraitHeight = frame.size.width;
    *outFrame = CGRectMake(
        portraitCenter.x - portraitWidth * 0.5,
        portraitCenter.y - portraitHeight * 0.5,
        portraitWidth, portraitHeight);
    return YES;
}

/* LC32UIKitReplacesUnityViewTurn: the game turned its GL root to a landscape
 * side itself. The canvas already shows that side, and the landscape bounds
 * the game sets next match it. */
- (void)dropGuestRootQuarterTurn {
    UIView *contentView = _guestContentView;
    if(!contentView || _geometryMode !=
            LC32LegacyIPadGeometryModePreservePhoneLandscapeCanvas ||
            !LC32GuestUsesFixedLandscapePhoneCanvas()) return;
    if(LC32TransformIsQuarterTurn(LC32NativeViewTransform(contentView)))
        LC32NativeSetViewTransform(contentView, CGAffineTransformIdentity);
}

/* LC32ProbePendingLockedPortraitGLRoots found that the GL root installed on
 * the portrait canvas (the conservative answer while its -setTransform:
 * override could not be probed) forwards rotations after all; the refit
 * classifies it again (see -fitGuestContentForViewport:hostOrientation:). */
- (void)refitAfterLockedPortraitGLRootProbe {
    if(!self.isViewLoaded || !_guestContentView) return;
    [self fitGuestContentForViewport:self.view.bounds
        hostOrientation:UIInterfaceOrientationUnknown];
    [self scheduleGuestLayout];
}

- (UIView *)guestCanvasView {
    return _canvasView;
}

- (BOOL)isGuestContentView:(UIView *)view {
    return view && view == _guestContentView;
}

- (void)fitGuestCanvasSiblings {
    /* A movie root covers the game's renderer while it plays; that renderer
     * goes back to the rootless window fit afterwards and must keep its
     * untransformed portrait drawable for it (9mm). */
    if(LC32GeometryModePreservesPhoneCanvas(_geometryMode) &&
            _canvasView &&
            !LC32ControllerIsMoviePlayer(_guestContentController)) {
        LC32FitLegacyCanvasSiblingViews(self.view, _canvasView);
    }
}

/* The guest is moving its root controller's view out of the compatibility
 * canvas (for example, Dead Space reparents BurstlyViewController's view into
 * ViewGLES and adds ViewGLES directly to the window).  On iOS the window's
 * root controller has no parentViewController, so detach it from this
 * invisible container before UIKit runs its hierarchy check, while keeping it
 * retained as guestContentController and re-attaching it in
 * -restoreGuestContentView: if its view is later added back to the window. */
- (void)canvasView:(UIView *)canvasView willRemoveSubview:(UIView *)subview {
    if(_updatingGuestContent || !canvasView || canvasView != _canvasView ||
            !subview || subview != _guestContentView) {
        return;
    }
    UIViewController *controller = _guestContentController;
    if(!controller || LC32NativeParentViewController(controller) != self) {
        return;
    }
    static SEL allowsWeak = sel_registerName("allowsWeakReference");
    if(!((BOOL (*)(id, SEL))objc_msgSend)(self, allowsWeak) ||
            !((BOOL (*)(id, SEL))objc_msgSend)(controller, allowsWeak)) {
        return;
    }
#if !__has_feature(objc_arc)
    [controller retain];
#endif
    [controller willMoveToParentViewController:nil];
    if(LC32NativeParentViewController(controller) == self) {
        [controller removeFromParentViewController];
    }
    fprintf(stderr, "LC32: detached canvas root %s from container after its "
        "view left the canvas\n", object_getClassName(controller));
#if !__has_feature(objc_arc)
    [controller release];
#endif
}

/* Games without a root controller took their controller's view off the
 * window and later added it back (Alien Space Retro, around each level).
 * That view is now this container's child, which UIKit refuses to move to
 * the window: put it back into the canvas instead. */
- (BOOL)restoreGuestContentView:(UIView *)view {
    UIView *canvasView = _canvasView;
    if(!view || view != _guestContentView || !canvasView) return NO;
    if(LC32NativeViewSuperview(view) == canvasView) {
        [canvasView bringSubviewToFront:view];
        return YES;
    }
    UIViewController *controller = _guestContentController;
    UIViewController *parent = LC32NativeParentViewController(controller);
    if(parent && parent != self) return NO;
    if(controller && parent != self) {
        [self addChildViewController:controller];
        [canvasView addSubview:view];
        [controller didMoveToParentViewController:self];
    } else {
        [canvasView addSubview:view];
    }
    [self fitGuestContentForViewport:self.view.bounds
        hostOrientation:UIInterfaceOrientationUnknown];
    [self scheduleGuestLayout];
    return YES;
}

- (void)scheduleGuestLayout {
    UIView *contentView = _guestContentView;
    if(!contentView || _guestLayoutPending) return;

    _guestLayoutPending = YES;
    const NSUInteger generation = _guestContentGeneration;
    LC32NativeSetViewNeedsLayout(contentView);
    dispatch_async(dispatch_get_main_queue(), ^{
        if(generation != _guestContentGeneration ||
                contentView != _guestContentView) {
            return;
        }
        _guestLayoutPending = NO;
        LC32NativeSetViewNeedsLayout(contentView);
        /* layoutIfNeeded can reach a guest EAGLView.layoutSubviews. Only force
         * it while the native main pthread owns a registered guest context;
         * otherwise leave the invalidation for UIKit's next safe transaction. */
        if(Dynarmic_guest_thread_is_registered()) {
            LC32NativeLayoutViewIfNeeded(contentView);
        }
    });
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    [self fitGuestContentForViewport:self.view.bounds
        hostOrientation:UIInterfaceOrientationUnknown];
    [self announceLandscapeSideChange];
}

/* UIKit turns this native root between the landscape sides without any
 * transition callback, and the window-level legacy callbacks that told the
 * guest never run. Games that flip their own GL view from
 * willRotateToInterfaceOrientation: (Alien Space Retro) need to hear it. */
- (void)announceLandscapeSideChange {
    if(!LC32NativeLegacyRotationEnabled()) return;
    UIWindowScene *scene = self.viewIfLoaded.window.windowScene;
    /* A 180-degree turn keeps the root's size, so layout alone does not
     * reliably follow it; the scene geometry does. */
    if(scene && scene != _observedScene) {
        [_observedScene removeObserver:self forKeyPath:@"effectiveGeometry"];
        [scene addObserver:self forKeyPath:@"effectiveGeometry"
                   options:0 context:nullptr];
#if __has_feature(objc_arc)
        _observedScene = scene;
#else
        [_observedScene release];
        _observedScene = [scene retain];
#endif
    }
    const UIInterfaceOrientation side = scene.interfaceOrientation;
    if(!UIInterfaceOrientationIsLandscape(side)) return;
    const UIInterfaceOrientation previous = _layoutLandscapeSide;
    if(!UIInterfaceOrientationIsLandscape(previous)) {
        _layoutLandscapeSide = side;
        if(LC32NativeLegacyRotationCanCallGuest()) {
            LC32NativeLegacyRotationAnnounceLandscapeSide(
                self, side, UIInterfaceOrientationUnknown);
        }
        return;
    }
    if(previous == side) {
        if(LC32NativeLegacyRotationCanCallGuest()) {
            LC32NativeLegacyRotationAnnounceLandscapeSide(
                self, side, UIInterfaceOrientationUnknown);
        }
        return;
    }
    /* A 180-degree turn keeps the container's bounds size, so UIKit does not
     * re-run viewDidLayoutSubviews. Refit the inner canvas wrapper so a
     * portrait-canvas counter-rotation flips with the new landscape side. */
    [self fitGuestContentForViewport:self.view.bounds
        hostOrientation:UIInterfaceOrientationUnknown];
    if(!LC32NativeLegacyRotationCanCallGuest()) return;
    _layoutLandscapeSide = side;
    LC32NativeLegacyRotationAnnounceLandscapeSide(self, side, previous);
}

- (void)willAnimateRotationToInterfaceOrientation:
        (UIInterfaceOrientation)toInterfaceOrientation
                                         duration:(NSTimeInterval)duration {
    [super willAnimateRotationToInterfaceOrientation:toInterfaceOrientation
                                            duration:duration];
    [self fitGuestContentForViewport:self.view.bounds
        hostOrientation:UIInterfaceOrientationUnknown];
}

- (void)didRotateFromInterfaceOrientation:
        (UIInterfaceOrientation)fromInterfaceOrientation {
    [super didRotateFromInterfaceOrientation:fromInterfaceOrientation];
    [self fitGuestContentForViewport:self.view.bounds
        hostOrientation:UIInterfaceOrientationUnknown];
}

- (void)observeValueForKeyPath:(NSString *)keyPath ofObject:(id)object
                        change:(NSDictionary *)change context:(void *)context {
    if(object != _observedScene) {
        [super observeValueForKeyPath:keyPath ofObject:object change:change
                              context:context];
        return;
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        [self announceLandscapeSideChange];
    });
}

- (void)dealloc {
    [_observedScene removeObserver:self forKeyPath:@"effectiveGeometry"];
#if !__has_feature(objc_arc)
    [_guestContentView release];
    [_guestContentController release];
    [_observedScene release];
    [super dealloc];
#endif
}

- (UIInterfaceOrientationMask)supportedInterfaceOrientations {
    if(LC32WindowIsPortraitHosted(LC32NativeViewWindow(self.viewIfLoaded))) {
        return UIInterfaceOrientationMaskPortrait;
    }
    /* UIKit can ask during a scene callback with no active guest JIT frame.
     * The root-install path already cached the guest policy when it was safe;
     * never enter guest code from this native container callback. */
    return LC32CachedGuestOrientationMask(_guestContentController);
}

- (UIInterfaceOrientation)preferredInterfaceOrientationForPresentation {
    const UIInterfaceOrientationMask mask =
        [self supportedInterfaceOrientations];
    /* UIKit turns a legacy window to this answer whenever a movie over it is
     * dismissed, without turning the scene. A game that asked for no side
     * (Time Tangle) stays on the one the scene is on; the fixed fallback
     * order put it upside down. */
    const UIInterfaceOrientation requested = (UIInterfaceOrientation)
        LC32LegacyRequestedOrientation.load(std::memory_order_relaxed);
    if(!LC32MaskForInterfaceOrientation(requested) &&
            LC32SettledLegacyOrientation(_guestContentController,
                UIInterfaceOrientationMaskAll) ==
                UIInterfaceOrientationUnknown) {
        /* The movie's view took this one's place in the window. */
        UIWindowScene *scene =
            LC32NativeViewWindow(self.viewIfLoaded).windowScene;
        const UIInterfaceOrientation current =
            (scene ?: _observedScene).interfaceOrientation;
        if(LC32MaskForInterfaceOrientation(current) & mask) return current;
    }
    const UIInterfaceOrientation target =
        LC32LegacyTargetOrientation(_guestContentController);
    return LC32MaskForInterfaceOrientation(target) & mask
        ? target : LC32FirstOrientationInMask(mask);
}

- (BOOL)prefersStatusBarHidden {
    return LC32GuestInterfacePolicy().statusBarHidden;
}

- (BOOL)shouldAutomaticallyForwardRotationMethods {
    /* LegacyRotation forwards to the guest through its guarded, FP-aware
     * callback path. Automatic forwarding would deliver the lifecycle twice. */
    return NO;
}

- (void)viewWillTransitionToSize:(CGSize)size
       withTransitionCoordinator:
        (id<UIViewControllerTransitionCoordinator>)coordinator {
    [super viewWillTransitionToSize:size
         withTransitionCoordinator:coordinator];
    UIInterfaceOrientation targetOrientation =
        LC32LegacyTargetOrientation(_guestContentController);
    CGRect targetViewport = self.view.bounds;
    UIWindow *window = self.view.window;
    if(window.windowScene) {
        targetViewport = LC32LegacyViewportInView(window, self.view);
    }
    if(!window.windowScene ||
            !LC32UsesClassicFullScreenViewport(window)) {
        targetViewport.size = size;
    }
    [self fitGuestContentForViewport:targetViewport
        hostOrientation:targetOrientation];
    void (^refitActualBounds)(void) = ^{
        [self fitGuestContentForViewport:self.view.bounds
            hostOrientation:UIInterfaceOrientationUnknown];
    };
    BOOL scheduled = NO;
    if(coordinator) {
        scheduled = [coordinator animateAlongsideTransition:nil completion:
            ^(__unused id<UIViewControllerTransitionCoordinatorContext>
              context) {
                refitActualBounds();
            }];
    }
    if(!scheduled) {
        dispatch_async(dispatch_get_main_queue(), refitActualBounds);
    }
}

@end

extern "C" void LC32UIKitPrepareGuestClass(Class cls) {
    if(!cls || !LC32ClassIsUIViewController(cls)) return;

    /* Preserve native and inherited -loadView implementations. A synthesized
     * class's own void trampoline is the only method which needs the legacy
     * reentrancy guard; method_setImplementation retains its guest encoding.
     * Keep this bridge guard even when legacy UIKit adaptation is disabled:
     * it only intercepts recursive guest -view reads while -loadView is active,
     * without changing geometry, hierarchy, or orientation policy. */
    Method guestLoadView = LC32ClassOwnMethod(cls, @selector(loadView));
    if(guestLoadView && method_getImplementation(guestLoadView) ==
            (IMP)&LC32InvokeGuestSelector) {
        method_setImplementation(
            guestLoadView, (IMP)&LC32GuestLoadView);
    }

    // Duration needs the ARM32 FP ABI even when UIKit policy is fully native.
    if(LC32NativeLegacyRotationEnabled() || !LC32_UIKIT_COMPATIBILITY) {
        Method guestWillRotate = LC32ClassOwnMethod(cls,
            @selector(willRotateToInterfaceOrientation:duration:));
        if(guestWillRotate && method_getImplementation(guestWillRotate) ==
                (IMP)&LC32InvokeGuestSelector) {
            method_setImplementation(guestWillRotate, (IMP)&LC32GuestWillRotate);
        }
    }
#if LC32_UIKIT_COMPATIBILITY
    if(LC32NativeLegacyRotationEnabled()) LC32PrepareNativeLegacyRotationClass(cls);
    if(!LC32UIKitLegacyCompatibilityEnabled()) return;

    auto addNativeAdapter = ^(SEL selector, IMP implementation) {
        Method declaration = class_getInstanceMethod(
            UIViewController.class, selector);
        if(!declaration) return false;
        return class_addMethod(cls, selector, implementation,
                               method_getTypeEncoding(declaration));
    };

    /* iOS 6 deprecated shouldAutorotateToInterfaceOrientation: and stopped
     * calling it on SDK 6+ apps. SDK 6+ binaries can still carry a dead
     * pre-iOS-6 stub that mutates engine orientation state when probed (e.g.
     * The Impossible Game, SDK 7.0; Paladog 3.60, SDK 9.2), so only install
     * the legacy probe adapter for pre-iOS-6 guests. */
    const bool hasLegacyRotation =
        LC32GetGuestExecutableSDKVersion() < 0x60000 &&
        LC32GuestClassHierarchyDefinesSelector(
            cls, @selector(shouldAutorotateToInterfaceOrientation:));

    /* Guest implementations of the modern methods are ordinary JIT-backed
     * trampolines. Wrap class-owned methods so native UIKit callbacks can use
     * a cached result without entering ARM32 code, and so the application-wide
     * Info.plist policy remains the outer constraint. Keep the original IMPs
     * for guest-thread queries made from LC32ApplyLegacyWindowPolicy. */
    Method guestSupportedOrientations = LC32ClassOwnMethod(
        cls, @selector(supportedInterfaceOrientations));
    if(guestSupportedOrientations && method_getImplementation(
            guestSupportedOrientations) !=
            (IMP)&LC32GuestSupportedInterfaceOrientations) {
        objc_setAssociatedObject((id)cls,
            LC32GuestSupportedOrientationsIMPKey,
            @(reinterpret_cast<uintptr_t>(method_getImplementation(
                guestSupportedOrientations))),
            OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        method_setImplementation(guestSupportedOrientations,
            (IMP)&LC32GuestSupportedInterfaceOrientations);
    }

    Method guestPreferredOrientation = LC32ClassOwnMethod(
        cls, @selector(preferredInterfaceOrientationForPresentation));
    if(guestPreferredOrientation && method_getImplementation(
            guestPreferredOrientation) !=
            (IMP)&LC32GuestPreferredInterfaceOrientation) {
        objc_setAssociatedObject((id)cls,
            LC32GuestPreferredOrientationIMPKey,
            @(reinterpret_cast<uintptr_t>(method_getImplementation(
                guestPreferredOrientation))),
            OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        method_setImplementation(guestPreferredOrientation,
            (IMP)&LC32GuestPreferredInterfaceOrientation);
    }

    if(hasLegacyRotation) {
        addNativeAdapter(@selector(supportedInterfaceOrientations),
            (IMP)&LC32LegacySupportedInterfaceOrientations);
        addNativeAdapter(
            @selector(preferredInterfaceOrientationForPresentation),
            (IMP)&LC32LegacyPreferredInterfaceOrientation);
    }

    /* UIStatusBarHidden and pre-iOS-7 UIApplication status-bar calls are no
     * longer consulted by modern UIKit. A guest implementation of the modern
     * method wins because class_addMethod leaves an existing method intact. */
    addNativeAdapter(@selector(prefersStatusBarHidden),
        (IMP)&LC32LegacyPrefersStatusBarHidden);
#endif
}

/* SVC 1002 forwards the first guest argument in r2, followed by r3 and the
 * guest stack pointer. Keep this exported entry point in that three-word
 * shape even though the UIKit adapter only needs the orientation. */
extern "C" u32 LC32UIKitHandleLegacyStatusBarOrientation(
        u32 orientationValue, u32, u32) {
    if(!LC32UIKitLegacyCompatibilityEnabled()) return 0;
    /* Ignore side-effect calls made while LiveExec32 is probing a guest
     * controller's orientation policy: letting a probe overwrite the requested
     * orientation or schedule another root adoption causes a self-amplifying
     * main-queue feedback loop. */
    if(LC32AllowGuestOrientationQuery) return 0;
    /* On iOS 8+, setStatusBarOrientation: no longer drives scene rotation for
     * phone/universal apps (and applying legacy window policy would pin a
     * multi-orientation SDK 8+ app to one side). Keep legacy iPad-canvas
     * guests on iPhones covered. */
    if(LC32GetGuestExecutableSDKVersion() >= 0x80000 &&
            !LC32UIKitLegacyIPadCanvasEnabled()) return 0;
    UIApplication *application = pthread_main_np()
        ? UIApplication.sharedApplication : nil;
    UIWindow *keyWindow = application ? application.keyWindow : nil;
    UIWindow *guestKeyWindow =
        (application && [application respondsToSelector:
            @selector(lc32_guestKeyWindow)])
        ? ((UIWindow *(*)(id, SEL))objc_msgSend)(
            application, @selector(lc32_guestKeyWindow))
        : keyWindow;
    if(application && !LC32GuestUsesFixedLandscapePhoneCanvas() &&
            LC32UIKitGuestStatusBarOrientationIsCosmetic(guestKeyWindow))
        return 0;
    const UIInterfaceOrientation orientation =
        (UIInterfaceOrientation)orientationValue;
    if(!LC32MaskForInterfaceOrientation(orientation)) return 0;
    LC32LegacyRequestedOrientation.store(
        orientation, std::memory_order_release);
    /* Early game engines can keep the native main thread inside their guest
     * loop indefinitely. Refit synchronously while this legacy setter is
     * already executing on that thread; queuing the only refit would leave
     * the old portrait placement in force forever. Scaling itself does not
     * enter guest code. */
    if(application) {
        if(keyWindow) LC32ScaleLegacyIPadWindow(keyWindow);
        for(UIScene *scene in application.connectedScenes) {
            if(![scene isKindOfClass:UIWindowScene.class]) continue;
            for(UIWindow *window in ((UIWindowScene *)scene).windows) {
                if(window != keyWindow) LC32ScaleLegacyIPadWindow(window);
            }
        }
    }

    /* Avoid entering guest shouldAutorotate... while its outgoing direct
     * UIKit host call is still on the JIT stack. Coalesce rapid setter calls
     * so they cannot flood the main queue. */
    if(!LC32LegacyRootAdoptionPending.exchange(
            true, std::memory_order_acq_rel)) {
        dispatch_async(dispatch_get_main_queue(), ^{
            LC32LegacyRootAdoptionPending.exchange(
                false, std::memory_order_acq_rel);
            LC32AdoptLegacyRootViewControllers();
        });
    }
    return 0;
}

extern "C" u32 LC32UIKitGetLegacyControllerOrientation(
        u32 low, u32 high, u32) {
    if(!LC32UIKitLegacyCompatibilityEnabled())
        return UIInterfaceOrientationUnknown;
    if(!pthread_main_np() || LC32GetGuestExecutableSDKVersion() >= 0x80000)
        return UIInterfaceOrientationUnknown;
    /* Those canvases already have a distinct logical orientation contract;
     * leave their existing controller getters unchanged. */
    if(LC32GuestUsesFixedLandscapePhoneCanvas() ||
            LC32GuestNeedsLegacyIPadCanvas())
        return UIInterfaceOrientationUnknown;
    UIViewController *controller = reinterpret_cast<UIViewController *>(
        static_cast<uintptr_t>(low | (static_cast<u64>(high) << 32)));
    if(![controller isKindOfClass:UIViewController.class])
        return UIInterfaceOrientationUnknown;

    using ControllerGetter = UIViewController *(*)(id, SEL);
    static ControllerGetter parentGetter = reinterpret_cast<ControllerGetter>(
        class_getMethodImplementation(UIViewController.class,
            @selector(parentViewController)));
    if(parentGetter(controller, @selector(parentViewController)))
        return UIInterfaceOrientationUnknown;
    static ControllerGetter presentingGetter =
        reinterpret_cast<ControllerGetter>(class_getMethodImplementation(
            UIViewController.class, @selector(presentingViewController)));
    if(presentingGetter(controller, @selector(presentingViewController)))
        return UIInterfaceOrientationUnknown;

    NSNumber *cached = objc_getAssociatedObject(
        controller, LC32LegacyOrientationMaskKey);
    const UIInterfaceOrientationMask mask = cached
        ? (UIInterfaceOrientationMask)cached.unsignedLongLongValue
        : LC32GuestInterfacePolicy().declaredOrientations;
    UIView *view = nil;
    LC32NativeViewIfLoaded(controller, &view);
    using WindowGetter = UIWindow *(*)(id, SEL);
    static WindowGetter windowGetter = reinterpret_cast<WindowGetter>(
        class_getMethodImplementation(UIView.class, @selector(window)));
    UIWindow *window = view ? windowGetter(view, @selector(window)) : nil;
    if(window) {
        if(!window.guest_selfOrNull)
            return UIInterfaceOrientationUnknown;
        if(LC32NativeWindowRootViewController(window) == controller) {
            using OrientationGetter = UIInterfaceOrientation (*)(id, SEL);
            static OrientationGetter orientationGetter =
                reinterpret_cast<OrientationGetter>(class_getMethodImplementation(
                    UIViewController.class, @selector(interfaceOrientation)));
            const UIInterfaceOrientation native = orientationGetter(
                controller, @selector(interfaceOrientation));
            /* Preserve an allowed native orientation, including an ongoing
             * transition. Old UIKit only applied its preferred/mask fallback
             * when the root's cached orientation was no longer supported. */
            if(LC32MaskForInterfaceOrientation(native) & mask)
                return UIInterfaceOrientationUnknown;
        } else {
            using ViewGetter = UIView *(*)(id, SEL);
            static ViewGetter superviewGetter = reinterpret_cast<ViewGetter>(
                class_getMethodImplementation(UIView.class, @selector(superview)));
            if(superviewGetter(view, @selector(superview)) != window)
                return UIInterfaceOrientationUnknown;
        }
    }

    /* iOS 10's _legacyInterfaceOrientation falls back to the application
     * orientation when a controller is not its window's root yet, including
     * when its view has already been added directly to that window. It also
     * corrects an attached root's stale orientation against its allowed mask.
     * Modern UIKit can instead report portrait during a landscape launch.
     * Do not load the view or invoke engine-owned orientation callbacks here. */
    const UIInterfaceOrientation current =
        UIApplication.sharedApplication.statusBarOrientation;
    return (LC32MaskForInterfaceOrientation(current) & mask)
        ? (u32)current : (u32)UIInterfaceOrientationUnknown;
}

/* See LC32DecidePortraitHostedLandscape; read by the guest-only
 * -[UIApplication statusBarOrientation] hook in GuestSelectorHooks.mm. */
extern "C" NSInteger LC32UIKitPortraitHostedStatusBarOrientation(void) {
    return LC32PortraitHostedLandscape == LC32PortraitHostState::Hosted
        ? LC32PortraitHostedLandscapeSide() : 0;
}

/* LegacyRotation.mm: only this window's hosted turns are announced. */
extern "C" bool LC32UIKitWindowIsPortraitHosted(UIWindow *window) {
    return LC32WindowIsPortraitHosted(window);
}

/* LegacyRotation.mm: constrain pre-iOS-6 root controllers whose Info.plist
 * omits UISupportedInterfaceOrientations (or hidden direct bookkeeping roots
 * on a fixed phone canvas) to the guest's resolved orientation policy instead
 * of AllButUpsideDown. Single-side landscape games such as Real Racing
 * (UIInterfaceOrientation=LandscapeRight, shouldAutorotateToInterfaceOrientation:
 * accepting only side 3) otherwise let iOS rotate the scene to side 4 while
 * UIKit also turns _UIWindowTransformLayer by 180 degrees, spinning the screen
 * 360 degrees back upside down (or snapping to portrait when held upright).
 * Games whose controller accepts both landscape sides (Real Racing 2 1.0.0)
 * widen declaredOrientations to 0x18 via LC32WidenLegacyLandscapeSides. */
extern "C" UIInterfaceOrientationMask
LC32UIKitLegacyControllerSupportedOrientations(UIViewController *controller) {
    if(!controller || !pthread_main_np()) return 0;
    UIWindow *window = nil;
    UIView *loadedView = nil;
    if(LC32NativeViewIfLoaded(controller, &loadedView) && loadedView) {
        UIWindow *candidate = LC32NativeViewWindow(loadedView);
        if(candidate && candidate.guest_selfOrNull &&
                LC32NativeWindowRootViewController(candidate) == controller) {
            window = candidate;
        }
    }
    if(!window) {
        for(UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
            if(![scene isKindOfClass:UIWindowScene.class]) continue;
            for(UIWindow *candidate in ((UIWindowScene *)scene).windows) {
                if(candidate.guest_selfOrNull &&
                        LC32NativeWindowRootViewController(candidate) ==
                            controller) {
                    window = candidate;
                    break;
                }
            }
            if(window) break;
        }
    }
    if(!window) return 0;

    if([objc_getAssociatedObject(
            window, LC32HideLegacyDirectGuestWindowRootKey) boolValue]) {
        if(LC32WindowIsPortraitHosted(window)) {
            return LC32PortraitHostFollowsLandscapeDevice(window) &&
                    LC32PortraitHostDeviceIsSideways(window)
                ? UIInterfaceOrientationMaskPortrait |
                    UIInterfaceOrientationMaskLandscape
                : UIInterfaceOrientationMaskPortrait;
        }
        const UIInterfaceOrientationMask declared =
            LC32GuestInterfacePolicy().declaredOrientations;
        if(LC32GuestUsesFixedLandscapePhoneCanvas() &&
                (declared & UIInterfaceOrientationMaskLandscape) ==
                    UIInterfaceOrientationMaskLandscape) {
            return UIInterfaceOrientationMaskLandscape;
        }
        return declared;
    }

    const LC32GuestUIKitPolicy &policy = LC32GuestInterfacePolicy();
    if(policy.usesLegacyInitialOrientation &&
            !(UIDevice.currentDevice.userInterfaceIdiom ==
                UIUserInterfaceIdiomPad &&
              policy.hasExplicitIPadOrientations) &&
            (policy.declaredOrientations &
                UIInterfaceOrientationMaskLandscape)) {
        return policy.declaredOrientations;
    }
    return 0;
}

/* GuestSelectorHooks.mm: true when controller is hosted inside a
 * portrait-hosted fixed phone canvas container. Its view is shown landscape
 * while the host scene stays portrait, so -[UIViewController interfaceOrientation]
 * should report the hosted landscape side rather than Portrait. */
extern "C" bool LC32UIKitControllerIsInPortraitHostedCanvas(
        UIViewController *controller) {
    if(!controller || !pthread_main_np() ||
            !LC32GuestUsesFixedLandscapePhoneCanvas())
        return false;
    UIViewController *parent = LC32NativeParentViewController(controller);
    unsigned depth = 0;
    while(parent && depth++ < 16) {
        if([parent isKindOfClass:LC32LegacyIPadContainerController.class]) {
            LC32LegacyIPadContainerController *container =
                (LC32LegacyIPadContainerController *)parent;
            if(!LC32GeometryModePreservesPhoneCanvas(container.geometryMode))
                return false;
            UIView *containerView = nil;
            UIWindow *window = LC32NativeViewIfLoaded(container, &containerView)
                ? LC32NativeViewWindow(containerView) : nil;
            return !window || LC32WindowIsPortraitHosted(window);
        }
        parent = LC32NativeParentViewController(parent);
    }
    return false;
}

/* Read by the guest-only -[UIApplication setStatusBarOrientation:] hooks in
 * GuestSelectorHooks.mm. Before iOS 6 that setter turned only the status bar
 * (and alerts/keyboard); a window without a root controller never rotated.
 * Under UIKit's native legacy mode the same call asks the scene for that
 * interface orientation, and FrontBoard grants it once the device turns that
 * way: H.A.W.X. (portrait-only, rootless EAGL window, flips its own picture
 * from UIDevice.orientation) requests LandscapeRight at launch, so holding
 * the phone island-left turned the scene under the portrait canvas. Keep the
 * request guest-visible only for portrait-only, rootless pre-iOS-6 guests. */
extern "C" bool LC32UIKitGuestStatusBarOrientationIsCosmetic(
        UIWindow *guestKeyWindow) {
    const uint32_t sdk = LC32GetGuestExecutableSDKVersion();
    if(sdk >= 0x80000) return false;
    const UIInterfaceOrientationMask declared =
        LC32GuestInterfacePolicy().declaredOrientations;
    if(!declared) return false;
    if(LC32PortraitHostedLandscape == LC32PortraitHostState::Hosted)
        return false;
    if(sdk < 0x60000) {
        if(!(declared & UIInterfaceOrientationMaskLandscape)) {
            if(!guestKeyWindow) return true;
            UIViewController *root =
                LC32NativeWindowRootViewController(guestKeyWindow);
            return !root ||
                [root isKindOfClass:LC32LegacyWindowRootController.class];
        }
        /* Pre-iOS-6 rootless windows never rotated even when Info.plist listed
         * landscape alongside portrait (Brothers in Arms 2: SDK 4.1, Portrait
         * + both landscape sides, rootless 320x480 EAGLView window). The game
         * sets a landscape status-bar orientation before creating its window
         * and draws sideways into its portrait drawable; keep the status bar
         * cosmetic and the scene portrait on phones. Landscape-only plists
         * keep the turned landscape canvas path. */
        if(!(declared & UIInterfaceOrientationMaskPortrait) ||
                UIDevice.currentDevice.userInterfaceIdiom !=
                    UIUserInterfaceIdiomPhone ||
                LC32GuestNeedsLegacyIPadCanvas())
            return false;
        if(!guestKeyWindow) return true;
        UIViewController *root =
            LC32NativeWindowRootViewController(guestKeyWindow);
        return !root ||
            [root isKindOfClass:LC32LegacyWindowRootController.class];
    }
    /* iOS 6/7 rotated only through a window's root controller; a rootless
     * window stayed portrait whatever the status bar or Info.plist said.
     * Modern Combat 4 (SDK 7.1, declares portrait + both landscape sides,
     * launches LandscapeRight) draws its GL picture and turns its intro
     * movie inside that portrait window itself, so a scene that turned
     * landscape showed it sideways and clipped to one end. Landscape-only
     * declarations keep the turned-window path
     * (LC32ClassifyFullScreenRootlessWindow). */
    if(!(declared & UIInterfaceOrientationMaskPortrait) ||
            UIDevice.currentDevice.userInterfaceIdiom !=
                UIUserInterfaceIdiomPhone ||
            LC32GuestNeedsLegacyIPadCanvas())
        return false;
    /* Our synthetic root (fixed 320x568 canvas) does not make the guest
     * window rotate; the guest still draws in its portrait window. */
    if(!guestKeyWindow) return false;
    UIViewController *root = LC32NativeWindowRootViewController(guestKeyWindow);
    return !root || [root isKindOfClass:LC32LegacyWindowRootController.class];
}

/* A rootless landscape game on the fixed phone canvas that supports both
 * landscape sides flips its own picture when the phone turns, and tells
 * UIApplication with setStatusBarOrientation:. iOS 7 then reported that side
 * from statusBarOrientation; a scene app's setter does nothing and the getter
 * kept the launch side here, so 9mm (EAGLView ConvertCoordP: converts touches
 * by statusBarOrientation) drew for the new side but mapped touches for the
 * old one. The status-bar hooks report the side the game set while this
 * holds; the window itself follows the scene (LC32FitLegacyDirectWindowLayers). */
static bool LC32RootlessGuestSetsStatusBarSide(UIWindow *guestKeyWindow) {
    /* iPhone OS 3-5 never turned a rootless window either; Starfront (iOS 3)
     * sets the side it reads from the device and maps touches by it. */
    const uint32_t sdk = LC32GetGuestExecutableSDKVersion();
    if(sdk >= 0x80000 || !LC32NativeLegacyRotationEnabled()) return false;
    const UIInterfaceOrientationMask declared =
        LC32GuestInterfacePolicy().declaredOrientations;
    if((declared & UIInterfaceOrientationMaskLandscape) !=
            UIInterfaceOrientationMaskLandscape ||
            (declared & (UIInterfaceOrientationMaskPortrait |
                         UIInterfaceOrientationMaskPortraitUpsideDown)))
        return false;
    return LC32WindowUsesRootlessPhoneCanvas(guestKeyWindow);
}

extern "C" bool LC32UIKitRootlessStatusBarOrientationFollowsGuest(
        UIWindow *guestKeyWindow) {
    return LC32PortraitHostedLandscape != LC32PortraitHostState::Hosted &&
        LC32RootlessGuestSetsStatusBarSide(guestKeyWindow);
}

/* The same game launched upright (portrait-hosted): the scene and window stay
 * portrait and the game turns its own sideways picture, so the side it sets
 * becomes the hosted side (status bar, UIDevice readings, hosted movies).
 * N.O.V.A. 2 (SDK 4.3) does not follow the phone on an iPhone; its Screen
 * Orientation option flips the picture and sets the side, and its EAGLView
 * maps touches by statusBarOrientation, so keeping the launch side mirrored
 * every touch after the flip. */
extern "C" bool LC32UIKitHostedStatusBarOrientationFollowsGuest(
        UIWindow *guestKeyWindow) {
    return LC32PortraitHostedLandscape == LC32PortraitHostState::Hosted &&
        LC32RootlessGuestSetsStatusBarSide(guestKeyWindow);
}

/* Read by the guest -[UIApplication statusBarOrientation] hook. The classic
 * iPad screen on an iPad held upright: a multitasking iPad keeps the scene
 * portrait for a landscape-only game, while iPhone OS 3.2-7 always showed
 * such a game on a landscape side and said so in statusBarOrientation.
 * Gameloft's EAGLView maps touches by it (9mm, N.O.V.A. 3): told portrait,
 * they dropped every tap on their sideways picture. Report the landscape
 * side the game is shown on: the side it set itself (`guestSide`; 9mm flips
 * its own picture and sets it), the side its window is turned to
 * (LegacyRotation.mm keeps that side while the scene is portrait), the last
 * landscape side the scene had, else its launch side. 0 while the scene is
 * landscape (UIKit's answer is right then) and for every other game. Game
 * threads get the last main-thread answer (LegacyRotation.mm refreshes it
 * when the scene turns), or the side the game set since. The launch turn
 * (LC32NativeLegacyRotationFinishClassicIPadLaunchTurn) takes its side from
 * here too, so LC32_CLASSIC_IPAD_UPRIGHT_SIDE=0 turns off both. */
#if LC32_UIKIT_COMPATIBILITY
static std::atomic<long> LC32ClassicIPadUprightAnswer{0};
static std::atomic<long> LC32ClassicIPadUprightLastSceneSide{0};
#endif
extern "C" long LC32UIKitClassicIPadUprightSide(UIWindow *guestKeyWindow,
                                                long guestSide) {
#if LC32_UIKIT_COMPATIBILITY
    auto &answer = LC32ClassicIPadUprightAnswer;
    auto &lastSceneSide = LC32ClassicIPadUprightLastSceneSide;
    if(!pthread_main_np()) {
        const long cached = answer.load();
        return cached && UIInterfaceOrientationIsLandscape(
                (UIInterfaceOrientation)guestSide) ? guestSide : cached;
    }
    static const bool disabled = [] {
        const char *value = getenv("LC32_CLASSIC_IPAD_UPRIGHT_SIDE");
        return value && value[0] == '0';
    }();
    const UIInterfaceOrientationMask declared =
        LC32GuestInterfacePolicy().declaredOrientations;
    if(disabled || !LC32GuestUsesClassicIPadScreen() ||
            LC32GetGuestExecutableSDKVersion() >= 0x80000 ||
            !LC32NativeLegacyRotationEnabled() ||
            !(declared & UIInterfaceOrientationMaskLandscape) ||
            (declared & (UIInterfaceOrientationMaskPortrait |
                         UIInterfaceOrientationMaskPortraitUpsideDown))) {
        answer.store(0);
        return 0;
    }
    UIWindowScene *scene = guestKeyWindow.windowScene;
    if(!scene) {
        for(UIScene *candidate in
                UIApplication.sharedApplication.connectedScenes) {
            if([candidate isKindOfClass:UIWindowScene.class]) {
                scene = (UIWindowScene *)candidate;
                break;
            }
        }
    }
    if(!scene) return answer.load();
    const UIInterfaceOrientation sceneSide = scene.interfaceOrientation;
    if(UIInterfaceOrientationIsLandscape(sceneSide)) {
        lastSceneSide.store(sceneSide);
        answer.store(0);
        return 0;
    }
    /* Either landscape side: a lone UIInterfaceOrientation key named only
     * the launch side, and the game may have turned to the other one with
     * the iPad since (LegacyRotation.mm keeps it). */
    auto shown = [](long side) {
        return UIInterfaceOrientationIsLandscape((UIInterfaceOrientation)side);
    };
    static const SEL windowSideGetter =
        sel_registerName("_windowInterfaceOrientation");
    const long windowSide = guestKeyWindow &&
            [guestKeyWindow respondsToSelector:windowSideGetter]
        ? ((UIInterfaceOrientation (*)(id, SEL))objc_msgSend)(
              guestKeyWindow, windowSideGetter)
        : 0;
    long side = 0;
    if(shown(guestSide)) {
        side = guestSide;
    } else if(shown(windowSide)) {
        side = windowSide;
    } else if(shown(lastSceneSide.load())) {
        side = lastSceneSide.load();
    } else if(shown(LC32GuestInterfacePolicy().preferredOrientation)) {
        side = LC32GuestInterfacePolicy().preferredOrientation;
    } else {
        /* The first landscape side the plist lists, as iOS launched it. */
        id names = NSBundle.mainBundle.infoDictionary[
            @"UISupportedInterfaceOrientations~ipad"];
        if(![names isKindOfClass:NSArray.class])
            names = NSBundle.mainBundle.infoDictionary[
                @"UISupportedInterfaceOrientations"];
        if([names isKindOfClass:NSArray.class]) {
            for(id name in (NSArray *)names) {
                if(![name isKindOfClass:NSString.class]) continue;
                const long named = LC32InterfaceOrientationFromName(name);
                if(shown(named)) {
                    side = named;
                    break;
                }
            }
        }
        if(!side) {
            side = (declared & UIInterfaceOrientationMaskLandscapeRight)
                ? UIInterfaceOrientationLandscapeRight
                : UIInterfaceOrientationLandscapeLeft;
        }
    }
    if(answer.exchange(side) != side) {
        fprintf(stderr, "LC32: guest status bar orientation %ld on the "
            "upright classic iPad screen\n", side);
    }
    return side;
#else
    (void)guestKeyWindow;
    (void)guestSide;
    return 0;
#endif
}

/* Read by the guest -[UIDevice orientation] hook. Modern Combat 4 flips its
 * GL picture and movies by UIDevice.orientation inside a window that iOS 6/7
 * never rotated. On the fixed 568-point canvas the window itself is turned
 * to whichever landscape side the scene takes, so a game that also follows
 * the device would show upside down on one side. Report its launch side. */
extern "C" bool LC32UIKitGuestFixedCanvasDeviceOrientation(
        UIDeviceOrientation *orientation) {
    if(LC32GetGuestExecutableSDKVersion() < 0x60000 ||
            LC32GetGuestExecutableSDKVersion() >= 0x80000 ||
            !LC32GuestUsesFixedLandscapePhoneCanvas() ||
            !LC32NativeLegacyRotationEnabled()) return false;
    const LC32GuestUIKitPolicy &policy = LC32GuestInterfacePolicy();
    if(!(policy.declaredOrientations & UIInterfaceOrientationMaskPortrait))
        return false;
    // Interface LandscapeRight (3) is device LandscapeLeft (3), and 4 is 4.
    const UIInterfaceOrientation side =
        UIInterfaceOrientationIsLandscape(policy.preferredOrientation)
            ? policy.preferredOrientation
            : UIInterfaceOrientationLandscapeRight;
    if(orientation) *orientation = (UIDeviceOrientation)side;
    return true;
}

/* Read by the guest -[UIDevice orientation] hook. An app that declares only
 * the two landscape sides never had a portrait interface, so a portrait,
 * flat or unknown device reading cannot name the side it is shown on. Only
 * an explicit UISupportedInterfaceOrientations array counts: the legacy
 * UIInterfaceOrientation key is just a launch side, and the app's
 * controllers may still support portrait. */
extern "C" bool LC32UIKitGuestDeclaresLandscapeOnly(void) {
    const LC32GuestUIKitPolicy &policy = LC32GuestInterfacePolicy();
    if(!policy.constrainsControllerOrientations) return false;
    const UIInterfaceOrientationMask declared = policy.declaredOrientations;
    return (declared & UIInterfaceOrientationMaskLandscape) &&
        !(declared & (UIInterfaceOrientationMaskPortrait |
                      UIInterfaceOrientationMaskPortraitUpsideDown));
}

/* Fixed-canvas games whose rootless window the synthetic root's orientation
 * policy decides (LC32WindowFollowsFixedCanvasRootPolicy), even when a
 * leftover AVKit full-screen controller sits on top of it, and whose
 * portrait hosting ends once the phone is held sideways
 * (LC32PortraitHostFollowsLandscapeDevice): Modern Combat 4 (pinned to its
 * launch side) and Modern Combat 3 under LC32_ASPECT=original (SDK 7.1, the
 * same 568 canvas and logo movie; lists only the two landscape sides and
 * names neither, so its window follows the scene side). Without this, an
 * upright launch turned sideways showed MC3 rotated in a small box (the scene
 * turned under the hosted window), and a sideways launch turned upright
 * during the logo showed it in the top half (the scene went portrait). */
extern "C" bool LC32UIKitGuestFixedCanvasFollowsRootPolicy(void) {
    if(LC32UIKitGuestFixedCanvasDeviceOrientation(nullptr)) return true;
    if(LC32GetGuestExecutableSDKVersion() < 0x60000 ||
            LC32GetGuestExecutableSDKVersion() >= 0x80000 ||
            !LC32GuestUsesFixedLandscapePhoneCanvas() ||
            !LC32NativeLegacyRotationEnabled()) return false;
    const LC32GuestUIKitPolicy &policy = LC32GuestInterfacePolicy();
    return policy.declaredOrientations == UIInterfaceOrientationMaskLandscape &&
        !LC32MaskForInterfaceOrientation(policy.preferredOrientation);
}

extern "C" u32 LC32UIKitGetLegacyStatusBarOrientation(void) {
    if(!LC32UIKitLegacyCompatibilityEnabled())
        return (u32)UIInterfaceOrientationUnknown;
    const LC32GuestUIKitPolicy &policy = LC32GuestInterfacePolicy();
    if(LC32GuestUsesFixedLandscapePhoneCanvas()) {
        /* Keep the guest's projection orientation paired with the native
         * wrapper that turns its fixed portrait canvas into landscape. */
        return (u32)LC32LegacyTargetOrientation(nil);
    }

    if(!LC32GuestNeedsLegacyIPadCanvas()) {
        /* Ordinary phone applications should retain the generated shim's
         * direct UIApplication forwarding behavior. In particular, apps
         * supporting both landscape sides must not observe our pre-scene
         * fallback and then a different settled scene orientation. */
        return (u32)UIInterfaceOrientationUnknown;
    }

    UIApplication *application = UIApplication.sharedApplication;
    UIInterfaceOrientation current = UIInterfaceOrientationUnknown;
    bool foundKeyWindow = false;
    for(UIScene *scene in application.connectedScenes) {
        if(![scene isKindOfClass:UIWindowScene.class]) continue;
        UIWindowScene *windowScene = (UIWindowScene *)scene;
        const UIInterfaceOrientation candidate =
            windowScene.interfaceOrientation;
        if(!LC32MaskForInterfaceOrientation(candidate)) continue;
        if(!LC32MaskForInterfaceOrientation(current)) current = candidate;
        for(UIWindow *window in windowScene.windows) {
            if(!window.isKeyWindow) continue;
            current = candidate;
            foundKeyWindow = true;
            break;
        }
        if(foundKeyWindow) break;
    }

    const UIInterfaceOrientationMask currentMask =
        LC32MaskForInterfaceOrientation(current);
    if(currentMask & policy.declaredOrientations) return (u32)current;

    const UIInterfaceOrientation requested = (UIInterfaceOrientation)
        LC32LegacyRequestedOrientation.load(std::memory_order_relaxed);
    if(LC32MaskForInterfaceOrientation(requested) &
            policy.declaredOrientations) {
        return (u32)requested;
    }
    if(LC32MaskForInterfaceOrientation(policy.preferredOrientation) &
            policy.declaredOrientations) {
        return (u32)policy.preferredOrientation;
    }
    return (u32)LC32FirstOrientationInMask(policy.declaredOrientations);
}

#if LC32_UIKIT_COMPATIBILITY
/* Non-zero while UIApplication loads NSMainNibFile. A "visible at launch"
 * window in that nib calls makeKeyAndVisible before the delegate's launch
 * method has run. */
static int LC32MainInterfaceLoadDepth;
static void (*LC32OriginalLoadMainInterfaceFile)(id, SEL);

static void LC32LoadMainInterfaceFile(id self, SEL _cmd) {
    LC32MainInterfaceLoadDepth++;
    LC32OriginalLoadMainInterfaceFile(self, _cmd);
    LC32MainInterfaceLoadDepth--;
}

/* -[UIViewController loadView] sizes a nib-archived view through
 * autoresizeArchivedView -> _defaultInitialViewFrame. iOS 3/4 answered with
 * the 320x480 screen's application frame; modern UIKit answers with the
 * native screen. Dungeon Raid's MainViewController EAGLView then came out
 * 393x852 inside the fixed portrait canvas, and its 320x480 GL viewport
 * (bottom-left of that drawable) landed below the screen. Give top-level
 * guest controllers the guest's own screen while that canvas is active.
 *
 * The landscape canvas needs the same answer for an iOS 6 landscape-only
 * controller whose nib view is the GL view itself. Eufloria HD builds its
 * framebuffer from -awakeFromNib, before any window exists, and configures
 * its renderer once with that drawable's swapped size (iOS 6 on an iPhone 5:
 * 640x1136 -> a 1136x640 picture, drawn into the 1136x640 storage UIKit's
 * landscape turn makes it reallocate). The native-screen 393x852 gave it a
 * 1704x786 picture, and kept LC32LegacyPhoneCanvasGeometryMode from
 * recognising the 320x568 GL root, so it got the portrait canvas: an
 * upright, squeezed picture. Other landscape-canvas roots keep the native
 * frame; their classification depends on it. On the classic iPad screen that
 * controller expects 768x1024; with the iPad held sideways the native answer
 * is landscape already, and the swapped size stretched the picture. */
static CGRect (*LC32OriginalDefaultInitialViewFrame)(id, SEL);

static bool LC32NibGLRootNeedsGuestInitialFrame(UIViewController *controller) {
    /* Landscape-only by an explicit supported-orientations list: a lone
     * landscape UIInterfaceOrientation is only the launch side. */
    const LC32GuestUIKitPolicy &policy = LC32GuestInterfacePolicy();
    if(!(LC32GuestUsesFixedLandscapePhoneCanvas() ||
                LC32GuestUsesClassicIPadScreen()) ||
            LC32GetGuestExecutableSDKVersion() < 0x60000 ||
            !policy.constrainsControllerOrientations ||
            (policy.declaredOrientations &
             (UIInterfaceOrientationMaskPortrait |
              UIInterfaceOrientationMaskPortraitUpsideDown))) {
        return false;
    }
    UIView *view = nil;
    static Class eaglLayerClass = NSClassFromString(@"CAEAGLLayer");
    return LC32NativeViewIfLoaded(controller, &view) && view &&
        [LC32NativeViewLayer(view) isKindOfClass:eaglLayerClass];
}

/* Under the SDK 8+ letterboxed screen (ModernPhoneCanvas.mm) the game's
 * windows and everything in them are in the guest's coordinates, and iOS 8
 * gave a top-level controller's archived view the app's screen. Tank Hero's
 * controller loads its EAGLView from its nib in -awakeFromNib and sets up its
 * renderer and touch space once from that first drawable: the native screen
 * (2556x1179 on an iPhone 14 Pro) instead of the 2001x1125 canvas left the
 * picture squeezed and every touch up and to the left of what was shown. */
extern "C" bool LC32UIKitModernPhoneScreen(CGRect *bounds,
                                           CGRect *applicationFrame);

static CGRect LC32DefaultInitialViewFrame(id self, SEL _cmd) {
    CGRect bounds, applicationFrame;
    if(LC32UIKitModernPhoneScreen(&bounds, nullptr) &&
            LC32ObjectUsesGuestClass(self)) {
        // UIKit's own getter: no guest override runs during view loading.
        using ParentGetter = UIViewController *(*)(id, SEL);
        static ParentGetter nativeParent = reinterpret_cast<ParentGetter>(
            class_getMethodImplementation(
                UIViewController.class, @selector(parentViewController)));
        if(!nativeParent(self, @selector(parentViewController))) {
            return bounds;
        }
    }
    if((LC32GuestUsesFixedPortraitPhoneCanvas() ||
                LC32NibGLRootNeedsGuestInitialFrame(
                    (UIViewController *)self)) &&
            LC32ObjectUsesGuestClass(self) &&
            !((UIViewController *)self).parentViewController &&
            (LC32UIKitFixedLandscapePhoneScreen(&bounds, &applicationFrame) ||
             LC32UIKitClassicIPadScreen(&bounds, &applicationFrame))) {
        const SEL fullScreen = NSSelectorFromString(@"wantsFullScreenLayout");
        const bool wantsFullScreen = [self respondsToSelector:fullScreen] &&
            ((BOOL (*)(id, SEL))objc_msgSend)(self, fullScreen);
        return wantsFullScreen ? bounds : applicationFrame;
    }
    return LC32OriginalDefaultInitialViewFrame(self, _cmd);
}

/* Leaving the app, iPadOS shrinks the scene for the app switcher's snapshot
 * (639x1366 on a 12.9-inch iPad held upright) and gives the size back on
 * return. A rootless classic-iPad window that UIKit leaves at its full size
 * (N.O.V.A. 2 HD) no longer matched the shrunk scene, so its content scale
 * was dropped, and nothing fitted it again on return because the window
 * itself never changed size: the game came back as an unscaled 768x1024
 * corner of the screen. Fit the game's windows again once it is active.
 * LC32_CLASSIC_IPAD_KEEP_SIDE=0 turns this off with the rest of the
 * leave-and-return handling (LegacyRotation.mm). */
static void LC32RefitClassicIPadWindowsAfterReturn(void) {
    static const bool disabled = [] {
        const char *value = getenv("LC32_CLASSIC_IPAD_KEEP_SIDE");
        return value && value[0] == '0';
    }();
    if(disabled || !LC32GuestUsesClassicIPadScreen()) return;
    for(int64_t delay : {(int64_t)0, (int64_t)500}) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                delay * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
            for(UIScene *scene in
                    UIApplication.sharedApplication.connectedScenes) {
                if(![scene isKindOfClass:UIWindowScene.class]) continue;
                for(UIWindow *window in ((UIWindowScene *)scene).windows)
                    LC32UIKitFitClassicIPadWindow(window);
            }
        });
    }
}

@interface UIWindow (LC32LegacyRootViewController)
- (void)lc32_makeKeyAndVisible;
+ (void)lc32_applicationDidBecomeActive:(NSNotification *)notification;
@end

/* A game that shows its own overlay over a movie (Starfront's intro
 * subtitles and Skip button) adds it to the window once the movie plays.
 * iOS 4 had already put the presented movie view in the window by then;
 * current UIKit is often still animating the presentation and adds the
 * movie view to the window when that ends, on top of the overlay, which
 * then can be neither seen nor tapped. Mark views the game adds while a
 * movie is being presented and raise them over it afterwards. */
extern "C" bool LC32UIKitMoviePresentationInProgress(void);
const void *LC32AddedDuringMoviePresentationKey =
    &LC32AddedDuringMoviePresentationKey;

/* UIKit's legacy presentation animates the movie controller's view inside
 * a UITransitionView in the window. */
static bool LC32WindowIsPresentingMovie(UIWindow *window) {
    static Class transitionClass = NSClassFromString(@"UITransitionView");
    for(UIView *view in LC32NativeViewSubviews(window)) {
        if(!transitionClass || ![view isKindOfClass:transitionClass]) continue;
        for(UIView *child in LC32NativeViewSubviews(view)) {
            UIResponder *next = child.nextResponder;
            if([next isKindOfClass:UIViewController.class] &&
                    LC32ControllerIsMoviePlayer((UIViewController *)next))
                return true;
        }
    }
    return false;
}

static void LC32NoteWindowSubviewAddedDuringMoviePresentation(
        UIWindow *window, UIView *subview) {
    if(!window.guest_selfOrNull || !subview.guest_selfOrNull ||
            [subview.nextResponder isKindOfClass:UIViewController.class] ||
            !(LC32UIKitMoviePresentationInProgress() ||
              LC32WindowIsPresentingMovie(window))) return;
    objc_setAssociatedObject(subview, LC32AddedDuringMoviePresentationKey,
        @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

static void LC32RaiseOverlaysAbovePresentedMovie(UIView *toView) {
    UIWindow *window = LC32NativeViewWindow(toView);
    UIResponder *next = toView.nextResponder;
    if(!window || LC32NativeViewSuperview(toView) != window ||
            ![next isKindOfClass:UIViewController.class] ||
            !LC32ControllerIsMoviePlayer((UIViewController *)next)) return;
    NSArray<UIView *> *subviews = [LC32NativeViewSubviews(window) copy];
    const NSUInteger movieIndex = [subviews indexOfObjectIdenticalTo:toView];
    for(NSUInteger i = 0; i < movieIndex; i++) {
        UIView *view = subviews[i];
        if(!objc_getAssociatedObject(view,
                LC32AddedDuringMoviePresentationKey)) continue;
        objc_setAssociatedObject(view, LC32AddedDuringMoviePresentationKey,
            nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [window bringSubviewToFront:view];
        fprintf(stderr, "LC32: %s added during the movie's presentation "
            "raised above the movie\n", object_getClassName(view));
    }
#if !__has_feature(objc_arc)
    [subviews release];
#endif
}

/* Games add loading/overlay views straight to the window at any time
 * (Zenonia 5's LoadingView); fit them to a landscape canvas as they arrive. */
static void LC32WindowDidAddSubview(id self, SEL _cmd, UIView *subview) {
    struct objc_super superInfo = {self, UIView.class};
    ((void (*)(struct objc_super *, SEL, UIView *))objc_msgSendSuper)(
        &superInfo, _cmd, subview);
    UIWindow *window = (UIWindow *)self;
    LC32NoteWindowSubviewAddedDuringMoviePresentation(window, subview);
    if(!window.guest_selfOrNull ||
            !LC32GuestUsesFixedLandscapePhoneCanvas()) return;
    LC32LegacyIPadContainerController *container =
        LC32LegacyContainerForWindow(window);
    if(!container || subview == container.viewIfLoaded) return;
    LC32ScheduleLegacyCanvasSiblingFit(container);
}

static LC32LegacyIPadContainerController *LC32LegacyContainerForCanvasChild(
        UIView *view) {
    UIView *canvas = LC32NativeViewSuperview(view);
    if(![canvas isKindOfClass:LC32LegacyCanvasWrapperView.class]) return nil;
    LC32LegacyIPadContainerController *container =
        LC32LegacyContainerForWindow(LC32NativeViewWindow(view));
    if(!container) {
        /* Before makeKeyAndVisible attaches the container's view to the
         * window, view.window is still nil; walk up from _canvasView to its
         * owning container controller. */
        UIView *wrapper = LC32NativeViewSuperview(canvas);
        if([wrapper isKindOfClass:LC32LegacyCanvasWrapperView.class]) {
            UIResponder *responder = wrapper.nextResponder;
            if([responder isKindOfClass:
                    LC32LegacyIPadContainerController.class]) {
                container = (LC32LegacyIPadContainerController *)responder;
            }
        }
    }
    return container;
}

/* A guest frame on the canvas root is in the old portrait window's
 * coordinates; see -[LC32LegacyIPadContainerController applyGuestRootFrame:]. */
static void (*LC32OriginalViewSetFrame)(id, SEL, CGRect);

static void LC32ViewSetFrame(id self, SEL _cmd, CGRect frame) {
    UIView *view = (UIView *)self;
    if(frame.size.height > frame.size.width) {
        LC32LegacyIPadContainerController *container =
            LC32LegacyContainerForCanvasChild(view);
        if([container isGuestContentView:view] &&
                [container applyGuestRootFrame:frame]) {
            return;
        }
    }
    LC32OriginalViewSetFrame(self, _cmd, frame);
}

/* GuestSelectorHooks.mm, for guest reads of -[UIView frame]. */
extern "C" bool LC32UIKitGuestViewFrameInPortraitWindow(
        UIView *view, CGRect nativeFrame, CGRect *outFrame) {
    if(!pthread_main_np() || !view || !outFrame ||
            !LC32GuestUsesFixedLandscapePhoneCanvas()) {
        return false;
    }
    LC32LegacyIPadContainerController *container =
        LC32LegacyContainerForCanvasChild(view);
    return [container isGuestContentView:view] &&
        [container guestRootFrameFromNativeFrame:nativeFrame outFrame:outFrame];
}

/* LegacyRotation.mm: report a sideways start to this controller as a turn from
 * portrait. Unity 3 reallocates its GL surface in didRotate only when the turn
 * went between portrait and landscape. On the classic iPad screen the first
 * surface can be portrait although the scene is landscape: the engine sizes it
 * from -interfaceOrientation before its window is shown, which can still
 * answer portrait then, and UIKit turns the view without a callback when the
 * window appears. WWE Rumblers then showed its 768x1024 surface stretched over
 * the landscape screen. A surface that was landscape already is only made
 * again. LC32_UNITY_VIEW_TURN=0 turns this off too. */
extern "C" bool LC32UIKitReportsLaunchTurnFromPortrait(
        UIViewController *controller) {
    if(LC32GameProfileUnityViewTurn()) return true;
    if(!LC32AllowsAutomaticUnityViewTurn() ||
            !LC32IsUnityViewController(controller)) {
        return false;
    }
    if(LC32GuestUsesClassicIPadScreen()) return true;
    if(!LC32GuestUsesFixedLandscapePhoneCanvas()) return false;
    using ParentGetter = UIViewController *(*)(id, SEL);
    static ParentGetter nativeParent = reinterpret_cast<ParentGetter>(
        class_getMethodImplementation(
            UIViewController.class, @selector(parentViewController)));
    UIViewController *parent = controller
        ? nativeParent(controller, @selector(parentViewController)) : nil;
    return [parent isKindOfClass:LC32LegacyIPadContainerController.class] &&
        ((LC32LegacyIPadContainerController *)parent).geometryMode ==
            LC32LegacyIPadGeometryModePreservePhoneLandscapeCanvas;
}

/* GuestSelectorHooks.mm, after a guest -setTransform: on any view. */
extern "C" void LC32UIKitDidSetGuestTransform(id object) {
    if(!pthread_main_np()) return;
    UIView *view = (UIView *)object;
    UIWindow *window = LC32NativeViewWindow(view);
    if(window && LC32WindowUsesRootlessPhoneCanvas(window)) {
        CALayer *layer = LC32NativeViewLayer(view);
        static Class eaglLayerClass = NSClassFromString(@"CAEAGLLayer");
        if((eaglLayerClass && [layer isKindOfClass:eaglLayerClass]) ||
                (LC32NativeViewSuperview(view) == window &&
                 LC32LegacyLayerIsQuarterTurnedPortraitCanvas(layer))) {
            LC32ScheduleRootlessWindowLayerLayout(window);
        }
    }
    if(!LC32GameProfileUnityViewTurn() && !LC32AllowsAutomaticUnityViewTurn())
        return;
    UIView *canvas = LC32NativeViewSuperview(view);
    if(![canvas isKindOfClass:LC32LegacyCanvasWrapperView.class]) return;
    LC32LegacyIPadContainerController *container =
        LC32LegacyContainerForWindow(LC32NativeViewWindow(view));
    if(!container) {
        /* Unity 3.5's OrientView turns its EAGLView right after
         * setRootViewController:, before makeKeyAndVisible attaches the
         * container's view to the window (so view.window is still nil). */
        UIView *wrapper = LC32NativeViewSuperview(canvas);
        if([wrapper isKindOfClass:LC32LegacyCanvasWrapperView.class]) {
            UIResponder *responder = wrapper.nextResponder;
            if([responder isKindOfClass:
                    LC32LegacyIPadContainerController.class]) {
                container = (LC32LegacyIPadContainerController *)responder;
            }
        }
    }
    if([container isGuestContentView:view] &&
            LC32UIKitReplacesUnityViewTurn(container)) {
        [container dropGuestRootQuarterTurn];
    }
}

static void (*LC32OriginalWindowAddSubview)(id, SEL, UIView *);
static void (*LC32OriginalWindowWillRemoveSubview)(id, SEL, UIView *);

static void LC32WindowWillRemoveSubview(id self, SEL _cmd, UIView *subview) {
    LC32OriginalWindowWillRemoveSubview(self, _cmd, subview);
    LC32MaybeReleaseAdoptedMovieRoot((UIWindow *)self, subview);
}

/* DOOM Resurrection's MainWindow.nib has a visible window and, apart from it,
 * a controller whose view is the GL view. Its launch method adds that view to
 * the window and allocates the drawable right there, before the postponed
 * adoption (see lc32_makeKeyAndVisible) can fit the view to the canvas. By
 * then UIKit has sized the view twice: -autoresizeArchivedView made it as
 * large as the native screen, and -addSubview: grew the still 320x480 nib
 * window to the scene, which added the difference again through the view's
 * flexible autoresizing (466x1224 on a 393x852 phone). The game never
 * reallocates and always draws into 320x480, so the picture came out squeezed
 * into a corner of the canvas. On iPhone OS that view was 320x480 throughout;
 * give it the size adoption will keep before the game can measure it. Nothing
 * is laid out here, for the reason adoption was postponed.
 *
 * iOS 6+ landscape-only GL roots are turned by adoption instead; see
 * LC32NibGLRootNeedsGuestInitialFrame. */
static char LC32PostponedNibAdoptionKey;
/* Set once the launch delegate returned and the postponed adoption ran. */
static bool LC32PostponedNibAdoptionDone;

static UIViewController *LC32PostponedNibGLRootOwner(UIView *view) {
    // The native getter: the guest must not run before UIKit adds the view.
    using NextResponder = UIResponder *(*)(id, SEL);
    static NextResponder nextResponder = reinterpret_cast<NextResponder>(
        class_getMethodImplementation(UIView.class, @selector(nextResponder)));
    UIResponder *next = nextResponder(view, @selector(nextResponder));
    UIView *rootView = nil;
    if(![next isKindOfClass:UIViewController.class] ||
            !LC32NativeViewIfLoaded((UIViewController *)next, &rootView) ||
            rootView != view) return nil;
    return (UIViewController *)next;
}

static bool LC32IsPostponedNibGLRoot(UIWindow *window, UIView *view) {
    if(!view || LC32PostponedNibAdoptionDone || !objc_getAssociatedObject(
                window, &LC32PostponedNibAdoptionKey) ||
            !LC32GuestUsesFixedLandscapePhoneCanvas() ||
            LC32GetGuestExecutableSDKVersion() >= 0x60000 ||
            LC32NativeWindowRootViewController(window)) return false;
    static Class eaglLayerClass = NSClassFromString(@"CAEAGLLayer");
    if(![LC32NativeViewLayer(view) isKindOfClass:eaglLayerClass] ||
            !LC32TransformNearlyEquals(LC32NativeViewTransform(view),
                                       CGAffineTransformIdentity)) return false;
    UIViewController *controller = LC32PostponedNibGLRootOwner(view);
    if(!controller ||
            !LC32WindowNeedsImmediateLegacyPhoneCanvas(
                window, controller)) return false;
    /* Any other size is the game's own choice. */
    const CGSize size = LC32NativeViewBounds(view).size;
    if(CGSizeEqualToSize(size, CGSizeMake(LC32GuestPhoneCanvasShortEdge(),
                                          LC32GuestPhoneCanvasLongEdge())))
        return true;
    return LC32OriginalDefaultInitialViewFrame && CGSizeEqualToSize(size,
        LC32OriginalDefaultInitialViewFrame(
            controller, NSSelectorFromString(@"_defaultInitialViewFrame")).size);
}

static void LC32FitPostponedNibGLRoot(UIWindow *window, UIView *view) {
    UIViewController *controller = LC32PostponedNibGLRootOwner(view);
    const bool turnsLandscape =
        (LC32GameProfileLandscapeGLRoot() &&
         !(LC32GuestInterfacePolicy().declaredOrientations &
           (UIInterfaceOrientationMaskPortrait |
            UIInterfaceOrientationMaskPortraitUpsideDown))) ||
        (controller && LC32LegacyGLRootTurnsLandscape(
            controller, view, /*cacheRefusal=*/false));
    const CGSize canvas = turnsLandscape
        ? CGSizeMake(LC32GuestPhoneCanvasLongEdge(),
                     LC32GuestPhoneCanvasShortEdge())
        : CGSizeMake(LC32GuestPhoneCanvasShortEdge(),
                     LC32GuestPhoneCanvasLongEdge());
    const CGSize size = LC32NativeViewBounds(view).size;
    if(LC32NativeViewSuperview(view) != window ||
            CGSizeEqualToSize(size, canvas)) return;
    LC32NativeSetViewBounds(view,
        CGRectMake(0, 0, canvas.width, canvas.height));
    LC32NativeSetViewCenter(view,
        CGPointMake(canvas.width * 0.5, canvas.height * 0.5));
    fprintf(stderr, "LC32: main-nib GL root %s kept at %.0fx%.0f "
        "(UIKit made it %.0fx%.0f)\n", object_getClassName(view),
        canvas.width, canvas.height, size.width, size.height);
}

static char LC32PendingWindowAddKey;
static std::atomic<uint64_t> LC32NextPendingWindowAddToken{0};
static std::atomic<uint32_t> LC32PendingWindowAddCount{0};
static std::mutex LC32PendingWindowAddMutex;
static thread_local bool LC32SuppressPendingWindowAddCancel = false;

extern "C" bool LC32UIKitSetSuppressPendingWindowAddCancel(bool suppress) {
    const bool previous = LC32SuppressPendingWindowAddCancel;
    LC32SuppressPendingWindowAddCancel = suppress;
    return previous;
}

/* Cancels any queued off-main -[UIWindow addSubview:] for subview and returns
 * the target window if one was still pending (used by LegacyMoviePlayer.mm's
 * off-main -removeFromSuperview hook so a quick add+remove cannot leave the
 * movie view attached). */
extern "C" UIWindow *LC32UIKitTakePendingWindowAdd(UIView *subview) {
    if(!subview ||
            LC32PendingWindowAddCount.load(std::memory_order_acquire) == 0)
        return nil;
    NSArray *pending = nil;
    {
        std::lock_guard<std::mutex> lock(LC32PendingWindowAddMutex);
        pending = objc_getAssociatedObject(subview, &LC32PendingWindowAddKey);
        if(pending) {
#if !__has_feature(objc_arc)
            [pending retain];
#endif
            objc_setAssociatedObject(subview, &LC32PendingWindowAddKey, nil,
                OBJC_ASSOCIATION_RETAIN);
            LC32PendingWindowAddCount.fetch_sub(1, std::memory_order_release);
        }
    }
    if(!pending) return nil;
    UIWindow *window = pending.count >= 2 ? (UIWindow *)pending[1] : nil;
    UIWindow *result = [window isKindOfClass:UIWindow.class] ? window : nil;
#if !__has_feature(objc_arc)
    if(result) [[result retain] autorelease];
    [pending release];
#endif
    return result;
}

static void (*LC32OriginalViewRemoveFromSuperview)(id, SEL);

static void LC32ViewRemoveFromSuperview(id self, SEL _cmd) {
    if(!LC32SuppressPendingWindowAddCancel &&
            LC32PendingWindowAddCount.load(std::memory_order_acquire) != 0) {
        (void)LC32UIKitTakePendingWindowAdd((UIView *)self);
    }
    LC32OriginalViewRemoveFromSuperview(self, _cmd);
}

static void LC32WindowAddSubviewOnMain(id self, SEL _cmd, UIView *subview) {
    UIWindow *window = (UIWindow *)self;
    LC32LegacyIPadContainerController *container =
        window.guest_selfOrNull && LC32GuestUsesFixedLandscapePhoneCanvas()
            ? LC32LegacyContainerForWindow(window) : nil;
    if([container restoreGuestContentView:subview]) return;
    const bool postponedNib = !LC32PostponedNibAdoptionDone &&
        objc_getAssociatedObject(window, &LC32PostponedNibAdoptionKey) &&
        !LC32NativeWindowRootViewController(window);
    if(postponedNib) {
        LC32PreserveRootlessRendererAutoresizing(window, true);
    }
    const bool nibGLRoot = LC32IsPostponedNibGLRoot(window, subview);
    LC32OriginalWindowAddSubview(self, _cmd, subview);
    if(nibGLRoot) {
        LC32FitPostponedNibGLRoot(window, subview);
    } else if(postponedNib && LC32GuestUsesClassicIPadScreen()) {
        LC32RotateClassicIPadGLRootAtLaunch(window, false);
    }
}

/* Legacy games that drive their render loop on a background thread (e.g.
 * Gameloft's Brothers in Arms -[MoviePlayer initWithFile:]) call
 * -[UIWindow addSubview:] with a UIViewController's view off-main. Modern
 * UIKit asserts main thread in -[_UIAfterCACommitQueue _enqueueCommitResponse:
 * forPhase:] during -[UIViewController viewDidMoveToWindow:
 * shouldAppearOrDisappear:]. Hop off-main guest window subview insertions to
 * the main queue with a generation token so a subsequent on-main add or
 * -removeFromSuperview supersedes the queued insert cleanly. */
static void LC32WindowAddSubview(id self, SEL _cmd, UIView *subview) {
    UIWindow *window = (UIWindow *)self;
    if(!pthread_main_np()) {
        if(!subview || !window.guest_selfOrNull) {
            LC32OriginalWindowAddSubview(self, _cmd, subview);
            return;
        }
        const uint64_t token = ++LC32NextPendingWindowAddToken;
        @autoreleasepool {
            NSArray *entry = @[@(token), window];
            std::lock_guard<std::mutex> lock(LC32PendingWindowAddMutex);
            if(!objc_getAssociatedObject(subview, &LC32PendingWindowAddKey)) {
                LC32PendingWindowAddCount.fetch_add(
                    1, std::memory_order_release);
            }
            objc_setAssociatedObject(subview, &LC32PendingWindowAddKey, entry,
                OBJC_ASSOCIATION_RETAIN);
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            bool active = false;
            {
                std::lock_guard<std::mutex> lock(LC32PendingWindowAddMutex);
                NSArray *current = objc_getAssociatedObject(
                    subview, &LC32PendingWindowAddKey);
                active = current && current.count >= 1 &&
                    [current[0] unsignedLongLongValue] == token;
            }
            if(!active) return;
            LC32WindowAddSubviewOnMain(window, _cmd, subview);
            {
                std::lock_guard<std::mutex> lock(LC32PendingWindowAddMutex);
                NSArray *current = objc_getAssociatedObject(
                    subview, &LC32PendingWindowAddKey);
                if(current && current.count >= 1 &&
                        [current[0] unsignedLongLongValue] == token) {
                    objc_setAssociatedObject(subview, &LC32PendingWindowAddKey,
                        nil, OBJC_ASSOCIATION_RETAIN);
                    LC32PendingWindowAddCount.fetch_sub(
                        1, std::memory_order_release);
                }
            }
        });
        return;
    }
    if(subview) (void)LC32UIKitTakePendingWindowAdd(subview);
    LC32WindowAddSubviewOnMain(self, _cmd, subview);
}

/* Tapsonic builds its gameplay EAGLView with -initWithCoder:nil. Old UIKit
 * decoded only the keys present, so a nil coder gave a default view. Modern
 * -[UIView initWithCoder:] applies a "decoded" all-zero transform, which
 * collapses the view to nothing (black screen). Treat a nil coder like
 * -initWithFrame:CGRectZero, using UIView's own initializer so a subclass
 * initWithFrame: override does not run twice. */
static id (*LC32OriginalViewInitWithCoder)(id, SEL, NSCoder *);

static id LC32ViewInitWithCoder(id self, SEL _cmd, NSCoder *coder) {
    if(coder) return LC32OriginalViewInitWithCoder(self, _cmd, coder);
    using InitWithFrame = id (*)(id, SEL, CGRect);
    static InitWithFrame initWithFrame = reinterpret_cast<InitWithFrame>(
        method_getImplementation(class_getInstanceMethod(
            UIView.class, @selector(initWithFrame:))));
    return initWithFrame(self, @selector(initWithFrame:), CGRectZero);
}

@interface UIView (LC32NilCoder)
@end

@implementation UIView (LC32NilCoder)
+ (void)load {
    Method method = class_getInstanceMethod(UIView.class,
                                            @selector(initWithCoder:));
    if(method) {
        LC32OriginalViewInitWithCoder = (id (*)(id, SEL, NSCoder *))
            method_setImplementation(method, (IMP)LC32ViewInitWithCoder);
    }
}
@end

@implementation UIWindow (LC32LegacyRootViewController)

+ (void)load {
    if(!LC32UIKitLegacyCompatibilityEnabled() &&
            !LC32NativeLegacyRotationEnabled()) return;
    class_addMethod(self, @selector(didAddSubview:),
        (IMP)LC32WindowDidAddSubview, "v@:@");
    LC32OriginalWindowAddSubview = (void (*)(id, SEL, UIView *))
        method_getImplementation(class_getInstanceMethod(
            self, @selector(addSubview:)));
    class_replaceMethod(self, @selector(addSubview:),
        (IMP)LC32WindowAddSubview, "v@:@");
    LC32OriginalWindowWillRemoveSubview = (void (*)(id, SEL, UIView *))
        method_getImplementation(class_getInstanceMethod(
            self, @selector(willRemoveSubview:)));
    class_replaceMethod(self, @selector(willRemoveSubview:),
        (IMP)LC32WindowWillRemoveSubview, "v@:@");
    Method viewSetFrame = class_getInstanceMethod(UIView.class,
                                                  @selector(setFrame:));
    if(viewSetFrame) {
        LC32OriginalViewSetFrame = (void (*)(id, SEL, CGRect))
            method_setImplementation(viewSetFrame, (IMP)LC32ViewSetFrame);
    }
    Method viewRemoveFromSuperview = class_getInstanceMethod(
        UIView.class, @selector(removeFromSuperview));
    if(viewRemoveFromSuperview) {
        LC32OriginalViewRemoveFromSuperview = (void (*)(id, SEL))
            method_setImplementation(viewRemoveFromSuperview,
                                     (IMP)LC32ViewRemoveFromSuperview);
    }
    Method original = class_getInstanceMethod(self,
                                               @selector(makeKeyAndVisible));
    Method compatibility = class_getInstanceMethod(
        self, @selector(lc32_makeKeyAndVisible));
    if(original && compatibility) {
        method_exchangeImplementations(original, compatibility);
    }
    Method loadMainInterface = class_getInstanceMethod(UIApplication.class,
        NSSelectorFromString(@"_loadMainInterfaceFile"));
    if(loadMainInterface) {
        LC32OriginalLoadMainInterfaceFile = (void (*)(id, SEL))
            method_setImplementation(loadMainInterface,
                                     (IMP)LC32LoadMainInterfaceFile);
    }
    Method defaultInitialViewFrame = class_getInstanceMethod(
        UIViewController.class,
        NSSelectorFromString(@"_defaultInitialViewFrame"));
    if(defaultInitialViewFrame) {
        LC32OriginalDefaultInitialViewFrame = (CGRect (*)(id, SEL))
            method_setImplementation(defaultInitialViewFrame,
                                     (IMP)LC32DefaultInitialViewFrame);
    }
    [NSNotificationCenter.defaultCenter addObserver:self
        selector:@selector(lc32_applicationDidBecomeActive:)
        name:UIApplicationDidBecomeActiveNotification
        object:nil];
}

+ (void)lc32_applicationDidBecomeActive:(NSNotification *)notification {
    LC32RefitClassicIPadWindowsAfterReturn();
    if(!LC32UIKitLegacyCompatibilityEnabled() &&
            !LC32UIKitNativeFixedPhoneCanvasEnabled()) return;
    UIApplication *application =
        [notification.object isKindOfClass:UIApplication.class]
            ? (UIApplication *)notification.object
            : UIApplication.sharedApplication;
    dispatch_async(dispatch_get_main_queue(), ^{
        LC32AdoptLegacyPhoneCanvases(application);
    });
}

- (void)lc32_makeKeyAndVisible {
    LC32LogFullScreenRootlessState(self, "makeKey");
    for(double delay : {1.0, 4.0, 10.0}) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                (int64_t)(delay * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            LC32LogFullScreenRootlessState(self, "settled");
        });
    }
    if(!LC32UIKitLegacyCompatibilityEnabled() &&
            !LC32UIKitLegacyIPadCanvasEnabled() &&
            !LC32UIKitNativeFixedPhoneCanvasEnabled()) {
        if(LC32GuestUsesFixedPortraitPhoneCanvas()) {
            LC32FitPortraitPhoneCanvasWindow(self);
        }
        [self lc32_makeKeyAndVisible];
        if(LC32GuestUsesFixedPortraitPhoneCanvas()) {
            LC32FitPortraitPhoneCanvasWindow(self);
            LC32WatchPortraitPhoneCanvasWindow(self);
            if(!LC32MainInterfaceLoadDepth) {
                LC32RotatePortraitPhoneCanvasGLRootAtLaunch(self);
            }
            /* The renderer and root view may be added or resized after
             * this call; UIKit can also re-size a rooted window once. */
            for(double delay : {0.0, 0.5, 2.0}) {
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                        (int64_t)(delay * NSEC_PER_SEC)),
                    dispatch_get_main_queue(), ^{
                        /* A rootless canvas window (Modern Conflict's
                         * OpenKODE EAGL window) draws its landscape picture
                         * into the portrait canvas itself. Keep the scene
                         * portrait here: the startup-complete pass that
                         * installs the anchor for rootless windows never
                         * runs for games whose frame loop pumps a nested run
                         * loop from a timer, so the scene turned with an
                         * unlocked phone and showed the canvas sideways. */
                        if(self.isKeyWindow)
                            LC32RestoreLegacyPortraitScene(self);
                        LC32FitPortraitPhoneCanvasWindow(self);
                        LC32RotatePortraitPhoneCanvasController(self);
                    });
            }
            return;
        }
        if(LC32GuestUsesClassicIPadScreen()) {
            if(!LC32MainInterfaceLoadDepth) {
                LC32RotateClassicIPadGLRootAtLaunch(self);
            } else {
                objc_setAssociatedObject(self, &LC32PostponedNibAdoptionKey,
                                         @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            }
        }
        LC32WatchFullScreenRootlessWindow(self);
        // The renderer's view may be added right after this call.
        dispatch_async(dispatch_get_main_queue(), ^{
            LC32FitFullScreenRootlessWindow(self);
        });
        return;
    }
    /* Installing a native root lays the window out synchronously
     * (window:setupWithInterfaceOrientation: -> layoutIfNeeded). iOS 3/4
     * laid out a main-nib window only after the launch delegate returned,
     * and games such as Star Battalion render from -layoutSubviews using
     * state created in that delegate. The DidFinishLaunching observer adopts
     * the root instead. */
    if(!LC32MainInterfaceLoadDepth) {
        LC32AdoptLegacyRootViewController(self);
    } else {
        objc_setAssociatedObject(self, &LC32PostponedNibAdoptionKey, @YES,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    [self lc32_makeKeyAndVisible];
    /* UIWindowScene geometry is authoritative only after makeKeyAndVisible.
     * Refit the virtual child canvas against that settled viewport without
     * changing guest-visible UIWindow bounds. */
    LC32ApplyLegacyWindowPolicy(self);
    LC32ScaleLegacyIPadWindow(self);
    dispatch_async(dispatch_get_main_queue(), ^{
        LC32ScaleLegacyIPadWindow(self);
    });
}

@end

#else // !LC32_UIKIT_COMPATIBILITY

extern "C" UIWindow *LC32UIKitTakePendingWindowAdd(UIView *subview) {
    (void)subview;
    return nil;
}

extern "C" bool LC32UIKitSetSuppressPendingWindowAddCancel(bool suppress) {
    (void)suppress;
    return false;
}

#endif // LC32_UIKIT_COMPATIBILITY

/*
 * Sentinel returned to the guest UIApplicationMain shim when the host run
 * loop was interrupted by a guest-debugger all-stop. The guest shim loops
 * back and re-enters this function, which then drives the run loop directly
 * (the app object and delegate already exist). Keep the value in sync with
 * GuestFrameworks/UIKit/UIKit.m.
 */
static const int LC32UIKITRunLoopDebuggerStop = 0x1C32DEAD;

/*
 * The guest debugger can request an all-stop (worker crash, ^C, breakpoint)
 * while the guest main thread is parked inside the host UIApplicationMain run
 * loop. That blocking mach_msg lives in CoreFoundation and is not tracked by
 * the coordinator's debuggerMachCalls, so it cannot be aborted like a guest
 * SVC wait. GSEventRunModal(0) also loops forever, so CFRunLoopStop alone
 * cannot make UIApplicationMain return. Instead the notifier below wakes the
 * main run loop and its armed block unwinds the run loop via a caught
 * Objective-C exception, returning control to the guest JIT so the stop
 * reply is delivered. Once the debugger resumes, the guest shim re-enters
 * this function and LC32RunDebuggerAwareMainRunLoop drives the run loop
 * directly with a poll, avoiding any further unwinding.
 */
@interface LC32DebuggerStopException : NSException
@end
@implementation LC32DebuggerStopException
@end

/* Non-zero only while UIApplicationMain's own run loop is executing, so the
 * notifier block only unwinds (throws) inside the @try below. */
static bool LC32RunLoopExceptionArmed = false;

static void LC32DebuggerStopRunLoopBlock(void) {
    if((LC32DebuggerAllStopRequested() ||
            LC32DebuggerSessionUnwindRequested()) &&
            LC32RunLoopExceptionArmed) {
        @throw [LC32DebuggerStopException
            exceptionWithName:@"LC32DebuggerStopException"
                       reason:@"Guest debugger requested an all-stop"
                     userInfo:nil];
    }
}

static void LC32DebuggerStopRunLoopNotify(void) {
    CFRunLoopRef runLoop = CFRunLoopGetMain();
    CFRunLoopPerformBlock(runLoop, kCFRunLoopCommonModes, ^{
        LC32DebuggerStopRunLoopBlock();
    });
    CFRunLoopWakeUp(runLoop);
}

static int LC32RunDebuggerAwareMainRunLoop(void) {
    /* Re-entry after a debugger stop: the app object and delegate already
     * exist, so drive the run loop directly. The short timeout bounds stop
     * latency even if the wake-up is missed. */
    for(;;) {
        CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.1, false);
        if(LC32DebuggerAllStopRequested() ||
                LC32DebuggerSessionUnwindRequested()) {
            return LC32UIKITRunLoopDebuggerStop;
        }
    }
}

__BEGIN_DECLS

void LC32_UIKit_UIAccessibilityPostNotification(
        u32 notificationValue, u32 argumentLow, u32 sp) {
    const u32 argumentHigh =
        Dynarmic_current_user_callbacks()->MemoryRead32(sp);
    id argument = reinterpret_cast<id>(static_cast<uintptr_t>(
        argumentLow | (static_cast<u64>(argumentHigh) << 32)));
    UIAccessibilityPostNotification(
        (UIAccessibilityNotifications)notificationValue, argument);
}

static float LC32UIKitFloatFromBits(u32 bits) {
    float value;
    memcpy(&value, &bits, sizeof(value));
    return value;
}

static id LC32UIKitObjectFromWords(u32 low, u32 high) {
    return reinterpret_cast<id>(static_cast<uintptr_t>(
        low | (static_cast<u64>(high) << 32)));
}

u32 LC32_UIKit_UIAccessibilityConvertFrameToScreenCoordinates(
        u32 guestResult, u32 xBits, u32 sp) {
    if(!guestResult || guestResult > UINT32_MAX - 15) return 0;

    const u32 yBits =
        Dynarmic_current_user_callbacks()->MemoryRead32(sp);
    const u32 widthBits =
        Dynarmic_current_user_callbacks()->MemoryRead32(sp + 4);
    const u32 heightBits =
        Dynarmic_current_user_callbacks()->MemoryRead32(sp + 8);
    UIView *view = LC32UIKitObjectFromWords(
        Dynarmic_current_user_callbacks()->MemoryRead32(sp + 12),
        Dynarmic_current_user_callbacks()->MemoryRead32(sp + 16));
    if(!view) return 0;

    const CGRect result = UIAccessibilityConvertFrameToScreenCoordinates(
        CGRectMake(LC32UIKitFloatFromBits(xBits),
            LC32UIKitFloatFromBits(yBits),
            LC32UIKitFloatFromBits(widthBits),
            LC32UIKitFloatFromBits(heightBits)),
        view);
    const struct {
        float x;
        float y;
        float width;
        float height;
    } guestRect = {
        static_cast<float>(result.origin.x),
        static_cast<float>(result.origin.y),
        static_cast<float>(result.size.width),
        static_cast<float>(result.size.height),
    };
    return Dynarmic_mem_1write(guestResult, sizeof(guestRect),
        const_cast<char *>(reinterpret_cast<const char *>(&guestRect))) == 0;
}

u32 LC32_UIKit_UIAccessibilityConvertPathToScreenCoordinates(
        u32 pathLow, u32 pathHigh, u32 sp) {
    UIBezierPath *path = LC32UIKitObjectFromWords(pathLow, pathHigh);
    UIView *view = LC32UIKitObjectFromWords(
        Dynarmic_current_user_callbacks()->MemoryRead32(sp),
        Dynarmic_current_user_callbacks()->MemoryRead32(sp + 4));
    if(!path || !view) return 0;
    UIBezierPath *result =
        UIAccessibilityConvertPathToScreenCoordinates(path, view);
    return result ? result.guest_self : 0;
}

u32 LC32_UIKit_UIAccessibilityFocusedElement(
        u32 identifierLow, u32 identifierHigh, u32) {
    NSString *identifier =
        LC32UIKitObjectFromWords(identifierLow, identifierHigh);
    id element = UIAccessibilityFocusedElement(identifier);
    return element ? [element guest_self] : 0;
}

void LC32_UIKit_UIAccessibilityZoomFocusChanged(
        u32 type, u32 xBits, u32 sp) {
    const u32 yBits =
        Dynarmic_current_user_callbacks()->MemoryRead32(sp);
    const u32 widthBits =
        Dynarmic_current_user_callbacks()->MemoryRead32(sp + 4);
    const u32 heightBits =
        Dynarmic_current_user_callbacks()->MemoryRead32(sp + 8);
    UIView *view = LC32UIKitObjectFromWords(
        Dynarmic_current_user_callbacks()->MemoryRead32(sp + 12),
        Dynarmic_current_user_callbacks()->MemoryRead32(sp + 16));
    if(!view) return;
    UIAccessibilityZoomFocusChanged((UIAccessibilityZoomType)type,
        CGRectMake(LC32UIKitFloatFromBits(xBits),
            LC32UIKitFloatFromBits(yBits),
            LC32UIKitFloatFromBits(widthBits),
            LC32UIKitFloatFromBits(heightBits)),
        view);
}

u32 LC32_UIKit_UIGuidedAccessRestrictionStateForIdentifier(
        u32 identifierLow, u32 identifierHigh, u32) {
    NSString *identifier =
        LC32UIKitObjectFromWords(identifierLow, identifierHigh);
    return identifier
        ? (u32)UIGuidedAccessRestrictionStateForIdentifier(identifier)
        : (u32)UIGuidedAccessRestrictionStateAllow;
}

u32 LC32_UIKit_UIVideoAtPathIsCompatibleWithSavedPhotosAlbum(
        u32 pathLow, u32 pathHigh, u32) {
    NSString *path = LC32UIKitObjectFromWords(pathLow, pathHigh);
    return path && UIVideoAtPathIsCompatibleWithSavedPhotosAlbum(path);
}

int LC32_UIKit_UIApplicationMain(u32 r2, u32 r3, u32 sp) {
    static bool firstEntry = true;
    if(!firstEntry) {
        return LC32RunDebuggerAwareMainRunLoop();
    }
    firstEntry = false;
    LC32SealDeferredTextSegments();
    LC32Launch::EnterApplication();
#if LC32_UIKIT_COMPATIBILITY
    if(LC32UIKitLegacyCompatibilityEnabled() || LC32NativeLegacyRotationEnabled()) {
        LC32GuestOrientationStartupCallbackDepth = LC32GuestCallbackDepth();
        LC32GuestOrientationStartupComplete.store(false, std::memory_order_release);
    }
#endif

    int argc = r2;
    u32 guest_argv = r3;
    NSString *principalClassName = (id)Dynarmic_current_user_callbacks()->MemoryRead64(sp);
    NSString *delegateClassName = (id)Dynarmic_current_user_callbacks()->MemoryRead64(sp += 8);
    /* An app class sharing a native class's name is bridged under an alias. */
    principalClassName = LC32HostClassNameForGuestClassName(principalClassName);
    delegateClassName = LC32HostClassNameForGuestClassName(delegateClassName);

    NSLog(@"UIApplicationMain(%d, 0x%x, %@, %@)\n", argc, guest_argv, principalClassName, delegateClassName);
#if LC32_UIKIT_COMPATIBILITY
    static id launchObserver;
    if(LC32UIKitLegacyCompatibilityEnabled() || LC32NativeLegacyRotationEnabled()) {
        LC32LaunchAdoptionPending = true;
        launchObserver = [NSNotificationCenter.defaultCenter
            addObserverForName:UIApplicationDidFinishLaunchingNotification
                        object:nil
                         queue:nil
                    usingBlock:^(__unused NSNotification *notification) {
            LC32LaunchAdoptionPending = false;
            if(LC32UIKitLegacyCompatibilityEnabled() ||
                    LC32UIKitLegacyIPadCanvasEnabled() ||
                    LC32UIKitNativeFixedPhoneCanvasEnabled())
                LC32AdoptLegacyRootViewControllers();
            LC32PostponedNibAdoptionDone = true;
            LC32FinishGuestOrientationStartupAfterLaunch();
        }];
    }
    (void)launchObserver;
#endif
    char executableName[] = "exec";
    char *host_argv[] = {executableName, nullptr};

    if(!LC32DebuggerActive()) {
        return UIApplicationMain(
            argc, host_argv, principalClassName, delegateClassName);
    }

    LC32SetDebuggerStopRunLoopNotifier(
        LC32DebuggerStopRunLoopNotify);
    LC32RunLoopExceptionArmed = true;
    int result;
    @try {
        result = UIApplicationMain(
            argc, host_argv, principalClassName, delegateClassName);
    } @catch(LC32DebuggerStopException *exception) {
        LC32RunLoopExceptionArmed = false;
        fprintf(stderr,
            "LC32: host run loop interrupted by guest debugger stop\n");
        fflush(stderr);
        return LC32UIKITRunLoopDebuggerStop;
    }
    LC32RunLoopExceptionArmed = false;
    fprintf(stderr,
        "LC32: host UIApplicationMain returned %d\n", result);
    fflush(stderr);
    return result;
}

u32 LC32_UIKit_NSStringFromCGSize(u32 widthBits, u32 heightBits, u32) {
    float width;
    float height;
    memcpy(&width, &widthBits, sizeof(width));
    memcpy(&height, &heightBits, sizeof(height));
    return NSStringFromCGSize(CGSizeMake(width, height)).guest_self;
}

u32 LC32_UIKit_NSStringFromCGPoint(u32 xBits, u32 yBits, u32) {
    float x;
    float y;
    memcpy(&x, &xBits, sizeof(x));
    memcpy(&y, &yBits, sizeof(y));
    return NSStringFromCGPoint(CGPointMake(x, y)).guest_self;
}

u32 LC32_UIKit_CGSizeFromString(u32 stringLow, u32 stringHigh, u32 sp) {
    NSString *string = reinterpret_cast<NSString *>(
        static_cast<uintptr_t>(stringLow |
            (static_cast<u64>(stringHigh) << 32)));
    const u32 guestResult =
        Dynarmic_current_user_callbacks()->MemoryRead32(sp);
    if(!string || !guestResult || guestResult > UINT32_MAX - 7)
        return 0;

    const CGSize size = CGSizeFromString(string);
    const struct {
        float width;
        float height;
    } guestSize = {
        static_cast<float>(size.width),
        static_cast<float>(size.height),
    };
    return Dynarmic_mem_1write(guestResult, sizeof(guestSize),
        const_cast<char *>(reinterpret_cast<const char *>(&guestSize))) == 0;
}

u32 LC32_UIKit_CGRectFromString(u32 stringLow, u32 stringHigh, u32 sp) {
    NSString *string = reinterpret_cast<NSString *>(
        static_cast<uintptr_t>(stringLow |
            (static_cast<u64>(stringHigh) << 32)));
    const u32 guestResult =
        Dynarmic_current_user_callbacks()->MemoryRead32(sp);
    if(!string || !guestResult || guestResult > UINT32_MAX - 15)
        return 0;

    const CGRect rect = CGRectFromString(string);
    const struct {
        float x;
        float y;
        float width;
        float height;
    } guestRect = {
        static_cast<float>(rect.origin.x),
        static_cast<float>(rect.origin.y),
        static_cast<float>(rect.size.width),
        static_cast<float>(rect.size.height),
    };
    return Dynarmic_mem_1write(guestResult, sizeof(guestRect),
        const_cast<char *>(reinterpret_cast<const char *>(&guestRect))) == 0;
}

void LC32_UIKit_UIGraphicsBeginImageContext(
        u32 widthBits, u32 heightBits, u32) {
    float width;
    float height;
    memcpy(&width, &widthBits, sizeof(width));
    memcpy(&height, &heightBits, sizeof(height));
    UIGraphicsBeginImageContext(CGSizeMake(width, height));
}

void LC32_UIKit_UIGraphicsBeginImageContextWithOptions(
        u32 widthBits, u32 heightBits, u32 sp) {
    float width;
    float height;
    float scale;
    memcpy(&width, &widthBits, sizeof(width));
    memcpy(&height, &heightBits, sizeof(height));
    const BOOL opaque = Dynarmic_current_user_callbacks()->MemoryRead32(sp);
    const u32 scaleBits =
        Dynarmic_current_user_callbacks()->MemoryRead32(sp + sizeof(u32));
    memcpy(&scale, &scaleBits, sizeof(scale));
    UIGraphicsBeginImageContextWithOptions(
        CGSizeMake(width, height), opaque, scale);
}

void LC32_UIKit_UIGraphicsEndImageContext(u32, u32, u32) {
    LC32CoreGraphicsReleaseHostedMirror(UIGraphicsGetCurrentContext());
    UIGraphicsEndImageContext();
}

void LC32_UIKit_UIGraphicsPushContext(
        u32 contextLow, u32 contextHigh, u32) {
    CGContextRef context = reinterpret_cast<CGContextRef>(
        static_cast<uintptr_t>(contextLow |
            (static_cast<u64>(contextHigh) << 32)));
    if(!context) return;
    LC32CoreGraphicsPrepareBitmapBacking(context);
    UIGraphicsPushContext(context);
}

void LC32_UIKit_UIGraphicsPopContext(u32, u32, u32) {
    LC32CoreGraphicsSyncBitmapBacking(UIGraphicsGetCurrentContext());
    UIGraphicsPopContext();
}

u32 LC32_UIKit_UIGraphicsGetCurrentContext(u32, u32, u32) {
    CGContextRef context = UIGraphicsGetCurrentContext();
    return context ? [(id)context guest_self] : 0;
}

u32 LC32_UIKit_UIGraphicsGetImageFromCurrentImageContext(u32, u32, u32) {
    LC32CoreGraphicsPrepareBitmapBacking(UIGraphicsGetCurrentContext());
    UIImage *image = UIGraphicsGetImageFromCurrentImageContext();
    return image ? image.guest_self : 0;
}

u32 LC32_UIKit_UIImageJPEGRepresentation(
        u32 imageLow, u32 imageHigh, u32 sp) {
    UIImage *image = reinterpret_cast<UIImage *>(static_cast<uintptr_t>(
        imageLow | (static_cast<u64>(imageHigh) << 32)));
    const u32 qualityBits =
        Dynarmic_current_user_callbacks()->MemoryRead32(sp);
    float quality;
    memcpy(&quality, &qualityBits, sizeof(quality));
    NSData *data = image
        ? UIImageJPEGRepresentation(image, static_cast<CGFloat>(quality))
        : nil;
    return data ? data.guest_self : 0;
}

u32 LC32_UIKit_UIImagePNGRepresentation(u32 imageLow, u32 imageHigh, u32) {
    UIImage *image = reinterpret_cast<UIImage *>(static_cast<uintptr_t>(
        imageLow | (static_cast<u64>(imageHigh) << 32)));
    NSData *data = image ? UIImagePNGRepresentation(image) : nil;
    return data ? data.guest_self : 0;
}

void LC32_UIKit_UIImageWriteToSavedPhotosAlbum(
        u32 imageLow, u32 imageHigh, u32 sp) {
    UIImage *image = reinterpret_cast<UIImage *>(static_cast<uintptr_t>(
        imageLow | (static_cast<u64>(imageHigh) << 32)));
    id completionTarget = reinterpret_cast<id>(static_cast<uintptr_t>(
        Dynarmic_current_user_callbacks()->MemoryRead32(sp) |
        (static_cast<u64>(
            Dynarmic_current_user_callbacks()->MemoryRead32(sp + 4))
            << 32)));
    SEL completionSelector = reinterpret_cast<SEL>(static_cast<uintptr_t>(
        Dynarmic_current_user_callbacks()->MemoryRead32(sp + 8) |
        (static_cast<u64>(
            Dynarmic_current_user_callbacks()->MemoryRead32(sp + 12))
            << 32)));
    void *contextInfo = reinterpret_cast<void *>(static_cast<uintptr_t>(
        Dynarmic_current_user_callbacks()->MemoryRead32(sp + 16)));
    if(image) UIImageWriteToSavedPhotosAlbum(
        image, completionTarget, completionSelector, contextInfo);
}

u32 LC32_UIKit_NSStringFromCGRect(
        u32 xBits, u32 yBits, u32 sp) {
    float x;
    float y;
    float width;
    float height;
    memcpy(&x, &xBits, sizeof(x));
    memcpy(&y, &yBits, sizeof(y));
    const u32 widthBits =
        Dynarmic_current_user_callbacks()->MemoryRead32(sp);
    const u32 heightBits =
        Dynarmic_current_user_callbacks()->MemoryRead32(sp + sizeof(u32));
    memcpy(&width, &widthBits, sizeof(width));
    memcpy(&height, &heightBits, sizeof(height));
    return NSStringFromCGRect(CGRectMake(x, y, width, height)).guest_self;
}

u32 LC32_UIKit_GetWindowRootViewController(
        u32 windowLow, u32 windowHigh, u32) {
    UIWindow *window = reinterpret_cast<UIWindow *>(static_cast<uintptr_t>(
        windowLow | (static_cast<u64>(windowHigh) << 32)));
    UIViewController *controller;
#if LC32_UIKIT_COMPATIBILITY
    if(LC32UIKitLegacyCompatibilityEnabled() ||
            LC32UIKitLegacyIPadCanvasEnabled() ||
            LC32UIKitNativeFixedPhoneCanvasEnabled() ||
            LC32LegacyContainerForWindow(window)) {
        NSNumber *legacyDirectRootState = objc_getAssociatedObject(
            window, LC32HideLegacyDirectGuestWindowRootKey);
        if(legacyDirectRootState.boolValue) return 0;
        controller = LC32GuestWindowRootViewController(window);
    } else {
#endif
        controller = LC32NativeWindowRootViewController(window);
#if LC32_UIKIT_COMPATIBILITY
    }
#endif
    if(!controller) return 0;
    u32 guestController = controller.guest_selfOrNull;
    if(!guestController && Dynarmic_guest_thread_is_registered()) {
        guestController = controller.guest_self;
    }
    return guestController;
}

void LC32UIKitModernCanvasWindowSetRootViewController(UIWindow *window);

void LC32_UIKit_SetWindowRootViewController(
        u32 windowLow, u32 windowHigh, u32 sp) {
    UIWindow *window = reinterpret_cast<UIWindow *>(static_cast<uintptr_t>(
        windowLow | (static_cast<u64>(windowHigh) << 32)));
    const u64 controllerAddress =
        Dynarmic_current_user_callbacks()->MemoryRead64(sp);
    UIViewController *controller = reinterpret_cast<UIViewController *>(
        static_cast<uintptr_t>(controllerAddress));
    if(!window) return;
#if LC32_UIKIT_COMPATIBILITY
    LC32NoteSDK8RootControllerOrientation(window, controller);
    if(!LC32UIKitLegacyCompatibilityEnabled() &&
            !LC32UIKitLegacyIPadCanvasEnabled() &&
            !LC32UIKitNativeFixedPhoneCanvasEnabled()) {
        LC32NativeSetWindowRootViewController(window, controller);
        LC32UIKitModernCanvasWindowSetRootViewController(window);
        return;
    }

    const bool suppressGuestCallbacks = !pthread_main_np();
    dispatch_block_t setRoot = ^{
        objc_setAssociatedObject(window, &LC32AdoptedMovieRootKey, nil,
            OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        const bool previous = LC32SuppressGuestOrientationQuery;
        NSNumber *legacyDirectRootState =
            LC32LegacyDirectGuestRootStateForAssignment(window, controller);
        objc_setAssociatedObject(
            window, LC32HideLegacyDirectGuestWindowRootKey,
            legacyDirectRootState,
            OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        if(legacyDirectRootState.boolValue) {
            LC32PreserveRootlessRendererAutoresizing(
                window, LC32NativeWindowRootViewController(window) == nil);
            if(window.windowScene) {
                const UIInterfaceOrientation current =
                    LC32WindowSceneOrientation(
                        window, LC32WindowSceneBounds(window));
                LC32DecidePortraitHostedLandscape(window, current);
            }
            if(LC32WindowIsPortraitHosted(window))
                LC32InstallLegacyPortraitWindowMask();
        }
        const bool needsImmediatePhoneCanvas =
            LC32WindowNeedsImmediateLegacyPhoneCanvas(
                window, controller);
        if(suppressGuestCallbacks) {
            LC32SuppressGuestOrientationQuery = true;
        }
        LC32LegacyIPadGeometryMode geometryMode =
            LC32LegacyIPadGeometryModeReflowRootController;
        LC32LegacyIPadContainerController *container =
            LC32LegacyContainerForWindow(window);
        /* A movie root gets its own landscape canvas. The root installed
         * after it gets the canvas from before the movie: it is classified
         * afresh when it can be, else it inherits that earlier mode (none if
         * the movie came first). */
        const bool movieRoot = LC32ControllerIsMoviePlayer(controller);
        const bool afterMovie = container &&
            LC32ControllerIsMoviePlayer(container.guestContentController);
        NSNumber *preMovieMode = container ? objc_getAssociatedObject(
            container, &LC32PreMovieGeometryModeKey) : nil;
        const bool hasInheritedMode = container && (afterMovie
            ? preMovieMode != nil && !needsImmediatePhoneCanvas
            : !movieRoot);
        const LC32LegacyIPadGeometryMode inheritedMode = afterMovie
            ? (LC32LegacyIPadGeometryMode)preMovieMode.intValue
            : container ? container.geometryMode : geometryMode;
        if(container && movieRoot && !afterMovie) {
            objc_setAssociatedObject(container, &LC32PreMovieGeometryModeKey,
                @((int)container.geometryMode),
                OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        } else if(container && afterMovie && !movieRoot) {
            objc_setAssociatedObject(container, &LC32PreMovieGeometryModeKey,
                nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        if(hasInheritedMode &&
                LC32GeometryModePreservesPhoneCanvas(inheritedMode)) {
            /* Once runtime geometry has identified a legacy drawable, keep
             * that window policy stable if the guest replaces its root. The
             * replacement view may not be loaded yet, so probing it here
             * would otherwise unwrap the container until another activation. */
            geometryMode = inheritedMode;
        } else if(needsImmediatePhoneCanvas) {
            geometryMode = LC32LegacyPhoneCanvasGeometryMode(controller);
        } else if(LC32GuestUsesFixedLandscapeIPadCanvas()) {
            /* This inferred-iPad class creates a 768x1024 EAGL surface and
             * rotates its projection from statusBarOrientation even though
             * it assigns a root controller. Preserve that old surface and
             * let the native wrapper perform UIKit's matching quarter-turn. */
            geometryMode =
                LC32LegacyIPadGeometryModePreservePortraitCanvas;
        }
        LC32InstallGuestWindowRootViewController(
            window, controller, geometryMode);
        LC32ApplyLegacyWindowPolicy(window);
        LC32ScaleLegacyIPadWindow(window);
        LC32UIKitModernCanvasWindowSetRootViewController(window);
        LC32SuppressGuestOrientationQuery = previous;
    };
    if(pthread_main_np()) {
        setRoot();
    } else {
        /* Guest callback pthreads can wait on the main guest loop, so a
         * synchronous hop can deadlock. The copied dispatch block retains the
         * window/controller until UIKit performs the assignment. Suppression
         * keeps that foreign native-main callback from entering guest code. */
        dispatch_async(dispatch_get_main_queue(), setRoot);
    }
#else
    LC32NativeSetWindowRootViewController(window, controller);
#endif
}

__END_DECLS

/* See LC32FitPresentedViewInTurnedRootlessWindow. */
static IMP LC32OriginalTransitionViewDidComplete;
static IMP LC32OriginalTransitionViewTransition;
extern "C" bool LC32RestoreMoviePresenterAfterTransition(UIView *view);

/* UIWindowController schedules -[UITransitionView transition:fromView:toView:
 * removeFromView:] asynchronously after _transition:... returns, with toView
 * still detached and sized to the full native scene (852x393) and fromView's
 * scale stripped by UIKit when reparented into UITransitionView. For
 * non-animated (0) and cross-dissolve (6) transitions, UIKit preserves view
 * centers instead of substituting a zero full-screen frame origin, so fitting
 * both full-screen guest views before and after UITransitionView starts the
 * animation keeps the transition inside the fixed phone canvas from frame 0
 * instead of flashing full screen until transitionViewDidComplete:. Slide/flip
 * styles (8-11) stay on transitionViewDidComplete: so UIKit's zero-origin
 * frame math cannot shift a fitted modal against the transition view edge. */
static BOOL LC32TransitionViewTransition(UIView *self, SEL cmd,
        int transition, UIView *fromView, UIView *toView,
        BOOL removeFromView) {
    static Class transitionViewClass = objc_getClass("UITransitionView");
    static const SEL isTransitioningSel = @selector(isTransitioning);
    UIWindow *window = nil;
    if(pthread_main_np() && (transition == 0 || transition == 6) &&
            self && object_getClass(self) == transitionViewClass) {
        const bool busy = [self respondsToSelector:isTransitioningSel] &&
            ((BOOL (*)(id, SEL))objc_msgSend)(self, isTransitioningSel);
        if(!busy) {
            UIView *sv = LC32NativeViewSuperview(self);
            if(sv && [sv isKindOfClass:UIWindow.class]) {
                window = (UIWindow *)sv;
            }
        }
    }
    BOOL result = NO;
    if(window) {
        [window retain];
        [fromView retain];
        [toView retain];
    }
    @try {
        if(window) {
            if([fromView isKindOfClass:UIView.class]) {
                LC32FitPresentedGuestViewOnPhoneCanvas(
                    window, fromView, /*allowInFlight=*/true,
                    /*updateCenter=*/false, self);
            }
            if([toView isKindOfClass:UIView.class]) {
                LC32FitPresentedGuestViewOnPhoneCanvas(
                    window, toView, /*allowInFlight=*/true,
                    /*updateCenter=*/false, self);
            }
        }
        result = ((BOOL (*)(id, SEL, int, UIView *, UIView *, BOOL))
            LC32OriginalTransitionViewTransition)(
                self, cmd, transition, fromView, toView, removeFromView);
        if(window && result) {
            if([fromView isKindOfClass:UIView.class] &&
                    LC32NativeViewWindow(fromView) == window) {
                LC32FitPresentedGuestViewOnPhoneCanvas(
                    window, fromView, /*allowInFlight=*/true,
                    /*updateCenter=*/false, nil);
            }
            if([toView isKindOfClass:UIView.class] &&
                    LC32NativeViewWindow(toView) == window) {
                LC32FitPresentedGuestViewOnPhoneCanvas(
                    window, toView, /*allowInFlight=*/true,
                    /*updateCenter=*/false, nil);
            }
        }
    } @finally {
        if(window) {
            [toView release];
            [fromView release];
            [window release];
        }
    }
    return result;
}

static bool LC32TransitionViewMethodMatchesSignature(Method method) {
    if(!method || method_getNumberOfArguments(method) != 6) return false;
    char ret[8] = {}, a2[8] = {}, a3[8] = {}, a4[8] = {}, a5[8] = {};
    method_getReturnType(method, ret, sizeof(ret));
    method_getArgumentType(method, 2, a2, sizeof(a2));
    method_getArgumentType(method, 3, a3, sizeof(a3));
    method_getArgumentType(method, 4, a4, sizeof(a4));
    method_getArgumentType(method, 5, a5, sizeof(a5));
    return (ret[0] == 'B' || ret[0] == 'c') &&
        a2[0] == 'i' && a3[0] == '@' && a4[0] == '@' &&
        (a5[0] == 'B' || a5[0] == 'c');
}

static void LC32TransitionViewDidComplete(id self, SEL cmd, id transitionView,
        UIView *fromView, UIView *toView, BOOL removeFromView) {
    if([toView isKindOfClass:UIView.class]) {
        /* Fit a presented guest controller before UIKit runs viewDidAppear:
         * inside transitionViewDidComplete:, so lazy EAGL renderbuffers
         * (e.g. Battleship Craft's BSMissionViewController) allocate at the
         * fixed phone canvas size instead of the full native scene. */
        UIWindow *window = LC32NativeViewWindow(toView);
        if(window) {
            LC32FitPresentedGuestViewOnPhoneCanvas(
                window, toView, /*allowInFlight=*/true, /*updateCenter=*/true);
        }
    }
    ((void (*)(id, SEL, id, UIView *, UIView *, BOOL))
        LC32OriginalTransitionViewDidComplete)(
            self, cmd, transitionView, fromView, toView, removeFromView);
#if LC32_UIKIT_COMPATIBILITY
    if([toView isKindOfClass:UIView.class])
        LC32RaiseOverlaysAbovePresentedMovie(toView);
#endif
    if([toView isKindOfClass:UIView.class] &&
            LC32FitPresentedViewInTurnedRootlessWindow(toView)) {
        /* AVKit's full-screen movie (Modern Combat 4's logo): the same
         * completion block next runs AVKit's animationEnded:, whose
         * -[AVPresentationController dismissalTransitionDidEnd:] puts the
         * presented container's transform back to identity, and the movie
         * played sideways in the turned window. Turn it again after that. */
        UIView *presented = toView;
        dispatch_async(dispatch_get_main_queue(), ^{
            const CGAffineTransform before = LC32NativeViewTransform(presented);
            if(LC32FitPresentedViewInTurnedRootlessWindow(presented) &&
                    !LC32TransformNearlyEquals(before,
                        LC32NativeViewTransform(presented))) {
                fprintf(stderr, "LC32: presented %s turned again after its "
                    "transition reset it\n",
                    object_getClassName(presented.nextResponder));
            }
        });
    }
    if([toView isKindOfClass:UIView.class])
        LC32FitPresentedViewInRootlessIPadWindow(toView);
    if([toView isKindOfClass:UIView.class]) {
        /* Re-apply in case UIKit reset bounds/center when moving toView into
         * UIWindow, and check again once isBeingPresented clears. */
        UIWindow *window = LC32NativeViewWindow(toView);
        if(window) {
            LC32FitPresentedGuestViewOnPhoneCanvas(
                window, toView, /*allowInFlight=*/true, /*updateCenter=*/true);
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            LC32CenterPresentedViewsOnPhoneCanvas(window);
            LC32UIKitFitClassicIPadWindow(window);
        });
    }
    if([toView isKindOfClass:UIView.class]) {
        /* A movie presenter's view gets its own geometry back in any window
         * (Starfront's sits in its EAGLView); only a turned full-screen
         * window needs fitting again afterwards. */
        const bool fullScreen =
            LC32ViewIsInTurnedFullScreenRootlessWindow(toView);
        if(LC32RestoreMoviePresenterAfterTransition(toView) && fullScreen) {
            LC32FitFullScreenRootlessWindow(LC32NativeViewWindow(toView));
        } else {
            LC32FitViewInFullScreenRootlessWindow(toView);
        }
        /* A movie presented from the renderer's controller lands inside that
         * view; the controller is still being presented here. */
        UIWindow *window = LC32NativeViewWindow(toView);
        dispatch_async(dispatch_get_main_queue(), ^{
            LC32FitNestedPresentedViewsInFullScreenRootlessWindow(window);
        });
    }
}

/* See LC32DecidePortraitHostedLandscape. Inside LiveContainer the
 * application-level mask comes from the guest's landscape-only Info.plist, and
 * UIKit throws UIApplicationInvalidInterfaceOrientation when the portrait-only
 * root shares no orientation with it. Add portrait for the hosted window. */
static IMP LC32OriginalSupportedOrientationsForWindow;
static IMP LC32OriginalPrivateSupportedOrientationsForWindow;

static UIInterfaceOrientationMask LC32PortraitHostedApplicationMask(
        UIInterfaceOrientationMask mask, UIWindow *window) {
    return [window isKindOfClass:UIWindow.class] &&
            (LC32WindowIsPortraitHosted(window) ||
             LC32WindowIsFullScreenRootlessHosted(window))
        ? mask | UIInterfaceOrientationMaskPortrait : mask;
}

static UIInterfaceOrientationMask LC32SupportedOrientationsForWindow(
        id self, SEL cmd, UIWindow *window) {
    return LC32PortraitHostedApplicationMask(
        ((UIInterfaceOrientationMask (*)(id, SEL, UIWindow *))
            LC32OriginalSupportedOrientationsForWindow)(self, cmd, window),
        window);
}

static UIInterfaceOrientationMask LC32PrivateSupportedOrientationsForWindow(
        id self, SEL cmd, UIWindow *window) {
    return LC32PortraitHostedApplicationMask(
        ((UIInterfaceOrientationMask (*)(id, SEL, UIWindow *))
            LC32OriginalPrivateSupportedOrientationsForWindow)(
                self, cmd, window),
        window);
}

/* iOS 26+ lays out a legacy full-screen presentation (UIWindowController
 * -_transition:fromViewController:toViewController:...) on the side
 * -_preferredInterfaceOrientationForPresentationInWindow:... picks: the
 * phone's orientation when it is an interface orientation, else the scene's,
 * passed through -_preferredInterfaceOrientationGivenCurrentOrientation:.
 * For a controller whose window does not own its orientation that call
 * returns its input unchanged, so the presented controller's own policy is
 * never consulted. iOS 6 presented on a side the controller supports. With
 * the phone upright, or flat under a portrait-hosted canvas (portrait scene),
 * Battleship Craft's landscape-only mission list (BSViewController answers
 * 0x18) was laid out upright: portrait bounds, sideways and misplaced on the
 * landscape screen, after a sideways launch too. During such a transition
 * only, a guest controller that accepts no portrait side gets the landscape
 * side it is presented from. */
extern "C" bool LC32NativeLegacyRotationUsesLegacyPolicy(Class cls);
static IMP LC32OriginalLegacyTransition;
static IMP LC32OriginalPreferredOrientationGivenCurrent;
/* Main thread only; set for the length of one legacy transition. The side
 * is the presenting window's as the transition starts: by the time UIKit
 * asks about the presented controller, the presenter already answers with
 * the phone's side. */
static UIViewController *LC32LegacyTransitionTarget;
static UIInterfaceOrientation LC32LegacyTransitionSide;

/* The landscape side a guest window shows `from` on, or Unknown. A
 * portrait-hosted window draws on the side LegacyRotation.mm last turned it
 * to, whatever UIKit made of the window when the phone stood up (it turns the
 * window portrait; LC32UIKitKeepPresentedPhoneCanvasTurn keeps the picture).
 * Otherwise the legacy window's own side, else the legacy status bar's, else
 * the scene's. */
static UIInterfaceOrientation LC32LegacyTransitionSourceSide(
        UIViewController *from) {
    UIView *view = nil;
    if(![from isKindOfClass:UIViewController.class] ||
            !LC32NativeViewIfLoaded(from, &view) || !view)
        return UIInterfaceOrientationUnknown;
    UIWindow *window = LC32NativeViewWindow(view);
    if(!window || !window.guest_selfOrNull) return UIInterfaceOrientationUnknown;
    if(LC32WindowIsPortraitHosted(window)) {
        const UIInterfaceOrientation side = LC32PortraitHostedLandscapeSide();
        return UIInterfaceOrientationIsLandscape(side)
            ? side : UIInterfaceOrientationUnknown;
    }
    static const SEL get = sel_registerName("_windowInterfaceOrientation");
    if([window respondsToSelector:get]) {
        const UIInterfaceOrientation side =
            ((UIInterfaceOrientation (*)(id, SEL))objc_msgSend)(window, get);
        if(UIInterfaceOrientationIsLandscape(side)) return side;
    }
    using Orientation = UIInterfaceOrientation (*)(id, SEL);
    UIInterfaceOrientation side = reinterpret_cast<Orientation>(objc_msgSend)(
        UIApplication.sharedApplication, @selector(statusBarOrientation));
    if(UIInterfaceOrientationIsLandscape(side)) return side;
    side = window.windowScene.interfaceOrientation;
    return UIInterfaceOrientationIsLandscape(side)
        ? side : UIInterfaceOrientationUnknown;
}

namespace {
struct LC32LegacyTransitionScope {
    UIViewController *target = nil;
    UIInterfaceOrientation side = UIInterfaceOrientationUnknown;
    bool active;
    LC32LegacyTransitionScope(UIViewController *to, UIViewController *from)
        : active(pthread_main_np()) {
        if(!active) return;
        /* Work the side out before publishing anything: a getter that
         * throws then leaves the previous transition's values in place. */
        const UIInterfaceOrientation toSide = LC32ObjectUsesGuestClass(to)
            ? LC32LegacyTransitionSourceSide(from)
            : UIInterfaceOrientationUnknown;
        target = LC32LegacyTransitionTarget;
        side = LC32LegacyTransitionSide;
        LC32LegacyTransitionTarget = to;
        LC32LegacyTransitionSide = toSide;
    }
    ~LC32LegacyTransitionScope() {
        if(!active) return;
        LC32LegacyTransitionTarget = target;
        LC32LegacyTransitionSide = side;
    }
};
}  // namespace

static void LC32LegacyTransition(id self, SEL cmd, int transition,
        UIViewController *from, UIViewController *to, id target,
        long long didFinish, id animation) {
    LC32LegacyTransitionScope scope(to, from);
    ((void (*)(id, SEL, int, id, id, id, long long, id))
        LC32OriginalLegacyTransition)(self, cmd, transition, from, to, target,
            didFinish, animation);
    UIView *toView = nil;
    if(pthread_main_np() && [to isKindOfClass:UIViewController.class] &&
            LC32NativeViewIfLoaded(to, &toView) && toView) {
        UIWindow *window = LC32NativeViewWindow(toView);
        if(window) {
            LC32FitPresentedGuestViewOnPhoneCanvas(
                window, toView, /*allowInFlight=*/true,
                /*updateCenter=*/(LC32NativeViewSuperview(toView) == window));
        }
    }
}

/* The landscape side a guest controller being presented should take instead
 * of `portrait`, or Unknown to leave UIKit's choice. */
static UIInterfaceOrientation LC32LegacyPresentationLandscapeSide(
        UIViewController *controller, UIInterfaceOrientation portrait) {
    /* No LC32UIKitLegacyCompatibilityEnabled() check: this transition is
     * the one UIKit runs for a process SDK before iOS 8, which is when that
     * switch is off (LiveContainer spoofs the guest's SDK on the phone). */
    /* A suppressed (layout) pass keeps even the guest runtime's method
     * lookup out, as for LC32LegacyRootControllerTurnsLandscape. */
    if(LC32GetGuestExecutableSDKVersion() >= 0x80000 ||
            LC32SuppressGuestOrientationQuery ||
            !LC32ObjectUsesGuestClass(controller))
        return UIInterfaceOrientationUnknown;
    UIInterfaceOrientation side = LC32LegacyTransitionSide;
    if(!UIInterfaceOrientationIsLandscape(side))
        return UIInterfaceOrientationUnknown;

    /* Its own iOS 6 policy, the game's raw answer: a
     * -supportedInterfaceOrientations that only returns a constant is read
     * from its code; otherwise the game is asked, outside launch and layout
     * passes (no adapter wraps the method while native legacy rotation is
     * on). A pre-iOS-6 controller is left to UIKit: its
     * -supportedInterfaceOrientations is LegacyRotation.mm's plist answer,
     * and probing its shouldAutorotateToInterfaceOrientation: has side
     * effects in some engines. */
    const SEL supported = @selector(supportedInterfaceOrientations);
    const Class cls = object_getClass(controller);
    if(!LC32GuestClassHierarchyDefinesSelector(cls, supported) ||
            LC32NativeLegacyRotationUsesLegacyPolicy(cls))
        return UIInterfaceOrientationUnknown;
    UIInterfaceOrientationMask mask = 0;
    u32 constant = 0;
    const bool fromCode =
        LC32GuestMethodReturnsConstant(cls, supported, constant);
    if(fromCode) {
        mask = constant;
    } else {
        if(!LC32CanQueryGuestOrientation()) return UIInterfaceOrientationUnknown;
        LC32GuestOrientationQueryScope queryScope;
        using Supported = UIInterfaceOrientationMask (*)(id, SEL);
        mask = reinterpret_cast<Supported>(objc_msgSend)(controller, supported);
    }
    constexpr UIInterfaceOrientationMask portraitMask =
        UIInterfaceOrientationMaskPortrait |
        UIInterfaceOrientationMaskPortraitUpsideDown;
    if(!(mask & UIInterfaceOrientationMaskLandscape) || (mask & portraitMask))
        return UIInterfaceOrientationUnknown;
    /* The plist only narrows which landscape side may be used. */
    const UIInterfaceOrientationMask declared =
        mask & LC32GuestInterfacePolicy().declaredOrientations;
    const UIInterfaceOrientationMask eligible =
        (declared & UIInterfaceOrientationMaskLandscape) ? declared : mask;
    if(!(eligible & LC32MaskForInterfaceOrientation(side))) {
        side = side == UIInterfaceOrientationLandscapeLeft
            ? UIInterfaceOrientationLandscapeRight
            : UIInterfaceOrientationLandscapeLeft;
        if(!(eligible & LC32MaskForInterfaceOrientation(side)))
            return UIInterfaceOrientationUnknown;
    }
    fprintf(stderr, "LC32: showing %s on side %ld, not %ld: it supports "
        "0x%lx%s\n", object_getClassName(controller), (long)side,
        (long)portrait, (unsigned long)mask,
        fromCode ? " (constant in its code)" : "");
    return side;
}

static UIInterfaceOrientation LC32PreferredOrientationGivenCurrent(
        UIViewController *self, SEL cmd, UIInterfaceOrientation current) {
    const UIInterfaceOrientation result =
        ((UIInterfaceOrientation (*)(id, SEL, UIInterfaceOrientation))
            LC32OriginalPreferredOrientationGivenCurrent)(self, cmd, current);
    if(!pthread_main_np() || !self || self != LC32LegacyTransitionTarget ||
            !UIInterfaceOrientationIsPortrait(result)) return result;
    const UIInterfaceOrientation side =
        LC32LegacyPresentationLandscapeSide(self, result);
    return side != UIInterfaceOrientationUnknown ? side : result;
}

__attribute__((constructor)) static void LC32InstallTurnedPresentationHook(void) {
    Method method = class_getInstanceMethod(
        objc_getClass("UIWindowController"),
        sel_registerName("transitionViewDidComplete:fromView:toView:removeFromView:"));
    if(method) {
        LC32OriginalTransitionViewDidComplete = method_setImplementation(
            method, (IMP)LC32TransitionViewDidComplete);
    }
    Method tvTransition = class_getInstanceMethod(
        objc_getClass("UITransitionView"),
        sel_registerName("transition:fromView:toView:removeFromView:"));
    if(LC32TransitionViewMethodMatchesSignature(tvTransition)) {
        LC32OriginalTransitionViewTransition = method_setImplementation(
            tvTransition, (IMP)LC32TransitionViewTransition);
    }
    Method transition = class_getInstanceMethod(
        objc_getClass("UIWindowController"),
        sel_registerName("_transition:fromViewController:toViewController:"
            "target:didFinish:animation:"));
    Method given = class_getInstanceMethod(UIViewController.class,
        sel_registerName("_preferredInterfaceOrientationGivenCurrentOrientation:"));
    /* Only where UIKit runs the legacy transition for us: a process SDK
     * before iOS 8, unless LC32_DISABLE_UIKIT_COMPATIBILITY=1. */
    if(transition && given && LC32NativeLegacyRotationEnabled() &&
            !strcmp(method_getTypeEncoding(transition), "v60@0:8i16@20@28@36q44@?52") &&
            !strcmp(method_getTypeEncoding(given), "q24@0:8q16")) {
        LC32OriginalLegacyTransition = method_setImplementation(
            transition, (IMP)LC32LegacyTransition);
        LC32OriginalPreferredOrientationGivenCurrent = method_setImplementation(
            given, (IMP)LC32PreferredOrientationGivenCurrent);
    }
    Method supported = class_getInstanceMethod(UIApplication.class,
        @selector(supportedInterfaceOrientationsForWindow:));
    if(supported) {
        LC32OriginalSupportedOrientationsForWindow = method_setImplementation(
            supported, (IMP)LC32SupportedOrientationsForWindow);
    }
    Method privateSupported = class_getInstanceMethod(UIApplication.class,
        sel_registerName("_supportedInterfaceOrientationsForWindow:"));
    if(privateSupported) {
        LC32OriginalPrivateSupportedOrientationsForWindow =
            method_setImplementation(privateSupported,
                (IMP)LC32PrivateSupportedOrientationsForWindow);
    }
}

/*
 * iOS 3/4-era games (Gameloft's Starfront) run their whole game loop on a
 * pthread and toggle the idle timer from it. Modern UIKit forwards the
 * setting to FrontBoard, which traps unless it runs on the main queue. The
 * setting is fire-and-forget, so hop asynchronously: the game thread may
 * hold a lock that the main guest loop is waiting for.
 */
@interface UIApplication (LC32OffMainIdleTimer)
- (void)lc32_setIdleTimerDisabled:(BOOL)disabled;
@end

@implementation UIApplication (LC32OffMainIdleTimer)

+ (void)load {
    Method original = class_getInstanceMethod(
        self, @selector(setIdleTimerDisabled:));
    Method compatibility = class_getInstanceMethod(
        self, @selector(lc32_setIdleTimerDisabled:));
    if(original && compatibility) {
        method_exchangeImplementations(original, compatibility);
    }
}

- (void)lc32_setIdleTimerDisabled:(BOOL)disabled {
    if(pthread_main_np()) {
        [self lc32_setIdleTimerDisabled:disabled];
        return;
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        [self lc32_setIdleTimerDisabled:disabled];
    });
}

@end

/*
 * iPhone OS 3/4 forwarded every touch that a view did not handle to its next
 * responder. Current UIKit refuses to forward a touch that begins while the
 * window holds more than one touch if the next responder is an exclusiveTouch
 * view. Starfront marks its EAGLView exclusive and leaves its movie
 * controller's empty view on top of it, so the game never saw its two-finger
 * selection box. Exclusive touch only ever kept touches away from other
 * views: when every touch in the window is inside the exclusive view, decide
 * again with its exclusivity lifted, so UIKit keeps its forwarding records.
 */
namespace {
using LC32WantsForwarding = BOOL (*)(id, SEL, id, id, id);
LC32WantsForwarding LC32OriginalTouchWantsForwarding;

BOOL LC32NativeViewIsExclusiveTouch(UIView *view) {
    using Getter = BOOL (*)(id, SEL);
    static Getter getter = reinterpret_cast<Getter>(
        class_getMethodImplementation(UIView.class, @selector(isExclusiveTouch)));
    return getter(view, @selector(isExclusiveTouch));
}

void LC32NativeSetViewExclusiveTouch(UIView *view, BOOL exclusive) {
    using Setter = void (*)(id, SEL, BOOL);
    static Setter setter = reinterpret_cast<Setter>(
        class_getMethodImplementation(UIView.class,
                                      @selector(setExclusiveTouch:)));
    setter(view, @selector(setExclusiveTouch:), exclusive);
}

bool LC32WindowTouchesStayInsideView(UITouch *touch, UIView *view,
                                     UIEvent *event) {
    UIWindow *window = touch.window;
    if(!window || LC32NativeViewWindow(view) != window) return false;
    NSSet<UITouch *> *touches = [event touchesForWindow:window];
    if(touches.count < 2) return false;
    for(UITouch *other in touches) {
        if(![other.view isDescendantOfView:view]) return false;
    }
    return true;
}

BOOL LC32TouchWantsForwarding(UITouch *self, SEL selector, UIResponder *from,
                              UIResponder *next, UIEvent *event) {
    BOOL wants = LC32OriginalTouchWantsForwarding(
        self, selector, from, next, event);
    if(wants || self.phase != UITouchPhaseBegan ||
            ![next isKindOfClass:UIView.class] ||
            LC32GetGuestExecutableSDKVersion() >= 0x80000) return wants;
    UIView *view = (UIView *)next;
    if(!LC32NativeViewIsExclusiveTouch(view) ||
            !LC32WindowTouchesStayInsideView(self, view, event)) return wants;
    LC32NativeSetViewExclusiveTouch(view, NO);
    wants = LC32OriginalTouchWantsForwarding(self, selector, from, next, event);
    LC32NativeSetViewExclusiveTouch(view, YES);
    return wants;
}
} // namespace

@interface LC32LegacyTouchForwarding : NSObject
@end

@implementation LC32LegacyTouchForwarding

+ (void)load {
    Method method = class_getInstanceMethod(UITouch.class, sel_registerName(
        "_wantsForwardingFromResponder:toNextResponder:withEvent:"));
    char returnType[8] = {};
    if(method) method_getReturnType(method, returnType, sizeof(returnType));
    if(!method || method_getNumberOfArguments(method) != 5 ||
            strcmp(returnType, @encode(BOOL))) return;
    LC32OriginalTouchWantsForwarding = reinterpret_cast<LC32WantsForwarding>(
        method_setImplementation(method, (IMP)LC32TouchWantsForwarding));
}

@end

/* Before iOS 7 a plain table's cells showed the table's background unless the
 * app colored them; iOS 7 made them white. Games that put a clear table over
 * their art and give cells only a border image and white text (Alien Space
 * Retro's level list) then show white boxes. Do what the iOS 7 transition
 * guide asked of apps, from tableView:willDisplayCell:, for older guests. */
namespace {
using LC32NotifyWillDisplayCell = void (*)(id, SEL, id, id);
LC32NotifyWillDisplayCell LC32OriginalNotifyWillDisplayCell;
const void *LC32LegacyCellBackgroundKey = &LC32LegacyCellBackgroundKey;

void LC32ApplyLegacyPlainCellBackground(UITableView *table,
                                        UITableViewCell *cell) {
    if(LC32GetGuestExecutableSDKVersion() >= 0x70000 ||
            ![cell isKindOfClass:UITableViewCell.class] ||
            table.style != UITableViewStylePlain ||
            !LC32ObjectUsesGuestClass(table.dataSource)) return;
    using ColorGetter = UIColor *(*)(id, SEL);
    using ColorSetter = void (*)(id, SEL, UIColor *);
    static ColorGetter getter = reinterpret_cast<ColorGetter>(
        class_getMethodImplementation(UITableViewCell.class,
                                      @selector(backgroundColor)));
    static ColorSetter setter = reinterpret_cast<ColorSetter>(
        class_getMethodImplementation(UITableViewCell.class,
                                      @selector(setBackgroundColor:)));
    /* UIKit's plain-cell fill; setting a backgroundView already counts as
     * customizing the fill, so compare the color itself. */
    SEL plainColor = sel_registerName("tableCellPlainBackgroundColor");
    static UIColor *defaultColor = [UIColor respondsToSelector:plainColor]
        ? ((UIColor *(*)(id, SEL))objc_msgSend)(UIColor.class, plainColor)
        : nil;
    UIColor *applied = objc_getAssociatedObject(cell,
                                                LC32LegacyCellBackgroundKey);
    UIColor *current = getter(cell, @selector(backgroundColor));
    // Only a cell whose fill is still UIKit's, or the one set here before.
    if(!(applied ? [current isEqual:applied]
                 : !current || (defaultColor && [current isEqual:defaultColor])))
        return;
    UIColor *color = table.backgroundColor ?: UIColor.clearColor;
    if(![current isEqual:color]) setter(cell, @selector(setBackgroundColor:), color);
    objc_setAssociatedObject(cell, LC32LegacyCellBackgroundKey,
        getter(cell, @selector(backgroundColor)),
        OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

void LC32NotifyWillDisplayLegacyCell(UITableView *self, SEL selector,
                                     UITableViewCell *cell,
                                     NSIndexPath *indexPath) {
    LC32ApplyLegacyPlainCellBackground(self, cell);
    LC32OriginalNotifyWillDisplayCell(self, selector, cell, indexPath);
}
} // namespace

@interface LC32LegacyTableCellBackground : NSObject
@end

@implementation LC32LegacyTableCellBackground

+ (void)load {
    Method method = class_getInstanceMethod(UITableView.class,
        sel_registerName("_notifyWillDisplayCell:forIndexPath:"));
    char returnType[8] = {};
    if(method) method_getReturnType(method, returnType, sizeof(returnType));
    if(!method || method_getNumberOfArguments(method) != 4 ||
            strcmp(returnType, @encode(void))) return;
    LC32OriginalNotifyWillDisplayCell =
        reinterpret_cast<LC32NotifyWillDisplayCell>(method_setImplementation(
            method, (IMP)LC32NotifyWillDisplayLegacyCell));
}

@end
