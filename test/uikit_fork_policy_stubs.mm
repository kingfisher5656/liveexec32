#import <UIKit/UIKit.h>

// Fork-only UIKit.mm policies referenced by LegacyRotation.mm. The native
// rotation fixtures do not use the fixed phone canvas or portrait hosting.

// LiveExec32Shared's guest-class query (AdoptRootSwallowedByGuestWindow asks
// it of window classes that override -addSubview:, such as UIKit's
// UITextEffectsWindow): the fixtures have no guest classes.
@interface NSObject (LC32RotationTestBridge)
- (BOOL)isGuestClass;
@end
@implementation NSObject (LC32RotationTestBridge)
- (BOOL)isGuestClass { return NO; }
@end
extern "C" bool LC32FullScreenRootlessHostingActive(void) { return false; }
extern "C" void LC32RefitPortraitPhoneCanvasWindowNow(UIWindow *) {}
extern "C" void LC32RefitPortraitPhoneCanvasWindowLater(UIWindow *) {}
extern "C" bool LC32UIKitFixedPortraitPhoneCanvasSize(CGSize *) {
    return false;
}
extern "C" bool LC32UIKitPortraitCanvasTurnsController(
        UIWindow *, UIViewController *) {
    return false;
}
extern "C" void LC32UIKitKeepPresentedPhoneCanvasTurn(
        UIWindow *, UIViewController *, void (^rotate)(void)) {
    if(rotate) rotate();
}
extern "C" bool LC32UIKitKeepsLegacyScenePortrait(void) { return false; }
extern "C" bool LC32UIKitReportsLaunchTurnFromPortrait(UIViewController *) { return false; }
extern "C" bool LC32UIKitClassicIPadWindowOwnsOrientation(UIWindow *) {
    return false;
}
extern "C" void LC32UIKitFitClassicIPadWindow(UIWindow *) {}
extern "C" void LC32UIKitRestoreClassicIPadWindowSize(UIWindow *) {}
extern "C" bool LC32UIKitGuestGetsClassicIPadScreen(void) { return false; }
extern "C" long LC32UIKitClassicIPadUprightSide(UIWindow *, long) { return 0; }
extern "C" long LC32UIKitGuestRootlessStatusBarSide(void) { return 0; }
extern "C" UIInterfaceOrientationMask LC32UIKitGuestDeclaredOrientations(void) {
    return 0;
}
extern "C" UIInterfaceOrientationMask
LC32UIKitLegacyControllerSupportedOrientations(UIViewController *) {
    return 0;
}
extern "C" bool LC32UIKitModernIPadRootKeepsPortrait(
        UIWindow *, UIViewController *, UIInterfaceOrientation) {
    return false;
}
extern "C" NSInteger LC32UIKitPortraitHostedStatusBarOrientation(void) { return 0; }
extern "C" void LC32UIKitPortraitHostedSideChanged(UIInterfaceOrientation) {}
extern "C" bool LC32UIKitWindowIsPortraitHosted(UIWindow *) { return false; }
extern "C" bool LC32UIKitControllerIsInPortraitHostedCanvas(UIViewController *) {
    return false;
}
extern "C" void LC32UIKitWindowRootControllerChanged(UIWindow *) {}
extern "C" void LC32UIKitSyncLegacyPortraitWindow(UIWindow *, bool) {}
extern "C" void LC32UIKitWindowLayersRebuilt(UIWindow *) {}
extern "C" bool LC32UIKitHoldsRendererLaunchRotation(UIWindow *, UIViewController *) {
    return false;
}
extern "C" void LC32UIKitNoteRootlessControllerOrientation(
    UIViewController *, UIInterfaceOrientation) {}
