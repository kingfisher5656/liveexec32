#import <Foundation/Foundation.h>
#import <GameKit/GameKit.h>

#include <stdio.h>

static BOOL pumpUntil(BOOL (^predicate)(void), NSTimeInterval timeout) {
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:timeout];
    while(!predicate() && [deadline timeIntervalSinceNow] > 0) {
        [[NSRunLoop mainRunLoop]
            runMode:NSDefaultRunLoopMode
            beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
    }
    return predicate();
}

static BOOL checkUnauthenticatedError(const char *label, NSError *error,
                                      BOOL onMainThread) {
    const BOOL ok = onMainThread && error != nil &&
        [error.domain isEqualToString:GKErrorDomain] &&
        error.code == GKErrorNotAuthenticated;
    printf("%s: %s (main=%d domain=%s code=%ld)\n",
           label, ok ? "PASS" : "FAIL", (int)onMainThread,
           error.domain.UTF8String ?: "<nil>", (long)error.code);
    return ok;
}

int main(void) {
    setvbuf(stdout, NULL, _IONBF, 0);
    NSAutoreleasePool *pool = [NSAutoreleasePool new];
    unsigned failures = 0;

    const BOOL authenticated = [[GKLocalPlayer localPlayer] isAuthenticated];
    printf("local-player-unauthenticated: %s\n",
           !authenticated ? "PASS" : "FAIL");
    if(authenticated) ++failures;

    __block unsigned authNotifCount = 0;
    id authObserver = [[NSNotificationCenter defaultCenter]
        addObserverForName:GKPlayerAuthenticationDidChangeNotificationName
                    object:nil
                     queue:nil
                usingBlock:^(NSNotification *note) {
                    (void)note;
                    ++authNotifCount;
                }];

    [[GKLocalPlayer localPlayer] authenticateWithCompletionHandler:nil];

    __block unsigned authCallCount = 0;
    __block BOOL authMain = NO;
    __block NSError *authError = nil;
    [[GKLocalPlayer localPlayer]
        authenticateWithCompletionHandler:^(NSError *error) {
            ++authCallCount;
            authMain = [NSThread isMainThread];
            [authError release];
            authError = [error retain];
        }];
    if(!pumpUntil(^BOOL { return authCallCount > 0; }, 2.0)) {
        printf("authenticate-completion: FAIL (timed out)\n");
        ++failures;
    } else {
        /* Pump briefly to catch duplicate callbacks or host auth notifications. */
        [[NSRunLoop mainRunLoop]
            runMode:NSDefaultRunLoopMode
            beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.1]];
        const BOOL ok = authCallCount == 1 && authMain && authError != nil &&
            [authError.domain isEqualToString:GKErrorDomain] &&
            authError.code == GKErrorNotSupported && authNotifCount == 0;
        printf("authenticate-completion: %s (calls=%u main=%d domain=%s code=%ld notifs=%u)\n",
               ok ? "PASS" : "FAIL", authCallCount, (int)authMain,
               authError.domain.UTF8String ?: "<nil>", (long)authError.code,
               authNotifCount);
        if(!ok) ++failures;
    }
    [[NSNotificationCenter defaultCenter] removeObserver:authObserver];
    [authError release];

    __block BOOL achInstanceDone = NO;
    __block BOOL achInstanceMain = NO;
    __block NSError *achInstanceError = nil;
    GKAchievement *achievement =
        [[[GKAchievement alloc] initWithIdentifier:@"test.ach.1"] autorelease];
    achievement.percentComplete = 100.0;
    [achievement reportAchievementWithCompletionHandler:^(NSError *error) {
        achInstanceMain = [NSThread isMainThread];
        achInstanceError = [error retain];
        achInstanceDone = YES;
    }];
    if(!pumpUntil(^BOOL { return achInstanceDone; }, 2.0) ||
       !checkUnauthenticatedError("achievement-instance-report",
                                  achInstanceError, achInstanceMain)) {
        ++failures;
    }
    [achInstanceError release];

    __block BOOL achBatchDone = NO;
    __block BOOL achBatchMain = NO;
    __block NSError *achBatchError = nil;
    [GKAchievement reportAchievements:@[achievement]
                withCompletionHandler:^(NSError *error) {
        achBatchMain = [NSThread isMainThread];
        achBatchError = [error retain];
        achBatchDone = YES;
    }];
    if(!pumpUntil(^BOOL { return achBatchDone; }, 2.0) ||
       !checkUnauthenticatedError("achievement-batch-report",
                                  achBatchError, achBatchMain)) {
        ++failures;
    }
    [achBatchError release];

    __block BOOL scoreInstanceDone = NO;
    __block BOOL scoreInstanceMain = NO;
    __block NSError *scoreInstanceError = nil;
    GKScore *score =
        [[[GKScore alloc] initWithCategory:@"test.lb.1"] autorelease];
    score.value = 100;
    [score reportScoreWithCompletionHandler:^(NSError *error) {
        scoreInstanceMain = [NSThread isMainThread];
        scoreInstanceError = [error retain];
        scoreInstanceDone = YES;
    }];
    if(!pumpUntil(^BOOL { return scoreInstanceDone; }, 2.0) ||
       !checkUnauthenticatedError("score-instance-report",
                                  scoreInstanceError, scoreInstanceMain)) {
        ++failures;
    }
    [scoreInstanceError release];

    __block BOOL scoreBatchDone = NO;
    __block BOOL scoreBatchMain = NO;
    __block NSError *scoreBatchError = nil;
    [GKScore reportScores:@[score] withCompletionHandler:^(NSError *error) {
        scoreBatchMain = [NSThread isMainThread];
        scoreBatchError = [error retain];
        scoreBatchDone = YES;
    }];
    if(!pumpUntil(^BOOL { return scoreBatchDone; }, 2.0) ||
       !checkUnauthenticatedError("score-batch-report",
                                  scoreBatchError, scoreBatchMain)) {
        ++failures;
    }
    [scoreBatchError release];

    [pool drain];
    return failures ? 1 : 0;
}
