#import <GameKit/GameKit.h>
#import <dispatch/dispatch.h>
#import <objc/runtime.h>

static char LC32GKAuthenticateHandlerKey;

/*
 * Native GameKit is available to the host, but forwarding a guest block to
 * it requires a dedicated ARM32/ARM64 block ABI bridge.  Keep legacy games
 * running without Game Center until that bridge exists: finish authentication
 * locally as unavailable and ensure block-taking leaderboard fallbacks stay
 * entirely in guest code.
 */
@implementation GKLocalPlayer (LC32BlockCompatibility)

- (void (^)(UIViewController *, NSError *))authenticateHandler {
    return objc_getAssociatedObject(self, &LC32GKAuthenticateHandlerKey);
}

- (void)setAuthenticateHandler:(void (^)(UIViewController *, NSError *))handler {
    void (^copied)(UIViewController *, NSError *) = [handler copy];
    objc_setAssociatedObject(self, &LC32GKAuthenticateHandlerKey, copied,
        OBJC_ASSOCIATION_RETAIN);
    if(copied) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if(objc_getAssociatedObject(self, &LC32GKAuthenticateHandlerKey) !=
                    copied) {
                return;
            }
            NSError *error = [NSError errorWithDomain:GKErrorDomain
                                                 code:GKErrorNotSupported
                                             userInfo:nil];
            copied(nil, error);
        });
        [copied release];
    }
}

- (BOOL)isAuthenticated {
    return NO;
}

- (void)loadDefaultLeaderboardCategoryIDWithCompletionHandler:
        (void (^)(NSString *, NSError *))completionHandler {
    if(completionHandler) completionHandler(nil, nil);
}

- (void)loadDefaultLeaderboardIdentifierWithCompletionHandler:
        (void (^)(NSString *, NSError *))completionHandler {
    if(completionHandler) completionHandler(nil, nil);
}

@end
