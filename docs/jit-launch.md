# Adaptive JIT launch (experimental)

On the native, dual-mapped JIT26 path with growing caches, Adaptive JIT
Launch reduces the executable memory prepared for workers from the first
launch. It also learns cache sizes during play. It is on by default for
this experiment. Turn it off globally under Advanced or for an individual
game under Performance with `LC32_JIT_ADAPTIVE=0`. The existing cache size
and translation reuse settings are independent.

## Worker cache preparation

All 32 pthreads and five workqueues keep private caches. Compact workers
reserve 128 KiB at the end of each cache, down from 2 MiB. The allocation
shrinks by that same difference, leaving the same space for translations
before a growth request. A regular primary worker starts at 6.125 MiB
with 6 MiB available for its prelude and blocks. A regular secondary
starts at 4.125 MiB with 4 MiB available. The smallest learned worker
starts at 1.125 MiB with 1 MiB available.

| Launch plan with 64 MiB main and two 32 MiB spares | Standard workers | Compact workers | Total with compact workers |
| --- | ---: | ---: | ---: |
| First run or normal worker plan | 256 MiB | 186.625 MiB | 314.625 MiB |
| Light profile with minimum worker sizes | 184 MiB | 114.625 MiB | 242.625 MiB |

The 69.375 MiB difference is 4,440 fewer 16 KiB pages to prepare.
These are executable cache budgets. Actual launch time and resident
memory depend on the device and game. A learned 128 MiB main adds 64 MiB
to either total. Spares, fresh overflow threads and grown caches use
their usual sizes.

ARM and Thumb keep their usual translation boundaries. A checked writer
limits each compact worker block to 64 KiB of native code. If it would
overflow, the compiler discards the unpublished bytes and
retries one guest instruction at the same address. Replayed templates
are already smaller than 64 KiB. When the cache reaches its reserve the
dispatcher requests a stop, then grows or clears it between runs.

Set `LC32_JIT_COMPACT=0` in a game environment file to compare the previous
reserve with the same adaptive profile. The launch log shows `compact=1`
when active. Check the prewarmed counts and MiB line, which excludes main
and spares. To measure on a device, subtract `main-jit-ready` from
`pools-ready` and check for repeated growth or clears after detach.
The simulator skips debugger page preparation.

## What is learned

Dynarmic reports the first translated block and subsequent MiB boundaries per
processor. A monitor samples the peaks every five seconds. After 12 samples
with a GL present or Metal drawable request, it atomically saves a small record
in the game's `Library/Caches/LC32-JIT-v1-*`. The sizing record contains
no guest code or absolute paths. New peaks can increase future allocations. Removing the file resets
training. An absent, damaged or outdated record uses the first-run plan.

* Slots 1–4 and the workqueues retain their full usable capacity.
* For games that have used at most 12 pthread slots, slots 5–12 get
  3–6 MiB of usable space including two MiB of headroom above rounded
  usage, up to the normal limit. Slots 13–16 keep 4 MiB usable.
  Slots 17–32 keep 1 MiB usable, so even an unexpected late thread has
  a prepared slot. If any secondary slot is used, the next launch after
  the monitor saves that peak uses normal worker capacities again.
* If the main cache previously passed 62 MiB, the next launch tries to start
  at 128 MiB to avoid a full recompile when growing. This can increase the
  cost of sessions that use less code. The main cache never shrinks below
  the regular 64 MiB initial size.
* Manual prewarm, low slot or spare overrides, non-default worker capacity,
  fixed caches, Asphalt 7, Deus Ex and Zen Garden skip both compact
  workers and learning. The first session in a new level can still need
  more space. Listen for audio pauses
  and check for growth, spare consumption and repeated clears after detach.

## Reusing compiled blocks

On native guest threads, select **Reuse JIT Translations** under Advanced
or in one game's Performance settings. This is independent of Adaptive JIT
Launch, the pool overrides and the JIT Cache Size setting. The game’s
Info.plist cannot change this setting.

| Setting | Environment value | Effect |
| --- | --- | --- |
| Shared memory (default) | `LC32_JIT_TRANSLATIONS=shared` | Reuse translations across the main JIT, pthreads, workqueues and cache growth in one process. |
| Memory and disk | `LC32_JIT_TRANSLATIONS=disk` | Also save launch translations and reuse them on the next run. Choose this only for trusted games and containers. |
| Off | `LC32_JIT_TRANSLATIONS=0` | Disable both kinds of reuse. Existing files are left alone. |

For a repeat launch, let the first session run until the log says
`LC32LAUNCH translations saved=`. The background monitor checks after
approximately 5, 15 and 60 seconds. After the first save, it writes only if
at least 256 KiB was added. A fast exit can skip writing. To reset the
cache, close the game and remove its `Library/Caches/LC32-Translations-v1-*`
file. Deleting the separate sizing profile is unnecessary.

The host retains up to 32 MiB of translation data plus an index for at
most 131,072 blocks. Once full, existing hits still work and new misses
compile normally. Each JIT keeps its own executable pages. Translations
are copied before linking, and branch targets, return stack references,
flags entries and callback trampolines are linked in the receiving JIT.
No cross-thread executable pointers survive a clear. The cache skips
blocks containing instance pointers, such as CP15 thread state, host
functions and certain vector fallbacks. It also skips failed instruction
fetches, large blocks, fastmem and verbose code generation.

A disk snapshot contains guest instruction words, unlinked AArch64 code
and relocation metadata. Keep it private. The file is authenticated with
HMAC-SHA256. Its contents remain unencrypted. The host uses a device-only Keychain item.
If the Keychain or cache directory is unavailable it keeps sharing in
memory. The runtime and games run in the same host process and may share
Keychain access. Authentication does not isolate a hostile guest. The
reader verifies a private copy before indexing any records. A framework
UUID, game identity, executable generation or code generation option
change invalidates the snapshot. Every replay checks the current execute permission and guest instruction
words, including game fixes. A mismatch on the requested block triggers
compilation. The first launch after an update rebuilds its snapshot.

The launch log reports restored blocks, snapshot bytes and cumulative
hits. `diskHits` counts installations from a previous launch. `sharedHits`
counts installations from a different processor this session, while
`localHits` covers a repeated installation on the same processor.
`rejected` counts changed or inaccessible source words. A block used
by several JITs can contribute more than one hit. These counts exclude
dispatches to code already installed in a JIT.

### Batched replay

With translation reuse enabled, a JIT can install up to 16 directly linked
blocks together. It follows consecutive translations from the same JIT
in the order they were recorded. All must be on the same executable,
non-writable 4 KiB guest page. The host checks each block's instruction
words under the VM lock and applies the same instruction substitutions
as a normal fetch. It retains no guest memory pointer. A missing or
changed successor ends the batch. Already installed blocks keep their
usual invalidation and debugger behavior.

Read-ahead stops at 8 KiB of native code, in the last quarter of the
cache or near the growth reserve. Larger individual blocks still install
on demand. Single stepping, writable code, instructions crossing a page
and branch tracing use scalar checks. The JIT links copies in its private
cache and synchronizes the instruction cache once for the new range.
Patches to distant older blocks are synchronized separately.

The log's `batches` counts groups of at least two blocks. `ahead` counts
the extra installations, which are also included in the hit counts. A
branch can take another path, so some installed code may never execute.
For a comparison, use `LC32_JIT_BATCH=0` in the game's environment file
to disable read-ahead and use scalar checks. The compact worker policy,
packed relocation handling and translation bank remain active. Remove
the override to restore the default. Watch cache growth and clears as
well as timing.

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

To isolate translation reuse, keep the same allocation plan and compare
Off, Shared memory and Memory and disk in alternating order. Check that
`restored` is nonzero for disk runs. Time from `translations-start` to
`translations-ready` includes authentication and indexing. The first
GL present time includes this cost.

Run `gmake -C test check-jit-launch check-jit-snapshot` for host tests.
The AArch64 Dynarmic tests tagged `[compact]` check capacity, ARM and
Thumb boundaries, retry, growth and clearing. Tests tagged `[templates]`
exercise native replay, relinking, concurrent clears, changed permissions,
Thumb fetches and CP15. The `[batch]` tests cover chain limits, permission
and page boundaries, invalidation, stepping, snapshots and private clears
across concurrent workers. On a test host, explicit `LC32_JIT_ADAPTIVE=1` plus `DYNARMIC_DUAL_MAPPED=1`,
`LC32_JIT_WQ_PARTITION=1`, and `LC32_JIT_CACHE_GROW=2` exercises learning
with simulated detach. Supply an app with a bundle ID and an isolated guest
home with a Library directory. Simulator runs omit debugger page preparation.
