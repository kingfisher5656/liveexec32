#pragma once

#include <string>
#include <thread>

namespace Dynarmic::A32 {
struct UserConfig;
}

namespace LC32Translations {
void Configure(const std::string& home, const std::string& bundle, const char* executable);
// Starts background snapshot loading during Dynarmic_nativeInitialize().
// Always call FinishStartup() before entering guest code, starting the
// monitor thread, or destroying the native runtime (idempotent).
void StartStartup(Dynarmic::A32::UserConfig& main, bool nativeThreads);
void FinishStartup();
void Attach(Dynarmic::A32::UserConfig& worker);
bool Active();
void MonitorTick();
}  // namespace LC32Translations
