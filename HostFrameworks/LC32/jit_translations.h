#pragma once

#include <string>

namespace Dynarmic::A32 {
struct UserConfig;
}

namespace LC32Translations {
void Configure(const std::string& home, const std::string& bundle, const char* executable);
void Start(Dynarmic::A32::UserConfig& main);
void Attach(Dynarmic::A32::UserConfig& worker);
bool Active();
void MonitorTick();
}  // namespace LC32Translations
