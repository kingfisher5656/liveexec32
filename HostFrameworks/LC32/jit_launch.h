#pragma once

#include <array>
#include <atomic>
#include <chrono>
#include <cstddef>
#include <cstdint>
#include <string>

namespace LC32Launch {

using Clock = std::chrono::steady_clock;
void Begin(Clock::time_point start, const std::string& home,
           const std::string& identifier, const char* executable);
void Mark(const char* stage);
void EnterApplication();
void Frame(bool metal);

// Opt-in startup wall times across threads. Samples can nest (e.g. a file
// syscall within Run). Only completed calls before the cutoff are counted.
enum class Work : size_t {
    MainRun, WorkerRun, MainCompile, WorkerCompile, MainReplay, WorkerReplay,
    FileMetadata, FileRead, FileWrite, FileMap, Bridge, GL, Metal, Present, Count
};
extern std::atomic<bool> sampling;
inline bool Measuring() { return sampling.load(std::memory_order_relaxed); }
inline uint64_t SampleStart() {
    if (!Measuring()) return 0;
    return std::chrono::duration_cast<std::chrono::nanoseconds>(
        Clock::now().time_since_epoch()).count();
}
void Record(Work work, uint64_t start, size_t units = 1);
void RecordTranslation(uint64_t start, size_t processor, size_t replayed);
uint64_t EnterScope(Work work, const char* detail = nullptr);
void ExitScope(Work work, uint64_t start, size_t units = 1);

class Sample {
public:
    explicit Sample(Work work, const char* detail = nullptr)
        : work(work), start(Measuring() ? EnterScope(work, detail) : 0) {}
    Sample(const Sample&) = delete;
    Sample& operator=(const Sample&) = delete;
    void SetUnits(size_t value) { units = value; }
    ~Sample() {
        if (start) ExitScope(work, start, units);
    }
private:
    Work work;
    uint64_t start;
    size_t units = 1;
};

// The first 12 pthread slots are tracked separately. A single worker
// in the secondary tier is enough to retain the entire normal pool.
class History {
public:
    static constexpr size_t primary = 12;
    static constexpr unsigned trainingWindows = 12;
    static constexpr unsigned slabTrainingWindows = 3;  // 15s provisional slab save
    bool Open(const std::string& home, const std::string& identifier, const char* executable,
              bool allowAllGames = false);
    void Observe(size_t id, size_t bytes);
    void ObserveSlab(size_t activeMainMiB, size_t activeWorkerMiB, size_t peakMiB, bool exhausted);
    void Sample(bool rendered);  // single writer, once per five-second monitor tick
    size_t PthreadMiB(size_t id, size_t normal) const;
    size_t MainMiB() const;
    size_t SlabMainMiB() const;
    size_t SlabWorkerMiB() const;
    bool Trained() const { return trained; }
    bool SlabTrained() const { return slabTrained; }
    size_t SlabLearnedPeakMiB() const { return slabLaunch.peakMiB; }
    size_t SlabLearnedFloorMiB() const { return slabLaunch.minSlabMiB; }

private:
    struct SlabRecord {
        uint16_t peakMiB = 0;
        uint16_t minSlabMiB = 0;
        uint8_t flags = 0;
        uint8_t reserved[3]{};
        bool operator==(const SlabRecord& o) const {
            return peakMiB == o.peakMiB && minSlabMiB == o.minSlabMiB && flags == o.flags;
        }
        bool operator!=(const SlabRecord& o) const { return !(*this == o); }
    };
    static constexpr uint8_t kSlabFlagExhausted = 1u << 0;
    static constexpr uint8_t kSlabFlagWorkerSlab = 1u << 1;

    using Peaks = std::array<uint8_t, primary + 2>;
    Peaks launch{};  // Immutable after Open. Cache plans never change mid-run.
    Peaks saved{};
    std::array<std::atomic<uint8_t>, primary + 2> observed{};
    std::string path;
    bool trained = false;
    unsigned windows = 0;

    SlabRecord slabLaunch{};  // Immutable after Open.
    SlabRecord slabSaved{};
    std::atomic<uint16_t> observedSlabPeakMiB{0};
    std::atomic<uint16_t> observedSlabFloorMiB{0};
    std::atomic<uint8_t> observedSlabFlags{0};
    std::string slabPath;
    bool slabTrained = false;
    unsigned slabWindows = 0;
};

bool Configure(bool debugger, bool eligible, bool allowAllGames = false);
bool Active();
bool CompactWorkers();
size_t PthreadMiB(size_t id, size_t normal);
size_t MainMiB();
size_t SlabMainMiB();
size_t SlabWorkerMiB();
void Observe(size_t id, size_t bytes);
void ObserveSlab(size_t activeMainMiB, size_t activeWorkerMiB, size_t peakMiB, bool exhausted);
void MonitorTick();

}  // namespace LC32Launch
