#import <MediaPlayer/MediaPlayer.h>
#import <LC32/LC32.h>
#import <dispatch/dispatch.h>
#import <objc/runtime.h>
#include <pthread.h>

/*
 * iPhone OS 2.x exposed this compatibility selector before controlStyle was
 * public. The iOS 10 implementation treats mode 2 as hidden and every other
 * value as the default embedded controls, so express it through the public
 * property instead of requiring the private selector on the current host.
 */
@interface MPMoviePlayerController (LC32MovieControlMode)
- (void)setMovieControlMode:(NSInteger)mode;
- (UIColor *)backgroundColor;
- (void)setBackgroundColor:(UIColor *)color;
- (UIImage *)thumbnailImageAtTime:(NSTimeInterval)time
                       timeOption:(MPMovieTimeOption)option;
@end

static void LC32StopMovie(MPMoviePlayerController *self, SEL selector);

/* How long an off-main -stop waits for the main thread (see -stop). */
static const int64_t LC32MovieStopWait = 250 * (int64_t)NSEC_PER_MSEC;
/* Identifies the off-main -stop still waiting for the main thread. */
static char LC32PendingMovieStopKey;

@implementation MPMoviePlayerController (LC32MovieControlMode)
- (UIColor *)backgroundColor {
    return self.backgroundView.backgroundColor;
}

- (void)setBackgroundColor:(UIColor *)color {
    self.backgroundView.backgroundColor = color;
}

/* The generated shims have no bridge for this one, and the current host
 * answers nil. Prince of Persia Classic lays such a still over its menu movie
 * when the player leaves the game; without one the paused movie's own last
 * frame stays on screen. */
- (UIImage *)thumbnailImageAtTime:(NSTimeInterval)time
                       timeOption:(MPMovieTimeOption)option {
    (void)time;
    (void)option;
    return nil;
}

- (BOOL)useApplicationAudioSession {
    NSNumber *preference = objc_getAssociatedObject(self, @selector(useApplicationAudioSession));
    return preference ? preference.boolValue : YES;
}

- (void)setUseApplicationAudioSession:(BOOL)useApplicationAudioSession {
    // Modern movie playback shares the application's session. Preserve the
    // removed legacy preference without changing the application's category.
    objc_setAssociatedObject(self, @selector(useApplicationAudioSession),
        @(useApplicationAudioSession), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

- (void)setMovieControlMode:(NSInteger)mode {
    self.controlStyle = mode == 2
        ? MPMovieControlStyleNone
        : MPMovieControlStyleDefault;
}

- (void)stop {
    if(pthread_main_np()) {
        LC32StopMovie(self, _cmd);
        return;
    }
    /* Native -stop changes the view hierarchy, so it must run on the main
     * thread (Cycloramic's tutorial stops its movie from a worker, which left
     * the app's buttons dead). Move the whole stop there, on the guest main
     * queue: the finish fallback below is queued on that queue too, and the
     * host main queue is a different one with no ordering between them.
     * Callers expect a stopped player on return, so wait for it, but not for
     * long: the main thread may itself be waiting for this worker. The stop
     * then still runs once the main thread is free, unless the app has
     * started the player again by then (-play withdraws it). */
    NSObject *request = [[NSObject alloc] init];
    objc_setAssociatedObject(self, &LC32PendingMovieStopKey, request,
        OBJC_ASSOCIATION_RETAIN);
    dispatch_semaphore_t stopped = dispatch_semaphore_create(0);
    dispatch_retain(stopped);
    dispatch_async(dispatch_get_main_queue(), ^{
        if(objc_getAssociatedObject(self, &LC32PendingMovieStopKey) ==
                request) {
            objc_setAssociatedObject(self, &LC32PendingMovieStopKey, nil,
                OBJC_ASSOCIATION_RETAIN);
            LC32StopMovie(self, _cmd);
        }
        dispatch_semaphore_signal(stopped);
        dispatch_release(stopped);
    });
    dispatch_semaphore_wait(stopped,
        dispatch_time(DISPATCH_TIME_NOW, LC32MovieStopWait));
    dispatch_release(stopped);
    [request release];
}

- (void)play {
    objc_setAssociatedObject(self, &LC32PendingMovieStopKey, nil,
        OBJC_ASSOCIATION_RETAIN);
    static uint64_t hostCommand __attribute__((aligned(8)));
    uint64_t command = LC32CachedHostSelector(&hostCommand, _cmd, NO);
    LC32InvokeHostSelector(self.host_self, command, (uint64_t)0);
}
@end

static void LC32StopMovie(MPMoviePlayerController *self, SEL selector) {
    // Current hosts discard the player on stop without finishing the legacy
    // playback session. Guests that release their movie view from the finish
    // notification otherwise leave an opaque, stopped view over their renderer.
    BOOL active = self.playbackState != MPMoviePlaybackStateStopped;
    NSNotificationCenter *center = [NSNotificationCenter defaultCenter];
    __block BOOL finished = NO;
    id observer = active ? [center
        addObserverForName:MPMoviePlayerPlaybackDidFinishNotification
        object:self queue:nil usingBlock:^(NSNotification *notification) {
            (void)notification;
            finished = YES;
        }] : nil;

    [self retain]; // A native finish observer may release the guest's owner.
    static uint64_t hostCommand __attribute__((aligned(8)));
    uint64_t command = LC32CachedHostSelector(&hostCommand, selector, NO);
    LC32InvokeHostSelector(self.host_self, command, (uint64_t)0);
    if(active) {
        // Let native completion queued by stop win, and let the guest's stop
        // stack unwind before observers are allowed to dispose of its owner.
        dispatch_async(dispatch_get_main_queue(), ^{
            [center removeObserver:observer];
            if(!finished && self.playbackState == MPMoviePlaybackStateStopped) {
                [center postNotificationName:MPMoviePlayerPlaybackDidFinishNotification
                    object:self userInfo:@{MPMoviePlayerPlaybackDidFinishReasonUserInfoKey:
                        @(MPMovieFinishReasonUserExited)}];
            }
        });
    }
    [self release];
}
