/*
 * A worker releases the last reference to objects the main thread allocated,
 * while the main thread allocates new ones, which then often get an address
 * that was freed a moment ago. Each new object must get its own native peer: a
 * leftover mapping of the old one made -addObject: see nil (BioShock at
 * launch).
 */
#import <Foundation/Foundation.h>
#include <pthread.h>
#include <sched.h>
#include <stdio.h>
#include <stdlib.h>

enum { Batch = 64, Slots = 64, Workers = 12 };
static volatile int stop;
static id slots[Slots];
static pthread_mutex_t slotLock = PTHREAD_MUTEX_INITIALIZER;

static id Exchange(unsigned slot, id object) {
    pthread_mutex_lock(&slotLock);
    id old = slots[slot];
    slots[slot] = object;
    pthread_mutex_unlock(&slotLock);
    return old;
}

static void *ReleaseObjects(void *unused) {
    for(unsigned i = 0; !stop; i = (i + 1) % Slots) {
        id object = Exchange(i, nil);
        if(object) [object release];
        else if(i == 0) sched_yield();
    }
    return unused;
}

int main(void) {
    int failures = 0;
    pthread_t threads[Workers];
    for(int i = 0; i < Workers; i++)
        if(pthread_create(&threads[i], NULL, ReleaseObjects, NULL)) return 2;

    unsigned next = 0;
    for(int round = 0; round < 600 && !failures; round++) {
        NSAutoreleasePool *pool = [NSAutoreleasePool new];
        NSMutableArray *list = [NSMutableArray array];
        @try {
            for(int i = 0; i < Batch; i++) {
                NSObject *object = [[NSObject alloc] init];
                [list addObject:object];
                if([list lastObject] != object) failures++;
                /* This one's last reference goes to the workers. */
                id garbage = [[NSObject alloc] init];
                (void)[list containsObject:garbage]; /* gives it a peer */
                next = (next + 1) % Slots;
                [Exchange(next, garbage) release];
                [object release];
            }
            if([list count] != Batch) failures++;
        } @catch(NSException *exception) {
            printf("round %d: %s\n", round, [[exception reason] UTF8String]);
            failures++;
        }
        [pool drain];
    }
    stop = 1;
    for(int i = 0; i < Workers; i++) pthread_join(threads[i], NULL);
    printf(failures ? "FAILED (%d)\n" : "passed\n", failures);
    fflush(stdout);
    exit(failures != 0);
}
