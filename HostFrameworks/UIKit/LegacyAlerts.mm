#import <UIKit/UIKit.h>
#import <objc/message.h>
#import <objc/runtime.h>
#include <dlfcn.h>
#include <initializer_list>
#include <mach-o/loader.h>
#include <ptrauth.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

@interface UIViewController (LC32LegacyPresentation)
- (void)presentViewController:(UIViewController *)presented
              withTransition:(int)transition completion:(void (^)(void))completion;
- (void)_windowControllerBasedPresentViewController:(UIViewController *)presented
                                    withTransition:(int)transition completion:(void (^)(void))completion;
- (void)_didFinishDismissTransition:(UIViewController *)dismissed;
- (id)_transitionCoordinator;
@end

struct LC32AlertBuildVersion { uint32_t platform, version; };
extern "C" bool dyld_program_sdk_at_least(LC32AlertBuildVersion version);
extern "C" void LC32RestoreEmbeddedMoviePresenter(UIViewController *presenter);
extern "C" void LC32NoteEmbeddedMoviePresenterDismissal(UIViewController *presenter);

namespace {
struct NativeMethod {
    Class owner;
    SEL selector;
    Method method;
    IMP original;
};

NativeMethod alertPolicy, publicPresent, modernPresent, viewInit, viewHosting;
NativeMethod windowPolicy, publicDismiss, privateDismiss, finishDismiss, finishDismissWithController;
NativeMethod transitionCoordinator;
NativeMethod alertAnimator, builtinDelegate, builtinDuration, builtinAnimator;
NativeMethod textEffectsSceneBounds;
NativeMethod windowTransitionDone, presentationCompletion;
Ivar dismissalAction, dismissalActionCompletion;

void *CodeAddress(void *address) {
#if __has_feature(ptrauth_calls)
    return ptrauth_strip(address, ptrauth_key_function_pointer);
#else
    return address;
#endif
}

bool Prepare(NativeMethod &entry, Class owner, const char *name,
             const char *result, std::initializer_list<const char *> arguments,
             void *nativeImage) {
    if(!owner) return false;
    entry.owner = owner;
    entry.selector = sel_registerName(name);
    entry.method = class_getInstanceMethod(owner, entry.selector);
    if(!entry.method || method_getNumberOfArguments(entry.method) != arguments.size() + 2)
        return false;
    char type[128];
    method_getReturnType(entry.method, type, sizeof(type));
    if(strcmp(type, result)) return false;
    unsigned index = 2;
    for(const char *argument : arguments) {
        method_getArgumentType(entry.method, index++, type, sizeof(type));
        if(strcmp(type, argument)) return false;
    }
    entry.original = method_getImplementation(entry.method);
    void *address = CodeAddress((void *)entry.original);
    Dl_info info = {};
    // Require native method boundaries, not a previously installed trampoline.
    // Return-address classification below must never broaden to arbitrary code.
    return dladdr(address, &info) && info.dli_fbase == nativeImage && info.dli_saddr == address;
}

void Replace(const NativeMethod &entry, IMP replacement) {
    class_replaceMethod(entry.owner, entry.selector, replacement,
        method_getTypeEncoding(entry.method));
}

// UIKit's policy helper tail-calls this UIWindow class method. Select a modern
// branch only in the exact original native method currently handling an alert
// or -[UITextEffectsWindow _sceneBounds]. Other policy reads, including game
// window rotation/layout, retain the real SDK.
thread_local void *policyCaller;
struct PolicyScope {
    void *previous = policyCaller;
    PolicyScope(BOOL alert, const NativeMethod &method) {
        policyCaller = alert ? CodeAddress((void *)method.original) : nullptr;
    }
    ~PolicyScope() { policyCaller = previous; }
    PolicyScope(const PolicyScope &) = delete;
    PolicyScope &operator=(const PolicyScope &) = delete;
};

__attribute__((noinline)) BOOL TransformPolicy(id self, SEL selector) {
    if(policyCaller) {
        void *returnPC = CodeAddress(__builtin_extract_return_addr(__builtin_return_address(0)));
        Dl_info info = {};
        // Look inside the calling instruction, not the next function boundary.
        if(dladdr((void *)((uintptr_t)returnPC - 1), &info) && info.dli_saddr == policyCaller)
            return YES;
    }
    return ((BOOL (*)(id, SEL))windowPolicy.original)(self, selector);
}

BOOL IsAlert(id object) { return [object isKindOfClass:UIAlertController.class]; }

UIViewController *ChildModal(UIViewController *controller) {
    SEL selector = sel_registerName("childModalViewController");
    if(![UIViewController instancesRespondToSelector:selector])
        selector = @selector(presentedViewController);
    // UIKit's own implementation: a guest subclass may override the accessor.
    IMP native = class_getMethodImplementation(UIViewController.class, selector);
    return ((UIViewController *(*)(id, SEL))native)(controller, selector);
}

BOOL DismissesAlert(UIViewController *controller) {
    // An ordinary child presented by an alert is not an alert dismissal.
    UIViewController *child = controller.presentedViewController;
    return IsAlert(child ?: controller);
}

BOOL BuiltinAnimatesAlert(id animator) {
    id delegate = ((id (*)(id, SEL))objc_msgSend)(animator, builtinDelegate.selector);
    return [delegate isKindOfClass:UIPresentationController.class] &&
        IsAlert([(UIPresentationController *)delegate presentedViewController]);
}

BOOL UseModernAlertPolicy(id, SEL) { return YES; }

CGRect TextEffectsSceneBounds(id self, SEL selector) {
    PolicyScope scope(YES, textEffectsSceneBounds);
    return ((CGRect (*)(id, SEL))textEffectsSceneBounds.original)(self, selector);
}

Class shimWindowClass;
IMP shimWindowOwnLayout;

// A guest kept in a portrait scene (fixed phone canvas turned to landscape,
// e.g. Dungeon Defenders, Tapsonic) still reports a landscape interface
// orientation. UIKit then turns the alert window's _UIWindowTransformLayer to
// landscape (bounds 874x402) but leaves the window itself at the portrait
// scene size (402x874), so the alert centres itself below the visible area.
// Give the window its transform layer's turned size. Only an exact swap is
// corrected; a window that already matches (landscape scenes) is untouched.
void FitShimWindowToTransformLayer(UIWindow *window) {
    static Class transformLayer = NSClassFromString(@"_UIWindowTransformLayer");
    CALayer *container = window.layer.superlayer;
    if(!transformLayer || ![container isKindOfClass:transformLayer] ||
       !CGAffineTransformIsIdentity(window.transform)) return;
    const CGSize target = container.bounds.size;
    const CGSize current = window.bounds.size;
    if(target.width > 0 && target.height > 0 && target.width != target.height &&
       fabs(target.width - current.height) < 0.5 &&
       fabs(target.height - current.width) < 0.5)
        window.frame = (CGRect){CGPointZero, target};
}

void ShimWindowLayoutSubviews(UIWindow *self, SEL selector) {
    FitShimWindowToTransformLayer(self);
    // An inherited layoutSubviews is looked up at call time so later UIWindow
    // hooks (LegacyIPadRootLayer's category, installed after this class's
    // +load) still run for the alert window.
    IMP next = shimWindowOwnLayout ?:
        class_getMethodImplementation(class_getSuperclass(shimWindowClass), selector);
    ((void (*)(id, SEL))next)(self, selector);
}

void InstallShimWindowFit(Class shimWindow) {
    if(!shimWindow || !class_getSuperclass(shimWindow)) return;
    SEL selector = @selector(layoutSubviews);
    Method method = class_getInstanceMethod(shimWindow, selector);
    if(!method) return;
    // Keep the subclass's own IMP only if it really has one; class_replaceMethod
    // otherwise adds an override to this subclass alone.
    unsigned count = 0;
    Method *own = class_copyMethodList(shimWindow, &count);
    for(unsigned index = 0; index < count; index++)
        if(method_getName(own[index]) == selector)
            shimWindowOwnLayout = method_getImplementation(own[index]);
    free(own);
    shimWindowClass = shimWindow;
    class_replaceMethod(shimWindow, selector, (IMP)ShimWindowLayoutSubviews,
        method_getTypeEncoding(method));
}

void ResumeLegacyPresentation(UIViewController *self, SEL, UIViewController *presented,
                              int transition, void (^completion)(void)) {
    [self presentViewController:presented withTransition:transition completion:completion];
}

void RestoreDelayedPresentation(void) {
    Class controller = UIViewController.class;
    SEL resume = @selector(_windowControllerBasedPresentViewController:withTransition:completion:);
    if([controller instancesRespondToSelector:resume]) return;
    Method present = class_getInstanceMethod(controller,
        @selector(presentViewController:withTransition:completion:));
    if(!present) return;
    // iOS 15 inlined the old method into presentViewController:withTransition:
    // completion:, but its delayed-presentation branch still builds an
    // NSInvocation for the removed selector (e.g. Game Center authentication).
    // Restore only that entry point, including its native argument encoding.
    class_addMethod(controller, resume, (IMP)ResumeLegacyPresentation,
        method_getTypeEncoding(present));
}

// Under a pre-iOS-8 SDK UIKit presents through its old window-controller path.
// On an iPad (iPadOS 18) that path still builds a page or form sheet's dimming
// view and UIDropShadowView in the window but never adds the presented view to
// them (no superview, zero frame, no presentation controller). The app was left
// under an empty dimming view that took every touch: Collapse 'Em All's mail
// button left the menu dead (MFMailComposeViewController asks for a page sheet
// on iPad). Present these sheets full screen, as iPhone OS did on an iPhone.
// The controller keeps reporting full screen afterwards. On the classic iPad
// screen UIKit takes a root controller's view off the window meanwhile, which
// suspends the canvas scale (rootless windows keep it and fit the presented
// view to the canvas, LC32FitClassicIPadSceneWindow).
void PresentSheetFullScreen(UIViewController *presented) {
    const UIModalPresentationStyle style = presented.modalPresentationStyle;
    if(style != UIModalPresentationPageSheet && style != UIModalPresentationFormSheet)
        return;
    presented.modalPresentationStyle = UIModalPresentationFullScreen;
    static int remaining = 10;
    if(remaining > 0) {
        remaining--;
        fprintf(stderr, "LC32: %s presented full screen instead of a %s sheet\n",
            class_getName(object_getClass(presented)),
            style == UIModalPresentationPageSheet ? "page" : "form");
    }
}

void Present(id self, SEL selector, UIViewController *presented, BOOL animated,
             void (^completion)(void)) {
    // Suppress an enclosing alert scope if user completion code starts a new
    // presentation synchronously. This method needs no policy override itself.
    PolicyScope scope(NO, publicPresent);
    if(!IsAlert(presented)) {
        UIViewController *presenter = (UIViewController *)self;
        if(presented) PresentSheetFullScreen(presented);
        UIViewController *existing = presenter.presentedViewController;
        UIView *presenterView = presenter.viewIfLoaded;
        if(existing || !presenterView.window || presenter.transitionCoordinator) {
            fprintf(stderr,
                "LC32: presentViewController %s on %s animated=%d while "
                "existing=%s(win=%p,dismissing=%d,presenting=%d,coord=%d) "
                "presenterWin=%p presenterCoord=%d\n",
                presented ? class_getName(object_getClass(presented)) : "nil",
                class_getName(object_getClass(presenter)),
                (int)animated,
                existing ? class_getName(object_getClass(existing)) : "nil",
                (__bridge void *)existing.viewIfLoaded.window,
                (int)existing.isBeingDismissed,
                (int)existing.isBeingPresented,
                existing.transitionCoordinator != nil,
                (__bridge void *)presenterView.window,
                presenter.transitionCoordinator != nil);
        }
        ((void (*)(id, SEL, UIViewController *, BOOL, void (^)(void)))publicPresent.original)(
            self, selector, presented, animated, completion);
        return;
    }
    void (^modernCompletion)(BOOL) = nil;
    if(completion) modernCompletion = ^(BOOL) { completion(); };
    ((void (*)(id, SEL, UIViewController *, BOOL, void (^)(BOOL)))objc_msgSend)(
        self, modernPresent.selector, presented, animated, modernCompletion);
}

typedef id (*ViewInitializer)(id __attribute__((ns_consumed)), SEL, CGRect)
    __attribute__((ns_returns_retained));
id InitializeAlertView(id self __attribute__((ns_consumed)), SEL selector,
                       CGRect frame) __attribute__((ns_returns_retained));
id InitializeAlertView(id self __attribute__((ns_consumed)), SEL selector, CGRect frame) {
    self = ((ViewInitializer)viewInit.original)(self, selector, frame);
    if(self) {
        // Match this native alert root's modern initialization. Its pre-iOS-8
        // host/autoresizing setup otherwise stretches an empty action-sheet
        // header across the window. Stop hosting before setting TAMIC to NO.
        ((void (*)(id, SEL, BOOL))objc_msgSend)(self, viewHosting.selector, NO);
        [(UIView *)self setTranslatesAutoresizingMaskIntoConstraints:NO];
        [(UIView *)self setAutoresizingMask:UIViewAutoresizingNone];
    }
    return self;
}

void Dismiss(UIViewController *self, SEL selector, int transition, void (^completion)(void)) {
    PolicyScope scope(DismissesAlert(self), publicDismiss);
    ((void (*)(id, SEL, int, void (^)(void)))publicDismiss.original)(
        self, selector, transition, completion);
}

void DismissFrom(UIViewController *self, SEL selector, int transition,
                 UIViewController *from, void (^completion)(void)) {
    PolicyScope scope(from ? IsAlert(from) : DismissesAlert(self), privateDismiss);
    UIViewController *presenter = self.presentedViewController
        ? self : self.presentingViewController;
    LC32NoteEmbeddedMoviePresenterDismissal(presenter);
    ((void (*)(id, SEL, int, UIViewController *, void (^)(void)))privateDismiss.original)(
        self, selector, transition, from, completion);
    LC32RestoreEmbeddedMoviePresenter(presenter);
}

void FinishDismiss(UIViewController *self, SEL selector) {
    PolicyScope scope(DismissesAlert(self), finishDismiss);
    ((void (*)(id, SEL))finishDismiss.original)(self, selector);
}

void FinishDismissWithController(UIViewController *self, SEL selector, UIViewController *dismissed) {
    // Newer UIKit passes the dismissed child explicitly; the old no-argument
    // selector is only a notification there. Older releases use the latter.
    //
    // Since iOS 26.4 -[UIWindowController transitionViewDidComplete:fromView:
    // toView:removeFromView:], the pre-iOS-8 presentation path, passes the
    // controller it returns to (self) instead of the dismissed one. UIKit then
    // lists the child as presented for good: its orientation mask keeps
    // deciding for the window, UIKit turns its detached view instead of the
    // root view and drops every later presentation (Time Tangle's logo movies).
    // Clean up the child, as the old method did.
    if(dismissed == self) dismissed = ChildModal(self) ?: dismissed;
    PolicyScope scope(IsAlert(dismissed), finishDismissWithController);
    ((void (*)(id, SEL, UIViewController *))finishDismissWithController.original)(self, selector, dismissed);
}

// Modern alert presentations run through UIPresentationController, whose active
// transition coordinator is only queried when _transitionCoordinator takes its
// modern policy branch. Under a pre-iOS-8 SDK it looks up UIWindowController's
// legacy transition controller instead and returns nil, so
// _UIAlertControllerShimPresenter skips animateAlongsideTransition:completion:
// and dismisses while the alert is still presenting. UIKit drops that
// dismissal, leaving short-lived UIAlertView spinners (Scribble Hero's
// "Loading / Please Wait...") stuck on screen blocking all touches.
id TransitionCoordinator(UIViewController *self, SEL selector) {
    PolicyScope scope(DismissesAlert(self), transitionCoordinator);
    return ((id (*)(id, SEL))transitionCoordinator.original)(self, selector);
}

// The same path fetches the caller's completion block for a finished dismissal
// from _presentationCompletionBlock. iOS 26.4 split UIViewController's single
// pending action in two, and that getter only reads the presentation's: the
// completion of dismissViewControllerAnimated:completion: never ran. Read the
// dismissal's for that one caller. Modern presentation controllers (alerts)
// also use the getter and deliver dismissal completions themselves.
__attribute__((noinline)) id PresentationCompletion(UIViewController *self, SEL selector) {
    void *returnPC = CodeAddress(__builtin_extract_return_addr(__builtin_return_address(0)));
    id block = ((id (*)(id, SEL))presentationCompletion.original)(self, selector);
    Dl_info info = {};
    if(block || !dladdr((void *)((uintptr_t)returnPC - 1), &info) ||
       info.dli_saddr != CodeAddress((void *)windowTransitionDone.original)) return block;
    id action = object_getIvar(self, dismissalAction);
    return action ? object_getIvar(action, dismissalActionCompletion) : nil;
}

void AnimateAlert(id self, SEL selector, id<UIViewControllerContextTransitioning> context,
                   void (^completion)(BOOL)) {
    BOOL alert = IsAlert([context viewControllerForKey:UITransitionContextFromViewControllerKey]) ||
        IsAlert([context viewControllerForKey:UITransitionContextToViewControllerKey]);
    PolicyScope scope(alert, alertAnimator);
    // The modern context deliberately returns no underlying presenter view.
    // The legacy animator instead grabs toViewController.view during dismissal,
    // reparents it into its temporary container and leaves the app invisible.
    ((void (*)(id, SEL, id, void (^)(BOOL)))alertAnimator.original)(self, selector, context, completion);
}

CGFloat BuiltinDuration(id self, SEL selector, int transition) {
    PolicyScope scope(BuiltinAnimatesAlert(self), builtinDuration);
    return ((CGFloat (*)(id, SEL, int))builtinDuration.original)(self, selector, transition);
}

void AnimateBuiltin(id self, SEL selector, id context) {
    PolicyScope scope(BuiltinAnimatesAlert(self), builtinAnimator);
    // Native nonanimated alerts use this animator too. Both its duration and
    // animation phases must use the modern context, not legacy view/delegate
    // callbacks that a UIAlertController presentation controller cannot serve.
    ((void (*)(id, SEL, id))builtinAnimator.original)(self, selector, context);
}

bool PrepareDismissalCompletion(void *nativeImage) {
    dismissalAction = class_getInstanceVariable(UIViewController.class, "_currentDismissalAction");
    dismissalActionCompletion = class_getInstanceVariable(
        NSClassFromString(@"UIViewControllerAction"), "_completion");
    return dismissalAction && dismissalActionCompletion &&
        Prepare(windowTransitionDone, NSClassFromString(@"UIWindowController"),
                "transitionViewDidComplete:fromView:toView:removeFromView:", "v",
                {"@", "@", "@", "B"}, nativeImage) &&
        Prepare(presentationCompletion, UIViewController.class,
                "_presentationCompletionBlock", "@?", {}, nativeImage);
}

bool PrepareAlertHooks(void *nativeImage) {
    Class controller = UIViewController.class;
    Class alertView = NSClassFromString(@"_UIAlertControllerPhoneTVMacView");
    Class animator = NSClassFromString(@"_UIAlertControllerAnimatedTransitioning");
    Class builtin = NSClassFromString(@"UIViewControllerBuiltinTransitionViewAnimator");
    if(!Prepare(alertPolicy, object_getClass(UIAlertController.class), "_shouldUsePresentationController", "B", {}, nativeImage) ||
       !Prepare(publicPresent, controller, "presentViewController:animated:completion:", "v", {"@", "B", "@?"}, nativeImage) ||
       !Prepare(modernPresent, controller, "_presentViewController:animated:completion:", "v", {"@", "B", "@?"}, nativeImage) ||
       !Prepare(viewInit, alertView, "initWithFrame:", "@", {@encode(CGRect)}, nativeImage) ||
       !Prepare(viewHosting, alertView, "_setHostsLayoutEngine:", "v", {"B"}, nativeImage) ||
       !Prepare(publicDismiss, controller, "dismissViewControllerWithTransition:completion:", "v", {"i", "@?"}, nativeImage) ||
       !Prepare(privateDismiss, controller, "_dismissViewControllerWithTransition:from:completion:", "v", {"i", "@", "@?"}, nativeImage) ||
       !Prepare(finishDismiss, controller, "_didFinishDismissTransition", "v", {}, nativeImage) ||
       !Prepare(alertAnimator, animator, "_animateTransition:completionBlock:", "v", {"@", "@?"}, nativeImage) ||
       !Prepare(builtinDelegate, builtin, "delegate", "@", {}, nativeImage) ||
       !Prepare(builtinDuration, builtin, "durationForTransition:", @encode(CGFloat), {"i"}, nativeImage) ||
       !Prepare(builtinAnimator, builtin, "animateTransition:", "v", {"@"}, nativeImage)) return false;
    if([controller instancesRespondToSelector:@selector(_didFinishDismissTransition:)] &&
       !Prepare(finishDismissWithController, controller, "_didFinishDismissTransition:", "v", {"@"}, nativeImage))
        return false;
    if([controller instancesRespondToSelector:@selector(_transitionCoordinator)] &&
       !Prepare(transitionCoordinator, controller, "_transitionCoordinator", "@", {}, nativeImage))
        return false;
    return true;
}
} // namespace

@interface LC32LegacyAlerts : NSObject
@end
@implementation LC32LegacyAlerts
+ (void)load {
    if(dyld_program_sdk_at_least({PLATFORM_IOS, 0x00080000})) return;
    // This missing-selector repair does not depend on the alert-specific
    // presentation/layout hooks being available on this UIKit release.
    RestoreDelayedPresentation();
    Dl_info nativeImage = {};
    if(!dladdr((__bridge const void *)UIViewController.class, &nativeImage)) return;
    if(!Prepare(windowPolicy, object_getClass(UIWindow.class),
                "_transformLayerRotationsAreEnabled", "B", {}, nativeImage.dli_fbase))
        return;
    // Keyboard windows (UITextEffectsWindow and its UIRemoteKeyboardWindow
    // subclass) lay out UIInputSetContainerView with modern Auto Layout
    // constraints. Under a pre-iOS-8 SDK, legacy view-transform rotation keeps
    // the window portrait and rotates the container, and Auto Layout then
    // resets the container's bounds back to the portrait window size — leaving
    // a portrait keyboard clipped off the bottom of a landscape screen. Enable
    // transform-layer rotation on UITextEffectsWindow's hierarchy (leaving
    // game windows on the legacy SDK policy) and let -[UITextEffectsWindow
    // _sceneBounds] take its modern oriented-bounds branch when not in
    // windowing mode so its root constraints match the landscape scene.
    // Prepare both hooks before replacing either so we never half-install.
    Class textEffectsWindow = NSClassFromString(@"UITextEffectsWindow");
    NativeMethod textEffectsPolicy = {};
    bool installKeyboard =
        Prepare(textEffectsPolicy, object_getClass(textEffectsWindow),
                "_transformLayerRotationsAreEnabled", "B", {}, nativeImage.dli_fbase) &&
        Prepare(textEffectsSceneBounds, textEffectsWindow, "_sceneBounds",
                @encode(CGRect), {}, nativeImage.dli_fbase);
    // Presentation, layout and dismissal are a matched native flow. Install
    // alert hooks only if this UIKit version (or an earlier hook) has every
    // prerequisite, independent of the keyboard hooks above.
    bool installAlerts = PrepareAlertHooks(nativeImage.dli_fbase);
    if(PrepareDismissalCompletion(nativeImage.dli_fbase))
        Replace(presentationCompletion, (IMP)PresentationCompletion);
    if(!installKeyboard && !installAlerts) return;
    if(installKeyboard) {
        Replace(textEffectsPolicy, (IMP)UseModernAlertPolicy);
        Replace(textEffectsSceneBounds, (IMP)TextEffectsSceneBounds);
    }
    if(installAlerts) {
        // UIAlertView presents through a native, separate window. The modern
        // presentation controller lays out in window coordinates, so that window
        // must rotate its backing rather than only its root controller's view.
        // Override the subclass policy, leaving every game window's SDK policy
        // unchanged. UIKit supplies the geometry and touch-coordinate conversion.
        NativeMethod shimWindowPolicy = {};
        if(Prepare(shimWindowPolicy,
                   object_getClass(NSClassFromString(@"_UIAlertControllerShimPresenterWindow")),
                   "_transformLayerRotationsAreEnabled", "B", {}, nativeImage.dli_fbase))
            Replace(shimWindowPolicy, (IMP)UseModernAlertPolicy);
        InstallShimWindowFit(NSClassFromString(@"_UIAlertControllerShimPresenterWindow"));
        Replace(alertPolicy, (IMP)UseModernAlertPolicy);
        Replace(publicPresent, (IMP)Present);
        Replace(viewInit, (IMP)InitializeAlertView);
        Replace(publicDismiss, (IMP)Dismiss);
        Replace(privateDismiss, (IMP)DismissFrom);
        Replace(finishDismiss, (IMP)FinishDismiss);
        if(finishDismissWithController.method)
            Replace(finishDismissWithController, (IMP)FinishDismissWithController);
        if(transitionCoordinator.method)
            Replace(transitionCoordinator, (IMP)TransitionCoordinator);
        Replace(alertAnimator, (IMP)AnimateAlert);
        Replace(builtinDuration, (IMP)BuiltinDuration);
        Replace(builtinAnimator, (IMP)AnimateBuiltin);
    }
    Replace(windowPolicy, (IMP)TransformPolicy);
}
@end

// Pre-iOS-8 apps (e.g. i-Gun's CustomAlertView) often subclass UIAlertView
// with cancelButtonTitle:nil otherButtonTitles:nil and add custom UIButton /
// UIImageView subviews in -initWithFrame: and -layoutSubviews. Modern iOS
// backs UIAlertView with UIAlertController and never adds the UIAlertView
// itself to any window, so those alerts show with zero buttons and cannot be
// accepted or dismissed. When a pre-iOS-8 UIAlertView has zero native buttons
// and at least one interactive UIControl subview, present the UIAlertView as a
// real modal view inside the guest's coordinate space so its subviews,
// -layoutSubviews, and button actions work as on iOS 2-6.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"

@interface LC32LegacyCustomAlertState : NSObject
@property(nonatomic, strong) UIView *backdrop;
@property(nonatomic, strong) NSArray<UIView *> *addedLabels;
@property(nonatomic, assign) BOOL visible;
@property(nonatomic, assign) BOOL dismissing;
@property(nonatomic, assign) BOOL appliedFallbackChrome;
@property(nonatomic, strong) UIColor *savedBackgroundColor;
@property(nonatomic, assign) CGFloat savedCornerRadius;
@property(nonatomic, assign) CGFloat savedBorderWidth;
@property(nonatomic, assign) CGColorRef savedBorderColor;
@end

@implementation LC32LegacyCustomAlertState
- (void)setSavedBorderColor:(CGColorRef)color {
    if(_savedBorderColor == color) return;
    if(_savedBorderColor) CGColorRelease(_savedBorderColor);
    _savedBorderColor = color ? CGColorRetain(color) : nullptr;
}
- (void)dealloc {
    if(_savedBorderColor) CGColorRelease(_savedBorderColor);
}
@end

namespace {
char kLegacyCustomAlertStateKey;

void DetachLegacyCustomAlertState(
        UIAlertView *alert, LC32LegacyCustomAlertState *state,
        bool removeBackdropFromSuperview) {
    if(!alert || !state) return;
    state.visible = NO;
    state.dismissing = YES;
    for(UIView *label in state.addedLabels) {
        if(label.superview == alert) [label removeFromSuperview];
    }
    if(alert.superview == state.backdrop) [alert removeFromSuperview];
    if(removeBackdropFromSuperview) [state.backdrop removeFromSuperview];
    if(state.appliedFallbackChrome) {
        alert.backgroundColor = state.savedBackgroundColor;
        alert.layer.cornerRadius = state.savedCornerRadius;
        alert.layer.borderWidth = state.savedBorderWidth;
        alert.layer.borderColor = state.savedBorderColor;
    }
    if(objc_getAssociatedObject(alert, &kLegacyCustomAlertStateKey) == state) {
        objc_setAssociatedObject(
            alert, &kLegacyCustomAlertStateKey, nil,
            OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
}

bool ExtractNonIdentityAffineTransform3D(
        const CATransform3D &t, CGAffineTransform *outAffine) {
    // Inspect CATransform3D struct fields directly to avoid linking QuartzCore
    // in standalone UIKit host/simulator tests.
    if(t.m13 != 0 || t.m14 != 0 || t.m23 != 0 || t.m24 != 0 ||
       t.m31 != 0 || t.m32 != 0 || t.m33 != 1 || t.m34 != 0 ||
       t.m43 != 0 || t.m44 != 1)
        return false;
    if(t.m11 == 1 && t.m12 == 0 && t.m21 == 0 && t.m22 == 1 &&
       t.m41 == 0 && t.m42 == 0)
        return false;
    *outAffine = CGAffineTransformMake(t.m11, t.m12, t.m21, t.m22, t.m41, t.m42);
    return true;
}

void ComputeLegacyCustomAlertBackdropGeometry(
        UIView *container, CGRect *outBounds, CGPoint *outCenter,
        CGAffineTransform *outTransform, BOOL *outUsesSublayerInverse) {
    const CGRect bounds = container.bounds;
    *outBounds = CGRectMake(0.0, 0.0, bounds.size.width, bounds.size.height);
    *outCenter = CGPointMake(CGRectGetMidX(bounds), CGRectGetMidY(bounds));
    *outTransform = CGAffineTransformIdentity;
    *outUsesSublayerInverse = NO;

    CGAffineTransform sub = CGAffineTransformIdentity;
    if(!ExtractNonIdentityAffineTransform3D(container.layer.sublayerTransform, &sub))
        return;
    const CGFloat det = sub.a * sub.d - sub.b * sub.c;
    const CGFloat scaleX = hypot(sub.a, sub.b);
    const CGFloat scaleY = hypot(sub.c, sub.d);
    if(!(fabs(det) > 1e-6) || !(scaleX > 1e-4) || !(scaleY > 1e-4) ||
       !isfinite(scaleX) || !isfinite(scaleY))
        return;

    const CGPoint anchor = {
        bounds.origin.x + container.layer.anchorPoint.x * bounds.size.width,
        bounds.origin.y + container.layer.anchorPoint.y * bounds.size.height,
    };
    // Core Animation maps sublayer point p to container point q via:
    //   q = Translate(+anchor) * sub * Translate(-anchor) * p
    CGAffineTransform toContainer =
        CGAffineTransformMakeTranslation(-anchor.x, -anchor.y);
    toContainer = CGAffineTransformConcat(toContainer, sub);
    toContainer = CGAffineTransformConcat(
        toContainer, CGAffineTransformMakeTranslation(anchor.x, anchor.y));
    const CGAffineTransform toSublayer = CGAffineTransformInvert(toContainer);
    const CGPoint viewportCenter = {
        CGRectGetMidX(bounds), CGRectGetMidY(bounds),
    };
    const CGPoint mappedCenter =
        CGPointApplyAffineTransform(viewportCenter, toSublayer);
    const CGFloat angle = atan2(sub.b, sub.a);
    const CGFloat avgScale = (scaleX + scaleY) * 0.5;
    if(!isfinite(mappedCenter.x) || !isfinite(mappedCenter.y) ||
       !isfinite(angle) || !(avgScale > 1e-4))
        return;

    *outBounds = CGRectMake(
        0.0, 0.0, bounds.size.width / avgScale, bounds.size.height / avgScale);
    *outCenter = mappedCenter;
    *outTransform = CGAffineTransformMakeRotation(-angle);
    *outUsesSublayerInverse = YES;
}
} // namespace

@interface LC32LegacyCustomAlertBackdropView : UIView
@property(nonatomic, weak) UIAlertView *alertView;
@property(nonatomic, weak) LC32LegacyCustomAlertState *state;
@end

@implementation LC32LegacyCustomAlertBackdropView
- (void)didMoveToWindow {
    [super didMoveToWindow];
    if(!self.window) {
        UIAlertView *alert = self.alertView;
        LC32LegacyCustomAlertState *state = self.state;
        if(alert && state && !state.dismissing) {
            self.userInteractionEnabled = NO;
            self.hidden = YES;
            DetachLegacyCustomAlertState(alert, state, false);
            dispatch_async(dispatch_get_main_queue(), ^{
                [self removeFromSuperview];
            });
        }
    }
}

- (void)layoutSubviews {
    [super layoutSubviews];
    UIAlertView *alert = self.alertView;
    if(alert && alert.superview == self) {
        alert.center = CGPointMake(
            CGRectGetMidX(self.bounds), CGRectGetMidY(self.bounds));
    }
}

- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    if(self.hidden || !self.userInteractionEnabled || self.alpha < 0.01)
        return nil;
    UIAlertView *alert = self.alertView;
    if(alert && !alert.hidden && alert.userInteractionEnabled &&
       alert.alpha >= 0.01) {
        CGPoint ptInAlert = [self convertPoint:point toView:alert];
        UIView *hit = [alert hitTest:ptInAlert withEvent:event];
        if(hit) return hit;
        for(UIView *sub in [alert.subviews reverseObjectEnumerator]) {
            if(sub.hidden || !sub.userInteractionEnabled || sub.alpha < 0.01)
                continue;
            CGPoint ptInSub = [alert convertPoint:ptInAlert toView:sub];
            UIView *subHit = [sub hitTest:ptInSub withEvent:event];
            if(subHit) return subHit;
        }
    }
    return [self pointInside:point withEvent:event] ? self : nil;
}
@end

namespace {
bool AlertHasInteractiveControl(UIView *view) {
    for(UIView *sub in view.subviews) {
        if(sub.hidden || !sub.userInteractionEnabled || sub.alpha < 0.01)
            continue;
        if([sub isKindOfClass:UIControl.class] && ((UIControl *)sub).enabled)
            return true;
        if(AlertHasInteractiveControl(sub)) return true;
    }
    return false;
}

bool AlertHasVisibleLabel(UIView *view) {
    for(UIView *sub in view.subviews) {
        if(sub.hidden || sub.alpha < 0.01) continue;
        if([sub isKindOfClass:UILabel.class]) return true;
    }
    return false;
}

bool AlertHasLargeBackgroundImage(UIView *view) {
    for(UIView *sub in view.subviews) {
        if(sub.hidden || sub.alpha < 0.01) continue;
        if([sub isKindOfClass:UIImageView.class] &&
           sub.bounds.size.width >= 200.0 && sub.bounds.size.height >= 100.0)
            return true;
    }
    return false;
}

UIWindow *FindLegacyCustomAlertWindow(UIWindow *preferredWindow) {
    if(preferredWindow && !preferredWindow.hidden &&
       preferredWindow.userInteractionEnabled && preferredWindow.windowScene) {
        return preferredWindow;
    }
    UIWindow *fallback = nil;
    for(UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if(![scene isKindOfClass:UIWindowScene.class]) continue;
        UIWindowScene *windowScene = (UIWindowScene *)scene;
        const bool active =
            windowScene.activationState == UISceneActivationStateForegroundActive;
        for(UIWindow *win in windowScene.windows) {
            if(win.hidden || !win.userInteractionEnabled ||
               win.windowLevel != UIWindowLevelNormal)
                continue;
            if(active && win.isKeyWindow) return win;
            if(!fallback || (active && !fallback.isKeyWindow)) fallback = win;
        }
    }
    return fallback;
}

bool RootViewHasVisibleSiblingAbove(UIWindow *window, UIView *rootView) {
    NSArray<UIView *> *subviews = window.subviews;
    NSUInteger idx = [subviews indexOfObjectIdenticalTo:rootView];
    if(idx == NSNotFound) return true;
    for(NSUInteger i = idx + 1; i < subviews.count; i++) {
        UIView *sibling = subviews[i];
        if([sibling isKindOfClass:LC32LegacyCustomAlertBackdropView.class])
            continue;
        if(!sibling.hidden && sibling.alpha >= 0.01 &&
           sibling.bounds.size.width > 0 && sibling.bounds.size.height > 0)
            return true;
    }
    return false;
}

UIView *FindLegacyCustomAlertHostView(UIWindow *preferredWindow) {
    UIWindow *window = FindLegacyCustomAlertWindow(preferredWindow);
    if(!window) return nil;
    UIViewController *root = window.rootViewController;
    SEL canvasSel = sel_registerName("guestCanvasView");
    if(root && !root.presentedViewController &&
       [root respondsToSelector:canvasSel]) {
        UIView *rootView = root.viewIfLoaded;
        UIView *canvas = ((UIView *(*)(id, SEL))objc_msgSend)(root, canvasSel);
        if(rootView && !RootViewHasVisibleSiblingAbove(window, rootView) &&
           canvas && canvas.window == window && !canvas.hidden &&
           canvas.bounds.size.width > 0 && canvas.bounds.size.height > 0) {
            return canvas;
        }
    }
    return window;
}
} // namespace

extern "C" bool LC32TryShowLegacyCustomAlertView(
        UIAlertView *alert, UIWindow *preferredWindow) {
    if(!alert || dyld_program_sdk_at_least({PLATFORM_IOS, 0x00080000}))
        return false;
    LC32LegacyCustomAlertState *existing =
        objc_getAssociatedObject(alert, &kLegacyCustomAlertStateKey);
    if(existing) return true;
    if(alert.alertViewStyle != UIAlertViewStyleDefault ||
       alert.numberOfButtons != 0 || !AlertHasInteractiveControl(alert))
        return false;
    UIView *container = FindLegacyCustomAlertHostView(preferredWindow);
    if(!container || container.bounds.size.width <= 0 ||
       container.bounds.size.height <= 0)
        return false;

    CGRect backdropBounds = CGRectZero;
    CGPoint backdropCenter = CGPointZero;
    CGAffineTransform backdropTransform = CGAffineTransformIdentity;
    BOOL usesSublayerInverse = NO;
    ComputeLegacyCustomAlertBackdropGeometry(
        container, &backdropBounds, &backdropCenter, &backdropTransform,
        &usesSublayerInverse);
    if(backdropBounds.size.width <= 0 || backdropBounds.size.height <= 0)
        return false;

    const CGFloat width = fmin(284.0, backdropBounds.size.width - 20.0);
    const CGFloat textWidth = fmax(40.0, width - 28.0);
    const CGFloat maxTextHeight = fmax(40.0, backdropBounds.size.height * 0.6);

    NSMutableArray<UIView *> *addedLabels = [NSMutableArray array];
    CGFloat contentBottom = 14.0;
    if(!AlertHasVisibleLabel(alert)) {
        NSString *title = alert.title;
        NSString *message = alert.message;
        if(title.length > 0) {
            UILabel *label = [[UILabel alloc] initWithFrame:CGRectZero];
            label.text = title;
            label.font = [UIFont boldSystemFontOfSize:18.0];
            label.textColor = UIColor.whiteColor;
            label.backgroundColor = UIColor.clearColor;
            label.textAlignment = NSTextAlignmentCenter;
            label.numberOfLines = 0;
            label.lineBreakMode = NSLineBreakByWordWrapping;
            label.shadowColor = [UIColor colorWithWhite:0.0 alpha:0.65];
            label.shadowOffset = CGSizeMake(0.0, -1.0);
            label.userInteractionEnabled = NO;
            CGSize fitted = [label sizeThatFits:CGSizeMake(textWidth, maxTextHeight)];
            CGFloat h = ceil(fitted.height);
            label.frame = CGRectMake(14.0, contentBottom, textWidth, h);
            contentBottom += h;
            [addedLabels addObject:label];
        }
        if(message.length > 0) {
            if(addedLabels.count > 0) contentBottom += 8.0;
            UILabel *label = [[UILabel alloc] initWithFrame:CGRectZero];
            label.text = message;
            label.font = [UIFont systemFontOfSize:16.0];
            label.textColor = UIColor.whiteColor;
            label.backgroundColor = UIColor.clearColor;
            label.textAlignment = NSTextAlignmentCenter;
            label.numberOfLines = 0;
            label.lineBreakMode = NSLineBreakByWordWrapping;
            label.shadowColor = [UIColor colorWithWhite:0.0 alpha:0.65];
            label.shadowOffset = CGSizeMake(0.0, -1.0);
            label.userInteractionEnabled = NO;
            CGSize fitted = [label sizeThatFits:CGSizeMake(textWidth, maxTextHeight)];
            CGFloat h = ceil(fitted.height);
            label.frame = CGRectMake(14.0, contentBottom, textWidth, h);
            contentBottom += h;
            [addedLabels addObject:label];
        }
    }

    const CGFloat height = fmax(
        136.0, fmin(contentBottom + 64.0, backdropBounds.size.height - 40.0));

    LC32LegacyCustomAlertBackdropView *backdrop =
        [[LC32LegacyCustomAlertBackdropView alloc] initWithFrame:backdropBounds];
    backdrop.bounds = backdropBounds;
    backdrop.center = backdropCenter;
    backdrop.transform = backdropTransform;
    backdrop.autoresizingMask = usesSublayerInverse
        ? UIViewAutoresizingNone
        : (UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight);
    backdrop.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.45];
    backdrop.userInteractionEnabled = YES;
    backdrop.alertView = alert;

    LC32LegacyCustomAlertState *state = [[LC32LegacyCustomAlertState alloc] init];
    state.backdrop = backdrop;
    state.addedLabels = addedLabels;
    state.visible = YES;
    backdrop.state = state;

    objc_setAssociatedObject(
        alert, &kLegacyCustomAlertStateKey, state, OBJC_ASSOCIATION_RETAIN_NONATOMIC);

    auto aborted = ^bool(void) {
        return state.dismissing ||
            objc_getAssociatedObject(alert, &kLegacyCustomAlertStateKey) != state;
    };

    if(!AlertHasLargeBackgroundImage(alert)) {
        state.appliedFallbackChrome = YES;
        state.savedBackgroundColor = alert.backgroundColor;
        state.savedCornerRadius = alert.layer.cornerRadius;
        state.savedBorderWidth = alert.layer.borderWidth;
        state.savedBorderColor = alert.layer.borderColor;
        alert.backgroundColor =
            [UIColor colorWithRed:0.09 green:0.15 blue:0.27 alpha:0.92];
        alert.layer.cornerRadius = 10.0;
        alert.layer.borderWidth = 2.0;
        alert.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.75].CGColor;
        if(aborted()) {
            DetachLegacyCustomAlertState(alert, state, true);
            return true;
        }
    }

    id<UIAlertViewDelegate> delegate = alert.delegate;
    if([delegate respondsToSelector:@selector(willPresentAlertView:)]) {
        [delegate willPresentAlertView:alert];
        if(aborted()) {
            DetachLegacyCustomAlertState(alert, state, true);
            return true;
        }
    }

    alert.hidden = NO;
    alert.alpha = 1.0;
    alert.userInteractionEnabled = YES;
    alert.clipsToBounds = NO;
    alert.bounds = CGRectMake(0.0, 0.0, width, height);
    alert.center = CGPointMake(
        CGRectGetMidX(backdrop.bounds), CGRectGetMidY(backdrop.bounds));
    if(aborted()) {
        DetachLegacyCustomAlertState(alert, state, true);
        return true;
    }
    for(UIView *label in addedLabels) [alert addSubview:label];
    if(aborted()) {
        DetachLegacyCustomAlertState(alert, state, true);
        return true;
    }
    [backdrop addSubview:alert];
    [container addSubview:backdrop];
    if(aborted()) {
        DetachLegacyCustomAlertState(alert, state, true);
        return true;
    }
    [alert setNeedsLayout];
    [alert layoutIfNeeded];

    if(aborted()) {
        DetachLegacyCustomAlertState(alert, state, true);
        return true;
    }

    fprintf(stderr,
        "LC32: presenting custom-subview %s as legacy modal view in %s (%.0fx%.0f)\n",
        class_getName(object_getClass(alert)),
        class_getName(object_getClass(container)),
        backdropBounds.size.width, backdropBounds.size.height);

    id<UIAlertViewDelegate> postDelegate = alert.delegate;
    if([postDelegate respondsToSelector:@selector(didPresentAlertView:)])
        [postDelegate didPresentAlertView:alert];
    return true;
}

extern "C" bool LC32TryDismissLegacyCustomAlertView(
        UIAlertView *alert, NSInteger buttonIndex, BOOL animated) {
    if(!alert) return false;
    LC32LegacyCustomAlertState *state =
        objc_getAssociatedObject(alert, &kLegacyCustomAlertStateKey);
    if(!state) return false;
    if(state.dismissing) return true;
    state.dismissing = YES;
    state.visible = NO;
    state.backdrop.userInteractionEnabled = NO;

    UIAlertView *strongAlert = alert;
    id<UIAlertViewDelegate> delegate = strongAlert.delegate;
    if([delegate respondsToSelector:@selector(alertView:willDismissWithButtonIndex:)])
        [delegate alertView:strongAlert willDismissWithButtonIndex:buttonIndex];

    void (^finish)(void) = ^{
        DetachLegacyCustomAlertState(strongAlert, state, true);
        id<UIAlertViewDelegate> didDelegate = strongAlert.delegate;
        if([didDelegate respondsToSelector:@selector(alertView:didDismissWithButtonIndex:)])
            [didDelegate alertView:strongAlert didDismissWithButtonIndex:buttonIndex];
    };

    if(animated) {
        [UIView animateWithDuration:0.15 animations:^{
            state.backdrop.alpha = 0.0;
        } completion:^(BOOL) {
            finish();
        }];
    } else {
        finish();
    }
    return true;
}

extern "C" bool LC32IsLegacyCustomAlertViewVisible(UIAlertView *alert) {
    if(!alert) return false;
    LC32LegacyCustomAlertState *state =
        objc_getAssociatedObject(alert, &kLegacyCustomAlertStateKey);
    return state != nil && state.visible;
}

#pragma clang diagnostic pop
