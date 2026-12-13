#include "jit_launch.h"

#include <algorithm>
#include <cerrno>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fcntl.h>
#include <iterator>
#include <mutex>
#include <pthread.h>
#include <sys/stat.h>
#include <unistd.h>
#include <unordered_map>
#include <utility>
#include <vector>

namespace LC32Launch {
std::atomic<bool> sampling{false};
namespace {
constexpr const char* names[] = {
    "main-run", "worker-run", "main-compile", "worker-compile", "main-replay", "worker-replay",
    "file-metadata", "file-read", "file-write", "mmap", "bridge", "gl", "metal", "present"
};
static_assert(std::size(names) == static_cast<size_t>(Work::Count));
struct Counter {
    uint64_t calls = 0, units = 0, elapsed = 0, beforeApp = 0;
};
struct MainFrame {
    Work work = Work::Count;
    const char* detail = nullptr;
};
std::array<Counter, std::size(names)> counters;
std::array<uint64_t, std::size(names)> mainExclTotal{};
std::array<uint64_t, std::size(names)> mainExclApp{};
std::array<MainFrame, 64> mainStack{};
size_t mainDepth = 0;
size_t mainOverflow = 0;
uint64_t mainLastTs = 0;
uint64_t mainAppStartTs = 0;
uint64_t mainUnattributedApp = 0;
bool mainInApp = false;
std::unordered_map<const char*, std::pair<uint64_t, uint64_t>> mainSelectorsApp;
std::mutex sampleLock;
unsigned profileTicks = 0;

uint64_t NowNs() {
    return std::chrono::duration_cast<std::chrono::nanoseconds>(
        Clock::now().time_since_epoch()).count();
}

void AdvanceMainLocked(uint64_t now) {
    if (mainLastTs != 0 && now > mainLastTs) {
        const uint64_t dt = now - mainLastTs;
        if (mainDepth > 0) {
            const auto& top = mainStack[mainDepth - 1];
            const size_t idx = static_cast<size_t>(top.work);
            mainExclTotal[idx] += dt;
            if (mainInApp) {
                mainExclApp[idx] += dt;
                if (top.detail) mainSelectorsApp[top.detail].second += dt;
            }
        } else if (mainInApp) {
            mainUnattributedApp += dt;
        }
    }
    if (now > mainLastTs) mainLastTs = now;
}

void FinishSamples(const char* reason) {
    if (!sampling.exchange(false, std::memory_order_relaxed)) return;
    // Exclude in-flight operations without holding the lock during logging.
    std::array<Counter, std::size(names)> totals;
    std::array<uint64_t, std::size(names)> exclApp{};
    uint64_t unattrApp = 0;
    uint64_t appSpanNs = 0;
    bool hadApp = false;
    std::vector<std::tuple<uint64_t, uint64_t, const char*>> topSelectors;
    {
        std::lock_guard lock(sampleLock);
        const uint64_t now = NowNs();
        if (mainInApp) {
            AdvanceMainLocked(now);
            hadApp = true;
            appSpanNs = now > mainAppStartTs ? now - mainAppStartTs : 0;
        }
        totals = counters;
        exclApp = mainExclApp;
        unattrApp = mainUnattributedApp;
        topSelectors.reserve(mainSelectorsApp.size());
        for (const auto& [name, stats] : mainSelectorsApp) {
            if (stats.second > 0) topSelectors.emplace_back(stats.second, stats.first, name);
        }
    }
    fprintf(stderr, "LC32LAUNCH profile end=%s\n", reason);
    for (size_t i = 0; i < totals.size(); ++i) {
        const auto& total = totals[i];
        fprintf(stderr, "LC32LAUNCH work=%s calls=%llu units=%llu total=%.3f ms beforeApp=%.3f ms\n",
                names[i], static_cast<unsigned long long>(total.calls),
                static_cast<unsigned long long>(total.units), total.elapsed / 1e6, total.beforeApp / 1e6);
    }
    if (hadApp) {
        fprintf(stderr,
                "LC32LAUNCH main-excl app=%.2f ms unattributed=%.2f ms guest=%.2f ms "
                "compile=%.2f ms replay=%.2f ms bridge=%.2f ms fileMeta=%.2f ms "
                "fileRead=%.2f ms fileWrite=%.2f ms mmap=%.2f ms gl=%.2f ms metal=%.2f ms present=%.2f ms\n",
                appSpanNs / 1e6, unattrApp / 1e6,
                exclApp[static_cast<size_t>(Work::MainRun)] / 1e6,
                exclApp[static_cast<size_t>(Work::MainCompile)] / 1e6,
                exclApp[static_cast<size_t>(Work::MainReplay)] / 1e6,
                exclApp[static_cast<size_t>(Work::Bridge)] / 1e6,
                exclApp[static_cast<size_t>(Work::FileMetadata)] / 1e6,
                exclApp[static_cast<size_t>(Work::FileRead)] / 1e6,
                exclApp[static_cast<size_t>(Work::FileWrite)] / 1e6,
                exclApp[static_cast<size_t>(Work::FileMap)] / 1e6,
                exclApp[static_cast<size_t>(Work::GL)] / 1e6,
                exclApp[static_cast<size_t>(Work::Metal)] / 1e6,
                exclApp[static_cast<size_t>(Work::Present)] / 1e6);
        std::sort(topSelectors.begin(), topSelectors.end(),
                  [](const auto& a, const auto& b) { return std::get<0>(a) > std::get<0>(b); });
        const size_t limit = std::min<size_t>(topSelectors.size(), 10);
        for (size_t i = 0; i < limit; ++i) {
            fprintf(stderr, "LC32LAUNCH main-sel name=%s calls=%llu excl=%.2f ms\n",
                    std::get<2>(topSelectors[i]),
                    static_cast<unsigned long long>(std::get<1>(topSelectors[i])),
                    std::get<0>(topSelectors[i]) / 1e6);
        }
    }
}

History history;
Clock::time_point origin;
std::string guestHome, bundle, binary;
bool active = false;
bool compact = false;
bool timing = false;
std::atomic<bool> rendered{false};
std::atomic<bool> firstFrame{true};

// This sizing profile contains no paths or code. It is independent of
// the optional translation snapshot and changes on binary replacement.
uint64_t Hash(const void* data, size_t count, uint64_t seed = 14695981039346656037ULL) {
    const auto* bytes = static_cast<const uint8_t*>(data);
    for (size_t i = 0; i < count; ++i)
        seed = (seed ^ bytes[i]) * 1099511628211ULL;
    return seed;
}

bool EligibleGame(const std::string& identifier) {
    return !identifier.empty() && identifier != "com.gameloft.Asphalt7" &&
        identifier != "com.squareenix.dxm" && identifier != "com.epicgames.ZenGarden";
}
}  // namespace

uint64_t EnterScope(Work work, const char* detail) {
    if (!Measuring()) return 0;
    const uint64_t now = NowNs();
    if (pthread_main_np() != 0) {
        std::lock_guard lock(sampleLock);
        if (!Measuring()) return 0;
        AdvanceMainLocked(now);
        if (mainDepth < mainStack.size()) {
            mainStack[mainDepth++] = {work, detail};
        } else {
            ++mainOverflow;
        }
        if (mainInApp && detail) {
            ++mainSelectorsApp[detail].first;
        }
    }
    return now;
}

void ExitScope(Work work, uint64_t start, size_t units) {
    const auto end = SampleStart();
    if (!start || !end) return;
    std::lock_guard lock(sampleLock);
    if (!Measuring()) return;
    if (pthread_main_np() != 0) {
        AdvanceMainLocked(end);
        if (mainOverflow > 0) --mainOverflow;
        else if (mainDepth > 0) --mainDepth;
    }
    auto& total = counters[static_cast<size_t>(work)];
    ++total.calls;
    total.units += units;
    total.elapsed += end - start;
}

void Record(Work work, uint64_t start, size_t units) {
    const auto end = SampleStart();
    if (!start || !end) return;
    // Lock only while profiling, never across guest code, file I/O or GL.
    std::lock_guard lock(sampleLock);
    if (!Measuring()) return;
    auto& total = counters[static_cast<size_t>(work)];
    ++total.calls;
    total.units += units;
    total.elapsed += end - start;
}

void RecordTranslation(uint64_t start, size_t processor, size_t replayed) {
    const auto end = SampleStart();
    if (!start || !end) return;
    const Work work = replayed
        ? (processor ? Work::WorkerReplay : Work::MainReplay)
        : (processor ? Work::WorkerCompile : Work::MainCompile);
    const size_t units = replayed ? replayed : 1;
    std::lock_guard lock(sampleLock);
    if (!Measuring()) return;
    if (processor == 0 && pthread_main_np() != 0) {
        if (start > mainLastTs) AdvanceMainLocked(start);
        const uint64_t base = std::max(start, mainLastTs);
        if (end > base) {
            const uint64_t dt = end - base;
            const size_t idx = static_cast<size_t>(work);
            mainExclTotal[idx] += dt;
            if (mainInApp) mainExclApp[idx] += dt;
            mainLastTs = end;
        }
    }
    auto& total = counters[static_cast<size_t>(work)];
    ++total.calls;
    total.units += units;
    total.elapsed += end - start;
}

void Begin(Clock::time_point start, const std::string& home,
           const std::string& identifier, const char* executable) {
    origin = start;
    const char* flag = getenv("LC32_LAUNCH_LOG");
    timing = !flag || strcmp(flag, "0") != 0;
    guestHome = home;
    bundle = identifier;
    binary = executable;
    const char* flagProfile = getenv("LC32_LAUNCH_PROFILE");
    sampling.store(timing && flagProfile && !strcmp(flagProfile, "1"), std::memory_order_relaxed);
    Mark("settings");
}

void Mark(const char* stage) {
    if (!timing) return;
    const double elapsed = std::chrono::duration<double, std::milli>(Clock::now() - origin).count();
    fprintf(stderr, "LC32LAUNCH %s t=%.2f ms\n", stage, elapsed);
}

void EnterApplication() {
    Mark("uiapplication-main");
    if (!Measuring()) return;
    std::lock_guard lock(sampleLock);
    if (Measuring()) {
        for (auto& counter : counters) counter.beforeApp = counter.elapsed;
        const uint64_t now = NowNs();
        AdvanceMainLocked(now);
        mainInApp = true;
        mainAppStartTs = now;
    }
}

void Frame(bool metal) {
    if (firstFrame.load(std::memory_order_relaxed) &&
            firstFrame.exchange(false, std::memory_order_relaxed)) {
        const char* stage = metal ? "first-metal-drawable-request" : "first-gl-present";
        Mark(stage);
        FinishSamples(stage);
    }
    if (active) rendered.store(true, std::memory_order_relaxed);
}

bool History::Open(const std::string& home, const std::string& identifier,
                   const char* executable, bool allowAllGames) {
    launch = {};
    saved = {};
    for (auto& p : observed) p.store(0, std::memory_order_relaxed);
    path.clear();
    trained = false;
    windows = 0;
    slabLaunch = {};
    slabSaved = {};
    observedSlabPeakMiB.store(0, std::memory_order_relaxed);
    observedSlabFloorMiB.store(0, std::memory_order_relaxed);
    observedSlabFlags.store(0, std::memory_order_relaxed);
    slabPath.clear();
    slabTrained = false;
    slabWindows = 0;

    if (home.size() < 2 || home.front() != '/' || identifier.empty() ||
        (!allowAllGames && !EligibleGame(identifier))) return false;
    struct stat st{};
    if (stat(executable, &st) != 0 || !S_ISREG(st.st_mode)) return false;
    const uint64_t stamp[] = {static_cast<uint64_t>(st.st_ino), static_cast<uint64_t>(st.st_size),
        static_cast<uint64_t>(st.st_mtimespec.tv_sec), static_cast<uint64_t>(st.st_mtimespec.tv_nsec)};
    const uint64_t key = Hash(stamp, sizeof(stamp), Hash(identifier.data(), identifier.size()));
    char name[64];
    snprintf(name, sizeof(name), "/LC32-JIT-v1-%016llx", static_cast<unsigned long long>(key));
    char slabName[64];
    snprintf(slabName, sizeof(slabName), "/LC32-JIT-Slab-v1-%016llx", static_cast<unsigned long long>(key));
    const std::string library = home + "/Library";
    if (lstat(library.c_str(), &st) != 0 || !S_ISDIR(st.st_mode)) return false;
    const std::string directory = library + "/Caches";
    if (lstat(directory.c_str(), &st) != 0) {
        if (errno != ENOENT || mkdir(directory.c_str(), 0700) != 0) return false;
    } else if (!S_ISDIR(st.st_mode)) {
        return false;
    }
    path = directory + name;
    slabPath = directory + slabName;
    // Accept only a complete, matching record. A missing or damaged profile
    // starts a new full-size training run.
    const int fd = open(path.c_str(), O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK);
    if (fd >= 0) {
        Peaks prior{};
        uint64_t checksum = 0;
        const bool valid = fstat(fd, &st) == 0 && S_ISREG(st.st_mode) &&
            st.st_size == static_cast<off_t>(prior.size() + sizeof(checksum)) &&
            read(fd, prior.data(), prior.size()) == static_cast<ssize_t>(prior.size()) &&
            read(fd, &checksum, sizeof(checksum)) == sizeof(checksum) &&
            checksum == Hash(prior.data(), prior.size()) && prior[0] > 0 &&
            *std::max_element(prior.begin(), prior.end()) <= 128;
        close(fd);
        if (valid) {
            launch = saved = prior;
            trained = true;
        }
    }
    const int sfd = open(slabPath.c_str(), O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK);
    if (sfd >= 0) {
        SlabRecord priorSlab{};
        uint64_t checksum = 0;
        const bool valid = fstat(sfd, &st) == 0 && S_ISREG(st.st_mode) &&
            st.st_size == static_cast<off_t>(sizeof(priorSlab) + sizeof(checksum)) &&
            read(sfd, &priorSlab, sizeof(priorSlab)) == static_cast<ssize_t>(sizeof(priorSlab)) &&
            read(sfd, &checksum, sizeof(checksum)) == sizeof(checksum) &&
            checksum == Hash(&priorSlab, sizeof(priorSlab)) &&
            priorSlab.peakMiB > 0 && priorSlab.peakMiB <= 512 &&
            priorSlab.minSlabMiB <= 128 &&
            (priorSlab.flags & ~(kSlabFlagExhausted | kSlabFlagWorkerSlab)) == 0 &&
            priorSlab.reserved[0] == 0 && priorSlab.reserved[1] == 0 && priorSlab.reserved[2] == 0;
        close(sfd);
        if (valid) {
            slabLaunch = slabSaved = priorSlab;
            slabTrained = true;
        }
    }
    return true;
}

void History::Observe(size_t id, size_t bytes) {
    // Called only at the first compilation and each new MiB high-water
    // mark. Never allocate, lock or write to disk on a guest thread.
    // The caller excludes dedicated workqueues.
    auto& peak = observed[std::min(id, primary + 1)];
    const uint8_t mib = static_cast<uint8_t>((bytes + 1048575) >> 20);
    uint8_t old = peak.load(std::memory_order_relaxed);
    while (old < mib && !peak.compare_exchange_weak(old, mib, std::memory_order_relaxed)) {}
}

void History::ObserveSlab(size_t activeMainMiB, size_t activeWorkerMiB, size_t peakMiB, bool exhausted) {
    const uint16_t clampedPeak = static_cast<uint16_t>(std::min<size_t>(peakMiB, 512));
    uint16_t oldPeak = observedSlabPeakMiB.load(std::memory_order_relaxed);
    while (oldPeak < clampedPeak &&
           !observedSlabPeakMiB.compare_exchange_weak(oldPeak, clampedPeak, std::memory_order_relaxed)) {}
    if (!exhausted) return;
    uint8_t addFlags = kSlabFlagExhausted;
    uint16_t nextFloor = 128;
    if (activeMainMiB < 48) nextFloor = 48;
    else if (activeMainMiB < 64) nextFloor = 64;
    else if (activeMainMiB < 96) nextFloor = 96;
    else if (activeMainMiB < 128) nextFloor = 128;
    else if (activeWorkerMiB == 0 && observed[0].load(std::memory_order_relaxed) > 64) {
        addFlags |= kSlabFlagWorkerSlab;
    }
    uint16_t oldFloor = observedSlabFloorMiB.load(std::memory_order_relaxed);
    while (oldFloor < nextFloor &&
           !observedSlabFloorMiB.compare_exchange_weak(oldFloor, nextFloor, std::memory_order_relaxed)) {}
    observedSlabFlags.fetch_or(addFlags, std::memory_order_relaxed);
}

void History::Sample(bool drew) {
    // 1. Slab sizing profile (15s provisional save, immediate promotion on exhaustion).
    if (!slabPath.empty()) {
        const uint16_t peak = observedSlabPeakMiB.load(std::memory_order_relaxed);
        const uint16_t floor = observedSlabFloorMiB.load(std::memory_order_relaxed);
        const uint8_t flags = observedSlabFlags.load(std::memory_order_relaxed);
        const bool hadObservation = (peak > 0 || floor > 0 || flags != 0);
        if (hadObservation) {
            if (!slabTrained && drew && slabWindows < slabTrainingWindows)
                ++slabWindows;
            const bool urgent = (flags & kSlabFlagExhausted) != 0;
            if (slabTrained || urgent || slabWindows >= slabTrainingWindows) {
                SlabRecord next = slabSaved;
                next.peakMiB = std::max(next.peakMiB, peak);
                next.minSlabMiB = std::max(next.minSlabMiB, floor);
                next.flags |= flags;
                if (next.peakMiB == 0 && next.minSlabMiB > 0)
                    next.peakMiB = next.minSlabMiB;
                if (next.peakMiB > 0 && next != slabSaved) {
                    const uint64_t checksum = Hash(&next, sizeof(next));
                    std::string temp = slabPath + ".XXXXXX";
                    const int fd = mkstemp(temp.data());
                    bool ok = false;
                    if (fd >= 0) {
                        const bool wrote =
                            write(fd, &next, sizeof(next)) == static_cast<ssize_t>(sizeof(next)) &&
                            write(fd, &checksum, sizeof(checksum)) == sizeof(checksum);
                        ok = close(fd) == 0 && wrote && rename(temp.c_str(), slabPath.c_str()) == 0;
                        if (!ok) unlink(temp.c_str());
                    }
                    if (!ok) {
                        fprintf(stderr, "LC32LAUNCH slab-profile write failed, slab tracking stopped\n");
                        slabPath.clear();
                    } else {
                        if (timing)
                            fprintf(stderr,
                                "LC32LAUNCH slab-profile saved peak=%u MiB floor=%u MiB workerSlab=%d\n",
                                unsigned(next.peakMiB), unsigned(next.minSlabMiB),
                                (next.flags & kSlabFlagWorkerSlab) ? 1 : 0);
                        slabSaved = next;
                    }
                }
            }
        }
    }

    // 2. Legacy per-JIT profile (60s training window).
    if (path.empty()) return;
    if (!trained && windows < trainingWindows) {
        if (drew) ++windows;
        if (windows < trainingWindows) return;
    }
    Peaks next = saved;
    for (size_t i = 0; i < next.size(); ++i)
        next[i] = std::max(next[i], observed[i].load(std::memory_order_relaxed));
    if (!next[0] || next == saved) return;

    const uint64_t checksum = Hash(next.data(), next.size());
    std::string temp = path + ".XXXXXX";
    const int fd = mkstemp(temp.data());
    bool ok = false;
    if (fd >= 0) {
        const bool wrote = write(fd, next.data(), next.size()) == static_cast<ssize_t>(next.size()) &&
            write(fd, &checksum, sizeof(checksum)) == sizeof(checksum);
        ok = close(fd) == 0 && wrote && rename(temp.c_str(), path.c_str()) == 0;
        if (!ok) unlink(temp.c_str());
    }
    if (!ok) {
        fprintf(stderr, "LC32LAUNCH profile write failed, tracking stopped\n");
        path.clear();
        return;
    }
    if (timing && (!saved[0] || (!saved.back() && next.back()) || (saved[0] <= 62 && next[0] > 62)))
        fprintf(stderr, "LC32LAUNCH profile saved mainPeak=%u MiB secondary=%d\n",
            unsigned(next[0]), next.back() != 0);
    saved = next;
}

size_t History::PthreadMiB(size_t id, size_t normal) const {
    // Never remove a prepared slot. Retain four full primary slots even if
    // thread creation order changes. Allow two MiB of growth above rounded
    // usage for the other primary slots. Sizes here include the standard
    // two MiB reserve. Compact workers trim it at allocation time.
    if (!trained || launch.back() || id <= 4 || id > 32) return normal;
    if (id <= primary)
        return std::min(normal, std::max<size_t>(5, launch[id] + 4));
    // Four secondary slots stay at 6 MiB to absorb late loader threads.
    // Even a never-used high ID gets 1 MiB usable before requesting growth.
    return id <= primary + 4 ? normal : std::min<size_t>(normal, 3);
}

size_t History::MainMiB() const {
    // Growing a 64 MiB main JIT throws away its compiled blocks and prepares
    // another 128 MiB. Skip the smaller allocation when it filled previously.
    return launch[0] > 62 ? 128 : 64;
}

static size_t TierForSlabPeakMiB(size_t peakMiB) {
    if (peakMiB <= 16) return 32;  // 128 ch (24 reserved -> 26 MiB non-initial)
    if (peakMiB <= 28) return 48;  // 192 ch (32 reserved -> 40 MiB non-initial)
    if (peakMiB <= 40) return 64;  // 256 ch (32 reserved -> 56 MiB non-initial)
    if (peakMiB <= 72) return 96;  // 384 ch (32 reserved -> 88 MiB non-initial)
    return 128;                    // 512 ch
}

size_t History::SlabMainMiB() const {
    if (slabTrained) {
        const size_t tier = TierForSlabPeakMiB(slabLaunch.peakMiB);
        const size_t floor = std::min<size_t>(128, slabLaunch.minSlabMiB);
        return std::min<size_t>(128, std::max(tier, floor));
    }
    // Before the first 15s slab profile is recorded, stay at 96 MiB
    // (or 128 MiB if legacy history already observed >64 MiB main code).
    if (trained && launch[0] > 64) return 128;
    return 96;
}

size_t History::SlabWorkerMiB() const {
    // Only split off a dedicated 64 MiB worker slab for BioShock-class titles
    // where main alone exceeds 64 MiB. Worker-heavy titles (e.g. Zen Garden,
    // where main uses ~12 MiB and one worker needs >64 MiB) get higher per-
    // worker capacity (96 MiB) by staying on the unified 128 MiB slab.
    if (slabTrained && (slabLaunch.flags & kSlabFlagWorkerSlab)) return 64;
    return (trained && launch[0] > 64) ? 64 : 0;
}

bool Configure(bool debugger, bool eligible, bool allowAllGames) {
    const char* flag = getenv("LC32_JIT_ADAPTIVE");
    // Explicit opt-in on non-device test hosts also requires forced growing
    // caches, dual mapping and workqueue partitioning at the call site.
    active = eligible && (flag ? strcmp(flag, "1") == 0 : debugger) &&
        history.Open(guestHome, bundle, binary.c_str(), allowAllGames);
    const char* workers = getenv("LC32_JIT_COMPACT");
    compact = active && (!workers || strcmp(workers, "1") == 0);
    if (active && timing) {
        if (history.SlabTrained()) {
            fprintf(stderr,
                "LC32LAUNCH adaptive=%s main=%zu MiB compact=%d slabProfile=learned(peak=%zuMiB,floor=%zuMiB)\n",
                history.Trained() ? "learned" : "training", history.MainMiB(), compact,
                history.SlabLearnedPeakMiB(), history.SlabLearnedFloorMiB());
        } else {
            fprintf(stderr, "LC32LAUNCH adaptive=%s main=%zu MiB compact=%d slabProfile=training\n",
                history.Trained() ? "learned" : "training", history.MainMiB(), compact);
        }
    }
    return active;
}

bool Active() { return active; }
bool CompactWorkers() { return compact; }
size_t PthreadMiB(size_t id, size_t normal) { return history.PthreadMiB(id, normal); }
size_t MainMiB() { return history.MainMiB(); }
size_t SlabMainMiB() { return active ? history.SlabMainMiB() : 96; }
size_t SlabWorkerMiB() { return active ? history.SlabWorkerMiB() : 0; }
void Observe(size_t id, size_t bytes) { history.Observe(id, bytes); }
void ObserveSlab(size_t activeMainMiB, size_t activeWorkerMiB, size_t peakMiB, bool exhausted) {
    if (active) history.ObserveSlab(activeMainMiB, activeWorkerMiB, peakMiB, exhausted);
}
void MonitorTick() {
    if (Measuring() && ++profileTicks >= 3) FinishSamples("timeout");
    if (active) history.Sample(rendered.exchange(false, std::memory_order_relaxed));
}

}  // namespace LC32Launch
