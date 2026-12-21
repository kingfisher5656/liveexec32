#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

#include <math.h>
#include <stdio.h>

@interface UIView (LC32SafeAreaTest)
@property(nonatomic, readonly, strong) UILayoutGuide *safeAreaLayoutGuide;
@property(nonatomic, readonly) UIEdgeInsets safeAreaInsets;
- (void)safeAreaInsetsDidChange;
@property(nonatomic) BOOL insetsLayoutMarginsFromSafeArea;
@end

@interface UIScrollView (LC32SafeAreaTest)
@property(nonatomic) NSInteger contentInsetAdjustmentBehavior;
@property(nonatomic, readonly) UIEdgeInsets adjustedContentInset;
- (void)adjustedContentInsetDidChange;
@property(nonatomic, readonly, strong) UILayoutGuide *contentLayoutGuide;
@property(nonatomic, readonly, strong) UILayoutGuide *frameLayoutGuide;
@end

@interface UIViewController (LC32SafeAreaTest)
@property(nonatomic) UIEdgeInsets additionalSafeAreaInsets;
- (void)viewSafeAreaInsetsDidChange;
@end

static int report(const char *name, int passed) {
    printf("uikit-safe-area-%s: %s\n", name, passed ? "PASS" : "FAIL");
    return passed;
}

static int edgeInsetsEqual(UIEdgeInsets a, UIEdgeInsets b) {
    return fabsf(a.top - b.top) < 1e-3f &&
        fabsf(a.left - b.left) < 1e-3f &&
        fabsf(a.bottom - b.bottom) < 1e-3f &&
        fabsf(a.right - b.right) < 1e-3f;
}

static int edgeInsetsFinite(UIEdgeInsets a) {
    return isfinite(a.top) && isfinite(a.left) &&
        isfinite(a.bottom) && isfinite(a.right);
}

int main(void) {
    setvbuf(stdout, NULL, _IONBF, 0);
    int passed = 1;

    @autoreleasepool {
        UIView *view = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 320, 480)];
        UILayoutGuide *guide = view.safeAreaLayoutGuide;
        CGRect layoutFrame = guide.layoutFrame;
        UIEdgeInsets viewInsets = view.safeAreaInsets;
        [view safeAreaInsetsDidChange];
        const BOOL origMargins = view.insetsLayoutMarginsFromSafeArea;
        view.insetsLayoutMarginsFromSafeArea = !origMargins;
        const BOOL toggledMargins = view.insetsLayoutMarginsFromSafeArea;
        view.insetsLayoutMarginsFromSafeArea = origMargins;

        const int viewPassed =
            [view respondsToSelector:@selector(safeAreaLayoutGuide)] &&
            guide != nil &&
            [guide isKindOfClass:UILayoutGuide.class] &&
            guide.topAnchor != nil &&
            guide.bottomAnchor != nil &&
            guide.leftAnchor != nil &&
            guide.rightAnchor != nil &&
            isfinite(layoutFrame.size.width) &&
            isfinite(layoutFrame.size.height) &&
            edgeInsetsFinite(viewInsets) &&
            toggledMargins == !origMargins &&
            view.insetsLayoutMarginsFromSafeArea == origMargins;
        passed &= report("view", viewPassed);

        UIScrollView *scroll =
            [[UIScrollView alloc] initWithFrame:CGRectMake(0, 0, 320, 480)];
        scroll.contentInsetAdjustmentBehavior = 2; /* Never */
        const NSInteger behavior = scroll.contentInsetAdjustmentBehavior;
        const UIEdgeInsets adjusted = scroll.adjustedContentInset;
        [scroll adjustedContentInsetDidChange];
        UILayoutGuide *contentGuide = scroll.contentLayoutGuide;
        UILayoutGuide *frameGuide = scroll.frameLayoutGuide;

        const int scrollPassed =
            behavior == 2 &&
            edgeInsetsFinite(adjusted) &&
            contentGuide != nil &&
            [contentGuide isKindOfClass:UILayoutGuide.class] &&
            frameGuide != nil &&
            [frameGuide isKindOfClass:UILayoutGuide.class];
        passed &= report("scrollview", scrollPassed);

        UIViewController *controller = [[UIViewController alloc] init];
        const UIEdgeInsets targetInsets = UIEdgeInsetsMake(10.0f, 20.0f, 30.0f, 40.0f);
        controller.additionalSafeAreaInsets = targetInsets;
        const UIEdgeInsets readInsets = controller.additionalSafeAreaInsets;
        [controller viewSafeAreaInsetsDidChange];

        const int controllerPassed = edgeInsetsEqual(readInsets, targetInsets);
        passed &= report("viewcontroller", controllerPassed);
    }

    printf("uikit-safe-area-regression: %s\n", passed ? "PASS" : "FAIL");
    return !passed;
}
