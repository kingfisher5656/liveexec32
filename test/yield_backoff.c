/*
 * sched_yield() back-off check (HostFrameworks/LC32/guest_yield_backoff.cpp).
 * With LC32_YIELD_BACKOFF=0 (host environment) the first check must fail: the
 * loop then polls millions of times a second.
 */
#include <pthread.h>
#include <sched.h>
#include <stdio.h>
#include <sys/sysctl.h>
#include <sys/time.h>
#include <stdlib.h>
#include <unistd.h>

static double Now(void) {
    struct timeval t;
    gettimeofday(&t, NULL);
    return t.tv_sec + t.tv_usec / 1e6;
}

static volatile unsigned sink;
static unsigned loopsPerMicrosecond;

static void Compute(unsigned loops) {
    unsigned x = sink;
    for(unsigned i = 0; i < loops; i++) x = x * 1664525u + 1013904223u;
    sink = x;
}

static unsigned PollFor(double seconds) {
    const double end = Now() + seconds;
    unsigned polls = 0;
    while(Now() < end) { sched_yield(); polls++; }
    return polls;
}

static void *Run(void *unused) {
    int failures = 0;
    Compute(1000000);
    double t = Now();
    Compute(20000000);
    loopsPerMicrosecond = (unsigned)(20.0 / (Now() - t));
    if(!loopsPerMicrosecond) loopsPerMicrosecond = 1;

    /* 1. Waiting costs almost nothing. */
    const unsigned polls = PollFor(1.0);
    printf("idle polling: %u polls in a second\n", polls);
    if(polls > 20000) failures++;

    /* The same for a loop that also reads a sysctl now and then, as Modern
     * Combat 4's does about once a millisecond. */
    const double end = Now() + 1.0;
    unsigned mixed = 0;
    while(Now() < end) {
        if(mixed++ % 4 == 0) {
            int mib[2] = {CTL_HW, HW_NCPU}, count;
            size_t size = sizeof(count);
            sysctl(mib, 2, &count, &size, NULL, 0);
        }
        sched_yield();
    }
    printf("idle polling with sysctl: %u polls in a second\n", mixed);
    if(mixed > 20000) failures++;

    /* 2. A worker that yields between jobs keeps its speed, even right after
     *    idling. 30 us of work per yield, 0.3 s of work in all. */
    for(int pass = 0; pass < 2; pass++) {
        const unsigned job = 30 * loopsPerMicrosecond;
        t = Now();
        for(int i = 0; i < 10000; i++) Compute(job);
        const double plain = Now() - t;
        PollFor(0.2);
        t = Now();
        for(int i = 0; i < 10000; i++) { Compute(job); sched_yield(); }
        const double yielding = Now() - t;
        printf("worker: %.0f ms without yields, %.0f ms with\n",
            plain * 1e3, yielding * 1e3);
        if(yielding > plain * 1.5 + 0.15) failures++;
    }

    /* 3. A yield-based 60 fps frame limiter stays accurate. */
    double worst = 0, total = 0;
    double next = Now() + 1 / 60.0;
    for(int i = 0; i < 120; i++) {
        Compute(3000 * loopsPerMicrosecond);
        while(Now() < next) sched_yield();
        const double late = Now() - next;
        total += late;
        if(late > worst) worst = late;
        next += 1 / 60.0;
    }
    printf("frame limiter: %.0f us late on average, %.0f us at worst\n",
        total / 120 * 1e6, worst * 1e6);
    if(total / 120 > 0.001) failures++;

    printf(failures ? "FAILED (%d)\n" : "passed\n", failures);
    fflush(stdout);
    exit(failures != 0);
    return unused;
}

int main(void) {
    pthread_t thread;
    if(pthread_create(&thread, NULL, Run, NULL)) return 2;
    for(;;) sleep(1);
}
