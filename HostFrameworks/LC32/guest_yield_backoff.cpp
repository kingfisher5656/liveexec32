#include "guest_yield_backoff.h"

#include <mach/mach_time.h>
#include <sched.h>
#include <stdio.h>
#include <stdlib.h>

#include <atomic>

namespace {

struct Limits {
    bool enabled;
    // Own time between two yields that counts as polling. Modern Combat 2
    // needs about 6 us on an iPhone 14 Pro, other games 2-3 us.
    uint64_t pollTicks;
    // The same for a turn that shows it idles (see ThreadState::statePoll):
    // Modern Combat 4's takes 17 us.
    uint64_t idleTurnTicks;
    // After a sleep caches are cold and the clock is low: allow this much.
    uint64_t coldPollTicks;
    uint64_t computedTicks;
    uint64_t spinTicks;       // keep yielding this long before any sleep
    uint64_t longIdleTicks;   // sleep longer after this much polling
    uint64_t shortSleepTicks; // fine enough for yield-based frame limiters
    uint64_t longSleepTicks;
    uint64_t emptyFrameSleepTicks;
    uint64_t veryLongIdleTicks;     // and sleep longer still after this much,
    uint64_t emptyFrameLongSleepTicks; // when the turns show they idle
};

// A worker that computes between its yields must not be mistaken for a cold
// poll for long. After this many slow polls in a row, or one very slow one,
// the thread runs without sleeps for a moment: a few quick polls in a row
// prove that it still idles, and otherwise the back-off starts over. Turns
// that show they idle need no such proof unless they are very slow: on a phone
// that has clocked down they never look quick, and Modern Combat 2, paused,
// kept starting over.
constexpr unsigned MaxColdPolls = 32;
constexpr unsigned ProbePolls = 8;
constexpr unsigned MaxProbes = 32;

const Limits &GetLimits() {
    static const Limits limits = [] {
        mach_timebase_info_data_t timebase = {};
        mach_timebase_info(&timebase);
        const auto us = [&](uint64_t microseconds) {
            return microseconds * 1000 * timebase.denom / timebase.numer;
        };
        const char *text = getenv("LC32_YIELD_BACKOFF");
        return Limits{!text || text[0] != '0', us(20), us(40), us(100), us(300),
            us(2000), us(50000), us(200), us(1000), us(4000), us(1000000),
            us(16000)};
    }();
    return limits;
}

enum class Phase : uint8_t {
    Spinning, // plain yields until the thread has polled for spinTicks
    Sleeping,
    Probing,  // plain yields again to measure a warm poll
};

struct ThreadState {
    uint64_t lastYield;    // when the previous yield returned
    uint64_t pollingSince;
    uint64_t emptyGLTicks; // since the previous yield
    uint64_t lockTicks;    // since the previous yield
    unsigned polls;        // in a row: cold when Sleeping, quick when Probing
    unsigned probes;
    Phase phase;
    bool worked;           // since the previous yield
    bool statePoll;        // asked whether it may go on since then
};

thread_local ThreadState state;

void LogFirstSleep() {
    static std::atomic<bool> logged{false};
    if(logged.exchange(true, std::memory_order_relaxed)) return;
    fprintf(stderr, "LC32: a guest thread is polling with sched_yield; letting "
        "it sleep (LC32_YIELD_BACKOFF=0 turns this off)\n");
}

} // namespace

bool LC32GuestYield(void) {
    const Limits &limits = GetLimits();
    if(!limits.enabled) {
        (void)sched_yield();
        return false;
    }

    ThreadState &s = state;
    const uint64_t now = mach_absolute_time();
    const uint64_t elapsed = now - s.lastYield;
    const uint64_t others = s.emptyGLTicks + s.lockTicks;
    const uint64_t own = elapsed > others ? elapsed - others : 0;
    const bool emptyFrame = s.emptyGLTicks != 0;

    const bool worked = s.worked;
    const bool idleTurn = !worked && (emptyFrame || s.statePoll);
    const bool statePoll = s.statePoll;
    const bool quick = !worked &&
        own <= (idleTurn ? limits.idleTurnTicks : limits.pollTicks);
    s.worked = false;
    s.statePoll = false;
    s.emptyGLTicks = 0;
    s.lockTicks = 0;

    // Far more than a cold or preempted poll: the thread computed something.
    bool idle = !worked && own <= limits.computedTicks;
    switch(s.phase) {
        case Phase::Spinning:
            idle = quick;
            if(quick && now - s.pollingSince >= limits.spinTicks) {
                s.phase = Phase::Sleeping;
                s.polls = 0;
                LogFirstSleep();
            }
            break;
        case Phase::Sleeping:
            s.polls = quick || (idleTurn && own <= limits.coldPollTicks)
                ? 0 : s.polls + 1;
            if(s.polls > MaxColdPolls ||
                    (!idleTurn && own > limits.coldPollTicks)) {
                s.phase = Phase::Probing;
                s.polls = 0;
                s.probes = 0;
            }
            break;
        case Phase::Probing:
            s.polls = quick ? s.polls + 1 : 0;
            if(s.polls >= ProbePolls) {
                s.phase = Phase::Sleeping;
                s.polls = 0;
            } else if(++s.probes >= MaxProbes) {
                idle = false;
            }
            break;
    }
    if(!idle) {
        s.phase = Phase::Spinning;
        s.pollingSince = now;
    }
    if(s.phase != Phase::Sleeping) {
        (void)sched_yield();
        s.lastYield = mach_absolute_time();
        return false;
    }

    // A frame limiter waits for a moment in time and needs the short sleeps;
    // frames with nothing in them, or a long wait, do not.
    const uint64_t waited = now - s.pollingSince;
    const bool veryLong = waited >= limits.veryLongIdleTicks;
    uint64_t duration;
    if(emptyFrame) {
        duration = veryLong ? limits.emptyFrameLongSleepTicks
            : limits.emptyFrameSleepTicks;
    } else if(waited < limits.longIdleTicks) {
        duration = limits.shortSleepTicks;
    } else {
        duration = veryLong && statePoll ? limits.emptyFrameSleepTicks
            : limits.longSleepTicks;
    }
    (void)mach_wait_until(now + duration);
    s.lastYield = mach_absolute_time();
    return true;
}

void LC32GuestYieldNoteWork(void) {
    state.worked = true;
}

void LC32GuestYieldNoteStatePoll(void) {
    state.statePoll = true;
}

void LC32GuestYieldNoteLockWait(uint64_t ticks) {
    state.lockTicks += ticks;
}

void LC32GuestYieldNoteEmptyGL(uint64_t ticks) {
    state.emptyGLTicks += ticks;
}
