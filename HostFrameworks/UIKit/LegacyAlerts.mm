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
