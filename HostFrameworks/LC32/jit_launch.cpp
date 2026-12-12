#include "jit_launch.h"

#include <algorithm>
#include <cerrno>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fcntl.h>
#include <iterator>
#include <mutex>
#include <sys/stat.h>
#include <unistd.h>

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
std::array<Counter, std::size(names)> counters;
std::mutex sampleLock;
unsigned profileTicks = 0;

void FinishSamples(const char* reason) {
    if (!sampling.exchange(false, std::memory_order_relaxed)) return;
    // Exclude in-flight operations without holding the lock during logging.
    const auto totals = [] {
        std::lock_guard lock(sampleLock);
        return counters;
    }();
    fprintf(stderr, "LC32LAUNCH profile end=%s\n", reason);
    for (size_t i = 0; i < totals.size(); ++i) {
        const auto& total = totals[i];
        fprintf(stderr, "LC32LAUNCH work=%s calls=%llu units=%llu total=%.3f ms beforeApp=%.3f ms\n",
                names[i], static_cast<unsigned long long>(total.calls),
                static_cast<unsigned long long>(total.units), total.elapsed / 1e6, total.beforeApp / 1e6);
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
    if (replayed)
        Record(processor ? Work::WorkerReplay : Work::MainReplay, start, replayed);
    else
        Record(processor ? Work::WorkerCompile : Work::MainCompile, start);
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
                   const char* executable) {
    if (home.size() < 2 || home.front() != '/' || !EligibleGame(identifier)) return false;
    struct stat st{};
    if (stat(executable, &st) != 0 || !S_ISREG(st.st_mode)) return false;
    const uint64_t stamp[] = {static_cast<uint64_t>(st.st_ino), static_cast<uint64_t>(st.st_size),
        static_cast<uint64_t>(st.st_mtimespec.tv_sec), static_cast<uint64_t>(st.st_mtimespec.tv_nsec)};
    const uint64_t key = Hash(stamp, sizeof(stamp), Hash(identifier.data(), identifier.size()));
    char name[64];
    snprintf(name, sizeof(name), "/LC32-JIT-v1-%016llx", static_cast<unsigned long long>(key));
    const std::string library = home + "/Library";
    if (lstat(library.c_str(), &st) != 0 || !S_ISDIR(st.st_mode)) return false;
    const std::string directory = library + "/Caches";
    if (lstat(directory.c_str(), &st) != 0) {
        if (errno != ENOENT || mkdir(directory.c_str(), 0700) != 0) return false;
    } else if (!S_ISDIR(st.st_mode)) {
        return false;
    }
    path = directory + name;
    // Accept only a complete, matching record. A missing or damaged profile
    // starts a new full-size training run.
    const int fd = open(path.c_str(), O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK);
    if (fd < 0) return true;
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

void History::Sample(bool drew) {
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

bool Configure(bool debugger, bool eligible) {
    const char* flag = getenv("LC32_JIT_ADAPTIVE");
    // Explicit opt-in on non-device test hosts also requires forced growing
    // caches, dual mapping and workqueue partitioning at the call site.
    active = eligible && (flag ? strcmp(flag, "1") == 0 : debugger) &&
        history.Open(guestHome, bundle, binary.c_str());
    const char* workers = getenv("LC32_JIT_COMPACT");
    compact = active && (!workers || strcmp(workers, "1") == 0);
    if (active && timing)
        fprintf(stderr, "LC32LAUNCH adaptive=%s main=%zu MiB compact=%d\n",
            history.Trained() ? "learned" : "training", history.MainMiB(), compact);
    return active;
}

bool Active() { return active; }
bool CompactWorkers() { return compact; }
size_t PthreadMiB(size_t id, size_t normal) { return history.PthreadMiB(id, normal); }
size_t MainMiB() { return history.MainMiB(); }
void Observe(size_t id, size_t bytes) { history.Observe(id, bytes); }
void MonitorTick() {
    if (Measuring() && ++profileTicks >= 3) FinishSamples("timeout");
    if (active) history.Sample(rendered.exchange(false, std::memory_order_relaxed));
}

}  // namespace LC32Launch
