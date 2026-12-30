#include "lc32_profile.h"
#include <malloc/malloc.h>
#include <mach/mach.h>

#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/resource.h>
#include <unistd.h>

#include <algorithm>
#include <dlfcn.h>
#include <objc/runtime.h>
#include <atomic>
#include <string>
#include <unordered_map>
#include <atomic>
#include <mutex>
#include <thread>
#include <vector>

int LC32ProfileActive = 0;
extern "C" uint64_t LC32GuestMappedBytesForProfile(void);
extern "C" void LC32_OpenGLES_ProfileReport(double seconds);
extern "C" void LC32_AudioToolbox_ProfileReport(double seconds);
extern "C" void LC32SlabStatsForProfile(void);
extern "C" void LC32RetiredGuestMemoryForProfile(uint64_t *count, uint64_t *bytes);
extern "C" void LC32DescribeGuestPageForProfile(uint32_t address, char *buffer, size_t size);
std::atomic<uint64_t> slowMisaligned{0}, slowCrossPage{0}, slowTotal{0}, slowFromJIT{0}, exclusiveWrites{0};
std::mutex slowCallerMutex;
std::unordered_map<const void *, uint64_t> slowCallers;

namespace {

constexpr int kFirstNumber = -200;
constexpr int kNumberCount = 1300; // -200 ... 1099 (mach traps, BSD, LC32 bridge)

struct ThreadStats {
    pthread_t thread;
    uint64_t threadId;
    bool mainThread;
    std::atomic<uint64_t> runTicks{0}, runs{0};
    std::atomic<uint64_t> svcInRunTicks{0}, svcOutRunTicks{0};
    std::atomic<uint64_t> waitInRunTicks{0}, waitOutRunTicks{0};
    std::atomic<uint64_t> glTicks{0}, glCalls{0};
    std::atomic<uint64_t> paceTicks{0}, presentTicks{0};
    std::atomic<uint64_t> compileTicks{0}, slowMemory{0};
    std::atomic<uint64_t> blocks{0}, codePeak{0}, codeSize{0};
    std::atomic<uint32_t> fpscr{0xffffffffu}; // last seen, none yet
    std::atomic<uint64_t> numberTicks[kNumberCount];
    std::atomic<uint64_t> numberCalls[kNumberCount];
    // Values at the previous report, so each report shows one window.
    uint64_t last[13] = {};
    struct HostCallStats { uint64_t ticks = 0, calls = 0; bool selector = false; };
    static constexpr size_t kFastHostCallSlots = 256;
    struct FastHostCallSlot {
        std::atomic<const void *> key{nullptr};
        std::atomic<uint8_t> selector{0};
        std::atomic<uint64_t> ticks{0};
        std::atomic<uint64_t> calls{0};
        uint64_t lastTicks = 0;
        uint64_t lastCalls = 0;
    };
    FastHostCallSlot fastHostCalls[kFastHostCallSlots];
    std::mutex hostCallMutex;
    std::unordered_map<const void *, HostCallStats> hostCalls; // overflow only; reset each report
    uint64_t lastNumberTicks[kNumberCount] = {};
    uint64_t lastNumberCalls[kNumberCount] = {};
    ThreadStats() {
        for(int i = 0; i < kNumberCount; i++) {
            numberTicks[i].store(0, std::memory_order_relaxed);
            numberCalls[i].store(0, std::memory_order_relaxed);
        }
    }
};

// Calls that block until something happens: time in them is waiting, not work.
bool IsBlockingCall(int number) {
    switch(number) {
        case 334: // __semwait_signal (sleep, usleep, nanosleep)
        case 305: // psynch_cvwait
        case 301: // psynch_mutexwait
        case 309: case 310: // psynch_rw_rdlock / wrlock
        case 93: case 407: // select, select_nocancel
        case 230: case 417: // poll, poll_nocancel
        case 363: case 369: case 374: // kevent, kevent64, kevent_qos
        case 368: // workq_kernreturn
        case -31: case -32: // mach_msg_trap, mach_msg_overwrite_trap
        case -36: case -37: case -38: case -39: // semaphore waits
        case -90: // mach_wait_until
        case 1017: // LC32GuestCallbackExecutorWait
        case LC32ProfileYieldSleepNumber:
            return true;
        default:
            return false;
    }
}

std::mutex registryMutex;
std::mutex slowPageMutex;              // slow-access page histogram
std::unordered_map<uint32_t, uint64_t> slowPages; // page | 1 for writes
struct SlowMutexWaitStats {
    uint64_t count = 0;
    uint64_t mainCount = 0;
    uint64_t totalTicks = 0;
    uint64_t maxTicks = 0;
};
std::mutex slowMutexWaitMutex;
std::unordered_map<uint32_t, SlowMutexWaitStats> slowMutexWaits;
std::vector<ThreadStats *> registry;
std::atomic<uint64_t> frames{0};
mach_timebase_info_data_t timebase;

ThreadStats *Current() {
    static thread_local ThreadStats *stats = nullptr;
    if(stats == nullptr) {
        stats = new ThreadStats();
        stats->thread = pthread_self();
        pthread_threadid_np(nullptr, &stats->threadId);
        stats->mainThread = pthread_main_np() != 0;
        std::lock_guard<std::mutex> lock(registryMutex);
        registry.push_back(stats);
    }
    return stats;
}

double Ms(uint64_t ticks) {
    return (double)ticks * timebase.numer / timebase.denom / 1e6;
}

void Add(std::atomic<uint64_t> &counter, uint64_t value) {
    counter.fetch_add(value, std::memory_order_relaxed);
}

/*
 * CPU time from the kernel for every thread of the process, ours and the
 * system's. The "busy" times below are wall time: a host call that waits (the
 * audio unit's pacing, the GPU) counts as busy there but costs no heat.
 */
void ReportCPU(double seconds) {
    struct Usage { uint64_t id; double ms; char name[64]; };
    static std::unordered_map<uint64_t, double> last;
    std::unordered_map<uint64_t, double> current;
    std::vector<Usage> threads;
    // The process total includes threads that have exited since.
    static double lastTotal = 0;
    struct rusage self = {};
    getrusage(RUSAGE_SELF, &self);
    const double total = (self.ru_utime.tv_sec + self.ru_stime.tv_sec) * 1e3 +
        (self.ru_utime.tv_usec + self.ru_stime.tv_usec) / 1e3;
    const double window = total - lastTotal;
    lastTotal = total;
    thread_act_array_t list = nullptr;
    mach_msg_type_number_t count = 0;
    if(task_threads(mach_task_self(), &list, &count) != KERN_SUCCESS) return;
    for(mach_msg_type_number_t i = 0; i < count; i++) {
        thread_identifier_info_data_t identity = {};
        thread_extended_info_data_t info = {};
        mach_msg_type_number_t size = THREAD_IDENTIFIER_INFO_COUNT;
        bool ok = thread_info(list[i], THREAD_IDENTIFIER_INFO,
            (thread_info_t)&identity, &size) == KERN_SUCCESS;
        size = THREAD_EXTENDED_INFO_COUNT;
        ok = ok && thread_info(list[i], THREAD_EXTENDED_INFO,
            (thread_info_t)&info, &size) == KERN_SUCCESS;
        mach_port_deallocate(mach_task_self(), list[i]);
        if(!ok) continue;
        // Nanoseconds, unlike what its header says for some systems.
        const double ms = (info.pth_user_time + info.pth_system_time) / 1e6;
        current[identity.thread_id] = ms;
        const auto before = last.find(identity.thread_id);
        Usage usage = {identity.thread_id,
            (ms - (before == last.end() ? 0 : before->second)) /
                (seconds > 0 ? seconds : 1), {}};
        strlcpy(usage.name, info.pth_name, sizeof(usage.name));
        threads.push_back(usage);
    }
    vm_deallocate(mach_task_self(), (vm_address_t)list, count * sizeof(*list));
    last.swap(current);
    if(seconds <= 0) return; // only the starting point
    std::sort(threads.begin(), threads.end(),
        [](const Usage &a, const Usage &b) { return a.ms > b.ms; });
    std::string text;
    for(size_t i = 0; i < threads.size() && i < 10 && threads[i].ms >= 1; i++) {
        char item[112];
        snprintf(item, sizeof(item), " %llu%s%s %.0f",
            (unsigned long long)threads[i].id, threads[i].name[0] ? ":" : "",
            threads[i].name, threads[i].ms);
        text += item;
    }
    // Energy the kernel charged to this process for CPU use, where it says.
    using Rusage = int (*)(int, int, void *);
    static const Rusage rusage = (Rusage)dlsym(RTLD_DEFAULT, "proc_pid_rusage");
    static uint64_t lastEnergy = 0;
    struct rusage_info_v6 usage = {};
    char energy[48] = "";
    if(rusage && rusage(getpid(), RUSAGE_INFO_V6, &usage) == 0 &&
            usage.ri_energy_nj) {
        if(lastEnergy) snprintf(energy, sizeof(energy), ", %.0f mW",
            (usage.ri_energy_nj - lastEnergy) / 1e6 / seconds);
        lastEnergy = usage.ri_energy_nj;
    }
    fprintf(stderr, "LC32PROF   cpu: %.0f ms/s in %u threads%s; most:%s\n",
        window / seconds, count, energy, text.c_str());
}

void Report(double seconds) {
    const uint64_t frameCount = frames.exchange(0, std::memory_order_relaxed);
    fprintf(stderr, "LC32PROF ---- %.1f s, %llu presents (%.1f fps); "
        "times are ms per second of wall time\n", seconds,
        (unsigned long long)frameCount, frameCount / seconds);
    ReportCPU(seconds);
    {
        // Memory: iOS kills the app at its footprint limit (4 GB on an
        // iPhone 14 Pro). Footprint minus malloc minus guest pages is mostly
        // GPU/driver memory and JIT code.
        task_vm_info_data_t vm = {};
        mach_msg_type_number_t vmCount = TASK_VM_INFO_COUNT;
        const double footprint =
            task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&vm,
                &vmCount) == KERN_SUCCESS ? vm.phys_footprint / 1048576.0 : 0;
        malloc_statistics_t mallocStats = {};
        malloc_zone_statistics(nullptr, &mallocStats);
        const bool ledgers = vmCount >= TASK_VM_INFO_REV5_COUNT;
        const double MB = 1048576.0;
        fprintf(stderr, "LC32PROF   memory: footprint %.0f MB, malloc in use "
            "%.0f MB, guest pages %.0f MB | graphics %.0f MB, media %.0f MB, "
            "internal %.0f MB, compressed %.0f MB, device %.0f MB, purgeable %.0f MB\n",
            footprint, mallocStats.size_in_use / MB,
            LC32GuestMappedBytesForProfile() / MB,
            ledgers ? (vm.ledger_tag_graphics_footprint +
                vm.ledger_tag_graphics_footprint_compressed) / MB : -1.0,
            ledgers ? (vm.ledger_tag_media_footprint +
                vm.ledger_tag_media_footprint_compressed) / MB : -1.0,
            vm.internal / MB, vm.compressed / MB,
            vm.device / MB, vm.ledger_purgeable_nonvolatile / MB);
        uint64_t retiredCount = 0, retiredBytes = 0;
        LC32RetiredGuestMemoryForProfile(&retiredCount, &retiredBytes);
        fprintf(stderr, "LC32PROF   unmapped guest memory awaiting release: "
            "%llu mappings, %.0f MB\n", (unsigned long long)retiredCount,
            retiredBytes / MB);
        LC32_OpenGLES_ProfileReport(seconds);
        LC32_AudioToolbox_ProfileReport(seconds);
        {
            std::vector<std::pair<uint32_t, SlowMutexWaitStats>> mutexWaits;
            {
                std::lock_guard<std::mutex> waitLock(slowMutexWaitMutex);
                mutexWaits.assign(slowMutexWaits.begin(), slowMutexWaits.end());
                slowMutexWaits.clear();
            }
            if(!mutexWaits.empty()) {
                std::sort(mutexWaits.begin(), mutexWaits.end(),
                    [](const auto &a, const auto &b) {
                        return a.second.totalTicks > b.second.totalTicks;
                    });
                std::string text = "LC32PROF   slow #301 mutex waits (>=5ms):";
                for(size_t i = 0; i < mutexWaits.size() && i < 6; ++i) {
                    char item[96];
                    snprintf(item, sizeof(item),
                        " 0x%08x %.1fms(max=%.1fms,n=%llu,main=%llu)",
                        mutexWaits[i].first,
                        Ms(mutexWaits[i].second.totalTicks),
                        Ms(mutexWaits[i].second.maxTicks),
                        (unsigned long long)mutexWaits[i].second.count,
                        (unsigned long long)mutexWaits[i].second.mainCount);
                    text += item;
                }
                fprintf(stderr, "%s\n", text.c_str());
            }
        }
    }
    std::lock_guard<std::mutex> lock(registryMutex);
    {
        // Each guest thread translates into its own code cache.
        struct CodeCache { uint64_t peak, size, blocks; bool mainThread; };
        std::vector<CodeCache> caches;
        for(ThreadStats *t : registry) {
            const uint64_t peak = t->codePeak.load();
            if(peak) caches.push_back({peak, t->codeSize.load(),
                t->blocks.load(), t->mainThread});
        }
        std::sort(caches.begin(), caches.end(),
            [](const CodeCache &a, const CodeCache &b) { return a.peak > b.peak; });
        std::string text;
        for(size_t i = 0; i < caches.size() && i < 24; i++) {
            char item[64];
            snprintf(item, sizeof(item), " %s%.1f/%.0f(%lluk)",
                caches[i].mainThread ? "main:" : "", caches[i].peak / 1048576.0,
                caches[i].size / 1048576.0,
                (unsigned long long)(caches[i].blocks / 1000));
            text += item;
        }
        fprintf(stderr, "LC32PROF   code caches, peak MB used/size (blocks "
            "translated):%s\n", text.c_str());
        LC32SlabStatsForProfile();
    }
    for(ThreadStats *t : registry) {
        uint64_t now[13] = {
            t->runTicks.load(), t->runs.load(), t->svcInRunTicks.load(),
            t->svcOutRunTicks.load(), t->glTicks.load(), t->glCalls.load(),
            t->paceTicks.load(), t->presentTicks.load(),
            t->compileTicks.load(), t->slowMemory.load(),
            t->waitInRunTicks.load(), t->waitOutRunTicks.load(), 0};
        uint64_t d[13];
        for(int i = 0; i < 13; i++) { d[i] = now[i] - t->last[i]; t->last[i] = now[i]; }
        auto rate = [&](int i) { return Ms(d[i]) / seconds; };
        // Present pacing sleeps to hold 60 fps: count it as waiting.
        const double waiting = rate(10) + rate(11) + rate(6);
        const double guest = rate(0) - rate(2) - rate(10) - rate(8);
        const double busy = guest + rate(8) + rate(2) + rate(3) - rate(6);
        // Skip threads that did almost no work in this window.
        if(busy < 20.0) {
            for(int i = 0; i < kNumberCount; i++) {
                t->lastNumberTicks[i] = t->numberTicks[i].load();
                t->lastNumberCalls[i] = t->numberCalls[i].load();
            }
            for(size_t i = 0; i < ThreadStats::kFastHostCallSlots; i++) {
                auto &slot = t->fastHostCalls[i];
                if(slot.key.load(std::memory_order_acquire) != nullptr) {
                    slot.lastTicks = slot.ticks.load(std::memory_order_relaxed);
                    slot.lastCalls = slot.calls.load(std::memory_order_relaxed);
                }
            }
            {
                std::lock_guard<std::mutex> callLock(t->hostCallMutex);
                t->hostCalls.clear();
            }
            continue;
        }
        char name[64] = {};
        pthread_getname_np(t->thread, name, sizeof(name));
        fprintf(stderr, "LC32PROF thread %llu%s%s%s: busy %.0f, waiting %.0f | "
            "guest code %.0f, compile %.0f, syscalls %.0f, host calls %.0f "
            "(GL %.0f in %.0f calls/s = %.0f per present; present %.0f, "
            "pacing %.0f) | run entries %.0f/s, slow memory %.0f/s, fpscr %08x\n",
            (unsigned long long)t->threadId, t->mainThread ? " main" : "",
            name[0] ? " " : "", name, busy, waiting,
            guest, rate(8), rate(2), rate(3), rate(4), d[5] / seconds,
            frameCount ? (double)d[5] / frameCount : 0.0,
            rate(7), rate(6), d[1] / seconds, d[9] / seconds,
            t->fpscr.load(std::memory_order_relaxed) & 0x07c00000u);
        struct Entry { int number; uint64_t ticks, calls; };
        std::vector<Entry> entries;
        for(int i = 0; i < kNumberCount; i++) {
            const uint64_t ticks = t->numberTicks[i].load();
            const uint64_t calls = t->numberCalls[i].load();
            const uint64_t dt = ticks - t->lastNumberTicks[i];
            const uint64_t dc = calls - t->lastNumberCalls[i];
            t->lastNumberTicks[i] = ticks;
            t->lastNumberCalls[i] = calls;
            if(dc) entries.push_back({i + kFirstNumber, dt, dc});
        }
        std::sort(entries.begin(), entries.end(),
            [](const Entry &a, const Entry &b) { return a.ticks > b.ticks; });
        {
            struct Call { const void *key; ThreadStats::HostCallStats stats; };
            std::vector<Call> calls;
            for(size_t i = 0; i < ThreadStats::kFastHostCallSlots; i++) {
                auto &slot = t->fastHostCalls[i];
                const void *key = slot.key.load(std::memory_order_acquire);
                if(key == nullptr) continue;
                const uint64_t ticks = slot.ticks.load(std::memory_order_relaxed);
                const uint64_t count = slot.calls.load(std::memory_order_relaxed);
                const uint64_t dt = ticks - slot.lastTicks;
                const uint64_t dc = count - slot.lastCalls;
                slot.lastTicks = ticks;
                slot.lastCalls = count;
                if(dc) {
                    calls.push_back({key, {dt, dc, slot.selector.load(std::memory_order_relaxed) != 0}});
                }
            }
            {
                std::lock_guard<std::mutex> callLock(t->hostCallMutex);
                for(auto &entry : t->hostCalls) calls.push_back({entry.first, entry.second});
                t->hostCalls.clear();
            }
            auto formatCalls = [&](const char *prefix) {
                std::string text = prefix;
                for(size_t i = 0; i < calls.size() && i < 6; i++) {
                    std::string label;
                    if(calls[i].stats.selector) {
                        label = std::string("-") + sel_getName((SEL)calls[i].key);
                    } else {
                        Dl_info info = {};
                        if(dladdr(calls[i].key, &info) && info.dli_sname) label = info.dli_sname;
                        else { char hex[32]; snprintf(hex, sizeof(hex), "%p", calls[i].key); label = hex; }
                    }
                    char item[256];
                    snprintf(item, sizeof(item), " %s %.0fms/%.0f", label.c_str(),
                        Ms(calls[i].stats.ticks) / seconds, calls[i].stats.calls / seconds);
                    text += item;
                }
                fprintf(stderr, "%s\n", text.c_str());
            };
            if(!calls.empty()) {
                std::sort(calls.begin(), calls.end(), [](const Call &a, const Call &b) {
                    return a.stats.ticks > b.stats.ticks;
                });
                formatCalls("LC32PROF   top host calls:");
                std::sort(calls.begin(), calls.end(), [](const Call &a, const Call &b) {
                    return a.stats.calls > b.stats.calls;
                });
                formatCalls("LC32PROF   top host calls (by count):");
            }
        }
        char line[512];
        int used = snprintf(line, sizeof(line), "LC32PROF   top syscalls:");
        for(size_t i = 0; i < entries.size() && i < 6; i++) {
            used += snprintf(line + used, sizeof(line) - used,
                " #%d %.0fms/%.0f", entries[i].number,
                Ms(entries[i].ticks) / seconds, entries[i].calls / seconds);
            if(used >= (int)sizeof(line)) break;
        }
        fprintf(stderr, "%s\n", line);
    }
}

} // namespace

extern "C" void LC32ProfileInitialize(void) {
    const char *value = getenv("LC32_PROFILE");
    if(value == nullptr || value[0] == '\0' || value[0] == '0') return;
    mach_timebase_info(&timebase);
    LC32ProfileActive = 1;
    fprintf(stderr, "LC32: profiling enabled (LC32_PROFILE)\n");
    std::thread([] {
        pthread_setname_np("LC32Profile");
        ReportCPU(0);
        uint64_t last = mach_absolute_time();
        for(;;) {
            sleep(5);
            const uint64_t now = mach_absolute_time();
            Report(Ms(now - last) / 1000.0);
            std::vector<std::pair<uint32_t, uint64_t>> pages;
            {
                std::lock_guard<std::mutex> lock(slowPageMutex);
                pages.assign(slowPages.begin(), slowPages.end());
                slowPages.clear();
            }
            std::sort(pages.begin(), pages.end(), [](auto &a, auto &b) { return a.second > b.second; });
            const uint64_t total = slowTotal.exchange(0);
            fprintf(stderr, "LC32PROF   slow memory: %.0f/s (from JIT code %.0f/s), misaligned %.0f/s, "
                "crossing a page %.0f/s; exclusive stores %.0f/s; top pages (accesses/s):\n", total / 5.0,
                slowFromJIT.exchange(0) / 5.0,
                slowMisaligned.exchange(0) / 5.0, slowCrossPage.exchange(0) / 5.0,
                exclusiveWrites.exchange(0) / 5.0);
            {
                std::vector<std::pair<const void *, uint64_t>> callers;
                {
                    std::lock_guard<std::mutex> lock(slowCallerMutex);
                    callers.assign(slowCallers.begin(), slowCallers.end());
                    slowCallers.clear();
                }
                std::sort(callers.begin(), callers.end(), [](auto &a, auto &b) { return a.second > b.second; });
                for(size_t i = 0; i < callers.size() && i < 6; i++) {
                    Dl_info info = {};
                    const char *name = dladdr(callers[i].first, &info) && info.dli_sname ? info.dli_sname : "?";
                    fprintf(stderr, "LC32PROF     host caller %s+0x%lx %.0f/s\n", name,
                        info.dli_saddr ? (long)((const char *)callers[i].first - (const char *)info.dli_saddr) : 0L,
                        callers[i].second / 5.0);
                }
            }
            for(size_t i = 0; i < pages.size() && i < 8; i++) {
                char state[96];
                LC32DescribeGuestPageForProfile(pages[i].first & ~1u, state, sizeof(state));
                fprintf(stderr, "LC32PROF     %08x %s %.0f  %s\n", pages[i].first & ~1u,
                    (pages[i].first & 1) ? "write" : "read", pages[i].second / 5.0, state);
            }
            last = now;
        }
    }).detach();
}

extern "C" void LC32ProfileAddRun(uint64_t ticks) {
    if(!LC32ProfileActive) return;
    ThreadStats *t = Current();
    Add(t->runTicks, ticks);
    Add(t->runs, 1);
}

extern "C" void LC32ProfileAddSVC(int number, int insideRun, uint64_t ticks) {
    if(!LC32ProfileActive) return;
    ThreadStats *t = Current();
    if(IsBlockingCall(number))
        Add(insideRun ? t->waitInRunTicks : t->waitOutRunTicks, ticks);
    else
        Add(insideRun ? t->svcInRunTicks : t->svcOutRunTicks, ticks);
    const int index = number - kFirstNumber;
    if(index >= 0 && index < kNumberCount) {
        Add(t->numberTicks[index], ticks);
        Add(t->numberCalls[index], 1);
    }
}

extern "C" void LC32ProfileAddGL(uint64_t ticks) {
    if(!LC32ProfileActive) return;
    ThreadStats *t = Current();
    Add(t->glTicks, ticks);
    Add(t->glCalls, 1);
}

extern "C" void LC32ProfileAddPresent(uint64_t paceTicks, uint64_t presentTicks) {
    if(!LC32ProfileActive) return;
    ThreadStats *t = Current();
    Add(t->paceTicks, paceTicks);
    Add(t->presentTicks, presentTicks);
    frames.fetch_add(1, std::memory_order_relaxed);
}


extern "C" void LC32ProfileAddSlowMemory(uint32_t address, int size, int write, int fromJIT, const void *caller) {
    if(!LC32ProfileActive) return;
    ThreadStats *t = Current();
    Add(t->slowMemory, 1);
    Add(slowTotal, 1);
    if(fromJIT) Add(slowFromJIT, 1);
    else if((t->slowMemory.load(std::memory_order_relaxed) & 15) == 0) {
        std::lock_guard<std::mutex> lock(slowCallerMutex);
        slowCallers[caller] += 16;
    }
    if(address & (size - 1)) Add(slowMisaligned, 1);
    if(((address & 0xfff) + size) > 0x1000) Add(slowCrossPage, 1);
    // Sample one access in 16 into the page histogram.
    if((t->slowMemory.load(std::memory_order_relaxed) & 15) == 0) {
        std::lock_guard<std::mutex> lock(slowPageMutex);
        slowPages[(address & ~0xfffu) | (write ? 1u : 0u)] += 16;
    }
}

extern "C" void LC32ProfileAddCompile(uint64_t ticks) {
    if(!LC32ProfileActive) return;
    Add(Current()->compileTicks, ticks);
}

extern "C" void LC32ProfileNoteCodeCache(uint64_t used, uint64_t size) {
    if(!LC32ProfileActive) return;
    ThreadStats *t = Current();
    Add(t->blocks, 1);
    if(used > t->codePeak.load(std::memory_order_relaxed))
        t->codePeak.store(used, std::memory_order_relaxed);
    t->codeSize.store(size, std::memory_order_relaxed);
}

extern "C" void LC32ProfileAddHostCall(const void *key, int isSelector, uint64_t ticks) {
    if(!LC32ProfileActive || key == nullptr) return;
    ThreadStats *t = Current();
    const uintptr_t h = (uintptr_t)key;
    const size_t base = ((h >> 3) ^ (h >> 11) ^ (h >> 19)) & (ThreadStats::kFastHostCallSlots - 1);
    // Single-writer per ThreadStats: plain load+add+store avoids mutexes and
    // atomic RMWs while the reporter reads monotonically increasing deltas.
    for(size_t probe = 0; probe < 8; probe++) {
        auto &slot = t->fastHostCalls[(base + probe) & (ThreadStats::kFastHostCallSlots - 1)];
        const void *slotKey = slot.key.load(std::memory_order_relaxed);
        if(slotKey == key) {
            slot.ticks.store(slot.ticks.load(std::memory_order_relaxed) + ticks, std::memory_order_relaxed);
            slot.calls.store(slot.calls.load(std::memory_order_relaxed) + 1, std::memory_order_relaxed);
            return;
        }
        if(slotKey == nullptr) {
            slot.selector.store(isSelector != 0 ? 1 : 0, std::memory_order_relaxed);
            slot.ticks.store(ticks, std::memory_order_relaxed);
            slot.calls.store(1, std::memory_order_relaxed);
            slot.key.store(key, std::memory_order_release);
            return;
        }
    }
    std::lock_guard<std::mutex> lock(t->hostCallMutex);
    auto &entry = t->hostCalls[key];
    entry.ticks += ticks;
    entry.calls += 1;
    entry.selector = isSelector != 0;
}

extern "C" void LC32ProfileNoteFpscr(uint32_t fpscr) {
    if(LC32ProfileActive) Current()->fpscr.store(fpscr, std::memory_order_relaxed);
}

extern "C" void LC32ProfileAddExclusiveWrite(void) {
    if(LC32ProfileActive) exclusiveWrites.fetch_add(1, std::memory_order_relaxed);
}

extern "C" void LC32ProfileNoteSlowMutexWait(uint32_t mutexAddress, uint64_t ticks) {
    if(!LC32ProfileActive || !mutexAddress || Ms(ticks) < 5.0) return;
    const bool isMain = pthread_main_np() != 0;
    std::lock_guard<std::mutex> lock(slowMutexWaitMutex);
    auto it = slowMutexWaits.find(mutexAddress);
    if(it == slowMutexWaits.end()) {
        if(slowMutexWaits.size() >= 32) return;
        it = slowMutexWaits.emplace(mutexAddress, SlowMutexWaitStats{}).first;
    }
    it->second.count += 1;
    if(isMain) it->second.mainCount += 1;
    it->second.totalTicks += ticks;
    if(ticks > it->second.maxTicks) it->second.maxTicks = ticks;
}
