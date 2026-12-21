#import <UIKit/UIKit.h>
#import <CoreGraphics/CoreGraphics+LC32.h>
#import <LC32/LC32.h>

/*
 * Guest UIKit shims are generated from the iOS 10.3 SDK, but 32-bit apps
 * built with Xcode 9+ (iOS 11+ SDK) still ship armv7 slices and gate iOS 11
 * safe-area and scroll-view APIs on runtime OS version checks such as
 * -[NSProcessInfo isOperatingSystemAtLeastVersion:]. Bridge these methods to
 * the modern host UIKit peers so they do not raise unrecognized-selector
 * aborts on modern iOS.
 */

@implementation UIView (LC32SafeArea)

- (UILayoutGuide *)safeAreaLayoutGuide {
    static uint64_t hostSelector __attribute__((aligned(8)));
    const uint64_t selector = LC32CachedHostSelector(
        &hostSelector, @selector(safeAreaLayoutGuide), NO);
    id guestResult = LC32InvokeHostObjectSelector(
        self.host_self, selector, (uint64_t)0);
    return LC32ReturnBorrowedGuestObject(guestResult);
}

- (UIEdgeInsets)safeAreaInsets {
    static uint64_t hostSelector __attribute__((aligned(8)));
    const uint64_t selector = LC32CachedHostSelector(
        &hostSelector, @selector(safeAreaInsets), YES);
    LC32Floats4_64 hostResult;
    LC32InvokeHostSelector(self.host_self, selector,
        &hostResult, sizeof(hostResult), (uint64_t)0);
    UIEdgeInsets guestResult;
    LC32Guest4Floats(&hostResult, &guestResult);
    return guestResult;
}

- (void)safeAreaInsetsDidChange {
    static uint64_t hostSelector __attribute__((aligned(8)));
    const uint64_t selector = LC32CachedHostSelector(
        &hostSelector, @selector(safeAreaInsetsDidChange), NO);
    (void)LC32InvokeHostSelector(self.host_self, selector, (uint64_t)0);
}

- (BOOL)insetsLayoutMarginsFromSafeArea {
    static uint64_t hostSelector __attribute__((aligned(8)));
    const uint64_t selector = LC32CachedHostSelector(
        &hostSelector, @selector(insetsLayoutMarginsFromSafeArea), NO);
    return (BOOL)(uint8_t)LC32InvokeHostSelector(
        self.host_self, selector, (uint64_t)0);
}

- (void)setInsetsLayoutMarginsFromSafeArea:(BOOL)insetsLayoutMarginsFromSafeArea {
    static uint64_t hostSelector __attribute__((aligned(8)));
    const uint64_t selector = LC32CachedHostSelector(
        &hostSelector, @selector(setInsetsLayoutMarginsFromSafeArea:), NO);
    (void)LC32InvokeHostSelector(self.host_self, selector,
        (uint64_t)(insetsLayoutMarginsFromSafeArea ? 1 : 0), (uint64_t)0);
}

@end

@implementation UIScrollView (LC32SafeArea)

- (NSInteger)contentInsetAdjustmentBehavior {
    static uint64_t hostSelector __attribute__((aligned(8)));
    const uint64_t selector = LC32CachedHostSelector(
        &hostSelector, @selector(contentInsetAdjustmentBehavior), NO);
    return (NSInteger)(int64_t)LC32InvokeHostSelector(
        self.host_self, selector, (uint64_t)0);
}

- (void)setContentInsetAdjustmentBehavior:(NSInteger)behavior {
    static uint64_t hostSelector __attribute__((aligned(8)));
    const uint64_t selector = LC32CachedHostSelector(
        &hostSelector, @selector(setContentInsetAdjustmentBehavior:), NO);
    (void)LC32InvokeHostSelector(self.host_self, selector,
        (uint64_t)(int64_t)behavior, (uint64_t)0);
}

- (UIEdgeInsets)adjustedContentInset {
    static uint64_t hostSelector __attribute__((aligned(8)));
    const uint64_t selector = LC32CachedHostSelector(
        &hostSelector, @selector(adjustedContentInset), YES);
    LC32Floats4_64 hostResult;
    LC32InvokeHostSelector(self.host_self, selector,
        &hostResult, sizeof(hostResult), (uint64_t)0);
    UIEdgeInsets guestResult;
    LC32Guest4Floats(&hostResult, &guestResult);
    return guestResult;
}

- (void)adjustedContentInsetDidChange {
    static uint64_t hostSelector __attribute__((aligned(8)));
    const uint64_t selector = LC32CachedHostSelector(
        &hostSelector, @selector(adjustedContentInsetDidChange), NO);
    (void)LC32InvokeHostSelector(self.host_self, selector, (uint64_t)0);
}

- (UILayoutGuide *)contentLayoutGuide {
    static uint64_t hostSelector __attribute__((aligned(8)));
    const uint64_t selector = LC32CachedHostSelector(
        &hostSelector, @selector(contentLayoutGuide), NO);
    id guestResult = LC32InvokeHostObjectSelector(
        self.host_self, selector, (uint64_t)0);
    return LC32ReturnBorrowedGuestObject(guestResult);
}

- (UILayoutGuide *)frameLayoutGuide {
    static uint64_t hostSelector __attribute__((aligned(8)));
    const uint64_t selector = LC32CachedHostSelector(
        &hostSelector, @selector(frameLayoutGuide), NO);
    id guestResult = LC32InvokeHostObjectSelector(
        self.host_self, selector, (uint64_t)0);
    return LC32ReturnBorrowedGuestObject(guestResult);
}

@end

@implementation UIViewController (LC32SafeArea)

- (UIEdgeInsets)additionalSafeAreaInsets {
    static uint64_t hostSelector __attribute__((aligned(8)));
    const uint64_t selector = LC32CachedHostSelector(
        &hostSelector, @selector(additionalSafeAreaInsets), YES);
    LC32Floats4_64 hostResult;
    LC32InvokeHostSelector(self.host_self, selector,
        &hostResult, sizeof(hostResult), (uint64_t)0);
    UIEdgeInsets guestResult;
    LC32Guest4Floats(&hostResult, &guestResult);
    return guestResult;
}

- (void)setAdditionalSafeAreaInsets:(UIEdgeInsets)insets {
    static uint64_t hostSelector __attribute__((aligned(8)));
    const uint64_t selector = LC32CachedHostSelector(
        &hostSelector, @selector(setAdditionalSafeAreaInsets:), NO);
    LC32Floats4_64 hostInsets;
    LC32Host4Floats(&insets, &hostInsets);
    (void)LC32InvokeHostSelector(self.host_self, selector,
        LC32HostAggregateArgument(&hostInsets), (uint64_t)0);
}

- (void)viewSafeAreaInsetsDidChange {
    static uint64_t hostSelector __attribute__((aligned(8)));
    const uint64_t selector = LC32CachedHostSelector(
        &hostSelector, @selector(viewSafeAreaInsetsDidChange), NO);
    (void)LC32InvokeHostSelector(self.host_self, selector, (uint64_t)0);
}

@end
