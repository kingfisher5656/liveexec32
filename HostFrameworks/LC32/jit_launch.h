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
void Frame(bool metal);

// The first 12 pthread slots are tracked separately. A single worker
// in the secondary tier is enough to retain the entire normal pool.
class History {
public:
    static constexpr size_t primary = 12;
    static constexpr unsigned trainingWindows = 12;
    bool Open(const std::string& home, const std::string& identifier, const char* executable);
    void Observe(size_t id, size_t bytes);
    void Sample(bool rendered);  // single writer, once per five-second monitor tick
    size_t PthreadMiB(size_t id, size_t normal) const;
    size_t MainMiB() const;
    bool Trained() const { return trained; }

private:
    using Peaks = std::array<uint8_t, primary + 2>;
    Peaks launch{};  // Immutable after Open. Cache plans never change mid-run.
    Peaks saved{};
    std::array<std::atomic<uint8_t>, primary + 2> observed{};
    std::string path;
    bool trained = false;
    unsigned windows = 0;
};

bool Configure(bool debugger, bool eligible);
bool Active();
bool CompactWorkers();
size_t PthreadMiB(size_t id, size_t normal);
size_t MainMiB();
void Observe(size_t id, size_t bytes);
void MonitorTick();

}  // namespace LC32Launch
