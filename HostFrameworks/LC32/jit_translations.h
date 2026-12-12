#pragma once

#include <string>
#include <thread>

namespace Dynarmic::A32 {
struct UserConfig;
}

namespace LC32Translations {
void Configure(const std::string& home, const std::string& bundle, const char* executable);
// Lives under the native lifecycle lock. Always join before publishing a
// runnable guest or starting the monitor, including on initialization failure.
class Startup {
public:
    void Start(Dynarmic::A32::UserConfig& main, bool nativeThreads);
    void Finish();
    ~Startup();

private:
    std::thread loader;
};
void Attach(Dynarmic::A32::UserConfig& worker);
bool Active();
void MonitorTick();
}  // namespace LC32Translations
