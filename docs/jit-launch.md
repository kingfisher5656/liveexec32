# Adaptive JIT launch (experimental)

On the native, dual-mapped JIT26 path with growing caches, the first launch
prepares the usual 64 MiB main cache, 32 pthread JITs, five workqueues and two
spares. Adaptive JIT Launch is on by default for this experiment. Turn it off
globally under Advanced or for an individual game under Performance. The
equivalent setting is `LC32_JIT_ADAPTIVE=0`. This leaves the existing cache
size setting and the translation optimizations in place.

## What is learned

Dynarmic reports the first translated block and subsequent MiB boundaries per
processor. A monitor samples the peaks every five seconds. After 12 samples
with a GL present or Metal drawable request, it atomically saves a small record
in the game's `Library/Caches/LC32-JIT-v1-*`. No guest code or absolute paths
are saved. New peaks can increase future allocations. Removing the file resets
training. An absent, damaged or outdated record uses the original allocation.

* Slots 1–4, the workqueues and both spares retain their original sizes.
* For games that have used at most 12 pthread slots, slots 5–12 start at
  5–8 MiB, allowing two MiB of headroom plus Dynarmic's two MiB reserve.
  Slots 13–16 stay at 6 MiB. Slots 17–32 start at 3 MiB, so even an unexpected
  late thread has a prepared slot. If any secondary slot is used, the next
  launch after the monitor saves that peak uses normal worker sizes again.
* If the main cache previously passed 62 MiB, the next launch tries to start
  at 128 MiB to avoid a full recompile when growing. This can increase the
  cost of sessions that use less code. The main cache never shrinks below
  the regular 64 MiB initial size.
* Manual prewarm, low slot or spare overrides, non-default worker capacity,
  fixed caches, Asphalt 7, Deus Ex and Zen Garden skip learning. The first
  session in a new level can still need more space. Listen for audio pauses
  and check for growth, spare consumption and repeated clears after detach.

## Measuring

`LC32LAUNCH` lines give cumulative monotonic milliseconds from entry into
`LC32RunGuest`. Subtract adjacent timestamps for individual phase durations.
External JIT activation and LiveContainer startup precede this clock.
`first-gl-present` records the first successful guest GL present.
`first-metal-drawable-request` records a request, which can time out. Neither
measures menu readiness. Use `LC32_LAUNCH_LOG=0` to silence timing lines.

For A/B tests, keep the same game, save and settings. Start with a full
session, then alternate at least five fresh processes each with learning on
and off. Record pool duration, first render, interactive menu time and a
level transition after debugger detach. Keep the full profiler off for
timing comparisons. A game with no rendering samples never trains.

Run `gmake -C test check-jit-launch` for the host regression tests. On a
test host, explicit `LC32_JIT_ADAPTIVE=1` plus `DYNARMIC_DUAL_MAPPED=1`,
`LC32_JIT_WQ_PARTITION=1`, and `LC32_JIT_CACHE_GROW=2` exercises learning
with simulated detach. Supply an app with a bundle ID and an isolated guest
home with a Library directory. Simulator runs omit debugger page preparation.
