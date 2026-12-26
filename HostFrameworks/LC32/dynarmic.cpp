#include "dynarmic_internal.h"
#include <dispatch/dispatch.h>
#include <unordered_set>

std::atomic<int> guestStopSignal{SIGTRAP};
std::atomic<int> pendingGuestFatalSignal{0};
std::atomic<bool> reemitPendingGuestStop{false};
std::atomic<bool> guestDebuggerEnabled{false};
std::atomic<bool> debuggerInterruptRequested{false};
std::atomic<bool> debuggerAllStopRequested{false};
/*
 * D/EOF can be handled inside a reverse callback while the outer protocol
 * frame is suspended below UIApplicationMain.  This one-shot condition asks
 * the UIKit shim to return to the outer JIT so that frame can observe the
 * nested protocol's terminal marker and close its sole socket reader.
 */
std::atomic<bool> debuggerSessionUnwindRequested{false};
/*
 * Registered by the host UIKit shim while the guest main thread is parked
 * inside the host UIApplicationMain run loop. When an all-stop is requested
 * (worker crash, ^C, breakpoint) the run loop's blocking mach_msg is not one
 * of the guest SVC waits tracked by debuggerMachCalls, so the coordinator
 * cannot abort it. The notifier wakes the main run loop; its block unwinds
 * the run loop via an Objective-C exception caught by the shim, returning
 * control to the guest JIT so the stop reply can be delivered.
 */
std::atomic<void (*)(void)> debuggerStopRunLoopNotifier{nullptr};
std::atomic<bool> nativeShutdownRequested{false};
std::atomic<bool> guestProcessExitRequested{false};
std::atomic<int> guestProcessExitCode{0};
std::atomic<bool> guestCrashTerminationStarted{false};
std::recursive_mutex guestVmMutex;
std::mutex guestMappingMutex;
thread_local GuestAbortMetadata pendingGuestAbortMetadata;
thread_local std::string pendingGuestCrashMessage;

std::string FormatString(const char *format, va_list arguments) {
    va_list copiedArguments;
    va_copy(copiedArguments, arguments);
    const int length = vsnprintf(nullptr, 0, format, copiedArguments);
    va_end(copiedArguments);
    if (length <= 0) {
        return {};
    }

    std::vector<char> buffer(static_cast<size_t>(length) + 1);
    vsnprintf(buffer.data(), buffer.size(), format, arguments);
    return std::string(buffer.data(), static_cast<size_t>(length));
}

void SetPendingGuestCrashMessage(const char *format, ...) {
    va_list arguments;
    va_start(arguments, format);
    pendingGuestCrashMessage = FormatString(format, arguments);
    va_end(arguments);
}

void SetPendingGuestCrashMessageIfEmpty(const char *format, ...) {
    if (!pendingGuestCrashMessage.empty()) {
        return;
    }
    va_list arguments;
    va_start(arguments, format);
    pendingGuestCrashMessage = FormatString(format, arguments);
    va_end(arguments);
}

std::mutex nativeLifecycleMutex;
std::condition_variable nativeLifecycleCondition;
NativeLifecycleState nativeLifecycleState =
    NativeLifecycleState::Uninitialized;
size_t nativeDetachedPumpsInFlight = 0;

static std::mutex guestVmEpochMutex;
static uint64_t guestVmEpoch = 1;
GuestVmEpochParticipant mainGuestVmParticipant;
static std::vector<GuestVmEpochParticipant *>
    guestVmEpochParticipants;
static std::vector<RetiredMemoryBacking>
    retiredMemoryBackings;

static void CollectReclaimableMemoryBackingsLocked(
        std::vector<RetiredMemoryBacking> &ready) {
    for (auto iterator = retiredMemoryBackings.begin();
            iterator != retiredMemoryBackings.end();) {
        bool safe = true;
        for (const GuestVmEpochParticipant *participant :
                guestVmEpochParticipants) {
            if (participant != nullptr &&
                    participant->activeDepth != 0 &&
                    participant->epoch <
                        iterator->retirementEpoch) {
                safe = false;
                break;
            }
        }
        if (!safe) {
            ++iterator;
            continue;
        }
        ready.push_back(*iterator);
        iterator =
            retiredMemoryBackings.erase(iterator);
    }
}

static void FinalizeReclaimedMemoryBackings(
        std::vector<RetiredMemoryBacking> &ready) {
    for (const RetiredMemoryBacking &retired : ready) {
        if (retired.customRelease != nullptr) {
            // Dispatch asynchronously outside all VM/epoch locks so external
            // owners (e.g. MTLBuffer CFRelease) never reenter under a lock.
            dispatch_async_f(
                dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0),
                retired.customReleaseContext,
                retired.customRelease);
        }
        t_memory_backing backing = retired.backing;
        if (backing != nullptr) {
            if (backing->addr != nullptr &&
                    munmap(backing->addr, backing->size) != 0) {
                fprintf(stderr,
                    "munmap retired backing failed: "
                    "addr=%p, size=0x%zx, errno=%d\n",
                    backing->addr, backing->size,
                    errno);
            }
            free(backing);
        }
    }
}

void RegisterGuestVmEpochParticipant(
        GuestVmEpochParticipant *participant) {
    if (participant == nullptr) {
        return;
    }
    std::lock_guard<std::mutex> lock(
        guestVmEpochMutex);
    if (participant->registered) {
        return;
    }
    participant->registered = true;
    participant->epoch = guestVmEpoch;
    participant->activeDepth = 0;
    guestVmEpochParticipants.push_back(
        participant);
}

void UnregisterGuestVmEpochParticipant(
        GuestVmEpochParticipant *participant) {
    if (participant == nullptr) {
        return;
    }
    std::vector<RetiredMemoryBacking> ready;
    {
        std::lock_guard<std::mutex> lock(
            guestVmEpochMutex);
        if (!participant->registered) {
            return;
        }
        assert(participant->activeDepth == 0);
        guestVmEpochParticipants.erase(std::remove(
            guestVmEpochParticipants.begin(),
            guestVmEpochParticipants.end(),
            participant), guestVmEpochParticipants.end());
        participant->registered = false;
        CollectReclaimableMemoryBackingsLocked(ready);
    }
    FinalizeReclaimedMemoryBackings(ready);
}

void RetireMemoryBacking(
        t_memory_backing backing) {
    if (backing == nullptr) {
        return;
    }
    std::vector<RetiredMemoryBacking> ready;
    {
        std::lock_guard<std::mutex> lock(
            guestVmEpochMutex);
        retiredMemoryBackings.push_back({
            .backing = backing,
            .retirementEpoch = ++guestVmEpoch,
        });
        CollectReclaimableMemoryBackingsLocked(ready);
    }
    FinalizeReclaimedMemoryBackings(ready);
}

void RetireExternalMemoryOwner(
        LC32MemoryBackingReleaseFn customRelease,
        void *customReleaseContext, size_t bytes) {
    if (customRelease == nullptr) {
        return;
    }
    std::vector<RetiredMemoryBacking> ready;
    {
        std::lock_guard<std::mutex> lock(
            guestVmEpochMutex);
        retiredMemoryBackings.push_back({
            .customRelease = customRelease,
            .customReleaseContext = customReleaseContext,
            .externalBytes = bytes,
            .retirementEpoch = ++guestVmEpoch,
        });
        CollectReclaimableMemoryBackingsLocked(ready);
    }
    FinalizeReclaimedMemoryBackings(ready);
}

extern "C" void LC32RetiredGuestMemoryForProfile(
        uint64_t *count, uint64_t *bytes) {
    std::lock_guard<std::mutex> lock(guestVmEpochMutex);
    uint64_t total = 0;
    for (const RetiredMemoryBacking &retired : retiredMemoryBackings) {
        if (retired.backing != nullptr) total += retired.backing->size;
        else total += retired.externalBytes;
    }
    *count = retiredMemoryBackings.size();
    *bytes = total;
    if (retiredMemoryBackings.empty()) return;
    uint64_t oldest = UINT64_MAX;
    for (const RetiredMemoryBacking &retired : retiredMemoryBackings)
        oldest = std::min(oldest, retired.retirementEpoch);
    for (const GuestVmEpochParticipant *participant : guestVmEpochParticipants) {
        if (participant != nullptr && participant->activeDepth != 0 &&
                participant->epoch < oldest) {
            fprintf(stderr, "LC32PROF     held back by %s participant "
                "(depth %zu, %llu epochs behind)\n",
                participant == &mainGuestVmParticipant ? "main" : "a",
                participant->activeDepth,
                (unsigned long long)(guestVmEpoch - participant->epoch));
        }
    }
}

thread_local size_t currentThreadGuestVmEpochDepth = 0;

GuestVmEpochPark::GuestVmEpochPark(
        GuestVmEpochParticipant *participant)
    : participant(participant) {
    if (participant == nullptr) {
        return;
    }
    std::vector<RetiredMemoryBacking> ready;
    {
        std::lock_guard<std::mutex> lock(guestVmEpochMutex);
        if (!participant->registered || participant->activeDepth == 0) {
            this->participant = nullptr;
            return;
        }
        savedDepth = participant->activeDepth;
        savedThreadDepth = currentThreadGuestVmEpochDepth;
        currentThreadGuestVmEpochDepth = 0;
        participant->activeDepth = 0;
        CollectReclaimableMemoryBackingsLocked(ready);
    }
    FinalizeReclaimedMemoryBackings(ready);
}

GuestVmEpochPark::~GuestVmEpochPark() {
    if (participant == nullptr) {
        return;
    }
    std::lock_guard<std::mutex> lock(guestVmEpochMutex);
    if (!participant->registered) {
        return;
    }
    assert(participant->activeDepth == 0);
    participant->activeDepth = savedDepth;
    participant->epoch = guestVmEpoch;
    currentThreadGuestVmEpochDepth = savedThreadDepth;
}

GuestVmEpochGuard::GuestVmEpochGuard(
        GuestVmEpochParticipant *participant)
    : participant(participant) {
    if (participant == nullptr) {
        return;
    }
    std::lock_guard<std::mutex> lock(guestVmEpochMutex);
    assert(participant->registered);
    if (participant->activeDepth++ == 0) {
        participant->epoch = guestVmEpoch;
    }
    ++currentThreadGuestVmEpochDepth;
}

GuestVmEpochGuard::~GuestVmEpochGuard() {
    if (participant == nullptr) {
        return;
    }
    assert(currentThreadGuestVmEpochDepth != 0);
    --currentThreadGuestVmEpochDepth;
    std::vector<RetiredMemoryBacking> ready;
    {
        std::lock_guard<std::mutex> lock(guestVmEpochMutex);
        assert(participant->activeDepth != 0);
        if (--participant->activeDepth == 0) {
            CollectReclaimableMemoryBackingsLocked(ready);
        }
    }
    FinalizeReclaimedMemoryBackings(ready);
}

/*
 * A native guest thread must not publish process-wide signal state until it
 * wins the all-stop coordinator. Otherwise two simultaneous faults can make
 * LLDB report one thread with another thread's signal (and a losing SIGTRAP
 * can incorrectly clear a winning fatal signal's replay state).
 */
thread_local GuestStopRequest currentGuestStopRequest;

static bool NativeGuestThreadsRequested() {
    static const bool requested = [] {
        const char *value = getenv("NATIVE_GUEST_THREADS");
        return value != nullptr && value[0] != '\0' &&
            strcmp(value, "0") != 0;
    }();
    return requested;
}

bool NativeGuestThreadsEnabled() {
    return NativeGuestThreadsRequested();
}

/*
 * Compile-time diagnostic for tracking corruption of one guest word.
 * Dynarmic's
 * normal page-table path intentionally bypasses MemoryWrite* callbacks, so a
 * watched page must remain unpublished there for the duration of the run.
 * The authoritative khash mapping remains present and services callbacks.
 */
#ifdef LC32_GUEST_MEMORY_WATCH_ADDRESS
void ConfigureGuestMemoryWatch() {
    fprintf(stderr,
        "LC32: watching guest writes at 0x%08llx-0x%08llx "
        "(%s page-table callbacks)\n",
        guestMemoryWatchAddress,
        guestMemoryWatchAddress + sizeof(u32),
        guestMemoryWatchForceCallbacks ? "forcing" : "not forcing");
}

bool GuestMemoryWatchOverlaps(u64 address, size_t size) {
    return size != 0 &&
        address < guestMemoryWatchAddress + sizeof(u32) &&
        guestMemoryWatchAddress < address + size;
}

bool GuestMemoryWatchContainsPage(u64 guestPageAddress) {
    if (!guestMemoryWatchForceCallbacks) {
        return false;
    }
    const u64 watchedStart =
        guestMemoryWatchAddress & ~u64(DYN_PAGE_MASK);
    const u64 watchedEnd =
        (guestMemoryWatchAddress + sizeof(u32) - 1) &
        ~u64(DYN_PAGE_MASK);
    const u64 page = guestPageAddress & ~u64(DYN_PAGE_MASK);
    return page == watchedStart || page == watchedEnd;
}
#endif

std::mutex debuggerMachCallsMutex;
std::vector<DebuggerMachCall *> debuggerMachCalls;

namespace {

enum class GuestCallbackExecutorState : uint8_t {
    Unavailable,
    Starting,
    Ready,
    Failed,
    Stopping,
};

enum class GuestCallbackClass : uint8_t {
    General = 0, // Block invokes and Objective-C selectors
    System = 1,  // Non-audio C callbacks and block releases
    Audio = 2,   // AudioQueue callbacks (protected from non-audio starvation)
};

constexpr uint32_t kGuestCallbackProtocolLegacy = 1;
constexpr uint32_t kGuestCallbackProtocolPool = 2;
constexpr size_t kGuestCallbackMaxGeneralWorkers = 8;
constexpr size_t kGuestCallbackMaxSystemWorkers = 10;
constexpr size_t kGuestCallbackMaxTotalWorkers = 12;
constexpr size_t kGuestCallbackWarmWorkers = 1;
constexpr auto kGuestCallbackWorkerIdleTimeout = std::chrono::seconds(20);
constexpr auto kGuestCallbackSpawnFailureBackoff =
    std::chrono::milliseconds(200);

struct GuestCallbackJob {
    LC32GuestBlockCallbackDescriptor descriptor = {};
    GuestCallbackClass jobClass = GuestCallbackClass::General;
    bool delivered = false;
    bool completed = false;
    bool canceled = false;
    std::condition_variable condition;
};

struct GuestCallbackWorkerState {
    std::shared_ptr<GuestCallbackJob> activeJob;
    bool idle = false;
};

static std::mutex guestCallbackExecutorMutex;
static std::condition_variable guestCallbackExecutorCondition;
static std::deque<std::shared_ptr<GuestCallbackJob>> guestCallbackJobs;
static std::unordered_map<gdb_thread_id_t, GuestCallbackWorkerState>
    guestCallbackWorkers;
static std::unordered_set<gdb_thread_id_t> guestCallbackRetiringWorkers;
static GuestCallbackExecutorState guestCallbackExecutorState =
    GuestCallbackExecutorState::Unavailable;
static uint32_t guestCallbackExecutorProtocol = 0;
static gdb_thread_id_t guestCallbackSpawnerThreadId = 0;
static bool guestCallbackSpawnInFlight = false;
static size_t guestCallbackUnregisteredWorkers = 0;
static std::chrono::steady_clock::time_point guestCallbackSpawnBackoffUntil{};
static uint32_t guestCallbackNextIdentifier = 1;

static void CancelQueuedGuestCallbacksLocked() {
    for(const std::shared_ptr<GuestCallbackJob> &job :
            guestCallbackJobs) {
        job->canceled = true;
        job->condition.notify_all();
    }
    guestCallbackJobs.clear();
}

struct GuestCallbackActiveCounts {
    size_t general = 0;
    size_t system = 0;
    size_t audio = 0;
    size_t idle = 0;

    size_t totalActive() const { return general + system + audio; }
};

static GuestCallbackActiveCounts CountGuestCallbackWorkersLocked() {
    GuestCallbackActiveCounts counts = {};
    for(const auto &entry : guestCallbackWorkers) {
        const GuestCallbackWorkerState &worker = entry.second;
        if(worker.activeJob) {
            switch(worker.activeJob->jobClass) {
                case GuestCallbackClass::General:
                    ++counts.general;
                    break;
                case GuestCallbackClass::System:
                    ++counts.system;
                    break;
                case GuestCallbackClass::Audio:
                    ++counts.audio;
                    break;
            }
        } else if(worker.idle) {
            ++counts.idle;
        }
    }
    return counts;
}

static bool CanStartJobClassLocked(
        GuestCallbackClass jobClass,
        const GuestCallbackActiveCounts &counts) {
    if(guestCallbackExecutorProtocol != kGuestCallbackProtocolPool) {
        return counts.totalActive() == 0;
    }
    const size_t total = counts.totalActive();
    if(total >= kGuestCallbackMaxTotalWorkers) return false;
    switch(jobClass) {
        case GuestCallbackClass::General:
            return counts.general < kGuestCallbackMaxGeneralWorkers &&
                (counts.general + counts.system) <
                    kGuestCallbackMaxSystemWorkers;
        case GuestCallbackClass::System:
            return (counts.general + counts.system) <
                kGuestCallbackMaxSystemWorkers;
        case GuestCallbackClass::Audio:
            return true;
    }
    return false;
}

static std::shared_ptr<GuestCallbackJob> PickEligibleJobLocked() {
    if(guestCallbackJobs.empty()) return nullptr;
    const GuestCallbackActiveCounts counts = CountGuestCallbackWorkersLocked();
    if(guestCallbackExecutorProtocol != kGuestCallbackProtocolPool) {
        if(counts.totalActive() != 0) return nullptr;
        std::shared_ptr<GuestCallbackJob> job =
            std::move(guestCallbackJobs.front());
        guestCallbackJobs.pop_front();
        return job;
    }
    static constexpr GuestCallbackClass kPriorityOrder[] = {
        GuestCallbackClass::Audio,
        GuestCallbackClass::System,
        GuestCallbackClass::General,
    };
    for(GuestCallbackClass candidate : kPriorityOrder) {
        if(!CanStartJobClassLocked(candidate, counts)) continue;
        for(auto it = guestCallbackJobs.begin();
                it != guestCallbackJobs.end(); ++it) {
            if((*it)->jobClass == candidate) {
                std::shared_ptr<GuestCallbackJob> job = std::move(*it);
                guestCallbackJobs.erase(it);
                return job;
            }
        }
    }
    return nullptr;
}

static bool HasEligibleQueuedJobLocked() {
    if(guestCallbackJobs.empty()) return false;
    const GuestCallbackActiveCounts counts = CountGuestCallbackWorkersLocked();
    for(const std::shared_ptr<GuestCallbackJob> &job : guestCallbackJobs) {
        if(CanStartJobClassLocked(job->jobClass, counts)) return true;
    }
    return false;
}

static size_t CountEligibleQueuedDemandLocked(
        const GuestCallbackActiveCounts &counts) {
    if(guestCallbackJobs.empty()) return 0;
    const size_t totalActive = counts.totalActive();
    if(totalActive >= kGuestCallbackMaxTotalWorkers) return 0;
    size_t queuedAudio = 0;
    size_t queuedSystem = 0;
    size_t queuedGeneral = 0;
    for(const std::shared_ptr<GuestCallbackJob> &job : guestCallbackJobs) {
        switch(job->jobClass) {
            case GuestCallbackClass::Audio:
                ++queuedAudio;
                break;
            case GuestCallbackClass::System:
                ++queuedSystem;
                break;
            case GuestCallbackClass::General:
                ++queuedGeneral;
                break;
        }
    }
    const size_t availTotal = kGuestCallbackMaxTotalWorkers - totalActive;
    const size_t activeNonAudio = counts.general + counts.system;
    const size_t availNonAudio = activeNonAudio < kGuestCallbackMaxSystemWorkers
        ? (kGuestCallbackMaxSystemWorkers - activeNonAudio) : 0;
    const size_t availGeneral = counts.general < kGuestCallbackMaxGeneralWorkers
        ? (kGuestCallbackMaxGeneralWorkers - counts.general) : 0;

    const size_t takeAudio = std::min(queuedAudio, availTotal);
    const size_t remAfterAudio = availTotal - takeAudio;
    const size_t takeSystem = std::min(
        queuedSystem, std::min(remAfterAudio, availNonAudio));
    const size_t remAfterSystem = remAfterAudio - takeSystem;
    const size_t remNonAudio = availNonAudio - takeSystem;
    const size_t takeGeneral = std::min(
        queuedGeneral, std::min(remAfterSystem, std::min(remNonAudio, availGeneral)));
    return takeAudio + takeSystem + takeGeneral;
}

static bool NeedsWorkerSpawnIgnoringBackoffLocked() {
    if(guestCallbackExecutorProtocol != kGuestCallbackProtocolPool ||
            guestCallbackExecutorState != GuestCallbackExecutorState::Ready ||
            guestCallbackSpawnerThreadId == 0 ||
            guestCallbackSpawnInFlight ||
            nativeShutdownRequested.load(std::memory_order_acquire) ||
            guestProcessExitRequested.load(std::memory_order_acquire)) {
        return false;
    }
    const size_t liveWorkers = guestCallbackWorkers.size();
    if(liveWorkers + guestCallbackUnregisteredWorkers >=
            kGuestCallbackMaxTotalWorkers) {
        return false;
    }
    const GuestCallbackActiveCounts counts = CountGuestCallbackWorkersLocked();
    const size_t eligibleDemand = CountEligibleQueuedDemandLocked(counts);
    return eligibleDemand > (counts.idle + guestCallbackUnregisteredWorkers);
}

static bool ShouldSpawnWorkerLocked(
        std::chrono::steady_clock::time_point now) {
    return NeedsWorkerSpawnIgnoringBackoffLocked() &&
        now >= guestCallbackSpawnBackoffUntil;
}

} // anonymous namespace

void ResetGuestCallbackExecutor() {
    std::lock_guard<std::mutex> lock(
        guestCallbackExecutorMutex);
    CancelQueuedGuestCallbacksLocked();
    for(auto &entry : guestCallbackWorkers) {
        if(entry.second.activeJob) {
            entry.second.activeJob->canceled = true;
            entry.second.activeJob->condition.notify_all();
            entry.second.activeJob.reset();
        }
    }
    guestCallbackWorkers.clear();
    guestCallbackRetiringWorkers.clear();
    guestCallbackExecutorState =
        GuestCallbackExecutorState::Unavailable;
    guestCallbackExecutorProtocol = 0;
    guestCallbackSpawnerThreadId = 0;
    guestCallbackSpawnInFlight = false;
    guestCallbackUnregisteredWorkers = 0;
    guestCallbackSpawnBackoffUntil = {};
    guestCallbackNextIdentifier = 1;
    guestCallbackExecutorCondition.notify_all();
}

void NotifyGuestCallbackExecutorWaiter() {
    std::lock_guard<std::mutex> lock(
        guestCallbackExecutorMutex);
    guestCallbackExecutorCondition.notify_all();
}

void StopGuestCallbackExecutor() {
    std::lock_guard<std::mutex> lock(
        guestCallbackExecutorMutex);
    if(guestCallbackExecutorState ==
            GuestCallbackExecutorState::Unavailable) {
        return;
    }
    guestCallbackExecutorState =
        GuestCallbackExecutorState::Stopping;
    CancelQueuedGuestCallbacksLocked();
    guestCallbackExecutorCondition.notify_all();
}

void GuestCallbackExecutorThreadExited(
        gdb_thread_id_t threadId) {
    std::lock_guard<std::mutex> lock(
        guestCallbackExecutorMutex);
    if(guestCallbackRetiringWorkers.erase(threadId) > 0) {
        guestCallbackExecutorCondition.notify_all();
        return;
    }

    if(threadId == guestCallbackSpawnerThreadId) {
        const bool expected = guestCallbackExecutorState ==
            GuestCallbackExecutorState::Stopping;
        guestCallbackSpawnerThreadId = 0;
        guestCallbackSpawnInFlight = false;
        guestCallbackUnregisteredWorkers = 0;
        if(expected || guestCallbackWorkers.empty()) {
            CancelQueuedGuestCallbacksLocked();
            guestCallbackExecutorState = expected
                ? GuestCallbackExecutorState::Stopping
                : GuestCallbackExecutorState::Failed;
        }
        guestCallbackExecutorCondition.notify_all();
        if(!expected &&
                !nativeShutdownRequested.load(
                    std::memory_order_acquire) &&
                !guestProcessExitRequested.load(
                    std::memory_order_acquire)) {
            fprintf(stderr,
                "LC32: guest callback spawner thread exited unexpectedly\n");
        }
        return;
    }

    auto iterator = guestCallbackWorkers.find(threadId);
    if(iterator == guestCallbackWorkers.end()) return;

    const bool expected = guestCallbackExecutorState ==
        GuestCallbackExecutorState::Stopping;
    std::shared_ptr<GuestCallbackJob> activeJob =
        std::move(iterator->second.activeJob);
    guestCallbackWorkers.erase(iterator);
    if(activeJob) {
        activeJob->canceled = true;
        activeJob->condition.notify_all();
    }
    if(guestCallbackExecutorProtocol != kGuestCallbackProtocolPool ||
            (guestCallbackWorkers.empty() &&
             guestCallbackSpawnerThreadId == 0 &&
             guestCallbackUnregisteredWorkers == 0)) {
        CancelQueuedGuestCallbacksLocked();
        guestCallbackExecutorState = expected
            ? GuestCallbackExecutorState::Stopping
            : GuestCallbackExecutorState::Failed;
    }
    guestCallbackExecutorCondition.notify_all();
    if(!expected &&
            !nativeShutdownRequested.load(
                std::memory_order_acquire) &&
            !guestProcessExitRequested.load(
                std::memory_order_acquire)) {
        fprintf(stderr,
            "LC32: guest callback executor thread exited unexpectedly\n");
    }
}

static bool SubmitGuestCallback(
        const LC32GuestBlockCallbackDescriptor &input,
        GuestCallbackClass jobClass) {
    auto job = std::make_shared<GuestCallbackJob>();
    job->descriptor = input;
    job->jobClass = jobClass;

    std::unique_lock<std::mutex> lock(
        guestCallbackExecutorMutex);
    if(guestCallbackExecutorState ==
            GuestCallbackExecutorState::Starting) {
        const bool ready = guestCallbackExecutorCondition.wait_for(
            lock, std::chrono::seconds(5), [] {
                return guestCallbackExecutorState !=
                    GuestCallbackExecutorState::Starting;
            });
        if(!ready) {
            fprintf(stderr,
                "LC32: timed out starting guest callback executor\n");
            return false;
        }
    }
    if(guestCallbackExecutorState !=
            GuestCallbackExecutorState::Ready ||
            nativeShutdownRequested.load(
                std::memory_order_acquire) ||
            guestProcessExitRequested.load(
                std::memory_order_acquire)) {
        return false;
    }
    if(guestCallbackExecutorProtocol == kGuestCallbackProtocolPool &&
            guestCallbackWorkers.empty() &&
            guestCallbackSpawnerThreadId == 0 &&
            guestCallbackUnregisteredWorkers == 0) {
        return false;
    }

    uint32_t identifier = guestCallbackNextIdentifier++;
    if(identifier == 0) identifier = guestCallbackNextIdentifier++;
    job->descriptor.identifier = identifier;
    guestCallbackJobs.push_back(job);
    guestCallbackExecutorCondition.notify_all();
    job->condition.wait(lock, [&] {
        return job->completed || job->canceled;
    });
    /* A delivered release may have run even if its worker exits before the
     * completion SVC. Treat that as consumed to prefer a teardown-only leak
     * over issuing _Block_release twice. Invocation callers still require an
     * explicit completion acknowledgement. */
    return job->completed ||
        (job->delivered &&
         job->descriptor.kind ==
             LC32GuestBlockCallbackKindRelease);
}

static u32 ServiceGuestCallbackSpawnerWaitLocked(
        std::unique_lock<std::mutex> &lock) {
    const gdb_thread_id_t threadId = CurrentGuestThreadId();
    if(guestCallbackExecutorState ==
            GuestCallbackExecutorState::Starting) {
        guestCallbackSpawnerThreadId = threadId;
        guestCallbackExecutorState =
            GuestCallbackExecutorState::Ready;
        guestCallbackExecutorCondition.notify_all();
    } else if(guestCallbackExecutorState !=
                  GuestCallbackExecutorState::Ready ||
              guestCallbackSpawnerThreadId != threadId) {
        return LC32GuestBlockCallbackWaitResultStop;
    }

    for(;;) {
        if(guestCallbackExecutorState !=
                GuestCallbackExecutorState::Ready ||
                guestCallbackSpawnerThreadId != threadId ||
                nativeShutdownRequested.load(
                    std::memory_order_acquire) ||
                guestProcessExitRequested.load(
                    std::memory_order_acquire)) {
            return LC32GuestBlockCallbackWaitResultStop;
        }

        if(NativeThreadStatePauseRequestedForCurrent() ||
                debuggerAllStopRequested.load(
                    std::memory_order_acquire)) {
            lock.unlock();
            (void)NativeThreadStatePauseHostWaitIfNeeded();
            (void)NativeDebuggerPauseHostWaitIfNeeded();
            lock.lock();
            if(GuestCallbackExecutorDebuggerStepPending()) {
                return LC32GuestBlockCallbackWaitResultRetry;
            }
            continue;
        }

        const auto now = std::chrono::steady_clock::now();
        if(ShouldSpawnWorkerLocked(now)) {
            guestCallbackSpawnInFlight = true;
            ++guestCallbackUnregisteredWorkers;
            return LC32GuestBlockCallbackWaitResultSpawn;
        }

        const bool waitingForBackoff =
            NeedsWorkerSpawnIgnoringBackoffLocked() &&
            now < guestCallbackSpawnBackoffUntil;
        const auto wakeupPred = [&] {
            const bool demandReady = waitingForBackoff
                ? ShouldSpawnWorkerLocked(std::chrono::steady_clock::now())
                : NeedsWorkerSpawnIgnoringBackoffLocked();
            return demandReady ||
                guestCallbackExecutorState !=
                    GuestCallbackExecutorState::Ready ||
                guestCallbackSpawnerThreadId != threadId ||
                NativeThreadStatePauseRequestedForCurrent() ||
                debuggerAllStopRequested.load(
                    std::memory_order_acquire) ||
                nativeShutdownRequested.load(
                    std::memory_order_acquire) ||
                guestProcessExitRequested.load(
                    std::memory_order_acquire);
        };
        if(waitingForBackoff) {
            guestCallbackExecutorCondition.wait_until(
                lock, guestCallbackSpawnBackoffUntil, wakeupPred);
        } else {
            guestCallbackExecutorCondition.wait(lock, wakeupPred);
        }
    }
}

u32 ServiceGuestCallbackExecutorWait(u32 guestDescriptor) {
    if(!NativeGuestThreadIsCurrent() ||
            CurrentGuestThreadId() <= 1) {
        return LC32GuestBlockCallbackWaitResultStop;
    }

    std::unique_lock<std::mutex> lock(
        guestCallbackExecutorMutex);
    if(!guestDescriptor) {
        if(guestCallbackExecutorProtocol != kGuestCallbackProtocolPool) {
            return LC32GuestBlockCallbackWaitResultStop;
        }
        return ServiceGuestCallbackSpawnerWaitLocked(lock);
    }

    const gdb_thread_id_t threadId = CurrentGuestThreadId();
    auto workerIt = guestCallbackWorkers.find(threadId);
    if(guestCallbackExecutorProtocol != kGuestCallbackProtocolPool) {
        if(guestCallbackExecutorState ==
                GuestCallbackExecutorState::Starting &&
                guestCallbackWorkers.empty()) {
            workerIt = guestCallbackWorkers.emplace(
                threadId, GuestCallbackWorkerState{}).first;
            guestCallbackExecutorState =
                GuestCallbackExecutorState::Ready;
            guestCallbackExecutorCondition.notify_all();
        } else if(guestCallbackExecutorState !=
                      GuestCallbackExecutorState::Ready ||
                  workerIt == guestCallbackWorkers.end()) {
            return LC32GuestBlockCallbackWaitResultStop;
        }
    } else {
        if(threadId == guestCallbackSpawnerThreadId ||
                guestCallbackExecutorState !=
                    GuestCallbackExecutorState::Ready) {
            return LC32GuestBlockCallbackWaitResultStop;
        }
        if(workerIt == guestCallbackWorkers.end()) {
            workerIt = guestCallbackWorkers.emplace(
                threadId, GuestCallbackWorkerState{}).first;
            if(guestCallbackUnregisteredWorkers > 0) {
                --guestCallbackUnregisteredWorkers;
            }
            guestCallbackExecutorCondition.notify_all();
        }
    }

    if(workerIt->second.activeJob) {
        std::shared_ptr<GuestCallbackJob> leaked =
            std::move(workerIt->second.activeJob);
        guestCallbackWorkers.erase(workerIt);
        guestCallbackRetiringWorkers.insert(threadId);
        leaked->canceled = true;
        leaked->condition.notify_all();
        guestCallbackExecutorCondition.notify_all();
        return LC32GuestBlockCallbackWaitResultStop;
    }

    const auto idleDeadline =
        std::chrono::steady_clock::now() + kGuestCallbackWorkerIdleTimeout;
    std::shared_ptr<GuestCallbackJob> job;

    for(;;) {
        workerIt = guestCallbackWorkers.find(threadId);
        if(workerIt == guestCallbackWorkers.end() ||
                guestCallbackExecutorState !=
                    GuestCallbackExecutorState::Ready ||
                nativeShutdownRequested.load(
                    std::memory_order_acquire) ||
                guestProcessExitRequested.load(
                    std::memory_order_acquire)) {
            if(workerIt != guestCallbackWorkers.end()) {
                guestCallbackWorkers.erase(workerIt);
            }
            guestCallbackRetiringWorkers.insert(threadId);
            guestCallbackExecutorCondition.notify_all();
            return LC32GuestBlockCallbackWaitResultStop;
        }

        if(NativeThreadStatePauseRequestedForCurrent() ||
                debuggerAllStopRequested.load(
                    std::memory_order_acquire)) {
            if(workerIt->second.idle) {
                workerIt->second.idle = false;
                guestCallbackExecutorCondition.notify_all();
            }
            lock.unlock();
            (void)NativeThreadStatePauseHostWaitIfNeeded();
            (void)NativeDebuggerPauseHostWaitIfNeeded();
            lock.lock();
            if(GuestCallbackExecutorDebuggerStepPending()) {
                return LC32GuestBlockCallbackWaitResultRetry;
            }
            continue;
        }

        job = PickEligibleJobLocked();
        if(job) {
            workerIt->second.idle = false;
            workerIt->second.activeJob = job;
            guestCallbackExecutorCondition.notify_all();
            break;
        }

        const bool canRetire =
            guestCallbackExecutorProtocol == kGuestCallbackProtocolPool &&
            !NativeDebuggerActive() &&
            guestCallbackWorkers.size() > kGuestCallbackWarmWorkers;
        if(canRetire && std::chrono::steady_clock::now() >= idleDeadline) {
            guestCallbackWorkers.erase(workerIt);
            guestCallbackRetiringWorkers.insert(threadId);
            guestCallbackExecutorCondition.notify_all();
            return LC32GuestBlockCallbackWaitResultStop;
        }

        workerIt->second.idle = true;
        const auto wakeupPred = [&] {
            return HasEligibleQueuedJobLocked() ||
                guestCallbackExecutorState !=
                    GuestCallbackExecutorState::Ready ||
                guestCallbackWorkers.find(threadId) ==
                    guestCallbackWorkers.end() ||
                NativeThreadStatePauseRequestedForCurrent() ||
                debuggerAllStopRequested.load(
                    std::memory_order_acquire) ||
                nativeShutdownRequested.load(
                    std::memory_order_acquire) ||
                guestProcessExitRequested.load(
                    std::memory_order_acquire);
        };
        if(canRetire) {
            guestCallbackExecutorCondition.wait_until(
                lock, idleDeadline, wakeupPred);
        } else {
            guestCallbackExecutorCondition.wait(lock, wakeupPred);
        }
    }

    const LC32GuestBlockCallbackDescriptor descriptor =
        job->descriptor;
    lock.unlock();

    if(Dynarmic_mem_1write(
            guestDescriptor, sizeof(descriptor),
            reinterpret_cast<char *>(
                const_cast<LC32GuestBlockCallbackDescriptor *>(
                    &descriptor))) != 0) {
        lock.lock();
        job->canceled = true;
        job->condition.notify_all();
        auto it = guestCallbackWorkers.find(threadId);
        if(it != guestCallbackWorkers.end() &&
                it->second.activeJob == job) {
            it->second.activeJob.reset();
        }
        guestCallbackExecutorCondition.notify_all();
        return LC32GuestBlockCallbackWaitResultRetry;
    }
    lock.lock();
    job->delivered = true;
    return LC32GuestBlockCallbackWaitResultJob;
}

u32 ServiceGuestCallbackExecutorComplete(u32 identifier) {
    std::lock_guard<std::mutex> lock(
        guestCallbackExecutorMutex);
    auto iterator = guestCallbackWorkers.find(CurrentGuestThreadId());
    if(iterator == guestCallbackWorkers.end() ||
            !iterator->second.activeJob ||
            iterator->second.activeJob->descriptor.identifier !=
                identifier) {
        return 0;
    }

    std::shared_ptr<GuestCallbackJob> job =
        std::move(iterator->second.activeJob);
    job->completed = true;
    job->condition.notify_all();
    guestCallbackExecutorCondition.notify_all();
    return guestCallbackExecutorState ==
               GuestCallbackExecutorState::Ready &&
           !nativeShutdownRequested.load(
               std::memory_order_acquire) &&
           !guestProcessExitRequested.load(
               std::memory_order_acquire);
}
bool Dynarmic_guest_thread_is_registered() {
    return threadHandle.jit != nullptr && threadHandle.cb != nullptr;
}

bool Dynarmic_submit_guest_block_callback(
        const LC32GuestBlockCallbackDescriptor *descriptor) {
    if(descriptor == nullptr ||
            descriptor->kind !=
                LC32GuestBlockCallbackKindInvoke ||
            descriptor->argumentCount >
                LC32_GUEST_BLOCK_CALLBACK_MAX_ARGUMENTS ||
            Dynarmic_guest_thread_is_registered()) {
        return false;
    }
    return SubmitGuestCallback(*descriptor, GuestCallbackClass::General);
}

bool Dynarmic_submit_guest_function_callback(
        const LC32GuestBlockCallbackDescriptor *descriptor) {
    if(descriptor == nullptr ||
            descriptor->kind !=
                LC32GuestBlockCallbackKindFunction ||
            descriptor->resultKind !=
                LC32GuestBlockValueVoid ||
            descriptor->argumentCount == 0 ||
            descriptor->argumentCount >
                LC32_GUEST_BLOCK_CALLBACK_MAX_ARGUMENTS ||
            Dynarmic_guest_thread_is_registered()) {
        return false;
    }
    return SubmitGuestCallback(*descriptor, GuestCallbackClass::System);
}

bool Dynarmic_submit_guest_audio_callback(
        const LC32GuestBlockCallbackDescriptor *descriptor) {
    if(descriptor == nullptr ||
            descriptor->kind !=
                LC32GuestBlockCallbackKindFunction ||
            descriptor->resultKind !=
                LC32GuestBlockValueVoid ||
            descriptor->argumentCount == 0 ||
            descriptor->argumentCount >
                LC32_GUEST_BLOCK_CALLBACK_MAX_ARGUMENTS ||
            Dynarmic_guest_thread_is_registered()) {
        return false;
    }
    return SubmitGuestCallback(*descriptor, GuestCallbackClass::Audio);
}

bool Dynarmic_submit_guest_selector_callback(
        const LC32GuestBlockCallbackDescriptor *descriptor) {
    if(descriptor == nullptr ||
            descriptor->kind !=
                LC32GuestBlockCallbackKindSelector ||
            descriptor->guestBlock == 0 ||
            descriptor->guestInvoke == 0 ||
            descriptor->resultKind != LC32GuestBlockValueVoid ||
            descriptor->argumentCount >
                LC32_GUEST_BLOCK_CALLBACK_MAX_ARGUMENTS ||
            Dynarmic_guest_thread_is_registered()) {
        return false;
    }
    return SubmitGuestCallback(*descriptor, GuestCallbackClass::General);
}

bool Dynarmic_submit_guest_block_release(u32 guestBlock) {
    if(!guestBlock || Dynarmic_guest_thread_is_registered()) {
        return false;
    }
    LC32GuestBlockCallbackDescriptor descriptor = {};
    descriptor.kind = LC32GuestBlockCallbackKindRelease;
    descriptor.guestBlock = guestBlock;
    return SubmitGuestCallback(descriptor, GuestCallbackClass::System);
}

u32 LC32GuestCallbackExecutorSupported(
        u32 requestedVersion, u32, u32) {
    if(!NativeGuestThreadsEnabled() ||
            sharedHandle.guest_LC32InvokeGuestC == 0) {
        return 0;
    }
    {
        std::lock_guard<std::mutex> lifecycleLock(
            nativeLifecycleMutex);
        if(nativeLifecycleState !=
                NativeLifecycleState::Running ||
                nativeShutdownRequested.load(
                    std::memory_order_acquire)) {
            return 0;
        }
    }
    std::lock_guard<std::mutex> lock(
        guestCallbackExecutorMutex);
    if(guestCallbackExecutorState !=
            GuestCallbackExecutorState::Unavailable) {
        return 0;
    }
    guestCallbackExecutorProtocol =
        requestedVersion >= kGuestCallbackProtocolPool
            ? kGuestCallbackProtocolPool
            : kGuestCallbackProtocolLegacy;
    guestCallbackExecutorState =
        GuestCallbackExecutorState::Starting;
    return guestCallbackExecutorProtocol;
}

u32 LC32GuestCallbackExecutorCreationResult(
        u32 error, u32 isDynamicWorker, u32) {
    std::lock_guard<std::mutex> lock(
        guestCallbackExecutorMutex);
    if(isDynamicWorker != 0) {
        if(guestCallbackExecutorProtocol != kGuestCallbackProtocolPool) {
            return 0;
        }
        guestCallbackSpawnInFlight = false;
        if(error != 0) {
            if(guestCallbackUnregisteredWorkers > 0) {
                --guestCallbackUnregisteredWorkers;
            }
            guestCallbackSpawnBackoffUntil =
                std::chrono::steady_clock::now() +
                kGuestCallbackSpawnFailureBackoff;
            fprintf(stderr,
                "LC32: guest callback worker pthread_create failed: %u (%s)\n",
                error, strerror(static_cast<int>(error)));
            if(guestCallbackWorkers.empty() &&
                    guestCallbackUnregisteredWorkers == 0) {
                CancelQueuedGuestCallbacksLocked();
            }
        } else {
            guestCallbackSpawnBackoffUntil = {};
        }
        guestCallbackExecutorCondition.notify_all();
        return error == 0;
    }

    if(guestCallbackExecutorState !=
            GuestCallbackExecutorState::Starting) {
        return 0;
    }
    if(error != 0) {
        guestCallbackExecutorState =
            GuestCallbackExecutorState::Failed;
        fprintf(stderr,
            "LC32: guest callback executor pthread_create failed: %u (%s)\n",
            error, strerror(static_cast<int>(error)));
    }
    guestCallbackExecutorCondition.notify_all();
    return error == 0;
}

thread_local bool guestSingleStepping;
thread_local bool guestDeferredSVC;
std::vector<DebuggerSoftwareBreakpoint> debuggerSoftwareBreakpoints;
std::mutex guestSoftwareTracepointsMutex;
std::vector<GuestSoftwareTracepoint> guestSoftwareTracepoints;

int NormalizeGuestStopSignal(int signal) {
    if (signal <= 0 || signal >= NSIG) {
        return SIGABRT;
    }
    return signal;
}

void CommitGuestStopSignal(int signal, bool pending) {
    signal = NormalizeGuestStopSignal(signal);
    guestStopSignal.store(signal, std::memory_order_relaxed);
    if (!pending) {
        pendingGuestFatalSignal.store(0, std::memory_order_relaxed);
        reemitPendingGuestStop.store(false, std::memory_order_relaxed);
    } else {
        pendingGuestFatalSignal.store(signal, std::memory_order_relaxed);
    }
}

void RecordGuestStopSignal(int signal, bool pending) {
    signal = NormalizeGuestStopSignal(signal);
    if (NativeGuestThreadsEnabled() &&
            guestDebuggerEnabled.load(std::memory_order_acquire)) {
        currentGuestStopRequest = {
            .signal = signal,
            .pending = pending,
            .valid = true,
        };
        return;
    }
    CommitGuestStopSignal(signal, pending);
}

void ClearCurrentGuestStopRequest() {
    currentGuestStopRequest = {};
}

GuestStopRequest CurrentGuestStopRequestForReason(
        Dynarmic::HaltReason reason) {
    GuestStopRequest request = currentGuestStopRequest;
    if (request.valid) {
        return request;
    }

    const Dynarmic::HaltReason visibleReason =
        reason & ~(LC32HaltReasonDebuggerPause |
                   LC32HaltReasonThreadState);
    request.valid = true;
    if (Dynarmic::Has(
            visibleReason, LC32HaltReasonInterrupt)) {
        request.signal = SIGINT;
    } else if (Dynarmic::Has(
            visibleReason,
            Dynarmic::HaltReason::MemoryAbort)) {
        request.signal = SIGSEGV;
        request.pending = true;
    } else {
        request.signal = SIGTRAP;
    }
    return request;
}

bool ConsumePendingGuestStop() {
    if (!reemitPendingGuestStop.exchange(false, std::memory_order_relaxed)) {
        return false;
    }

    const int signal = pendingGuestFatalSignal.load(std::memory_order_relaxed);
    if (signal <= 0) {
        return false;
    }
    guestStopSignal.store(signal, std::memory_order_relaxed);
    return true;
}

void UpdateGuestStopSignalForHalt(Dynarmic::HaltReason reason) {
    const Dynarmic::HaltReason visibleReason =
        reason & ~(LC32HaltReasonDebuggerPause |
                   LC32HaltReasonThreadState);
    if (!visibleReason) {
        return;
    }
    if (Dynarmic::Has(
            visibleReason, LC32HaltReasonInterrupt)) {
        debuggerInterruptRequested.store(false, std::memory_order_release);
        RecordGuestStopSignal(SIGINT, false);
    } else if (Dynarmic::Has(
            visibleReason,
            Dynarmic::HaltReason::MemoryAbort)) {
        RecordGuestStopSignal(SIGSEGV, true);
    } else if (!Dynarmic::Has(
            visibleReason, LC32HaltReasonTrap)) {
        // A normal single-step or any non-fault emulator stop must not retain
        // the signal from an earlier fatal stop.
        RecordGuestStopSignal(SIGTRAP, false);
    }
}

int FindGuestMapping(u32 loadAddress) {
    for (int i = 0; i < guestMappingLen; ++i) {
        if (guestMappings[i].start == loadAddress) {
            return i;
        }
    }
    return -1;
}

void RemoveGuestMapping(u32 loadAddress) {
    std::lock_guard<std::mutex> lock(guestMappingMutex);
    const int index = FindGuestMapping(loadAddress);
    if (index < 0) {
        return;
    }

    free(const_cast<char *>(guestMappings[index].name));
    for (int i = index; i + 1 < guestMappingLen; ++i) {
        guestMappings[i] = guestMappings[i + 1];
    }
    guestMappings[--guestMappingLen] = {};
    ++guestMappingGeneration;
}

extern "C"
int return_with_carry(int result, bool carry) {
    threadHandle.cpsr->setCarry(carry);
    return carry ? errno : result;
}

extern "C"
bool LC32DebuggerActive() {
    return NativeDebuggerActive();
}

extern "C"
bool LC32DebuggerAllStopRequested() {
    return debuggerAllStopRequested.load(std::memory_order_acquire);
}

extern "C"
bool LC32DebuggerSessionUnwindRequested() {
    return debuggerSessionUnwindRequested.load(
        std::memory_order_acquire);
}

extern "C"
void LC32SetDebuggerStopRunLoopNotifier(
        void (*notifier)(void)) {
    debuggerStopRunLoopNotifier.store(
        notifier, std::memory_order_release);
}

extern "C"
int return_with_carry_direct(int result, bool carry) {
    threadHandle.cpsr->setCarry(carry);
    return result;
}

extern "C"
__attribute__((visibility("hidden")))
int syscallRetCarry(long syscall, ...);
__asm__(" \
.private_extern _syscallRetCarry \n \
_syscallRetCarry: \n \
    mov x16, x0 \n \
    ldp x0, x1, [sp] \n \
    ldp x2, x3, [sp, #0x10] \n \
    ldp x4, x5, [sp, #0x20] \n \
    ldr x6, [sp, #0x30] \n \
    svc #0x80 \n \
    mov x1, #0 \n \
    b.lo LcarryClear\n \
    mov x1, #1 \n \
LcarryClear: \n \
    b _return_with_carry_direct \n \
");
