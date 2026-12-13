# Adaptive JIT launch (experimental)

On the native, dual-mapped JIT26 path with growing caches, Adaptive JIT
Launch reduces the executable memory prepared for workers from the first
launch. It also learns cache sizes during play. It is on by default for
this experiment. Turn it off globally under Advanced or for an individual
game under Performance with `LC32_JIT_ADAPTIVE=0`. The existing cache size
and translation reuse settings are independent.

## Shared CodeSlab & worker cache preparation

On native dual-mapped JIT26 runs, LiveExec32 defaults to a shared chunked
`oaknut::CodeSlab` (48–128 MiB main slab, plus an optional 64 MiB worker slab
for BioShock-class titles with >64 MiB main code) partitioned into 256 KiB
chunks. Preparing the slab takes 1–2 TXM `brk #0xf00d` traps total with zero
per-worker prewarm or launch spares, and late workers claim 256 KiB chunks on
demand even after the JIT debugger detaches. Set `LC32_JIT_SLAB=0` to fall back
to legacy per-JIT growing caches (or `LC32_JIT_SLAB_MB=<N>` to force a fixed
slab size).

Each slab chunk packs emitted code down to a 16 KiB rollover reserve (~94–97%
usable capacity per 256 KiB chunk), rolling over to a fresh chunk if a larger
block hits the tail. Retired worker JITs synchronously release their extra
chunks (`chunks[1..N-1]`) back to the slab when parked in the worker pool.
In both slab and compact-worker modes, A32 blocks are capped at 512 guest
instructions and a checked writer bounds each block to 64 KiB of native code;
unusually dense branchless blocks rewind before publishing and back off the
instruction cap geometrically (`attempted / 4`) so compilation stays linear.

When `LC32_JIT_SLAB=0` (legacy per-JIT growing mode), all 32 pthreads and five
workqueues keep private caches, and compact workers reserve 128 KiB at the end
of each cache, down from 2 MiB:

| Launch plan with 64 MiB main and two 32 MiB spares | Standard workers | Compact workers | Total with compact workers |
| --- | ---: | ---: | ---: |
| First run or normal worker plan | 256 MiB | 186.625 MiB | 314.625 MiB |
| Light profile with minimum worker sizes | 184 MiB | 114.625 MiB | 242.625 MiB |

The 69.375 MiB difference is 4,440 fewer 16 KiB pages to prepare.
These are executable cache budgets. Actual launch time and resident
memory depend on the device and game. A learned 128 MiB main adds 64 MiB
to either total. Spares, fresh overflow threads and grown caches use
their usual sizes.

Replayed templates are already smaller than 64 KiB. When a cache reaches its
reserve (and no further slab chunk can be allocated), the dispatcher requests
a stop, then grows or clears it between runs.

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
at least 256 KiB was added. A fast exit can skip writing. To reset the cache, close the game and remove its
`Library/Caches/LC32-Translations-v2-*` file. Deleting the separate sizing
profile is unnecessary.

The host retains up to 128 MiB of translation data (mmap-backed) plus an index
for up to 524,288 blocks (`LC32-Translations-v2-*` streaming HMAC-SHA256 disk
snapshots). Once full, existing hits still work and new misses compile normally.
Each JIT keeps its own executable chunks. Translations are copied before
linking, and branch targets, return stack references, flags entries and
callback trampolines are linked in the receiving JIT. No cross-thread
executable pointers survive a clear. Relocatable CP15 thread pointers
(`cp15_uro_ptr` / `cp15_uprw_ptr` in `A32JitState`) allow TLS-reading blocks to
be shared across threads. The cache still skips blocks containing host-instance
pointers, failed instruction fetches, large blocks, fastmem and verbose code
generation.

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

With translation reuse enabled, a JIT can install up to 64 directly linked
blocks together (up to 32 KiB of native code) across validated read-only
executable (`exec_page_table`) guest pages. It follows consecutive translations
from the same JIT in the order they were recorded, applying the same
instruction substitutions as a normal fetch. It retains no guest memory
pointer. A missing or changed successor ends the batch. Already installed
blocks keep their usual invalidation and debugger behavior.

Read-ahead stops at 32 KiB of native code or near the chunk/growth reserve.
Larger individual blocks still install on demand. Single stepping, writable
code, instructions crossing a page and branch tracing use scalar checks. The
JIT links copies in its private cache and synchronizes the instruction cache
once for the new range. Patches to distant older blocks are synchronized
separately.

The log's `batches` counts groups of at least two blocks. `ahead` counts
the extra installations, which are also included in the hit counts. A
branch can take another path, so some installed code may never execute.
For a comparison, use `LC32_JIT_BATCH=0` in the game's environment file
to disable read-ahead and use scalar checks. The compact worker policy,
packed relocation handling and translation bank remain active. Remove
the override to restore the default. Watch cache growth and clears as
well as timing.

## Parallel cache loading

**Parallel Cache Loading** defaults to on in Advanced and can be overridden
under Performance for a game. It applies only to **Memory and disk**.
Set `LC32_LAUNCH_PARALLEL=0` to load the same file synchronously. Shared
memory and Off never start a disk reader.

The loader authenticates and indexes a private snapshot while the launch
thread creates the main JIT and worker pools. Constructors only compare the
bank's immutable compilation options. Startup joins the loader before
starting the monitor or allowing guest code to run. A thread creation
failure uses synchronous loading. Missing storage leaves memory sharing
available. Old or invalid snapshots start with an empty bank.

Debugger-backed preparation stays on one thread. In growing mode, main
growth reservation, dedicated workqueues, full-size spares, pthreads and
runtime reservations have a specific priority when address space is scarce.
No worker is made available early. The debugger can detach during startup.

## Measuring

`LC32LAUNCH` lines give cumulative monotonic milliseconds from entry into
`LC32RunGuest`. Parallel operations can finish in either order. Measure
the main JIT from `main-jit-start` to `main-jit-ready` and the workers and
reservations from there to `pools-ready`. Use `runtime-ready` for completion
of both cache loading and JIT setup. The snapshot line reports milliseconds
for opening storage (including Keychain), reading and authenticating
(`verify`), validation and indexing (`index`), total loader time (`load`)
and time spent joining the loader after pool setup (`wait`). Serial mode
waits before JIT setup, so its join time is zero. Never add the duration
of a parallel load to the duration of the pool setup.

Use `executable-start` and `executable-mapped` for the main image and
`dyld-start` and `dyld-mapped` for the loader image. The interval from
`guest-ready` to `uiapplication-main` includes guest dynamic linking and
initializers. Some guests never call UIApplicationMain.
External JIT activation and LiveContainer startup precede this clock.
`first-gl-present` records the first successful guest GL present.
`first-metal-drawable-request` records a request, which can time out. Neither
measures menu readiness. Use `LC32_LAUNCH_LOG=0` to silence timing lines.

### Launch Profiler

Enable **Advanced → Diagnostics → Launch Profiler** or set
`LC32_LAUNCH_PROFILE=1` for a diagnostic run. This is independent of the
continuous performance profiler. Sampling ends on the first render event
or after three five-second monitor ticks. Disabling launch logs also disables
sampling. On a guest without UI, look for `profile end=timeout`.

Each `work=` line reports completed calls, units, total wall milliseconds
and the portion completed before the first UIApplicationMain entry
(`beforeApp`, meaningful only when that milestone preceded the report).
Main and worker run times include translation and inline syscalls. Compile
counts fresh blocks. Replay calls can install several blocks, counted as
units. File reads and writes count transferred bytes for read, pread,
readv and their write counterparts, including non-cancelable forms.
Descriptor I/O includes pipes and log writes. Metadata includes opens,
closes, seeks and common path queries. The mmap row includes anonymous
mappings. File rows omit I/O performed internally by native frameworks.
Bridge covers completed out-of-JIT function and selector calls. GL and
Metal count dispatches, and present includes GL pacing and presentation.
Times from concurrent threads and nested calls can overlap. Do not sum them.
Calls still running at the cutoff are omitted.

### Comparing device logs

Run `python3 Scripts/launch-report.py first.log second.log > launches.csv`
from the checkout. The CSV keeps launch order, timing and work counters
without copying paths or bundle identifiers. Use complete logs from this
build. Missing milestones stay blank. Group by game, device, build,
profile settings and worker allocation separately. For a slow launch,
compare `worker_setup_ms`, `snapshot_wait_ms`, `guest_init_ms` and
`app_to_render_ms`. Use profiled runs to investigate which work fills a
long interval. A long wait with a small compile total merits checking
I/O, host calls and frame pacing before optimizing the translator again.

For A/B tests, keep the same game, save and settings. Start with a full
session, then alternate at least five fresh processes each with learning on
and off. To compare parallel loading, leave learning fixed, select Memory
and disk, train once and alternate Parallel Cache Loading with the same
restored count. Turn off both profilers. Record pool duration, first render,
interactive menu time and a level transition after debugger detach. A game
with no rendering samples never trains.

To isolate translation reuse, keep the same allocation plan and compare
Off, Shared memory and Memory and disk in alternating order. Check that
`restored` is nonzero for disk runs. Time from `translations-start` to
`translations-ready` includes authentication and indexing. The first
GL present time includes any portion of this cost left on the critical path.

Run `gmake -C test check-jit-launch check-jit-snapshot` for host tests.
The AArch64 Dynarmic tests tagged `[compact]` check capacity, ARM and
Thumb boundaries, retry, growth and clearing. Tests tagged `[templates]`
exercise native replay, relinking, concurrent clears, changed permissions,
Thumb fetches and CP15. The `[batch]` tests cover chain limits, permission
and page boundaries, invalidation, stepping, snapshots and private clears
across concurrent workers. The `[startup]` tests hold a reader mid-restore
while constructing two JITs and verify compile and replay accounting.
On a test host, explicit `LC32_JIT_ADAPTIVE=1` plus `DYNARMIC_DUAL_MAPPED=1`,
`LC32_JIT_WQ_PARTITION=1`, and `LC32_JIT_CACHE_GROW=2` exercises learning
with simulated detach. Supply an app with a bundle ID and an isolated guest
home with a Library directory. Simulator runs omit debugger page preparation.
