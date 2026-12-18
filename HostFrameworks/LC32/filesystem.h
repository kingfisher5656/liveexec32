#pragma once

#include <filesystem>
#include <map>
#include <string>
#include <string_view>

extern "C" void ap_getparents(char *name);

using namespace std;
class LC32Filesystem {

private:
    bool isSubpath(string_view target, string_view base);
    bool pathLeftToRight(const vector<string>& leftVec, const vector<string>& rightVec, const char *input, char *output, bool *matchedNonRootMount = nullptr);

public:
    void destroy() {
        delete this;
    }

    LC32Filesystem() {}
    void addMountpoint(string guest, string host);
    // Guest-only rewrite applied after normalization, before mount lookup.
    // Host->guest translation is unchanged, so host paths keep one spelling.
    void addGuestPathAlias(string guest, string target);
    bool pathGuestToHost(uint32_t inputAddr, char *output);
    bool pathGuestToHost(const char *input, char *output);
    bool pathGuestToHost(const char *input, char *output, bool *usedExplicitMapping);
    bool pathHostToGuest(const char *input, uint32_t outputAddr);
    bool pathHostToGuest(const char *input, char *output);

    vector<string> guestmpVec;
    vector<string> guestAliasVec;
    vector<string> guestAliasTargetVec;
    vector<string> hostmpVec;
};

