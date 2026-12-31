#import <GameKit/GameKit.h>
#import <LC32/LC32.h>
#import <dispatch/dispatch.h>

static void LC32GKDeliverLocalError(
        void (^completionHandler)(NSError *error), GKErrorCode code) {
    if(!completionHandler) return;
    void (^copiedHandler)(NSError *) = [completionHandler copy];
    dispatch_async(dispatch_get_main_queue(), ^{
        NSError *error = [NSError errorWithDomain:GKErrorDomain
                                             code:code
                                         userInfo:nil];
        copiedHandler(error);
        [copiedHandler release];
    });
}

static void LC32GKDeliverUnauthenticatedError(
        void (^completionHandler)(NSError *error)) {
    LC32GKDeliverLocalError(completionHandler, GKErrorNotAuthenticated);
}

/*
 * Some games built with early Apple LLVM versions set BLOCK_HAS_SIGNATURE on
 * these callbacks while leaving the descriptor's signature pointer null.
 * GameKit already specifies each callback ABI, so capture the legacy block in
 * a current-compiler wrapper whose descriptor the generic host bridge can
 * parse.  Invoking the captured block in guest code does not inspect its
 * descriptor, and the wrapper's copy helper preserves its normal lifetime.
 */

@implementation GKAchievement (LC32LegacyBlockCompatibility)

+ (void)reportAchievements:(NSArray *)achievements
     withCompletionHandler:(void (^)(NSError *error))completionHandler {
    /*
     * Guest GKLocalPlayer currently reports isAuthenticated == NO, so games
     * skip loading achievement metadata. Modern host GameKit can still invoke
     * reportAchievements:withCompletionHandler: with a nil error, which breaks
     * games (e.g. ZombieSmash) that only look up loaded metadata on a
     * successful report. Fail locally with GKErrorNotAuthenticated while
     * unauthenticated, matching the legacy iOS GameKit contract.
     */
    if(![[GKLocalPlayer localPlayer] isAuthenticated]) {
        LC32GKDeliverUnauthenticatedError(completionHandler);
        return;
    }

    void (^typedHandler)(NSError *) = nil;
    if(completionHandler) {
        typedHandler = [^(NSError *error) {
            completionHandler(error);
        } copy];
    }

    static uint64_t hostCommand __attribute__((aligned(8)));
    LC32InvokeHostSelector(
        self.host_self, LC32CachedHostSelector(&hostCommand, _cmd, NO),
        [achievements host_self], [typedHandler host_self], (uint64_t)0);
    [typedHandler release];
}

- (void)reportAchievementWithCompletionHandler:
        (void (^)(NSError *error))completionHandler {
    /* Modern GameKit replaces the deprecated instance API with this batch
     * class method.  Preserve the legacy one-achievement behavior. */
    [GKAchievement reportAchievements:@[self]
                 withCompletionHandler:completionHandler];
}

@end

@implementation GKScore (LC32LegacyBlockCompatibility)

+ (void)reportScores:(NSArray *)scores
withCompletionHandler:(void (^)(NSError *error))completionHandler {
    if(![[GKLocalPlayer localPlayer] isAuthenticated]) {
        LC32GKDeliverUnauthenticatedError(completionHandler);
        return;
    }

    void (^typedHandler)(NSError *) = nil;
    if(completionHandler) {
        typedHandler = [^(NSError *error) {
            completionHandler(error);
        } copy];
    }

    static uint64_t hostCommand __attribute__((aligned(8)));
    LC32InvokeHostSelector(
        self.host_self, LC32CachedHostSelector(&hostCommand, _cmd, NO),
        [scores host_self], [typedHandler host_self], (uint64_t)0);
    [typedHandler release];
}

- (void)reportScoreWithCompletionHandler:
        (void (^)(NSError *error))completionHandler {
    [GKScore reportScores:@[self] withCompletionHandler:completionHandler];
}

@end

@implementation GKLeaderboard (LC32LegacyPropertyCompatibility)

- (NSString *)category {
    return self.identifier;
}

- (void)setCategory:(NSString *)category {
    self.identifier = category;
}

@end

@implementation GKLocalPlayer (LC32LegacyBlockCompatibility)

- (void)authenticateWithCompletionHandler:
        (void (^)(NSError *error))completionHandler {
    /*
     * Guest GKLocalPlayer hard-wires isAuthenticated == NO and completes
     * setAuthenticateHandler: locally with GKErrorNotSupported without waking
     * host GameKit.  Forwarding this deprecated call to host GameKit still
     * ends in an unauthenticated error while letting gamed post asynchronous
     * GKPlayerAuthenticationDidChangeNotificationName mid-startup, which
     * deadlocks UE3 games (e.g. Brand New Boy) whose game thread holds
     * @synchronized(GActiveAsyncTasks) while waiting for the startup movie to
     * finish on the main thread.  Deliver GKErrorNotSupported once on the main
     * queue locally while unauthenticated, matching setAuthenticateHandler:.
     */
    if(![self isAuthenticated]) {
        LC32GKDeliverLocalError(completionHandler, GKErrorNotSupported);
        return;
    }

    void (^typedHandler)(NSError *) = nil;
    if(completionHandler) {
        __block BOOL delivered = NO;
        typedHandler = [^(NSError *error) {
            if(delivered) return;
            delivered = YES;
            if(!error && ![self isAuthenticated]) {
                error = [NSError errorWithDomain:GKErrorDomain
                                            code:GKErrorNotSupported
                                        userInfo:nil];
            }
            completionHandler(error);
        } copy];
    }

    static uint64_t hostCommand __attribute__((aligned(8)));
    LC32InvokeHostSelector(
        self.host_self, LC32CachedHostSelector(&hostCommand, _cmd, NO),
        [typedHandler host_self], (uint64_t)0);
    [typedHandler release];
}

@end

@implementation GKMatchmaker (LC32LegacyBlockCompatibility)

- (void)setInviteHandler:
        (void (^)(GKInvite *acceptedInvite,
                  NSArray *playerIDsToInvite))inviteHandler {
    void (^typedHandler)(GKInvite *, NSArray *) = nil;
    if(inviteHandler) {
        typedHandler = ^(GKInvite *acceptedInvite,
                         NSArray *playerIDsToInvite) {
            inviteHandler(acceptedInvite, playerIDsToInvite);
        };
    }

    static uint64_t hostCommand __attribute__((aligned(8)));
    LC32InvokeHostSelector(
        self.host_self, LC32CachedHostSelector(&hostCommand, _cmd, NO),
        [typedHandler host_self], (uint64_t)0);
}

@end

@implementation GKVoiceChat (LC32LegacyBlockCompatibility)

- (void)setPlayerStateUpdateHandler:
        (void (^)(NSString *playerID,
                  GKVoiceChatPlayerState state))playerStateUpdateHandler {
    void (^typedHandler)(NSString *, GKVoiceChatPlayerState) = nil;
    if(playerStateUpdateHandler) {
        typedHandler = ^(NSString *playerID, GKVoiceChatPlayerState state) {
            playerStateUpdateHandler(playerID, state);
        };
    }

    static uint64_t hostCommand __attribute__((aligned(8)));
    LC32InvokeHostSelector(
        self.host_self, LC32CachedHostSelector(&hostCommand, _cmd, NO),
        [typedHandler host_self], (uint64_t)0);
}

@end
