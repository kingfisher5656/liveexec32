#include "jit_launch.h"

#include <cassert>
#include <cstdio>
#include <cstdlib>
#include <filesystem>
#include <fstream>
#include <thread>
#include <unistd.h>

using LC32Launch::History;
namespace fs = std::filesystem;
constexpr size_t MiB = 1 << 20;

int main() {
    char scratch[] = "/tmp/lc32-jit-launch.XXXXXX";
    assert(mkdtemp(scratch));
    const fs::path root(scratch);
    const auto cache = root / "Library/Caches";
    const auto game = root / "game";
    std::ofstream(game) << "guest";
    const auto open = [&](History& h, const char* id = "example.game") {
        return h.Open(root.string(), id, game.c_str());
    };
    History missing;
    assert(!open(missing));
    fs::create_directory(root / "Library");
    for (const auto id : {"", "com.gameloft.Asphalt7", "com.squareenix.dxm", "com.epicgames.ZenGarden"}) {
        History excluded;
        assert(!open(excluded, id));
    }
    History first;
    assert(open(first) && !first.Trained());
    assert(first.MainMiB() == 64 && first.PthreadMiB(32, 6) == 6);
    first.Observe(0, 16 * MiB);
    assert(fs::is_directory(cache));
    first.Observe(5, MiB + 1);
    first.Observe(7, 3 * MiB);
    for (unsigned i = 0; i < 50; ++i) first.Sample(false);
    for (unsigned i = 1; i < History::trainingWindows; ++i) first.Sample(true);
    assert(fs::is_empty(cache));
    first.Sample(true);
    assert(!first.Trained() && first.PthreadMiB(32, 6) == 6);
    History second;
    assert(open(second) && second.Trained());
    assert(second.MainMiB() == 64);
    assert(second.PthreadMiB(1, 8) == 8);
    assert(second.PthreadMiB(5, 8) == 6);
    assert(second.PthreadMiB(6, 8) == 5);
    assert(second.PthreadMiB(7, 8) == 7);
    assert(second.PthreadMiB(16, 6) == 6);
    assert(second.PthreadMiB(17, 6) == 3);
    assert(second.PthreadMiB(32, 6) == 3);
    assert(second.PthreadMiB(33, 6) == 6);
    History other;
    assert(open(other, "different") && !other.Trained());
    std::thread late([&] { second.Observe(17, 1); });
    second.Observe(0, 62 * MiB + 1);
    second.Observe(0, 5 * MiB);
    late.join();
    second.Sample(false);
    History third;
    assert(open(third) && third.Trained());
    assert(third.MainMiB() == 128);
    assert(third.PthreadMiB(17, 6) == 6 && third.PthreadMiB(6, 8) == 8);
    const auto record = fs::directory_iterator(cache)->path();
    std::ofstream(record) << "invalid";
    History broken;
    assert(open(broken) && !broken.Trained());
    broken.Observe(0, MiB);
    for (unsigned i = 0; i < History::trainingWindows; ++i) broken.Sample(true);
    History fixed;
    assert(open(fixed) && fixed.Trained());
    std::ofstream(game, std::ios::app) << "update";
    History updated;
    assert(open(updated) && !updated.Trained());
    setenv("LC32_LAUNCH_LOG", "0", 1);
    unsetenv("LC32_JIT_ADAPTIVE");
    unsetenv("LC32_JIT_COMPACT");
    LC32Launch::Begin(LC32Launch::Clock::now(), root.string(), "example.game", game.c_str());
    assert(!LC32Launch::Configure(false, true) && !LC32Launch::CompactWorkers());
    assert(LC32Launch::Configure(true, true) && LC32Launch::CompactWorkers());
    setenv("LC32_JIT_COMPACT", "0", 1);
    assert(LC32Launch::Configure(true, true) && !LC32Launch::CompactWorkers());
    setenv("LC32_JIT_COMPACT", "1", 1);
    assert(!LC32Launch::Configure(true, false) && !LC32Launch::CompactWorkers());
    setenv("LC32_JIT_ADAPTIVE", "0", 1);
    assert(!LC32Launch::Configure(true, true) && !LC32Launch::CompactWorkers());
    fs::remove_all(root);
    puts("JIT launch policy and persistence PASS");
}
