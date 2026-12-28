#include "dynarmic_internal.h"
#include "guest_mach_messages.h"
#include "jit_launch.h"
#include "jit_translations.h"

#include <cassert>
#include <utility>
#include <oaknut/configurable_code_block.hpp>

void InvalidateAllGuestJits(
        u32 address, size_t size) {
    if (size == 0) {
        return;
    }
    Dynarmic::A32::Jit *mainJit =
        sharedHandle.cb != nullptr
        ? DynarmicCallbacks32Jit(sharedHandle.cb)
        : nullptr;
    if (mainJit != nullptr) {
        mainJit->InvalidateCacheRange(
            address, size);
    }
    std::lock_guard<std::mutex> lock(
        nativeGuestJitMutex);
    for (NativeGuestJit *runtime : nativeGuestJits) {
        if (runtime != nullptr &&
                runtime->jit != nullptr &&
                runtime->jit != mainJit) {
            runtime->jit->InvalidateCacheRange(
                address, size);
        }
    }
}

void ScheduleMainGuestWorkqueueTransition() {
    Dynarmic::A32::Jit *mainJit =
        sharedHandle.cb != nullptr
        ? DynarmicCallbacks32Jit(sharedHandle.cb)
        : nullptr;
    if (mainJit != nullptr) {
        mainJit->HaltExecution(LC32HaltReasonWorkqueue);
    }
    /* A normal workqueue request does not set a debugger-wide stop flag, so
     * InterruptDebuggerMachCalls would deliberately do nothing here. Wake
     * only the main guest JIT's published host wait. */
    InterruptNativeThreadStateHostCalls(1, /*threadStatePause=*/false);
}

void HaltAllGuestJits(
        Dynarmic::HaltReason reason) {
    Dynarmic::A32::Jit *mainJit =
        sharedHandle.cb != nullptr
        ? DynarmicCallbacks32Jit(sharedHandle.cb)
        : nullptr;
    if (mainJit != nullptr) {
        mainJit->HaltExecution(reason);
    }
    std::lock_guard<std::mutex> lock(
        nativeGuestJitMutex);
    for (NativeGuestJit *runtime : nativeGuestJits) {
        if (runtime != nullptr &&
                runtime->jit != nullptr &&
                runtime->jit != mainJit) {
            runtime->jit->HaltExecution(reason);
        }
    }
}

void ClearAllGuestJitHalts(
        Dynarmic::HaltReason reason) {
    Dynarmic::A32::Jit *mainJit =
        sharedHandle.cb != nullptr
        ? DynarmicCallbacks32Jit(sharedHandle.cb)
        : nullptr;
    if (mainJit != nullptr) {
        mainJit->ClearHalt(reason);
    }
    std::lock_guard<std::mutex> lock(
        nativeGuestJitMutex);
    for (NativeGuestJit *runtime : nativeGuestJits) {
        if (runtime != nullptr &&
                runtime->jit != nullptr &&
                runtime->jit != mainJit) {
            runtime->jit->ClearHalt(reason);
        }
    }
}

Dynarmic::HaltReason NativeDebuggerVisibleReason(
        Dynarmic::HaltReason reason) {
    return reason & ~(LC32HaltReasonDebuggerPause |
                      LC32HaltReasonThreadState);
}

static bool NativeDebuggerStopOwnerAlive(
        gdb_thread_id_t owner) {
    if (owner == 1) {
        return sharedHandle.cb != nullptr &&
            DynarmicCallbacks32Jit(sharedHandle.cb) != nullptr;
    }
    if (owner == 2) {
        std::lock_guard<std::recursive_mutex> lock(
            guestWorkqueueMutex);
        return guestWorkqueueUpcallActive &&
            guestWorkqueueWaitingContextValid;
    }
    std::lock_guard<std::recursive_mutex> lock(
        guestThreadMutex);
    for (const GuestThreadContext &thread :
            guestThreads) {
        if (thread.debuggerId == owner) {
            return thread.alive;
        }
    }
    return false;
}

/*
 * Called with nativeDebugger.mutex held. The registry locks are acquired in
 * the same coordinator-first order used by stopped register access. A thread
 * A context transition or retiring thread transfers an already committed
 * owner only after dropping its registry lock, closing both sides of the
 * validation/commit race.
 */
gdb_thread_id_t NativeDebuggerNormalizeStopOwnerLocked(
        gdb_thread_id_t owner) {
    /*
     * Thread 2 owns the main JIT while the workqueue overlay is active.
     * Thread 1 remains alive only as a saved register context and must not be
     * exposed as the owner of a stop taken by that JIT.
     */
    if (owner == 1 &&
            NativeDebuggerStopOwnerAlive(2)) {
        return 2;
    }
    if (NativeDebuggerStopOwnerAlive(owner)) {
        return owner;
    }
    if (NativeDebuggerStopOwnerAlive(2)) {
        return 2;
    }
    return 1;
}

void NativeDebuggerTransferStopOwner(
        gdb_thread_id_t previousOwner,
        gdb_thread_id_t replacementOwner) {
    if (!NativeDebuggerActive()) {
        return;
    }
    std::lock_guard<std::mutex> lock(
        nativeDebugger.mutex);
    if ((nativeDebugger.state ==
                NativeDebuggerRunState::Stopping ||
            nativeDebugger.state ==
                NativeDebuggerRunState::Stopped) &&
            nativeDebugger.stopOwner ==
                previousOwner) {
        nativeDebugger.stopOwner =
            NativeDebuggerNormalizeStopOwnerLocked(
                replacementOwner);
    }
}

bool NativeDebuggerRequestStop(
        gdb_thread_id_t owner,
        Dynarmic::HaltReason reason,
        int forcedSignal,
        bool forcedPendingSignal,
        bool queueWhileStopped) {
    const Dynarmic::HaltReason visibleReason =
        NativeDebuggerVisibleReason(reason);
    GuestStopRequest request =
        CurrentGuestStopRequestForReason(
            visibleReason);
    if (forcedSignal > 0) {
        request.signal =
            NormalizeGuestStopSignal(forcedSignal);
        request.pending = forcedPendingSignal;
        request.valid = true;
    }
    bool firstStop = false;
    {
        std::lock_guard<std::mutex> lock(nativeDebugger.mutex);
        if (nativeDebugger.state ==
                NativeDebuggerRunState::Running) {
            nativeDebugger.state =
                NativeDebuggerRunState::Stopping;
            nativeDebugger.stopOwner =
                NativeDebuggerNormalizeStopOwnerLocked(
                    owner);
            nativeDebugger.stopReason = !!visibleReason
                ? visibleReason
                : LC32HaltReasonTrap;
            nativeDebugger.stopSignal =
                NormalizeGuestStopSignal(request.signal);
            CommitGuestStopSignal(
                nativeDebugger.stopSignal,
                request.pending);
            debuggerAllStopRequested.store(
                true, std::memory_order_release);
            firstStop = true;
        } else if (queueWhileStopped &&
                nativeDebugger.state ==
                    NativeDebuggerRunState::Stopped) {
            nativeDebugger.pendingInterrupt = true;
        }
    }
    if (!firstStop) {
        return false;
    }
    ClearCurrentGuestStopRequest();

    /*
     * Never hold the coordinator while touching the JIT registry or aborting
     * host waits. Workers acknowledge this stop after Run()/Step() returns.
     */
    HaltAllGuestJits(LC32HaltReasonDebuggerPause);
    InterruptDebuggerMachCalls();
    /*
     * The guest main thread may be parked inside the host UIApplicationMain
     * run loop, whose blocking mach_msg is not tracked by debuggerMachCalls.
     * Wake the run loop so its armed block can unwind the host call and let
     * the main JIT return to the coordinator. Harmless when the main thread
     * is executing guest code (no run loop is running).
     */
    if (void (*notifier)(void) =
            debuggerStopRunLoopNotifier.load(
                std::memory_order_acquire)) {
        notifier();
    }
    NotifyNativeDebuggerWaiters();
    nativeDebugger.condition.notify_all();
    return true;
}

/*
 * A thread can lose first-stop-wins after completing a fatal SVC while a peer
 * reports another stop. Unlike a synchronous instruction fault, that SVC will
 * not naturally replay. Preserve its TLS request and publish it as soon as
 * this logical thread is next resumed.
 */
bool NativeDebuggerRepublishPendingStop(
        gdb_thread_id_t owner) {
    if (!currentGuestStopRequest.valid ||
            !currentGuestStopRequest.pending) {
        ClearCurrentGuestStopRequest();
        return false;
    }
    (void)NativeDebuggerRequestStop(
        owner, LC32HaltReasonTrap);
    return true;
}

static bool NativeDebuggerWaitForWorkerCommand(
        NativeGuestJit *runtime, bool &singleStep,
        uint64_t &commandGeneration) {
    commandGeneration = 0;
    if (runtime == nullptr) {
        return false;
    }
    if (nativeShutdownRequested.load(std::memory_order_acquire) ||
            guestProcessExitRequested.load(
                std::memory_order_acquire)) {
        return false;
    }
    if (!NativeDebuggerActive()) {
        singleStep = false;
        return true;
    }

    std::unique_lock<std::mutex> lock(nativeDebugger.mutex);
    nativeDebugger.condition.wait(lock, [runtime] {
        return nativeShutdownRequested.load(
                   std::memory_order_acquire) ||
            guestProcessExitRequested.load(
                   std::memory_order_acquire) ||
            !NativeDebuggerActive() ||
            nativeGuestThreadRetiring ||
            nativeDebugger.state ==
                NativeDebuggerRunState::ShuttingDown ||
            (nativeDebugger.state ==
                NativeDebuggerRunState::Running &&
             NativeDebuggerRunsThreadLocked(
                 runtime->debuggerId));
    });
    if (nativeShutdownRequested.load(std::memory_order_acquire) ||
            guestProcessExitRequested.load(
                std::memory_order_acquire) ||
            nativeGuestThreadRetiring ||
            nativeDebugger.state ==
                NativeDebuggerRunState::ShuttingDown) {
        return false;
    }
    if (!NativeDebuggerActive()) {
        singleStep = false;
        return true;
    }

    singleStep =
        NativeDebuggerStepsThreadLocked(
            runtime->debuggerId);
    commandGeneration = nativeDebugger.generation;
    NativeDebuggerSetWorkerExecutingLocked(runtime, true);
    return true;
}

static void NativeDebuggerWorkerStopped(
        NativeGuestJit *runtime,
        Dynarmic::HaltReason reason) {
    const Dynarmic::HaltReason visibleReason =
        NativeDebuggerVisibleReason(reason);
    if (!!visibleReason && !nativeGuestThreadRetiring) {
        (void)NativeDebuggerRequestStop(
            runtime->debuggerId, visibleReason);
    }
    {
        std::lock_guard<std::mutex> lock(nativeDebugger.mutex);
        NativeDebuggerSetWorkerExecutingLocked(
            runtime, false);
    }
    nativeDebugger.condition.notify_all();
}

struct NativeGuestThreadStart {
    gdb_thread_id_t debuggerId;
    NativeGuestJit *runtime;
    /* bsdthread_create flags of a guest pthread (0 for workqueue threads). */
    u32 startFlags = 0;
};

/*
 * pthread_attr_setschedparam reaches bsdthread_create as
 * PTHREAD_START_SETSCHED with the policy in bits 16-23 and the priority in
 * the low 16 bits; XNU applies that priority to the new thread relative to
 * BASEPRI_DEFAULT (31). Audio engines depend on it: FMOD (Unity 3/4) starts
 * its mixer thread SCHED_FIFO at 90-99, and its RemoteIO render callback
 * copies from the mixer's ring without checking that the mixer kept up, so
 * a mixer that runs late replays stale ring blocks (choppy, out-of-order
 * music, Honkai Gakuen). A native guest pthread has its own host thread, so
 * give such a request the QoS that host audio threads use. Requests at or
 * below the default are left alone: FMOD asks for priority 0 for its
 * ordinary threads, which XNU would run at the lowest user priority.
 * LC32_GUEST_THREAD_PRIORITY=0 turns this off.
 */
constexpr u32 kGuestStartPolicyShift = 16;
constexpr u32 kGuestStartPolicyMask = 0xff;
constexpr u32 kGuestStartImportanceMask = 0xffff;
constexpr u32 kGuestBasePriorityDefault = 31;

static bool GuestThreadPriorityEnabled() {
    static const bool enabled = [] {
        const char *value = getenv("LC32_GUEST_THREAD_PRIORITY");
        return !(value && (strcmp(value, "0") == 0 ||
            strcasecmp(value, "off") == 0 ||
            strcasecmp(value, "false") == 0 ||
            strcasecmp(value, "no") == 0));
    }();
    return enabled;
}

static void ApplyGuestStartPriority(
        gdb_thread_id_t debuggerId, u32 startFlags) {
    if ((startFlags & PTHREAD_START_SETSCHED) == 0) return;
    const u32 priority = startFlags & kGuestStartImportanceMask;
    if (priority <= kGuestBasePriorityDefault ||
            !GuestThreadPriorityEnabled()) {
        return;
    }
    const u32 policy =
        (startFlags >> kGuestStartPolicyShift) & kGuestStartPolicyMask;
    const int result = pthread_set_qos_class_self_np(
        QOS_CLASS_USER_INTERACTIVE, 0);
    static std::atomic<u32> reported{0};
    if (reported.fetch_add(1, std::memory_order_relaxed) < 16) {
        fprintf(stderr,
            "LC32: guest thread %llu asked for scheduling policy %u "
            "priority %u; host thread raised to user-interactive%s\n",
            static_cast<unsigned long long>(debuggerId), policy, priority,
            result == 0 ? "" : " (failed)");
    }
}

class NativeGuestAutoreleasePool {
public:
    NativeGuestAutoreleasePool() {
        using Push = void *(*)();
        static Push push = reinterpret_cast<Push>(
            dlsym(RTLD_DEFAULT, "objc_autoreleasePoolPush"));
        if (push != nullptr) {
            token = push();
        }
    }

    ~NativeGuestAutoreleasePool() {
        using Pop = void (*)(void *);
        static Pop pop = reinterpret_cast<Pop>(
            dlsym(RTLD_DEFAULT, "objc_autoreleasePoolPop"));
        if (token != nullptr && pop != nullptr) {
            pop(token);
        }
    }

    NativeGuestAutoreleasePool(
        const NativeGuestAutoreleasePool &) = delete;
    NativeGuestAutoreleasePool &operator=(
        const NativeGuestAutoreleasePool &) = delete;

private:
    void *token = nullptr;
};

/*
 * On iOS 26 every new JIT region is prepared by the attached JIT debugger
 * (oaknut's JIT26PrepareRegion traps with brk #0xf00d for it). Once that
 * connection is gone, e.g. after the app was in the background, the next
 * guest pthread's fresh 16 MiB code cache kills the process with SIGTRAP
 * (Air Mail: a Crystal achievement popup thread after a mission). Keep the
 * JIT of an exited guest thread for the next thread that gets its processor
 * id (ids are handed out lowest-first), and prepare a few spares while the
 * first guest thread is created, when the debugger is known to be attached.
 */
struct PooledNativeGuestJit {
    Dynarmic::A32::Jit *jit = nullptr;
    DynarmicCpsr *cpsr = nullptr;
    DynarmicCallbacks32 *callbacks = nullptr;
};
static std::mutex pooledNativeGuestJitMutex;
static PooledNativeGuestJit pooledNativeGuestJits[MaxNativeGuestProcessors];
static constexpr size_t PrimaryPrewarmedNativeGuestJits = LC32Launch::History::primary;
static constexpr size_t GrowingPrewarmedNativeGuestJits = 32;
static constexpr size_t DedicatedWorkqueueJits =
    MaxNativeGuestWorkqueueWorkers + 1;  // 4 ordinary + event manager
static constexpr size_t FirstDedicatedWorkqueueId =
    MaxNativeGuestProcessors - DedicatedWorkqueueJits;
static_assert(FirstDedicatedWorkqueueId > GrowingPrewarmedNativeGuestJits,
    "dedicated workqueue IDs must not overlap prewarmed pthread IDs");
static constexpr size_t MaxLowCodeSlotReservation = 80;
static std::atomic<size_t> dedicatedWorkqueueJitsReady{0};

static std::mutex jit26TracedMonitorMutex;
static pthread_t jit26TracedMonitorThread = {};
static bool jit26TracedMonitorStarted = false;

static double NativeJitElapsedSeconds() {
    static const auto start = std::chrono::steady_clock::now();
    return std::chrono::duration<double>(
        std::chrono::steady_clock::now() - start).count();
}

static bool NativeGuestJitUsesDualMapping() {
    const char *dual = getenv("DYNARMIC_DUAL_MAPPED");
    return dual != nullptr
        ? dual[0] != '\0' && strcmp(dual, "0") != 0
        : oaknut::detail::RequiresDualMapping();
}

static bool NativeGuestJitsNeedDebuggerPrepare() {
    // Only dual-mapped code blocks on iOS 26+ TXM execute JIT26PrepareRegion.
    return NativeGuestThreadsEnabled() &&
        NativeGuestJitUsesDualMapping() &&
        oaknut::detail::UsesJIT26PrepareRegion();
}

static bool NativeGuestWorkqueuePartitionOverride() {
    const char *value = getenv("LC32_JIT_WQ_PARTITION");
    return value != nullptr && value[0] != '\0' && strcmp(value, "0") != 0;
}

static bool NativeGuestWorkqueuePartitionEnabled() {
    return NativeGuestThreadsEnabled() &&
        (NativeGuestJitsNeedDebuggerPrepare() ||
         NativeGuestWorkqueuePartitionOverride());
}

static int HostProcessTraced() {
    int mib[4] = {CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()};
    struct kinfo_proc info = {};
    size_t size = sizeof(info);
    if (sysctl(mib, 4, &info, &size, nullptr, 0) != 0 ||
            size < sizeof(info)) {
        return -1;
    }
    return (info.kp_proc.p_flag & P_TRACED) != 0 ? 1 : 0;
}

static double HostProcessFootprintMB() {
    task_vm_info_data_t vm = {};
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO,
            reinterpret_cast<task_info_t>(&vm), &count) != KERN_SUCCESS) {
        return -1.0;
    }
    return static_cast<double>(vm.phys_footprint) / (1024.0 * 1024.0);
}

static void ObserveSharedSlabUsageForLaunch();

static void *RunJit26TracedMonitor(void *) {
    int lastTraced = HostProcessTraced();
    for (;;) {
        {
            std::unique_lock<std::mutex> lock(nativeLifecycleMutex);
            nativeLifecycleCondition.wait_for(
                lock, std::chrono::seconds(5), [] {
                    return nativeLifecycleState != NativeLifecycleState::Running ||
                        nativeShutdownRequested.load(std::memory_order_acquire);
                });
            if (nativeLifecycleState != NativeLifecycleState::Running ||
                    nativeShutdownRequested.load(std::memory_order_acquire)) {
                break;
            }
        }
        ObserveSharedSlabUsageForLaunch();
        LC32Launch::MonitorTick();
        LC32Translations::MonitorTick();
        if (!NativeGuestJitsNeedDebuggerPrepare() && !LC32Launch::Active() &&
                !LC32Launch::Measuring() && !LC32Translations::Active()) {
            break;
        }
        const int traced = HostProcessTraced();
        if (traced != lastTraced) {
            fprintf(stderr,
                "LC32: host traced changed %d -> %d footprint=%.0f MB t=%.1fs\n",
                lastTraced, traced, HostProcessFootprintMB(),
                NativeJitElapsedSeconds());
            lastTraced = traced;
        }
    }
    return nullptr;
}

void StartJit26TracedMonitorIfNeeded() {
    if (!NativeGuestJitsNeedDebuggerPrepare() && !LC32Launch::Active() &&
            !LC32Launch::Measuring() && !LC32Translations::Active()) {
        return;
    }
    (void)NativeJitElapsedSeconds();
    std::lock_guard<std::mutex> lock(jit26TracedMonitorMutex);
    if (jit26TracedMonitorStarted) {
        return;
    }
    pthread_t thread;
    if (pthread_create(&thread, nullptr, RunJit26TracedMonitor, nullptr) == 0) {
        jit26TracedMonitorThread = thread;
        jit26TracedMonitorStarted = true;
    }
}

void StopJit26TracedMonitor() {
    pthread_t thread = {};
    bool started = false;
    {
        std::lock_guard<std::mutex> lock(jit26TracedMonitorMutex);
        started = jit26TracedMonitorStarted;
        thread = jit26TracedMonitorThread;
        jit26TracedMonitorStarted = false;
    }
    if (started) {
        (void)pthread_join(thread, nullptr);
    }
}

static bool BuildNativeGuestJitParts(
        size_t processorId, size_t codeCacheSize,
        PooledNativeGuestJit &parts, bool isPrewarm);

// A separate cache is required for every JIT. Keep the per-pthread footprint
// well below Dynarmic's 128 MiB default. 16 MiB thrashed on Modern Combat 4's
// game thread: the hot code did not fit, so the cache filled and was cleared
// every few seconds of play on device, each clear a visible hitch while
// everything was recompiled. 32 MiB held it with no clears during play.
// Prepared regions on TXM devices are resident (iOS 26/27 StikDebug and
// iOS 17-18 TXM touch every page when preparing a region), so each worker JIT
// costs its full cache size in footprint. LC32_JIT_CACHE_MB (4-128; e.g. from
// LiveExec32.env) overrides it.
static size_t NativeGuestJitCacheSize() {
    size_t size = 32 * 1024 * 1024;
    if (const char *mb = getenv("LC32_JIT_CACHE_MB")) {
        const long value = strtol(mb, nullptr, 10);
        if (value >= 4 && value <= 128)
            size = static_cast<size_t>(value) * 1024 * 1024;
    }
    return size;
}

/*
 * Growing code caches (iOS 26+ devices that need the JIT debugger).
 *
 * The debugger prepares a region by touching each of its pages, one round trip
 * per 16 KiB page: about 5 ms of work per MiB, spread over this process, the
 * debugger and the tunnel between them. Full-size caches for the main thread
 * and the 17 prewarmed threads came to 592 MiB, so every launch cost nearly
 * three seconds of that, and then iOS compressed most of those pages because
 * nothing ever used them. Only the thread that runs the game needs a big
 * cache (7-16 MiB in most games, 34-36 MiB in Snoopy's Street Fair and
 * Deus Ex: The Fall, up to 106 MiB on BioShock's main thread); the others
 * stay below 2 MiB. Start workers at 8 MiB and the main thread at 64 MiB
 * (32 MiB overflowed right after menu music started in 30-36 MiB games, and
 * growing 32 -> 128 MiB via JIT26PrepareRegion's brk #0xf00d stops all
 * threads including CoreAudio for ~0.6 s and crackles audio), and let
 * Dynarmic replace the cache with a full-size one if it fills up.
 * LC32_JIT_CACHE_GROW=0 restores full-size caches; 1 turns growing on
 * elsewhere, for testing, and 2 does so as if the debugger had already left.
 */
static constexpr size_t InitialWorkerJitCacheSize = size_t{8} << 20;
// Plans include the standard 2 MiB reserve before clear/growth, so 6 MiB
// gives 4 MiB usable (vs 2 MiB at 4 MiB, where a ~2.7 MiB loader thread
// overflows and consumes a full-size launch spare).
static constexpr size_t SecondaryWorkerJitCacheSize = size_t{6} << 20;

/*
 * StikDebug detaches about 90-140 seconds after launch, and preparing a new
 * region while it is still attached stops every thread (including CoreAudio)
 * for ~5 ms/MiB. Prepare spare worker caches at launch before audio starts,
 * and consume them first when a worker grows (or when a post-detach worker
 * overflows the prewarmed pthread pool) so neither early nor post-detach
 * allocations stall audio, thrash, or trap with SIGTRAP. LC32_JIT_SPARE_CACHES
 * sets the number (0-8).
 */
static constexpr long DefaultSpareJitCaches = 2;
static void *mainJitGrowthReservation = nullptr;
static size_t mainJitGrowthSize = 0;
static std::mutex sharedSlabStatsMutex;
static std::shared_ptr<oaknut::CodeSlab> sharedMainJitSlab;
static std::shared_ptr<oaknut::CodeSlab> sharedWorkerJitSlab;
static size_t activeSlabMainMiB = 0;
static size_t activeSlabWorkerMiB = 0;
static bool activeSlabManualOverride = false;

static void ObserveSharedSlabUsageForLaunch() {
    std::shared_ptr<oaknut::CodeSlab> mainSlab;
    std::shared_ptr<oaknut::CodeSlab> workerSlab;
    size_t mainMiB = 0;
    size_t workerMiB = 0;
    bool manualOverride = false;
    {
        std::lock_guard<std::mutex> lock(sharedSlabStatsMutex);
        mainSlab = sharedMainJitSlab;
        workerSlab = sharedWorkerJitSlab;
        mainMiB = activeSlabMainMiB;
        workerMiB = activeSlabWorkerMiB;
        manualOverride = activeSlabManualOverride;
    }
    if (mainSlab == nullptr || manualOverride) return;
    const auto mStats = mainSlab->GetStats();
    size_t peakChunks = mStats.peak_used_chunks;
    bool exhausted = mStats.exhausted_allocations > 0;
    if (workerSlab != nullptr && workerSlab != mainSlab) {
        const auto wStats = workerSlab->GetStats();
        peakChunks += wStats.peak_used_chunks;
        exhausted = exhausted || wStats.exhausted_allocations > 0;
    }
    const size_t peakBytes = peakChunks * oaknut::CodeSlab::kChunkSize;
    const size_t peakMiB = (peakBytes + (1u << 20) - 1u) >> 20;
    LC32Launch::ObserveSlab(mainMiB, workerMiB, peakMiB, exhausted);
}

static bool NativeGuestJitSlabEnabled() {
    static const bool enabled = [] {
        if (!NativeGuestThreadsEnabled() || !NativeGuestJitUsesDualMapping()) {
            return false;
        }
        const char *flag = getenv("LC32_JIT_SLAB");
        if (flag != nullptr && flag[0] != '\0') {
            return strcmp(flag, "0") != 0;
        }
        // Respect explicit legacy pool/prewarm overrides for A/B diagnostics.
        if (getenv("LC32_JIT_PTHREAD_PREWARM") || getenv("LC32_JIT_WQ_PREWARM") ||
                getenv("LC32_JIT_SPARE_CACHES") || getenv("LC32_JIT_LOW_SLOTS")) {
            return false;
        }
        const char *grow = getenv("LC32_JIT_CACHE_GROW");
        if (grow != nullptr && (grow[0] == '0' || grow[0] == '2')) {
            return false;
        }
        return true;
    }();
    return enabled;
}

static size_t ParseClampedSizeEnv(
        const char *name, size_t fallback, size_t minValue, size_t maxValue,
        bool *wasSet = nullptr) {
    if (wasSet != nullptr) {
        *wasSet = false;
    }
    const char *value = getenv(name);
    if (value == nullptr || value[0] == '\0') {
        return fallback;
    }
    char *end = nullptr;
    const long parsed = strtol(value, &end, 10);
    if (end == value || *end != '\0') {
        return fallback;
    }
    if (wasSet != nullptr) {
        *wasSet = true;
    }
    return static_cast<size_t>(std::clamp<long>(
        parsed, static_cast<long>(minValue), static_cast<long>(maxValue)));
}

static bool SimulatingDetachedJit26() {
    const char *test = getenv("LC32_JIT_CACHE_GROW");
    return test != nullptr && test[0] == '2';
}

static bool NativeGuestJitCachesGrow() {
    static const bool grow = [] {
        const char *value = getenv("LC32_JIT_CACHE_GROW");
        if (value != nullptr && value[0] != '\0') return value[0] != '0';
        return NativeGuestJitsNeedDebuggerPrepare();
    }();
    return grow;
}

static bool PrepareNativeGuestJitCacheGrowth(size_t size) {
    // Prefer a prewarmed spare prepared at launch before trapping into the
    // JIT debugger: brk #0xf00d pauses all threads (including CoreAudio)
    // while the debugger touches every page, and once the debugger detaches
    // spares are the only way a worker cache can grow.
    const bool dualMapped = NativeGuestJitUsesDualMapping();
    if (dualMapped && oaknut::UseSpareForNextDualCodeBlock(size)) {
        fprintf(stderr,
            "LC32: a guest JIT cache grows into %zu MiB prepared at launch\n",
            size >> 20);
        return true;
    }
    // Without the debugger a new region could never run (the guest would die
    // on its first instruction); clearing the small cache still works. This
    // holds for cooperative guest threads too, unlike the prewarm check.
    const bool needsDebugger =
        dualMapped && oaknut::detail::UsesJIT26PrepareRegion();
    const int traced = SimulatingDetachedJit26() ? 0
        : needsDebugger ? HostProcessTraced() : 1;
    bool possible = traced == 1;
    if (possible && dualMapped) {
        // Claim address space the debugger can reach before agreeing. Only
        // the main thread grows the main JIT, so it alone uses this pointer.
        void *reservation = nullptr;
        if (pthread_main_np() && size == mainJitGrowthSize)
            reservation = std::exchange(mainJitGrowthReservation, nullptr);
        if (!oaknut::ReserveNextDualCodeBlock(reservation, size))
            possible = !needsDebugger;
    }
    static std::atomic<unsigned> refusals{0};
    if (!possible && refusals.fetch_add(1) < 4) {
        fprintf(stderr,
            "LC32: a guest JIT cache cannot grow to %zu MiB (traced=%d)\n",
            size >> 20, traced);
    }
    return possible;
}

static void ApplyGrowingJitCache(
        Dynarmic::A32::UserConfig &config, size_t initialSize) {
    if (!NativeGuestJitCachesGrow() || initialSize >= config.code_cache_size)
        return;
    config.code_cache_max_size = config.code_cache_size;
    config.code_cache_size = initialSize;
    config.prepare_code_cache_growth = PrepareNativeGuestJitCacheGrowth;
}

static size_t InitialWorkerCacheSizeForId(
        size_t processorId, size_t fullSize, bool prewarm) {
    if (!NativeGuestJitCachesGrow()) {
        return fullSize;
    }
    const size_t initial =
        (processorId >= FirstDedicatedWorkqueueId ||
         processorId <= PrimaryPrewarmedNativeGuestJits)
            ? InitialWorkerJitCacheSize
            : SecondaryWorkerJitCacheSize;
    const size_t planned = LC32Launch::Active() && processorId < FirstDedicatedWorkqueueId
        ? LC32Launch::PthreadMiB(processorId, initial >> 20) << 20 : initial;
    // The adaptive plan includes Dynarmic's 2 MiB reserve. Keep the
    // usable bytes and remove only the difference in tail reservations.
    // Fresh overflow workers and full-size growth spares are unchanged.
    if (prewarm && LC32Launch::CompactWorkers()) {
        assert(planned >= (size_t{3} << 20) && planned < fullSize);
        return planned - Dynarmic::A32::UserConfig::compact_savings;
    }
    return std::min(fullSize, planned);
}

void ApplyMainGuestJitCacheSize(Dynarmic::A32::UserConfig &config) {
    if (NativeGuestJitSlabEnabled()) {
        if (LC32Launch::Configure(NativeGuestJitsNeedDebuggerPrepare(), true, /*allowAllGames=*/true)) {
            config.report_code_cache_usage = LC32Launch::Observe;
        }
        size_t mainSlabMiB = LC32Launch::SlabMainMiB();
        size_t workerSlabMiB = LC32Launch::SlabWorkerMiB();
        bool overrideSet = false;
        const size_t slabOverride = ParseClampedSizeEnv("LC32_JIT_SLAB_MB", 0, 1, 128, &overrideSet);
        if (overrideSet) {
            mainSlabMiB = slabOverride;
            workerSlabMiB = 0;
        } else if (NativeGuestJitCacheSize() >= (size_t{64} << 20)) {
            // Large-cache titles (e.g. Zen Garden) share one 128 MiB slab (1 TXM trap).
            if (mainSlabMiB < 128) mainSlabMiB = 128;
        }
        try {
            const size_t mainTotalChunks =
                (mainSlabMiB << 20) / oaknut::CodeSlab::kChunkSize;
            const size_t desiredMainReserve = workerSlabMiB ? 4 : 32;
            const size_t mainReserve =
                std::min(desiredMainReserve, mainTotalChunks / 4);
            auto mainSlab = std::make_shared<oaknut::CodeSlab>(
                mainSlabMiB << 20, mainReserve);
            auto workerSlab = workerSlabMiB > 0
                ? std::make_shared<oaknut::CodeSlab>(workerSlabMiB << 20, 32)
                : mainSlab;
            {
                std::lock_guard<std::mutex> lock(sharedSlabStatsMutex);
                sharedMainJitSlab = mainSlab;
                sharedWorkerJitSlab = workerSlab;
                activeSlabMainMiB = mainSlabMiB;
                activeSlabWorkerMiB = workerSlabMiB;
                activeSlabManualOverride = overrideSet;
            }
            config.code_slab = mainSlab;
            config.code_slab_max_bytes = mainSlabMiB << 20;
            config.code_cache_size = mainSlabMiB << 20;
            mainJitGrowthSize = 0;
            fprintf(stderr,
                "LC32LAUNCH slab main=%zu MiB worker=%zu MiB chunks=%zu reserve=%zu dual=%d\n",
                mainSlabMiB, workerSlabMiB,
                mainSlab->GetStats().total_chunks +
                    (workerSlabMiB ? workerSlab->GetStats().total_chunks : 0),
                mainReserve,
                mainSlab->is_dual_mapped() ? 1 : 0);
            return;
        } catch (const std::bad_alloc &) {
            fprintf(stderr,
                "LC32: shared code slab (%zu MiB) allocation failed, falling back to per-JIT caches\n",
                mainSlabMiB);
            std::lock_guard<std::mutex> lock(sharedSlabStatsMutex);
            sharedMainJitSlab.reset();
            sharedWorkerJitSlab.reset();
            activeSlabMainMiB = 0;
            activeSlabWorkerMiB = 0;
            activeSlabManualOverride = false;
        }
    }
    // A manual pool configuration always wins. Test hosts can exercise
    // this path by explicitly enabling dual mapping, growth and partitioning.
    const bool eligible = NativeGuestThreadsEnabled() && NativeGuestJitCachesGrow() &&
        NativeGuestJitUsesDualMapping() && NativeGuestWorkqueuePartitionEnabled() &&
        NativeGuestJitCacheSize() == (size_t{32} << 20) &&
        !getenv("LC32_JIT_PTHREAD_PREWARM") && !getenv("LC32_JIT_WQ_PREWARM") &&
        !getenv("LC32_JIT_SPARE_CACHES") && !getenv("LC32_JIT_LOW_SLOTS");
    if (LC32Launch::Configure(NativeGuestJitsNeedDebuggerPrepare(), eligible))
        config.report_code_cache_usage = LC32Launch::Observe;
    size_t mainMiB = LC32Launch::MainMiB();
    // A previous run needed the full main cache. Only promote it up front
    // if the debugger can reach that contiguous mapping on this launch.
    if (mainMiB == 128 && NativeGuestJitsNeedDebuggerPrepare() &&
            !oaknut::ReserveNextLowDualCodeBlock(mainMiB << 20)) {
        fprintf(stderr, "LC32: no low mapping for learned main cache, using 64 MiB\n");
        mainMiB = 64;
    }
    ApplyGrowingJitCache(config, mainMiB << 20);
    mainJitGrowthSize = config.code_cache_max_size;
}

static size_t DedicatedWorkqueueJitCacheSize() {
    return std::min(NativeGuestJitCacheSize(), size_t{16} << 20);
}

static size_t DedicatedWorkqueuePrewarmTarget() {
    return ParseClampedSizeEnv(
        "LC32_JIT_WQ_PREWARM", DedicatedWorkqueueJits, 0,
        DedicatedWorkqueueJits);
}

static bool NativeGuestPthreadPrewarmOverride(size_t &overrideCount) {
    bool wasSet = false;
    const size_t parsed = ParseClampedSizeEnv(
        "LC32_JIT_PTHREAD_PREWARM", 0, 0,
        FirstDedicatedWorkqueueId - 1, &wasSet);
    if (wasSet) {
        overrideCount = parsed;
    }
    return wasSet;
}

static size_t PthreadPrewarmTarget() {
    size_t overrideCount = 0;
    if (NativeGuestPthreadPrewarmOverride(overrideCount)) {
        return overrideCount;
    }
    return NativeGuestJitCachesGrow()
        ? GrowingPrewarmedNativeGuestJits
        : PrimaryPrewarmedNativeGuestJits;
}

static bool NativeGuestPthreadPrewarmEnabled() {
    size_t unused = 0;
    return NativeGuestThreadsEnabled() &&
        (NativeGuestJitsNeedDebuggerPrepare() || LC32Launch::Active() ||
         NativeGuestPthreadPrewarmOverride(unused));
}

static long SpareJitCacheTarget(size_t size) {
    if (!NativeGuestJitCachesGrow() || !NativeGuestJitUsesDualMapping() ||
            size <= SecondaryWorkerJitCacheSize) {
        return 0;
    }
    return static_cast<long>(ParseClampedSizeEnv(
        "LC32_JIT_SPARE_CACHES",
        static_cast<size_t>(DefaultSpareJitCaches), 0, 8));
}

/*
 * The iOS 26 JIT debugger prepares each new code cache, but it can only reach
 * the low 64 GiB of the address space (StikDebug sends page addresses as nine
 * hex digits). Once that runs out, e.g. while Asphalt 7 loads its first race,
 * new mappings land at 0x70_xxxx_xxxx; the cache of a thread created then is
 * never prepared and its first instruction dies with KERN_CODESIGN_ERROR.
 * Set address space aside for the worker caches while it is still free; the
 * reservations cost no memory. LC32_JIT_LOW_SLOTS overrides the count (0 turns
 * it off); with DYNARMIC_DUAL_MAPPED=1 it also exercises the path elsewhere.
 */
static void ReserveMainGuestJitGrowthAddressSpace() {
    static std::once_flag once;
    std::call_once(once, [] {
        (void)NativeJitElapsedSeconds();
        // The main JIT's larger region cannot come from a slot; reserve it
        // before worker prewarms fragment the low 64 GiB address space.
        if (mainJitGrowthSize != 0 && NativeGuestJitUsesDualMapping()) {
            mainJitGrowthReservation =
                oaknut::ReserveLowDualCodeBlock(mainJitGrowthSize);
        }
    });
}

void ReserveNativeGuestJitAddressSpace() {
    static std::once_flag once;
    std::call_once(once, [] {
        ReserveMainGuestJitGrowthAddressSpace();
        // Only worker JITs take slots, and only dual-mapped code blocks use
        // them (oaknut::ConfigurableCodeBlock makes the same choice).
        if (!NativeGuestThreadsEnabled() || !NativeGuestJitUsesDualMapping()) {
            return;
        }
        const size_t size = NativeGuestJitCacheSize();
        long slots = 0;
        if (oaknut::detail::UsesJIT26PrepareRegion()) {
            if (NativeGuestJitCachesGrow()) {
                // Launch prewarms (workqueues, spares, pthreads) already took
                // exact-sized mappings below 64 GiB. Reserve runtime slots for
                // post-launch growths beyond the spares, overflow pthreads, and
                // any shortfall if prewarm targets were lowered via env vars.
                const size_t pthreadShortfall =
                    NativeGuestPthreadPrewarmEnabled() &&
                        PthreadPrewarmTarget() < GrowingPrewarmedNativeGuestJits
                    ? GrowingPrewarmedNativeGuestJits - PthreadPrewarmTarget()
                    : 0;
                const size_t wqShortfall =
                    NativeGuestWorkqueuePartitionEnabled() &&
                        DedicatedWorkqueuePrewarmTarget() < DedicatedWorkqueueJits
                    ? DedicatedWorkqueueJits - DedicatedWorkqueuePrewarmTarget()
                    : 0;
                const size_t planned = 12 + pthreadShortfall + wqShortfall;
                slots = static_cast<long>(std::clamp<size_t>(
                    planned, 12, MaxLowCodeSlotReservation));
            } else {
                const size_t planned =
                    PthreadPrewarmTarget() + DedicatedWorkqueuePrewarmTarget() +
                    static_cast<size_t>(SpareJitCacheTarget(size)) + 9;
                slots = static_cast<long>(std::clamp<size_t>(
                    std::max<size_t>(48, planned), 40, MaxLowCodeSlotReservation));
            }
        }
        slots = static_cast<long>(ParseClampedSizeEnv(
            "LC32_JIT_LOW_SLOTS", static_cast<size_t>(slots), 0,
            MaxLowCodeSlotReservation));
        if (slots <= 0) return;
        const size_t reserved = oaknut::ReserveLowDualCodeBlockSlots(
            size, static_cast<size_t>(slots));
        fprintf(stderr,
            "LC32: reserved %zu of %ld guest thread JIT regions "
            "(%zu MiB each) below 64 GiB\n",
            reserved, slots, size >> 20);
    });
}

size_t NativeGuestWorkqueueOrdinaryLimit() {
    const size_t ready =
        dedicatedWorkqueueJitsReady.load(std::memory_order_acquire);
    if (ready >= 2 && ready < DedicatedWorkqueueJits) {
        // Reserve the last ready dedicated slot exclusively for the singleton
        // event manager so blocked ordinary workers cannot starve timers.
        return std::min(MaxNativeGuestWorkqueueWorkers, ready - 1);
    }
    return MaxNativeGuestWorkqueueWorkers;
}

static bool TakePooledNativeGuestJit(
        size_t processorId, PooledNativeGuestJit &parts) {
    if (processorId >= MaxNativeGuestProcessors) return false;
    std::lock_guard<std::mutex> lock(pooledNativeGuestJitMutex);
    PooledNativeGuestJit &slot = pooledNativeGuestJits[processorId];
    if (slot.jit == nullptr) return false;
    parts = slot;
    slot = PooledNativeGuestJit{};
    return true;
}

static size_t CountPooledNativeGuestJits() {
    std::lock_guard<std::mutex> lock(pooledNativeGuestJitMutex);
    size_t count = 0;
    for (const auto &slot : pooledNativeGuestJits) {
        if (slot.jit != nullptr) ++count;
    }
    return count;
}

extern "C" void LC32SlabStatsForProfile(void) {
    std::shared_ptr<oaknut::CodeSlab> mainSlab;
    std::shared_ptr<oaknut::CodeSlab> workerSlab;
    {
        std::lock_guard<std::mutex> lock(sharedSlabStatsMutex);
        mainSlab = sharedMainJitSlab;
        workerSlab = sharedWorkerJitSlab;
    }
    if (mainSlab == nullptr) return;
    const auto mainStats = mainSlab->GetStats();
    const size_t mainUsed = mainStats.total_chunks - mainStats.free_chunks;
    const size_t pooled = CountPooledNativeGuestJits();
    if (workerSlab != nullptr && workerSlab != mainSlab) {
        const auto wStats = workerSlab->GetStats();
        const size_t wUsed = wStats.total_chunks - wStats.free_chunks;
        fprintf(stderr,
            "LC32PROF   code slabs: main %zu/%zu chunks (peak %zu, %.1f/%.0f MB), "
            "worker %zu/%zu chunks (peak %zu, %.1f/%.0f MB), pooled workers %zu\n",
            mainUsed, mainStats.total_chunks, mainStats.peak_used_chunks,
            double(mainUsed * oaknut::CodeSlab::kChunkSize) / 1048576.0,
            double(mainStats.slab_bytes) / 1048576.0,
            wUsed, wStats.total_chunks, wStats.peak_used_chunks,
            double(wUsed * oaknut::CodeSlab::kChunkSize) / 1048576.0,
            double(wStats.slab_bytes) / 1048576.0,
            pooled);
    } else {
        fprintf(stderr,
            "LC32PROF   code slab: %zu/%zu chunks used (peak %zu, %.1f/%.0f MB, "
            "free %zu), pooled workers %zu\n",
            mainUsed, mainStats.total_chunks, mainStats.peak_used_chunks,
            double(mainUsed * oaknut::CodeSlab::kChunkSize) / 1048576.0,
            double(mainStats.slab_bytes) / 1048576.0,
            mainStats.free_chunks, pooled);
    }
}

static bool PoolNativeGuestJit(
        size_t processorId, const PooledNativeGuestJit &parts) {
    if (processorId >= MaxNativeGuestProcessors) return false;
    std::lock_guard<std::mutex> lock(pooledNativeGuestJitMutex);
    PooledNativeGuestJit &slot = pooledNativeGuestJits[processorId];
    if (slot.jit != nullptr) return false;
    slot = parts;
    return true;
}

static void PrepareSpareJitCaches(size_t size) {
    const long count = SpareJitCacheTarget(size);
    if (count <= 0) {
        return;
    }
    long built = 0;
    // Preparing one without the debugger would kill the process.
    while (built < count &&
            (!NativeGuestJitsNeedDebuggerPrepare() ||
             HostProcessTraced() == 1) &&
            oaknut::AddSpareDualCodeBlock(size)) {
        ++built;
    }
    fprintf(stderr,
        "LC32: prepared %ld of %ld spare JIT caches (%zu MiB each)\n",
        built, count, size >> 20);
}

static void PrewarmNativeGuestJits() {
    static std::once_flag once;
    std::call_once(once, [] {
        if (sharedWorkerJitSlab != nullptr) {
            return;
        }
        const bool needPthreadPrewarm = NativeGuestPthreadPrewarmEnabled();
        const bool needWorkqueuePrewarm = NativeGuestWorkqueuePartitionEnabled();
        if (!needPthreadPrewarm && !needWorkqueuePrewarm) {
            return;
        }

        const size_t workqueueTarget =
            needWorkqueuePrewarm ? DedicatedWorkqueuePrewarmTarget() : 0;
        const size_t pthreadTarget =
            needPthreadPrewarm ? PthreadPrewarmTarget() : 0;
        const size_t plannedRegions = workqueueTarget + pthreadTarget;
        if (plannedRegions > 0) {
            fprintf(stderr,
                "LC32: prewarming %zu JIT26 regions, traced=%d\n",
                plannedRegions, HostProcessTraced());
        }

        size_t pthreadBuilt = 0;
        size_t workqueueBuilt = 0;
        size_t prewarmedBytes = 0;
        const size_t pthreadCacheSize = NativeGuestJitCacheSize();
        const size_t workqueueCacheSize = DedicatedWorkqueueJitCacheSize();
        const bool needsDebugger = NativeGuestJitsNeedDebuggerPrepare();

        // Prewarm the small dedicated workqueue set first so tight memory
        // never starves the 5 workqueue slots behind the larger pthread set.
        if (needWorkqueuePrewarm) {
            for (size_t i = 0; i < workqueueTarget; ++i) {
                if (needsDebugger && HostProcessTraced() != 1) {
                    break;
                }
                const size_t id = FirstDedicatedWorkqueueId + i;
                PooledNativeGuestJit parts;
                if (!BuildNativeGuestJitParts(
                        id, workqueueCacheSize, parts, /*isPrewarm=*/true)) {
                    break;
                }
                if (!PoolNativeGuestJit(id, parts)) {
                    delete parts.cpsr;
                    delete parts.jit;
                    DestroyDynarmicCallbacks32(parts.callbacks);
                    continue;
                }
                ++workqueueBuilt;
                prewarmedBytes +=
                    InitialWorkerCacheSizeForId(id, workqueueCacheSize, true);
            }
            dedicatedWorkqueueJitsReady.store(
                workqueueBuilt, std::memory_order_release);
        }

        // Prepare full-size spares ahead of the pthread pool so secondary
        // prewarms can never starve cache growth or post-detach overflow.
        LC32Launch::Mark("workqueues-ready");
        PrepareSpareJitCaches(pthreadCacheSize);
        LC32Launch::Mark("spares-ready");

        if (needPthreadPrewarm) {
            for (size_t id = 1;
                    id <= pthreadTarget &&
                        id < FirstDedicatedWorkqueueId;
                    ++id) {
                if (needsDebugger && HostProcessTraced() != 1) {
                    break;
                }
                PooledNativeGuestJit parts;
                if (!BuildNativeGuestJitParts(
                        id, pthreadCacheSize, parts, /*isPrewarm=*/true)) {
                    break;
                }
                if (!PoolNativeGuestJit(id, parts)) {
                    delete parts.cpsr;
                    delete parts.jit;
                    DestroyDynarmicCallbacks32(parts.callbacks);
                    continue;
                }
                ++pthreadBuilt;
                prewarmedBytes +=
                    InitialWorkerCacheSizeForId(id, pthreadCacheSize, true);
            }
        }

        fprintf(stderr,
            "LC32: prewarmed %zu guest thread JITs and %zu workqueue JITs (%g MiB)\n",
            pthreadBuilt, workqueueBuilt, double(prewarmedBytes) / (1 << 20));
        LC32Launch::Mark("pthreads-ready");
        if (needWorkqueuePrewarm && workqueueBuilt <= 1) {
            fprintf(stderr,
                "LC32: warning: only %zu dedicated workqueue JIT(s) prewarmed; "
                "falling back to on-demand workqueue JIT creation\n",
                workqueueBuilt);
        } else if (needWorkqueuePrewarm &&
                workqueueBuilt < DedicatedWorkqueueJits) {
            fprintf(stderr,
                "LC32: warning: only %zu of %zu dedicated workqueue JITs prewarmed "
                "(%zu ordinary + 1 event manager)\n",
                workqueueBuilt, DedicatedWorkqueueJits, workqueueBuilt - 1);
        }
    });
}

void PrewarmNativeGuestJitsIfNeeded() {
    if (NativeGuestWorkqueuePartitionEnabled() ||
            NativeGuestPthreadPrewarmEnabled()) {
        PrewarmNativeGuestJits();
    }
}

void InitializeNativeGuestJitPools() {
    if (sharedWorkerJitSlab != nullptr) {
        // The shared chunked slab is already prepared (1-2 TXM traps total).
        // Worker and workqueue JITs claim 256 KiB chunks on demand with zero
        // mmap/vm_remap/brk traps, even after StikDebug detaches.
        if (NativeGuestWorkqueuePartitionEnabled()) {
            dedicatedWorkqueueJitsReady.store(
                DedicatedWorkqueueJits, std::memory_order_release);
        }
        return;
    }
    ReserveMainGuestJitGrowthAddressSpace();
    if (NativeGuestJitCachesGrow()) {
        // Prewarm before reserving full-size low slots: each small prewarmed
        // JIT would otherwise tie up an entire 32-64 MiB slot in the limited
        // low-64 GiB address space on iOS 26/27 and starve spares and growth.
        PrewarmNativeGuestJitsIfNeeded();
        ReserveNativeGuestJitAddressSpace();
    } else {
        ReserveNativeGuestJitAddressSpace();
        PrewarmNativeGuestJitsIfNeeded();
    }
}

static bool BuildNativeGuestJitParts(
        size_t processorId, size_t codeCacheSize,
        PooledNativeGuestJit &parts, bool isPrewarm) {
    std::shared_ptr<oaknut::CodeSlab> workerSlab;
    std::shared_ptr<oaknut::CodeSlab> mainSlab;
    {
        std::lock_guard<std::mutex> lock(sharedSlabStatsMutex);
        workerSlab = sharedWorkerJitSlab;
        mainSlab = sharedMainJitSlab;
    }
    if (workerSlab != nullptr) {
        parts.callbacks =
            CreateDynarmicCallbacks32(sharedHandle.memory);

        Dynarmic::A32::UserConfig config;
        config.callbacks =
            DynarmicCallbacks32UserCallbacks(parts.callbacks);
        auto workerCp15 = DynarmicCallbacks32CP15(parts.callbacks);
        config.coprocessors[15] = workerCp15;
        config.cp15_uro_ptr = &workerCp15->uro;
        config.cp15_uprw_ptr = &workerCp15->uprw;
        config.processor_id = processorId;
        LC32Translations::Attach(config);
        if (LC32Launch::Active() && processorId < FirstDedicatedWorkqueueId)
            config.report_code_cache_usage = LC32Launch::Observe;
        config.global_monitor = sharedHandle.monitor;
        config.always_little_endian = false;
        config.wall_clock_cntpct = true;
        config.check_halt_on_memory_access = false;
        config.skip_constant_memory_reads = true;
        config.define_unpredictable_behaviour = true;
        LC32ApplyFastFP(config);
        LC32ApplyJitOptimizations(config);
        const auto wStats = workerSlab->GetStats();
        const size_t usableSlabBytes =
            wStats.total_chunks > wStats.reserved_floor_chunks
                ? (wStats.total_chunks - wStats.reserved_floor_chunks) *
                      oaknut::CodeSlab::kChunkSize
                : oaknut::CodeSlab::kChunkSize;
        const bool dedicatedWorkerSlab = (workerSlab != mainSlab);
        // On slabs < 128 MiB let a heavy worker reach usableSlabBytes so real
        // slab exhaustion triggers adaptive tier promotion rather than silent
        // per-JIT clears. On 128 MiB shared slabs (e.g. Zen Garden where UE4's
        // render worker holds ~65-80 MiB while main uses ~12 MiB), cap a single
        // worker at 3/4 of the slab (96 MiB) while preserving headroom for main
        // and sibling threads.
        const size_t workerMaxBytes =
            (dedicatedWorkerSlab || wStats.slab_bytes < (size_t{128} << 20))
                ? usableSlabBytes
                : std::min(usableSlabBytes,
                           std::max(codeCacheSize, (wStats.slab_bytes * 3) / 4));
        config.code_slab = workerSlab;
        config.code_slab_max_bytes =
            std::max(oaknut::CodeSlab::kChunkSize, workerMaxBytes);
        config.code_cache_size = config.code_slab_max_bytes;

        DynarmicCallbacks32SetPageTable(
            parts.callbacks,
            sharedHandle.num_page_table_entries,
            sharedHandle.page_table,
            sharedHandle.write_page_table);
        if (sharedHandle.page_table != nullptr) {
            config.page_table = reinterpret_cast<
                std::array<std::uint8_t *,
                    Dynarmic::A32::UserConfig::NUM_PAGE_TABLE_ENTRIES> *>(
                        sharedHandle.page_table);
            if (sharedHandle.write_page_table != nullptr) {
                config.write_page_table = reinterpret_cast<
                    std::array<std::uint8_t *,
                        Dynarmic::A32::UserConfig::NUM_PAGE_TABLE_ENTRIES> *>(
                            sharedHandle.write_page_table);
            }
            config.absolute_offset_page_table = true;
            config.detect_misaligned_access_via_page_table =
                16 | 32 | 64 | 128;
            config.only_detect_misalignment_via_page_table_on_page_boundary =
                true;
        }

        try {
            parts.jit = new Dynarmic::A32::Jit(config);
            parts.cpsr = new DynarmicCpsr(parts.jit);
        } catch (const std::exception &exception) {
            fprintf(stderr,
                "LC32: slab worker JIT id=%zu creation failed: %s\n",
                processorId, exception.what());
            if (parts.jit != nullptr) {
                delete parts.jit;
            }
            DestroyDynarmicCallbacks32(parts.callbacks);
            parts = PooledNativeGuestJit{};
            return false;
        }
        return true;
    }
    const size_t initialSize =
        InitialWorkerCacheSizeForId(processorId, codeCacheSize, isPrewarm);
    const bool dualMapped = NativeGuestJitUsesDualMapping();
    const bool needsDebugger = NativeGuestJitsNeedDebuggerPrepare();
    const bool simulateDetached = SimulatingDetachedJit26();
    const int traced = simulateDetached ? 0
        : needsDebugger ? HostProcessTraced() : 1;
    const bool disallowTrap =
        !isPrewarm && (simulateDetached || (needsDebugger && traced != 1));

    struct PendingSpareGuard {
        bool armed = false;
        ~PendingSpareGuard() {
            if (armed) {
                oaknut::ReturnUnusedSpareForNextDualCodeBlock();
            }
        }
    } pendingSpareGuard;

    struct PendingLowBlockGuard {
        bool armed = false;
        ~PendingLowBlockGuard() {
            if (armed) {
                oaknut::CancelNextDualCodeBlockReservation();
            }
        }
    } pendingLowBlockGuard;

    bool usingFullSizeSpare = false;
    if (disallowTrap) {
        if (dualMapped && oaknut::UseSpareForNextDualCodeBlock(codeCacheSize)) {
            usingFullSizeSpare = true;
            pendingSpareGuard.armed = true;
            fprintf(stderr,
                "LC32: worker JIT id=%zu using %zu MiB spare prepared at launch "
                "(traced=%d t=%.1fs)\n",
                processorId, codeCacheSize >> 20, traced,
                NativeJitElapsedSeconds());
        } else {
            fprintf(stderr,
                "LC32: refusing fresh worker JIT id=%zu "
                "(traced=%d, no %zu MiB spare available, t=%.1fs)\n",
                processorId, traced, codeCacheSize >> 20,
                NativeJitElapsedSeconds());
            return false;
        }
    } else if (isPrewarm && dualMapped && needsDebugger) {
        if (!oaknut::ReserveNextLowDualCodeBlock(initialSize)) {
            fprintf(stderr,
                "LC32: stopping JIT26 prewarm at id=%zu: no %g MiB region below 64 GiB\n",
                processorId, double(initialSize) / (1 << 20));
            return false;
        }
        pendingLowBlockGuard.armed = true;
    } else if (!isPrewarm && needsDebugger) {
        fprintf(stderr,
            "LC32: fresh worker JIT id=%zu size=%zu MiB traced=%d t=%.1fs\n",
            processorId, initialSize >> 20, traced,
            NativeJitElapsedSeconds());
    }
    parts.callbacks =
        CreateDynarmicCallbacks32(sharedHandle.memory);

    Dynarmic::A32::UserConfig config;
    config.callbacks =
        DynarmicCallbacks32UserCallbacks(parts.callbacks);
    auto legacyWorkerCp15 = DynarmicCallbacks32CP15(parts.callbacks);
    config.coprocessors[15] = legacyWorkerCp15;
    config.cp15_uro_ptr = &legacyWorkerCp15->uro;
    config.cp15_uprw_ptr = &legacyWorkerCp15->uprw;
    config.processor_id = processorId;
    LC32Translations::Attach(config);
    if (LC32Launch::Active() && processorId < FirstDedicatedWorkqueueId)
        config.report_code_cache_usage = LC32Launch::Observe;
    config.global_monitor = sharedHandle.monitor;
    config.always_little_endian = false;
    config.wall_clock_cntpct = true;
    config.check_halt_on_memory_access = false;
    config.skip_constant_memory_reads = true;
    config.define_unpredictable_behaviour = true;
    LC32ApplyFastFP(config);
    LC32ApplyJitOptimizations(config);
    config.code_cache_size = codeCacheSize;
    config.compact_code_cache = isPrewarm && LC32Launch::CompactWorkers();
    if (!usingFullSizeSpare) {
        ApplyGrowingJitCache(config, initialSize);
    }

    DynarmicCallbacks32SetPageTable(
        parts.callbacks,
        sharedHandle.num_page_table_entries,
        sharedHandle.page_table,
        sharedHandle.write_page_table);
    if (sharedHandle.page_table != nullptr) {
        config.page_table = reinterpret_cast<
            std::array<std::uint8_t *,
                Dynarmic::A32::UserConfig::NUM_PAGE_TABLE_ENTRIES> *>(
                    sharedHandle.page_table);
        if (sharedHandle.write_page_table != nullptr) {
            config.write_page_table = reinterpret_cast<
                std::array<std::uint8_t *,
                    Dynarmic::A32::UserConfig::NUM_PAGE_TABLE_ENTRIES> *>(
                        sharedHandle.write_page_table);
        }
        config.absolute_offset_page_table = true;
        config.detect_misaligned_access_via_page_table =
            16 | 32 | 64 | 128;
        config.only_detect_misalignment_via_page_table_on_page_boundary =
            true;
    }

    try {
        parts.jit =
            new Dynarmic::A32::Jit(config);
        parts.cpsr =
            new DynarmicCpsr(parts.jit);
    } catch (const std::exception &exception) {
        fprintf(stderr,
            "LC32: native guest JIT creation failed: %s\n",
            exception.what());
        if (parts.jit != nullptr) {
            delete parts.jit;
        }
        DestroyDynarmicCallbacks32(parts.callbacks);
        parts = PooledNativeGuestJit{};
        return false;
    }
    return true;
}

static NativeGuestJit *CreateNativeGuestJit(
        const context32 &initial, size_t processorId,
        size_t codeCacheSize, bool allowFreshBuild) {
    PrewarmNativeGuestJits();

    auto *runtime = new NativeGuestJit();
    runtime->processorId = processorId;
    PooledNativeGuestJit parts;
    if (TakePooledNativeGuestJit(processorId, parts)) {
        parts.jit->Reset();
        parts.jit->SetCheckHaltOnMemoryAccess(false);
        parts.jit->ClearCacheNow();
    } else if (!allowFreshBuild ||
            !BuildNativeGuestJitParts(
                processorId, codeCacheSize, parts, /*isPrewarm=*/false)) {
        delete runtime;
        return nullptr;
    }
    runtime->jit = parts.jit;
    runtime->cpsr = parts.cpsr;
    runtime->callbacks = parts.callbacks;

    DynarmicCallbacks32BindJit(
        runtime->callbacks, runtime->jit,
        runtime->cpsr);
    runtime->jit->Regs() = initial.regs;
    runtime->jit->ExtRegs() = initial.extRegs;
    runtime->jit->SetCpsr(initial.cpsr);
    // Fresh threads arrive with a zeroed context.
    runtime->jit->SetFpscr(initial.fpscr != 0
        ? initial.fpscr : LC32GuestInitialFpscr());
    auto cp15 = DynarmicCallbacks32CP15(runtime->callbacks);
    cp15->uro = initial.uro;
    cp15->uprw = 0;
    runtime->jit->ClearExclusiveState();
    RegisterGuestVmEpochParticipant(
        &runtime->vmEpochParticipant);

    {
        std::lock_guard<std::mutex> lock(
            nativeGuestJitMutex);
        nativeGuestJits.push_back(runtime);
    }
    return runtime;
}

void DestroyNativeGuestJit(
        NativeGuestJit *runtime) {
    if (runtime == nullptr) {
        return;
    }
    {
        std::unique_lock<std::mutex> lock(
            nativeGuestJitMutex);
        nativeGuestJits.erase(std::remove(
            nativeGuestJits.begin(), nativeGuestJits.end(),
            runtime), nativeGuestJits.end());
        nativeGuestJitCondition.wait(lock, [runtime] {
            return runtime->threadStateUsers == 0;
        });
    }
    if (sharedHandle.monitor != nullptr &&
            runtime->processorId <
                MaxNativeGuestProcessors) {
        sharedHandle.monitor->ClearProcessor(
            runtime->processorId);
    }
    UnregisterGuestVmEpochParticipant(
        &runtime->vmEpochParticipant);
    // Pool before the id is released, so its next owner finds this JIT.
    // bsdthread_terminate leaves a level-triggered Exit halt set after Run()
    // returned; clear non-invalidation halts so the next thread does not stop
    // immediately while preserving any CacheInvalidation queued before removal.
    if (runtime->jit != nullptr) {
        runtime->jit->ClearExclusiveState();
        // Release extra slab chunks immediately on retirement so finished
        // loader/worker threads do not hoard shared CodeSlab capacity while
        // sitting idle in pooledNativeGuestJits. The worker is already out of
        // nativeGuestJits and quiescent here.
        runtime->jit->ClearCacheNow();
        constexpr u32 nonInvalidationHalts =
            ~static_cast<u32>(Dynarmic::HaltReason::CacheInvalidation);
        runtime->jit->ClearHalt(
            static_cast<Dynarmic::HaltReason>(nonInvalidationHalts));
    }
    if (runtime->jit == nullptr || !PoolNativeGuestJit(runtime->processorId,
            PooledNativeGuestJit{runtime->jit, runtime->cpsr,
                                 runtime->callbacks})) {
        delete runtime->cpsr;
        delete runtime->jit;
        DestroyDynarmicCallbacks32(runtime->callbacks);
    }
    {
        std::lock_guard<std::recursive_mutex> lock(
            guestThreadMutex);
        guestProcessorIdsInUse &=
            ~(uint64_t{1} << runtime->processorId);
    }
    delete runtime;
}

void JoinNativeGuestJit(
        NativeGuestJit *runtime) {
    if (runtime == nullptr ||
            !runtime->hostThreadCreated) {
        return;
    }
    const int result =
        pthread_join(runtime->hostThread, nullptr);
    if (result != 0) {
        /*
         * Continuing would free a JIT and callbacks that the host thread may
         * still own. Treat this as an internal lifecycle invariant failure
         * instead of turning a rare join error into a use-after-free.
         */
        fprintf(stderr,
            "LC32: pthread_join guest-thread=%llu "
            "failed: %d (%s)\n",
            runtime->debuggerId, result,
            strerror(result));
        abort();
    }
    runtime->hostThreadCreated = false;
}

static void ReapExitedNativeGuestJits() {
    std::vector<NativeGuestJit *> exited;
    {
        std::lock_guard<std::mutex> lock(
            nativeGuestJitMutex);
        for (auto iterator = nativeGuestJits.begin();
                iterator != nativeGuestJits.end();) {
            NativeGuestJit *runtime = *iterator;
            if (runtime != nullptr && runtime->exited) {
                exited.push_back(runtime);
                iterator = nativeGuestJits.erase(iterator);
            } else {
                ++iterator;
            }
        }
    }
    for (NativeGuestJit *runtime : exited) {
        JoinNativeGuestJit(runtime);
        DestroyNativeGuestJit(runtime);
    }
}

static void *RunNativeGuestThread(void *opaque) {
    std::unique_ptr<NativeGuestThreadStart> start(
        static_cast<NativeGuestThreadStart *>(opaque));
    NativeGuestJit *runtime = start->runtime;
    {
        std::unique_lock<std::mutex> lock(
            runtime->startMutex);
        runtime->startCondition.wait(lock, [&] {
            return runtime->startAllowed;
        });
    }

    threadHandle.jit = runtime->jit;
    threadHandle.cpsr = runtime->cpsr;
    threadHandle.cb = runtime->callbacks;
    nativeGuestThreadId = start->debuggerId;
    nativeGuestThreadRetiring = false;
    nativeGuestRuntime = runtime;
    runtime->hostMachThread =
        pthread_mach_thread_np(pthread_self());
    ApplyGuestStartPriority(start->debuggerId, start->startFlags);

    LC32_DEBUG_FPRINTF(stderr,
        "LC32: native guest-thread=%llu running on "
        "host-thread=0x%x processor=%zu\n",
        start->debuggerId, runtime->hostMachThread,
        runtime->processorId);

    u32 retirementFreeAddress = 0;
    u32 retirementFreeSize = 0;
    const bool isWorkqueueWorker = runtime->workqueue;
    bool pumpAfterExit = false;
    {
        /*
         * Unlike NSThread and libdispatch workers, a raw host pthread has no
         * Objective-C autorelease pool. Guest code can enter the host bridge
         * from this thread, so keep a pool alive while its JIT is running.
         * Drain it before clearing TLS or destroying the per-thread runtime.
         */
        NativeGuestAutoreleasePool autoreleasePool;
        for (;;) {
            bool singleStep = false;
            uint64_t commandGeneration = 0;
            if (!NativeDebuggerWaitForWorkerCommand(
                    runtime, singleStep,
                    commandGeneration)) {
                break;
            }

            if (NativeDebuggerRepublishPendingStop(
                    runtime->debuggerId)) {
                (void)ConsumeNativeDebuggerHostWaitStep(
                    commandGeneration);
                NativeDebuggerWorkerStopped(
                    runtime,
                    LC32HaltReasonDebuggerPause);
                continue;
            }
            if (ConsumeNativeDebuggerHostWaitStep(
                    commandGeneration) &&
                    singleStep) {
                runtime->jit->ClearHalt(
                    LC32HaltReasonDebuggerPause);
            }
            const Dynarmic::HaltReason reason = singleStep
                ? Dynarmic_emu_1step()
                : Dynarmic_emu_1resume();
            if (nativeDebuggerHostWaitStep) {
                /*
                 * The interrupted callback has now copied out its result and
                 * the old Run() has unwound. Registers are stable even if a
                 * peer wins before this worker reaches its follow-up step.
                 */
                std::lock_guard<std::mutex> lock(
                    nativeDebugger.mutex);
                runtime->debuggerHostWaitPaused = false;
            }

            bool retiringSelectedThread = false;
            if (nativeGuestThreadRetiring &&
                    NativeDebuggerActive()) {
                std::lock_guard<std::mutex> lock(
                    nativeDebugger.mutex);
                retiringSelectedThread =
                    nativeDebugger.stepThread ==
                        runtime->debuggerId &&
                    (singleStep ||
                     nativeDebugger.resumeMode ==
                         NativeDebuggerResumeMode::ContinueOne);
            }
            if (retiringSelectedThread) {
                (void)NativeDebuggerRequestStop(
                    ActiveMainDebuggerThread(),
                    Dynarmic::HaltReason::Step,
                    SIGTRAP, false);
            }
            NativeDebuggerWorkerStopped(
                runtime, reason);

            if (nativeGuestThreadRetiring) {
                break;
            }
            if (NativeDebuggerActive()) {
                /*
                 * A debugger halt parks this host pthread with its JIT and
                 * register file intact. The next loop iteration waits for a
                 * ContinueAll or a step command selecting this guest thread.
                 */
                continue;
            }

            if (!nativeShutdownRequested.load(
                    std::memory_order_acquire) &&
                    !guestProcessExitRequested.load(
                        std::memory_order_acquire) &&
                    !!NativeDebuggerVisibleReason(
                        reason)) {
                fprintf(stderr,
                    "LC32: native guest-thread=%llu stopped "
                    "without bsdthread_terminate "
                    "(reason=0x%llx)\n",
                    start->debuggerId,
                    static_cast<unsigned long long>(
                        reason));
            }
            break;
        }

        mach_port_t leftoverPort = MACH_PORT_NULL;
        {
            std::lock_guard<std::recursive_mutex> lock(
                guestThreadMutex);
            if (GuestThreadContext *thread =
                    FindGuestThread(start->debuggerId, false)) {
                leftoverPort = thread->threadPort;
                retirementFreeAddress =
                    thread->retirementFreeAddress;
                retirementFreeSize =
                    thread->retirementFreeSize;
                thread->retirementFreeAddress = 0;
                thread->retirementFreeSize = 0;
                thread->threadPort = MACH_PORT_NULL;
                thread->alive = false;
                thread->runnable = false;
                thread->savedValid = false;
                thread->nativeJit = nullptr;
            }
        }
        NativeDebuggerTransferStopOwner(
            start->debuggerId, 1);
        GuestCallbackExecutorThreadExited(
            start->debuggerId);
        ClearGuestThreadExceptionPorts(leftoverPort);
        if (MACH_PORT_VALID(leftoverPort)) {
            (void)mach_port_destroy(
                mach_task_self(), leftoverPort);
        }

        /*
         * The pool may own bridge autorelease tokens whose dealloc methods
         * release guest references.  This logical guest thread is already
         * retired and its Exit halt is still latched, so advertising its JIT
         * here could partially execute a fresh guest callback before the halt
         * is observed.  Make direct guest entry unavailable before the pool
         * pops; bridge releases will use the callback executor or the existing
         * deferred-release queue instead.
        */
        threadHandle = {};
        pumpAfterExit = isWorkqueueWorker &&
            !nativeShutdownRequested.load(
                std::memory_order_acquire) &&
            !guestProcessExitRequested.load(
                std::memory_order_acquire);
    }

    /*
     * bsdthread_terminate executes on this guest stack.  Dynarmic may still
     * finish the translated block containing the SVC after the callback asks
     * it to halt, and draining the host autorelease pool above may re-enter
     * guest destructors on the same worker.  Release the stack only after
     * both have fully unwound, but before pthread_join can observe exit.
     */
    if (retirementFreeAddress != 0 &&
            retirementFreeSize != 0 &&
            Dynarmic_munmap(
                retirementFreeAddress,
                retirementFreeSize) != 0) {
        fprintf(stderr,
            "LC32: deferred native thread unmap "
            "failed guest-thread=%llu free=0x%x+0x%x "
            "errno=%d\n",
            start->debuggerId,
            retirementFreeAddress,
            retirementFreeSize, errno);
    }

    nativeGuestThreadId = 0;
    nativeGuestThreadRetiring = false;
    nativeGuestRuntime = nullptr;
    runtime->hostMachThread = MACH_PORT_NULL;
    NativeThreadStateOwnerExited(runtime->threadState);

    const auto signalJoinSemaphore = [](
            mach_port_t semaphore, gdb_thread_id_t debuggerId) {
        if (!MACH_PORT_VALID(semaphore)) {
            return;
        }
        const kern_return_t result =
            semaphore_signal_trap(semaphore);
        if (result != KERN_SUCCESS) {
            fprintf(stderr,
                "LC32: native guest-thread=%llu join "
                "semaphore 0x%x failed: 0x%x\n",
                debuggerId, semaphore, result);
        }
    };

    /*
     * A completed one-shot worker otherwise keeps its joinable host pthread
     * and 16 MiB JIT cache until another guest thread is created. Serialize
     * with creation and teardown before deciding ownership: Running means no
     * reaper or destroy pass can have claimed this runtime. A shutdown keeps
     * the existing joinable path so Dynarmic_nativeDestroy can wait for us.
     */
    std::unique_lock<std::mutex> lifecycleLock(
        nativeLifecycleMutex);
    if (nativeLifecycleState == NativeLifecycleState::Running &&
            runtime->hostThreadCreated &&
            pthread_equal(runtime->hostThread, pthread_self())) {
        const int detachResult = pthread_detach(pthread_self());
        if (detachResult == 0) {
            const mach_port_t joinSemaphore = runtime->joinSemaphore;
            const gdb_thread_id_t debuggerId = runtime->debuggerId;
            runtime->joinSemaphore = MACH_PORT_NULL;
            runtime->hostThreadCreated = false;
            DestroyNativeGuestJit(runtime);
            const bool shouldPump = pumpAfterExit &&
                !nativeShutdownRequested.load(
                    std::memory_order_acquire) &&
                !guestProcessExitRequested.load(
                    std::memory_order_acquire);
            if (shouldPump) {
                ++nativeDetachedPumpsInFlight;
            }
            lifecycleLock.unlock();
            signalJoinSemaphore(joinSemaphore, debuggerId);
            if (shouldPump) {
                /* This worker has already pooled its JIT and cleared its
                 * processor ID, and Dynarmic_nativeDestroy waits for
                 * nativeDetachedPumpsInFlight to reach zero before teardown. */
                (void)PumpGuestWorkqueue();
                {
                    std::lock_guard<std::mutex> doneLock(
                        nativeLifecycleMutex);
                    --nativeDetachedPumpsInFlight;
                }
                nativeLifecycleCondition.notify_all();
            }
            return nullptr;
        }
        fprintf(stderr,
            "LC32: pthread_detach guest-thread=%llu failed: %d (%s)\n",
            runtime->debuggerId, detachResult,
            strerror(detachResult));
    }
    lifecycleLock.unlock();

    {
        std::lock_guard<std::mutex> lock(
            nativeGuestJitMutex);
        runtime->exited = true;
    }
    nativeGuestJitCondition.notify_all();
    if (MACH_PORT_VALID(runtime->joinSemaphore)) {
        signalJoinSemaphore(
            runtime->joinSemaphore, runtime->debuggerId);
        runtime->joinSemaphore = MACH_PORT_NULL;
    }
    return nullptr;
}

bool StartNativeGuestWorkqueueWorker(
        const GuestWorkqueueJob &job) {
    if (!NativeGuestThreadsEnabled() ||
            guest_bsdthread_wqthread_start == 0 ||
            guest_bsdthread_pthread_size <= 0 ||
            guest_bsdthread_tsd_offset >=
                static_cast<u32>(guest_bsdthread_pthread_size)) {
        return false;
    }

    std::unique_lock<std::mutex> lifecycleLock(
        nativeLifecycleMutex);
    if (nativeLifecycleState != NativeLifecycleState::Running ||
            nativeShutdownRequested.load(
                std::memory_order_acquire) ||
            guestProcessExitRequested.load(
                std::memory_order_acquire)) {
        return false;
    }
    EnsureGuestThreadRegistry();
    /* Joining an exited peer here both releases its code cache and makes its
     * processor ID available before this worker reserves another one. */
    ReapExitedNativeGuestJits();

    const bool partitioned = NativeGuestWorkqueuePartitionEnabled();
    if (partitioned) {
        PrewarmNativeGuestJits();
    }
    const size_t dedicatedReady = partitioned
        ? dedicatedWorkqueueJitsReady.load(std::memory_order_acquire)
        : 0;
    const bool useDedicatedReadyPool = partitioned && dedicatedReady >= 2;
    const bool isEventManagerJob =
        job.hasDelivery && job.delivery.eventManager;
    // Never build a fresh JIT on a dedicated workqueue miss once at least two
    // dedicated JITs prewarmed (ordinary + reserved event manager); requeue
    // and wait for a ready slot to retire. Fall back to on-demand creation if
    // 0 or 1 dedicated JITs prewarmed, or when the shared slab supplies chunks
    // on demand without prewarming.
    const bool allowFreshBuild =
        !useDedicatedReadyPool || sharedWorkerJitSlab != nullptr;
    const size_t codeCacheSize = partitioned
        ? DedicatedWorkqueueJitCacheSize()
        : NativeGuestJitCacheSize();
    size_t firstId = partitioned ? FirstDedicatedWorkqueueId : 1;
    size_t endId = MaxNativeGuestProcessors;
    if (useDedicatedReadyPool) {
        const size_t managerId =
            FirstDedicatedWorkqueueId + dedicatedReady - 1;
        if (isEventManagerJob) {
            firstId = managerId;
            endId = managerId + 1;
        } else {
            firstId = FirstDedicatedWorkqueueId;
            endId = managerId;
        }
    }

    gdb_thread_id_t debuggerId = 0;
    size_t processorId = 0;
    u32 signalMask = 0;
    {
        std::lock_guard<std::recursive_mutex> lock(
            guestThreadMutex);
        debuggerId = guestNextDebuggerThreadId++;
        for (const GuestThreadContext &thread : guestThreads) {
            if (thread.debuggerId == 1 && thread.alive) {
                signalMask = thread.signalMask;
                break;
            }
        }
        for (size_t candidate = firstId;
                candidate < endId;
                ++candidate) {
            const uint64_t bit = uint64_t{1} << candidate;
            if ((guestProcessorIdsInUse & bit) == 0) {
                guestProcessorIdsInUse |= bit;
                processorId = candidate;
                break;
            }
        }
    }
    if (processorId == 0) {
        return false;
    }
    const auto releaseProcessor = [processorId] {
        std::lock_guard<std::recursive_mutex> lock(
            guestThreadMutex);
        guestProcessorIdsInUse &=
            ~(uint64_t{1} << processorId);
    };

    const u64 pthreadSize64 =
        (static_cast<u64>(guest_bsdthread_pthread_size) +
         DYN_PAGE_MASK) & ~static_cast<u64>(DYN_PAGE_MASK);
    if (pthreadSize64 == 0 ||
            pthreadSize64 > UINT32_MAX -
                GuestWorkqueueGuardSize -
                GuestWorkqueueStackSize) {
        releaseProcessor();
        return false;
    }
    const u32 allocationSize =
        GuestWorkqueueGuardSize + GuestWorkqueueStackSize +
        static_cast<u32>(pthreadSize64);
    const u32 allocationAddress = Dynarmic_mmap(
        0, allocationSize, PROT_READ | PROT_WRITE,
        MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    if (allocationAddress == UINT32_MAX) {
        releaseProcessor();
        return false;
    }
    const auto releaseAllocation = [=] {
        (void)Dynarmic_munmap(
            allocationAddress, allocationSize);
    };
    if (Dynarmic_mprotect(
            allocationAddress, GuestWorkqueueGuardSize,
            PROT_NONE) != 0) {
        releaseAllocation();
        releaseProcessor();
        return false;
    }

    const u32 stackBottom =
        allocationAddress + GuestWorkqueueGuardSize;
    const u32 pthreadAddress =
        stackBottom + GuestWorkqueueStackSize;
    const u32 eventList = pthreadAddress -
        static_cast<u32>(GuestWorkqueueEventCapacity *
                         sizeof(guest_kevent_qos_s));
    const u32 messageBuffer = eventList -
        static_cast<u32>(GuestWorkqueueMessageCapacity);
    const u32 stackPointer = (messageBuffer - 16) & ~0xfu;

    const mach_port_t threadPort = AllocateGuestThreadPort();
    if (!MACH_PORT_VALID(threadPort)) {
        releaseAllocation();
        releaseProcessor();
        return false;
    }
    const auto releasePort = [threadPort] {
        (void)mach_port_destroy(
            mach_task_self(), threadPort);
    };

    u32 priority = job.priority;
    u32 eventListArgument = 0;
    u32 eventCount = 0;
    u32 upcallFlags =
        WQ_FLAG_THREAD_NEWSPI | WQ_FLAG_THREAD_TSD_BASE_SET;
    if (job.hasDelivery) {
        guest_kevent_qos_s event = job.delivery.event;
        if (job.delivery.message.size() >
                GuestWorkqueueMessageCapacity) {
            releasePort();
            releaseAllocation();
            releaseProcessor();
            return false;
        }
        if (!job.delivery.message.empty()) {
            if (Dynarmic_mem_1write(
                    messageBuffer, job.delivery.message.size(),
                    reinterpret_cast<char *>(const_cast<uint8_t *>(
                        job.delivery.message.data()))) != 0) {
                releasePort();
                releaseAllocation();
                releaseProcessor();
                return false;
            }
            event.ext[0] = messageBuffer;
            event.ext[1] = job.delivery.message.size();
        }
        if (Dynarmic_mem_1write(
                eventList, sizeof(event),
                reinterpret_cast<char *>(&event)) != 0) {
            releasePort();
            releaseAllocation();
            releaseProcessor();
            return false;
        }
        eventListArgument = eventList;
        eventCount = 1;
        upcallFlags |= WQ_FLAG_THREAD_KEVENT;
        if (job.delivery.eventManager) {
            upcallFlags |= WQ_FLAG_THREAD_EVENT_MANAGER;
        }
    }
    if ((priority & PTHREAD_PRIORITY_OVERCOMMIT_FLAG) != 0) {
        upcallFlags |= WQ_FLAG_THREAD_OVERCOMMIT;
    }
    upcallFlags |= GuestWorkqueueQosClass(priority);

    context32 initial = {};
    initial.cpsr = (guest_bsdthread_wqthread_start & 1) != 0
        ? 0x00000030
        : 0x000001d0;
    initial.regs[Reg::R0] = pthreadAddress;
    initial.regs[Reg::R1] = threadPort;
    initial.regs[Reg::R2] = stackBottom;
    initial.regs[Reg::R3] = eventListArgument;
    initial.regs[Reg::R4] = upcallFlags;
    initial.regs[Reg::R5] = eventCount;
    initial.regs[Reg::SP] = stackPointer;
    initial.regs[Reg::PC] =
        guest_bsdthread_wqthread_start & ~1u;
    initial.uro = pthreadAddress + guest_bsdthread_tsd_offset;

    NativeGuestJit *runtime =
        CreateNativeGuestJit(
            initial, processorId, codeCacheSize, allowFreshBuild);
    if (runtime == nullptr) {
        releasePort();
        releaseAllocation();
        releaseProcessor();
        return false;
    }
    runtime->debuggerId = debuggerId;
    runtime->workqueue = true;
    runtime->workqueueEventManager = job.hasDelivery && job.delivery.eventManager;

    GuestThreadContext thread = {};
    thread.debuggerId = debuggerId;
    thread.threadSelfId = AllocateGuestThreadSelfId();
    thread.pthreadAddress = pthreadAddress;
    thread.threadPort = threadPort;
    thread.allocationAddress = allocationAddress;
    thread.allocationSize = allocationSize;
    /* If guest cleanup faults before bsdthread_terminate supplies its range,
     * the host runtime still owns and eventually releases this allocation. */
    thread.retirementFreeAddress = allocationAddress;
    thread.retirementFreeSize = allocationSize;
    thread.saved = initial;
    thread.signalMask = signalMask;
    thread.savedValid = true;
    thread.alive = true;
    thread.runnable = true;
    thread.workqueue = true;
    thread.nativeJit = runtime;
    {
        std::lock_guard<std::recursive_mutex> lock(
            guestThreadMutex);
        guestThreads.push_back(std::move(thread));
    }

    auto *start = new NativeGuestThreadStart{
        .debuggerId = debuggerId,
        .runtime = runtime,
    };
    pthread_t hostThread;
    const int createResult = pthread_create(
        &hostThread, nullptr, RunNativeGuestThread, start);
    if (createResult != 0) {
        delete start;
        {
            std::lock_guard<std::recursive_mutex> lock(
                guestThreadMutex);
            guestThreads.erase(std::remove_if(
                guestThreads.begin(), guestThreads.end(),
                [debuggerId](const GuestThreadContext &candidate) {
                    return candidate.debuggerId == debuggerId;
                }), guestThreads.end());
        }
        NativeThreadStateOwnerExited(runtime->threadState);
        DestroyNativeGuestJit(runtime);
        releasePort();
        releaseAllocation();
        return false;
    }
    runtime->hostThread = hostThread;
    runtime->hostThreadCreated = true;
    {
        std::lock_guard<std::mutex> lock(runtime->startMutex);
        runtime->startAllowed = true;
    }
    runtime->startCondition.notify_one();
    LC32_DEBUG_FPRINTF(stderr,
        "LC32: native workqueue guest-thread=%llu pthread=0x%x "
        "port=0x%x pc=0x%x sp=0x%x flags=0x%x\n",
        debuggerId, pthreadAddress, threadPort,
        initial.regs[Reg::PC], initial.regs[Reg::SP],
        upcallFlags);
    return true;
}

u32 GuestBsdthreadCreate(
        u32 function, u32 argument, u32 stack, u32 pthread,
        u32 flags) {
    EnsureGuestThreadRegistry();
    if (guest_bsdthread_thread_start == 0 ||
            guest_bsdthread_pthread_size <= 0 ||
            function == 0 || stack == 0) {
        return return_with_carry_direct(EINVAL, true);
    }

    std::unique_lock<std::mutex> nativeCreateLock;
    if (NativeGuestThreadsEnabled()) {
        nativeCreateLock =
            std::unique_lock<std::mutex>(
                nativeLifecycleMutex);
        if (nativeLifecycleState !=
                NativeLifecycleState::Running ||
                nativeShutdownRequested.load(
                    std::memory_order_acquire)) {
            return return_with_carry_direct(
                EAGAIN, true);
        }
        ReapExitedNativeGuestJits();
    }

    const bool custom = (flags & PTHREAD_START_CUSTOM) != 0;
    u32 allocationAddress = 0;
    u32 allocationSize = 0;
    u32 stackTop = stack;
    u32 pthreadAddress = pthread;

    if (!custom) {
        const u64 pthreadSize =
            (static_cast<u64>(guest_bsdthread_pthread_size) +
             DYN_PAGE_MASK) & ~static_cast<u64>(DYN_PAGE_MASK);
        const u64 requiredSize =
            static_cast<u64>(DYN_PAGE_SIZE) + stack + pthreadSize;
        const u64 roundedSize =
            (requiredSize + DYN_PAGE_MASK) &
            ~static_cast<u64>(DYN_PAGE_MASK);
        if (pthreadSize == 0 || roundedSize > UINT32_MAX ||
                roundedSize < requiredSize) {
            return return_with_carry_direct(EINVAL, true);
        }

        allocationSize = static_cast<u32>(roundedSize);
        allocationAddress = Dynarmic_mmap(
            0, allocationSize, PROT_READ | PROT_WRITE,
            MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
        if (allocationAddress == UINT32_MAX) {
            return return_with_carry_direct(ENOMEM, true);
        }
        if (Dynarmic_mprotect(
                allocationAddress, DYN_PAGE_SIZE, PROT_NONE) != 0) {
            (void)Dynarmic_munmap(
                allocationAddress, allocationSize);
            return return_with_carry_direct(ENOMEM, true);
        }
        const u64 pthread64 =
            static_cast<u64>(allocationAddress) +
            DYN_PAGE_SIZE + stack;
        if (pthread64 > UINT32_MAX) {
            (void)Dynarmic_munmap(
                allocationAddress, allocationSize);
            return return_with_carry_direct(ENOMEM, true);
        }
        pthreadAddress = static_cast<u32>(pthread64);
        stackTop = pthreadAddress;
    } else if (pthreadAddress == 0) {
        return return_with_carry_direct(EINVAL, true);
    }

    if (stackTop < 16) {
        if (allocationAddress != 0) {
            (void)Dynarmic_munmap(
                allocationAddress, allocationSize);
        }
        return return_with_carry_direct(EINVAL, true);
    }

    const mach_port_t threadPort = AllocateGuestThreadPort();
    if (!MACH_PORT_VALID(threadPort)) {
        if (allocationAddress != 0) {
            (void)Dynarmic_munmap(
                allocationAddress, allocationSize);
        }
        return return_with_carry_direct(EAGAIN, true);
    }

    GuestThreadContext thread = {};
    size_t processorId = 0;
    {
        std::lock_guard<std::recursive_mutex> lock(
            guestThreadMutex);
        thread.debuggerId =
            guestNextDebuggerThreadId++;
        if (NativeGuestThreadsEnabled()) {
            const size_t pthreadEndId = NativeGuestWorkqueuePartitionEnabled()
                ? FirstDedicatedWorkqueueId
                : MaxNativeGuestProcessors;
            for (size_t candidate = 1;
                    candidate < pthreadEndId;
                    ++candidate) {
                const uint64_t bit =
                    uint64_t{1} << candidate;
                if ((guestProcessorIdsInUse & bit) == 0) {
                    guestProcessorIdsInUse |= bit;
                    processorId = candidate;
                    break;
                }
            }
            if (processorId == 0) {
                (void)mach_port_destroy(
                    mach_task_self(), threadPort);
                if (allocationAddress != 0) {
                    (void)Dynarmic_munmap(
                        allocationAddress, allocationSize);
                }
                return return_with_carry_direct(
                    EAGAIN, true);
            }
        }
    }
    thread.threadSelfId = AllocateGuestThreadSelfId();
    thread.pthreadAddress = pthreadAddress;
    thread.threadPort = threadPort;
    thread.allocationAddress = allocationAddress;
    thread.allocationSize = allocationSize;
    thread.alive = true;
    thread.runnable = true;
    thread.savedValid = true;
    {
        std::lock_guard<std::recursive_mutex> lock(
            guestThreadMutex);
        if (GuestThreadContext *parent =
                FindGuestThread(CurrentGuestThreadId(), true)) {
            thread.signalMask = parent->signalMask;
        }
    }

    u32 childFlags = flags;
    if (guest_bsdthread_tsd_offset != 0 &&
            guest_bsdthread_tsd_offset <
                static_cast<u32>(guest_bsdthread_pthread_size) &&
            pthreadAddress <=
                UINT32_MAX - guest_bsdthread_tsd_offset) {
        thread.saved.uro =
            pthreadAddress + guest_bsdthread_tsd_offset;
        childFlags |= PTHREAD_START_TSD_BASE_SET;
    }
    thread.saved.cpsr =
        (guest_bsdthread_thread_start & 1) != 0
        ? 0x00000030
        : 0x000001d0;
    thread.saved.regs[Reg::R0] = pthreadAddress;
    thread.saved.regs[Reg::R1] = threadPort;
    thread.saved.regs[Reg::R2] = function;
    thread.saved.regs[Reg::R3] = argument;
    thread.saved.regs[Reg::R4] = stack;
    thread.saved.regs[Reg::R5] = childFlags;
    thread.saved.regs[Reg::R7] = 0;
    thread.saved.regs[Reg::SP] = stackTop - 16;
    thread.saved.regs[Reg::LR] = 0;
    thread.saved.regs[Reg::PC] =
        guest_bsdthread_thread_start & ~1u;

    LC32_DEBUG_FPRINTF(stderr,
        "LC32: bsdthread_create guest-thread=%llu self=0x%llx "
        "pthread=0x%x port=0x%x pc=0x%x sp=0x%x flags=0x%x\n",
        thread.debuggerId, thread.threadSelfId,
        thread.pthreadAddress, thread.threadPort,
        thread.saved.regs[Reg::PC], thread.saved.regs[Reg::SP],
        childFlags);

    if (NativeGuestThreadsEnabled()) {
        NativeGuestJit *runtime =
            CreateNativeGuestJit(
                thread.saved, processorId,
                NativeGuestJitCacheSize(), /*allowFreshBuild=*/true);
        if (runtime == nullptr) {
            {
                std::lock_guard<std::recursive_mutex> lock(
                    guestThreadMutex);
                guestProcessorIdsInUse &=
                    ~(uint64_t{1} << processorId);
            }
            (void)mach_port_destroy(
                mach_task_self(), threadPort);
            if (allocationAddress != 0) {
                (void)Dynarmic_munmap(
                    allocationAddress, allocationSize);
            }
            return return_with_carry_direct(
                EAGAIN, true);
        }
        thread.nativeJit = runtime;
        const gdb_thread_id_t debuggerId =
            thread.debuggerId;
        runtime->debuggerId = debuggerId;
        {
            std::lock_guard<std::recursive_mutex> lock(
                guestThreadMutex);
            guestThreads.push_back(
                std::move(thread));
        }

        auto *start = new NativeGuestThreadStart{
            .debuggerId = debuggerId,
            .runtime = runtime,
            .startFlags = flags,
        };
        pthread_t hostThread;
        const int createResult = pthread_create(
            &hostThread, nullptr,
            RunNativeGuestThread, start);
        if (createResult != 0) {
            delete start;
            {
                std::lock_guard<std::recursive_mutex> lock(
                    guestThreadMutex);
                guestThreads.erase(std::remove_if(
                    guestThreads.begin(), guestThreads.end(),
                    [debuggerId](const GuestThreadContext &candidate) {
                        return candidate.debuggerId == debuggerId;
                    }), guestThreads.end());
            }
            NativeThreadStateOwnerExited(runtime->threadState);
            DestroyNativeGuestJit(runtime);
            (void)mach_port_destroy(
                mach_task_self(), threadPort);
            if (allocationAddress != 0) {
                (void)Dynarmic_munmap(
                    allocationAddress, allocationSize);
            }
            return return_with_carry_direct(
                createResult, true);
        }
        runtime->hostThread = hostThread;
        runtime->hostThreadCreated = true;
        {
            std::lock_guard<std::mutex> lock(
                runtime->startMutex);
            runtime->startAllowed = true;
        }
        runtime->startCondition.notify_one();
    } else {
        std::lock_guard<std::recursive_mutex> lock(
            guestThreadMutex);
        guestThreads.push_back(std::move(thread));
    }
    return return_with_carry_direct(
        static_cast<int>(pthreadAddress), false);
}

u32 GuestBsdthreadTerminate(
        u32 freeAddress, u32 freeSize, mach_port_t threadPort,
        mach_port_t joinSemaphore) {
    EnsureGuestThreadRegistry();
    if (GuestWorkqueueActiveForCurrentThread() &&
            !NativeGuestWorkqueueIsCurrent()) {
        return return_with_carry_direct(EINVAL, true);
    }

    const gdb_thread_id_t currentThreadId =
        CurrentGuestThreadId();
    {
        std::lock_guard<std::recursive_mutex> lock(
            guestThreadMutex);
        GuestThreadContext *current =
            FindGuestThread(currentThreadId, true);
        if (current == nullptr || current->debuggerId == 1) {
            return return_with_carry_direct(EINVAL, true);
        }
    }

    if (freeAddress != 0 && freeSize != 0 &&
            ValidateGuestMunmapRange(
                freeAddress, freeSize) != 0) {
        return return_with_carry_direct(EINVAL, true);
    }

    const bool nativeThread =
        NativeGuestThreadIsCurrent();
    if (nativeThread) {
        /* Core Animation otherwise commits implicit transactions in its
         * pthread TLS destructor, after this guest JIT has retired. Drawing
         * callbacks need the still-live guest and this thread's CGContext. */
        InvokeNativeGuestHostCall([] {
            LC32FlushHostThreadTransactions();
        });
    }
    if (MACH_PORT_VALID(joinSemaphore) &&
            !nativeThread) {
        const kern_return_t result =
            semaphore_signal_trap(joinSemaphore);
        if (result != KERN_SUCCESS) {
            fprintf(stderr,
                "LC32: bsdthread_terminate join semaphore 0x%x "
                "failed: 0x%x\n",
                joinSemaphore, result);
        }
    }

    mach_port_t currentPort = MACH_PORT_NULL;
    gdb_thread_id_t debuggerId = 0;
    {
        std::lock_guard<std::recursive_mutex> lock(
            guestThreadMutex);
        GuestThreadContext *current =
            FindGuestThread(currentThreadId, false);
        if (current == nullptr) {
            return return_with_carry_direct(EINVAL, true);
        }
        currentPort = current->threadPort;
        debuggerId = current->debuggerId;
        if (freeAddress != 0 && freeSize != 0) {
            current->retirementFreeAddress = freeAddress;
            current->retirementFreeSize = freeSize;
        }
        current->threadPort = MACH_PORT_NULL;
        current->alive = false;
        current->runnable = false;
        current->savedValid = false;
    }
    NativeDebuggerTransferStopOwner(
        debuggerId, 1);

    if (MACH_PORT_VALID(threadPort) &&
            threadPort != currentPort) {
        fprintf(stderr,
            "LC32: bsdthread_terminate port mismatch "
            "argument=0x%x current=0x%x\n",
            threadPort, currentPort);
    }
    if (MACH_PORT_VALID(currentPort)) {
        ClearGuestThreadExceptionPorts(currentPort);
        (void)mach_port_destroy(
            mach_task_self(), currentPort);
    }

    LC32_DEBUG_FPRINTF(stderr,
        "LC32: bsdthread_terminate guest-thread=%llu "
        "free=0x%x+0x%x\n",
        debuggerId, freeAddress, freeSize);
    if (nativeThread) {
        if (nativeGuestRuntime != nullptr) {
            /*
             * pthread_join must not return while the host worker still owns
             * its JIT. Signal from RunNativeGuestThread after it has published
             * the exited state. The reaper keeps the processor slot reserved
             * until the host pthread is joined and its JIT is destroyed.
             */
            nativeGuestRuntime->joinSemaphore =
                joinSemaphore;
        }
        nativeGuestThreadRetiring = true;
        if (threadHandle.jit != nullptr) {
            /*
             * SVCs are normally serviced after Run() has returned.  Keep the
             * exit halt level-triggered so the JIT cannot execute the syscall
             * epilogue on the stack bsdthread_terminate just released.
             */
            threadHandle.jit->HaltExecution(
                LC32HaltReasonExit);
        }
        return return_with_carry_direct(0, false);
    }
    guestThreadCurrentRetiring = true;
    guestThreadRotationRequested = true;
    if (LiveGuestThreadCount() == 0) {
        guestThreadCurrentRetiring = false;
        guestThreadRotationRequested = false;
        if (threadHandle.jit != nullptr) {
            threadHandle.jit->HaltExecution(
                LC32HaltReasonExit);
        }
    } else if (threadHandle.jit != nullptr) {
        /* Run() is usually already stopped for the SVC.  Publish a
         * level-triggered scheduler halt before returning to its loop. */
        threadHandle.jit->HaltExecution(
            LC32HaltReasonWorkqueue);
    }
    return return_with_carry_direct(0, false);
}

void GuestThreadRequestRotation() {
    EnsureGuestThreadRegistry();
    if (NativeGuestThreadIsCurrent()) {
        return;
    }
    if (guestThreadCurrentRetiring || guestSingleStepping ||
            GuestWorkqueueActiveForCurrentThread() ||
            GuestWorkqueueTransitionPending() ||
            LiveGuestThreadCount() <= 1) {
        return;
    }
    guestThreadRotationRequested = NextGuestThread() != nullptr;
}

bool GuestThreadCanYieldBeforeBlocking() {
    EnsureGuestThreadRegistry();
    if (NativeGuestThreadIsCurrent()) {
        return false;
    }
    return !GuestWorkqueueActiveForCurrentThread() &&
        NextGuestThread() != nullptr;
}

bool GuestThreadYieldBeforeBlocking() {
    if (!GuestThreadCanYieldBeforeBlocking()) {
        return false;
    }
    if (!guestSingleStepping) {
        guestThreadRotationRequested = true;
    }
    return true;
}

bool GuestThreadTransitionPending() {
    if (NativeGuestThreadIsCurrent()) {
        return false;
    }
    return guestThreadRotationRequested;
}

bool HandleGuestThreadTransition() {
    if (NativeGuestThreadIsCurrent()) {
        return false;
    }
    u32 retirementFreeAddress = 0;
    u32 retirementFreeSize = 0;
    {
        std::lock_guard<std::recursive_mutex> lock(
            guestThreadMutex);
        if (!guestThreadRotationRequested ||
                GuestWorkqueueActiveForCurrentThread() ||
                threadHandle.jit == nullptr ||
                threadHandle.cb == nullptr) {
            return false;
        }

        GuestThreadContext *current =
            FindGuestThread(guestCurrentThreadId, false);
        GuestThreadContext *next = NextGuestThread();
        if (current == nullptr || next == nullptr ||
                !next->savedValid) {
            guestThreadRotationRequested = false;
            guestThreadCurrentRetiring = false;
            return false;
        }

        if (!guestThreadCurrentRetiring) {
            SaveGuestContext(current->saved);
            current->savedValid = true;
        } else {
            retirementFreeAddress =
                current->retirementFreeAddress;
            retirementFreeSize =
                current->retirementFreeSize;
            current->retirementFreeAddress = 0;
            current->retirementFreeSize = 0;
        }
        LoadGuestContext(next->saved);
        THREAD_TRACE(
            "LC32: switched guest-thread %llu -> %llu pc=0x%x\n",
            guestCurrentThreadId, next->debuggerId,
            threadHandle.jit->Regs()[Reg::PC]);
        guestCurrentThreadId = next->debuggerId;
        guestThreadRotationRequested = false;
        guestThreadCurrentRetiring = false;
    }
    /* The JIT now uses the next thread's stack and register context. */
    if (retirementFreeAddress != 0 &&
            retirementFreeSize != 0 &&
            Dynarmic_munmap(
                retirementFreeAddress,
                retirementFreeSize) != 0) {
        fprintf(stderr,
            "LC32: deferred cooperative thread unmap "
            "failed free=0x%x+0x%x errno=%d\n",
            retirementFreeAddress,
            retirementFreeSize, errno);
    }
    return true;
}

u64 GuestCurrentThreadSelfId() {
    EnsureGuestThreadRegistry();
    if (GuestWorkqueueActiveForCurrentThread() &&
            !NativeGuestWorkqueueIsCurrent()) {
        std::lock_guard<std::recursive_mutex> lock(
            guestWorkqueueMutex);
        return guestWorkqueueThreadSelfId;
    }
    std::lock_guard<std::recursive_mutex> lock(
        guestThreadMutex);
    GuestThreadContext *current =
        FindGuestThread(CurrentGuestThreadId(), true);
    return current != nullptr
        ? current->threadSelfId
        : __thread_selfid();
}

mach_port_t GuestCurrentSyntheticThreadPort() {
    EnsureGuestThreadRegistry();
    if (GuestWorkqueueActiveForCurrentThread() &&
            !NativeGuestWorkqueueIsCurrent()) {
        std::lock_guard<std::recursive_mutex> lock(
            guestWorkqueueMutex);
        return guestWorkqueueThreadPort;
    }
    std::lock_guard<std::recursive_mutex> lock(
        guestThreadMutex);
    GuestThreadContext *current =
        FindGuestThread(CurrentGuestThreadId(), true);
    return current != nullptr ? current->threadPort : MACH_PORT_NULL;
}

int GuestThreadSigmask(
        int how, u32 guestSet, u32 guestOldSet) {
    EnsureGuestThreadRegistry();
    const bool cooperativeWorkqueue =
        GuestWorkqueueActiveForCurrentThread() &&
        !NativeGuestWorkqueueIsCurrent();
    std::recursive_mutex &mutex = cooperativeWorkqueue
        ? guestWorkqueueMutex
        : guestThreadMutex;
    std::lock_guard<std::recursive_mutex> lock(mutex);
    u32 *mask = nullptr;
    if (cooperativeWorkqueue) {
        mask = &guestWorkqueueSignalMask;
    } else if (GuestThreadContext *current =
            FindGuestThread(CurrentGuestThreadId(), true)) {
        mask = &current->signalMask;
    }
    if (mask == nullptr) {
        return EINVAL;
    }

    const u32 oldMask = *mask;
    if (guestOldSet != 0 &&
            Dynarmic_mem_1write(
                guestOldSet, sizeof(oldMask),
                reinterpret_cast<char *>(
                    const_cast<u32 *>(&oldMask))) != 0) {
        return EFAULT;
    }
    if (guestSet == 0) {
        return 0;
    }

    u32 set = 0;
    if (Dynarmic_mem_1read(
            guestSet, sizeof(set),
            reinterpret_cast<char *>(&set)) != 0) {
        return EFAULT;
    }
    switch (how) {
        case SIG_BLOCK:
            *mask |= set;
            break;
        case SIG_UNBLOCK:
            *mask &= ~set;
            break;
        case SIG_SETMASK:
            *mask = set;
            break;
        default:
            return EINVAL;
    }
    return 0;
}

bool NativeGuestThreadIsCurrent() {
    return NativeGuestThreadsEnabled() &&
        nativeGuestThreadId != 0;
}

bool NativeGuestWorkqueueIsCurrent() {
    return NativeGuestThreadIsCurrent() &&
        nativeGuestRuntime != nullptr &&
        nativeGuestRuntime->workqueue;
}

void NativeGuestWorkqueueHostBlockEnter() {
    if (!NativeGuestWorkqueueIsCurrent()) {
        return;
    }
    if (nativeGuestWorkqueueHostBlockDepth++ != 0) {
        return;
    }
    /*
     * Service outstanding requests before this worker blocks, but never
     * invent an ordinary upcall. iOS 10 libdispatch decrements dgq_pending
     * on worker entry; an unrequested worker underflows that counter and
     * prevents later enqueues from requesting any workers for this queue.
     */
    (void)PumpGuestWorkqueue();
}

void NativeGuestWorkqueueHostBlockExit() {
    if (!NativeGuestWorkqueueIsCurrent() ||
            nativeGuestWorkqueueHostBlockDepth == 0) {
        return;
    }
    --nativeGuestWorkqueueHostBlockDepth;
}

bool GuestWorkqueueActiveForCurrentThread() {
    if (NativeGuestThreadIsCurrent()) {
        return NativeGuestWorkqueueIsCurrent() ||
            guestWorkqueueOverlayCurrent;
    }
    std::lock_guard<std::recursive_mutex> lock(
        guestWorkqueueMutex);
    return guestWorkqueueUpcallActive;
}
