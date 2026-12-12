#include "jit_launch.h"

#include <cassert>
#include <cstdio>
#include <cstdlib>
#include <string>
#include <thread>
#include <unistd.h>

int main(int argc, char** argv) {
    using namespace LC32Launch;
    assert(argc == 2);
    const std::string mode = argv[1];
    setenv("LC32_LAUNCH_PROFILE", mode == "off" ? "0" : "1", 1);
    setenv("LC32_LAUNCH_LOG", mode == "quiet" ? "0" : "1", 1);

    FILE* output = tmpfile();
    assert(output);
    const int saved = dup(STDERR_FILENO);
    assert(saved >= 0 && dup2(fileno(output), STDERR_FILENO) >= 0);
    Begin(Clock::now(), "", "", "");
    const bool enabled = mode != "off" && mode != "quiet";
    assert(Measuring() == enabled);
    RecordTranslation(SampleStart(), 0, 0);
    Record(Work::FileRead, SampleStart(), 512);
    std::thread workers[4];
    for (auto& worker : workers) {
        worker = std::thread([] {
            for (int n = 0; n < 100; ++n)
                RecordTranslation(SampleStart(), 1, 8);
        });
    }
    for (auto& worker : workers) worker.join();
    EnterApplication();
    { Sample measure(Work::Metal); }
    const auto pending = SampleStart();
    if (mode == "timeout") {
        MonitorTick();
        MonitorTick();
        assert(Measuring());
        MonitorTick();
        assert(!Measuring());
    }
    Frame(mode == "metal");
    assert(!Measuring() && SampleStart() == 0);
    Record(Work::GL, pending);
    Frame(false);
    MonitorTick();
    fflush(stderr);
    assert(dup2(saved, STDERR_FILENO) >= 0);
    close(saved);
    rewind(output);
    std::string log;
    char line[512];
    while (fgets(line, sizeof(line), output)) log += line;
    fclose(output);

    if (mode == "quiet") {
        assert(log.empty());
    } else {
        const std::string first = mode == "metal" ? "first-metal-drawable-request" : "first-gl-present";
        assert(log.find(first + " t=") != std::string::npos);
        assert(log.find("LC32LAUNCH first-") == log.rfind("LC32LAUNCH first-"));
        if (enabled) {
            assert(log.find("profile end=" + (mode == "timeout" ? mode : first)) != std::string::npos);
            assert(log.find("profile end=") == log.rfind("profile end="));
            assert(log.find("work=main-compile calls=1 units=1 ") != std::string::npos);
            assert(log.find("work=worker-replay calls=400 units=3200 ") != std::string::npos);
            assert(log.find("work=file-read calls=1 units=512 ") != std::string::npos);
            assert(log.find("uiapplication-main t=") != std::string::npos);
            assert(log.find("work=gl calls=0 units=0 ") != std::string::npos);
            assert(log.find("work=metal calls=1 units=1 ") != std::string::npos);
            const auto file = log.find("work=file-read ");
            assert(log.find("beforeApp=", file) < log.find('\n', file));
        } else {
            assert(log.find("work=") == std::string::npos);
        }
    }
    printf("Launch profiler %s PASS\n", mode.c_str());
}
