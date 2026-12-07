#pragma once

#include <stdint.h>

/*
 * Back-off for guest threads that do nothing but poll and sched_yield().
 *
 * Games from single-core iPhones run their loop as
 *     while (running) { if (active) Frame(); sched_yield(); }
 * There the yield handed the CPU to the main thread. On a phone with idle
 * cores it returns at once, so while the loop has nothing to do (an intro
 * movie plays or is paused, a level loads on another thread, a sound thread
 * waits for buffers) it spins a performance core flat out, and Modern
 * Combat 2 also clears and flushes an unseen frame 14,000 times a second.
 *
 * LC32GuestYield() sleeps instead once a thread has only been polling for a
 * while. Real work (a present, a draw, I/O, any other system or host call, or
 * just computing between two yields) ends that at once.
 * LC32_YIELD_BACKOFF=0 turns it off.
 */

#ifdef __cplusplus
extern "C" {
#endif

/// sched_yield(), or a short sleep for a thread that is only polling.
/// Returns true if it slept.
bool LC32GuestYield(void);

/// The calling guest thread did something other than poll.
void LC32GuestYieldNoteWork(void);

/// The calling guest thread asked for a state that games wait on (whether a
/// view takes touches): not work, and a sign that it is idling.
void LC32GuestYieldNoteStatePoll(void);

/// Time the calling guest thread was blocked on a lock.
void LC32GuestYieldNoteLockWait(uint64_t ticks);

/// Time the calling guest thread spent in GL calls that put nothing on screen
/// by themselves (clears, flushes); it does not count as work.
void LC32GuestYieldNoteEmptyGL(uint64_t ticks);

#ifdef __cplusplus
}
#endif
