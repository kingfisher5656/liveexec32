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
    assert(LC32Launch::SlabMainMiB() == 96 && LC32Launch::SlabWorkerMiB() == 0);

    // Adaptive CodeSlab sizing: 15s (3-window) provisional save, exact tiers,
    // immediate exhaustion promotion, and corrupt-record recovery.
    {
        const fs::path slabRoot = root / "slab";
        fs::create_directories(slabRoot / "Library");
        const auto slabGame = slabRoot / "slabgame";
        std::ofstream(slabGame) << "slab-guest";
        const auto openSlab = [&](History& h, const char* id = "com.example.slab") {
            return h.Open(slabRoot.string(), id, slabGame.c_str(), /*allowAllGames=*/true);
        };

        // Untrained defaults to 96 MiB / 0 worker slab.
        History s1;
        assert(openSlab(s1) && !s1.SlabTrained());
        assert(s1.SlabMainMiB() == 96 && s1.SlabWorkerMiB() == 0);
        // Light game (14 MiB peak) saves after 3 rendered windows (15s), not 2.
        s1.ObserveSlab(96, 0, 14, false);
        for (unsigned i = 0; i < 10; ++i) s1.Sample(false);
        for (unsigned i = 1; i < History::slabTrainingWindows; ++i) s1.Sample(true);
        History s1Early;
        assert(openSlab(s1Early) && !s1Early.SlabTrained());
        s1.Sample(true);
        // Immutable within launch s1; learned on launch s2 -> 32 MiB tier.
        assert(!s1.SlabTrained() && s1.SlabMainMiB() == 96);
        History s2;
        assert(openSlab(s2) && s2.SlabTrained());
        assert(s2.SlabMainMiB() == 32 && s2.SlabWorkerMiB() == 0);

        // Exhaustion on 32 MiB promotes immediately on a single Sample(false) -> 48 MiB.
        s2.ObserveSlab(32, 0, 15, true);
        s2.Sample(false);
        History s3;
        assert(openSlab(s3) && s3.SlabTrained());
        assert(s3.SlabMainMiB() == 48 && s3.SlabWorkerMiB() == 0);

        // Peak growth promotes monotonically across tiers: 24 -> 48, 37 -> 64, 63 -> 96, 89 -> 128.
        s3.ObserveSlab(48, 0, 24, false);
        s3.Sample(true);
        History s3b;
        assert(openSlab(s3b) && s3b.SlabMainMiB() == 48);

        s3b.ObserveSlab(48, 0, 37, false);
        s3b.Sample(true);
        History s4;
        assert(openSlab(s4) && s4.SlabMainMiB() == 64 && s4.SlabWorkerMiB() == 0);

        s4.ObserveSlab(64, 0, 63, false);
        s4.Sample(true);
        History s5;
        assert(openSlab(s5) && s5.SlabMainMiB() == 96 && s5.SlabWorkerMiB() == 0);

        s5.ObserveSlab(96, 0, 89, false);
        s5.Sample(true);
        History s6;
        assert(openSlab(s6) && s6.SlabMainMiB() == 128 && s6.SlabWorkerMiB() == 0);

        // Worker-heavy exhaustion at 128 MiB (main <= 64 MiB, e.g. Zen Garden)
        // stays on the unified 128 MiB slab so workers keep 96 MiB headroom.
        s6.Observe(0, 12 * MiB);
        s6.ObserveSlab(128, 0, 110, true);
        s6.Sample(false);
        History s6b;
        assert(openSlab(s6b) && s6b.SlabMainMiB() == 128 && s6b.SlabWorkerMiB() == 0);

        // Main-heavy exhaustion at 128 MiB (main > 64 MiB, e.g. BioShock)
        // promotes to +64 MiB dedicated worker slab.
        s6b.Observe(0, 70 * MiB);
        s6b.ObserveSlab(128, 0, 110, true);
        s6b.Sample(false);
        History s7;
        assert(openSlab(s7) && s7.SlabMainMiB() == 128 && s7.SlabWorkerMiB() == 64);

        // Corrupt slab record falls back safely to untrained 96 MiB.
        for (const auto& entry : fs::directory_iterator(slabRoot / "Library/Caches")) {
            if (entry.path().filename().string().rfind("LC32-JIT-Slab-v1-", 0) == 0) {
                std::ofstream(entry.path()) << "corrupt";
            }
        }
        History sCorrupt;
        assert(openSlab(sCorrupt) && !sCorrupt.SlabTrained());
        assert(sCorrupt.SlabMainMiB() == 96 && sCorrupt.SlabWorkerMiB() == 0);
    }

    fs::remove_all(root);
    puts("JIT launch policy and persistence PASS");
}
