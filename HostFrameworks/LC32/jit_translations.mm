#include "jit_translations.h"
#include "jit_snapshot.h"
#include "jit_launch.h"

#import <Foundation/Foundation.h>
#import <Security/Security.h>

#include <dlfcn.h>
#include <mach-o/loader.h>
#include <dynarmic/interface/A32/config.h>
#include <dynarmic/interface/A32/translation_cache.h>

namespace LC32Translations {
namespace {
using Cache = Dynarmic::A32::TranslationCache;
constexpr size_t capacity = 32 << 20;
std::shared_ptr<Cache> bank;
std::unique_ptr<SnapshotFile> file;
std::string guestHome, identifier, binary;
bool trace = false;
size_t saved = 0;
unsigned ticks = 0;

bool FrameworkID(BuildID& id) {
    Dl_info image{};
    if (!dladdr(reinterpret_cast<const void*>(&FrameworkID), &image)) return false;
    const auto* header = static_cast<const mach_header_64*>(image.dli_fbase);
    if (!header || header->magic != MH_MAGIC_64) return false;
    auto* p = reinterpret_cast<const uint8_t*>(header + 1);
    for (uint32_t i = 0; i < header->ncmds; ++i) {
        const auto* cmd = reinterpret_cast<const load_command*>(p);
        if (cmd->cmd == LC_UUID) {
            memcpy(id.data(), reinterpret_cast<const uuid_command*>(cmd)->uuid, id.size());
            return id != BuildID{};
        }
        p += cmd->cmdsize;
    }
    return false;
}

// Native keychain only. Never use the guest keychain shim or a plaintext
// fallback in the data directory. Missing entitlements leave sharing enabled.
bool LoadKey(Key& key) {
    @autoreleasepool {
        NSMutableDictionary* query = [@{
            (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
            (__bridge id)kSecAttrService: @"com.kdt.LiveExec32.JIT.v1",
            (__bridge id)kSecAttrAccount: @"translations",
            (__bridge id)kSecAttrSynchronizable: @NO,
            (__bridge id)kSecReturnData: @YES
        } mutableCopy];
        CFTypeRef result = nullptr;
        const OSStatus status = SecItemCopyMatching((__bridge CFDictionaryRef)query, &result);
        NSData* value = CFBridgingRelease(result);
        if (status == errSecSuccess && [value isKindOfClass:NSData.class] && value.length == key.size()) {
            [value getBytes:key.data() length:key.size()];
            return true;
        }
        if (status != errSecItemNotFound || SecRandomCopyBytes(kSecRandomDefault, key.size(), key.data()))
            return false;
        [query removeObjectForKey:(__bridge id)kSecReturnData];
        query[(__bridge id)kSecAttrAccessible] = (__bridge id)kSecAttrAccessibleWhenUnlockedThisDeviceOnly;
        query[(__bridge id)kSecValueData] = [NSData dataWithBytes:key.data() length:key.size()];
        return SecItemAdd((__bridge CFDictionaryRef)query, nullptr) == errSecSuccess;
    }
}

void LoadSnapshot() {
    Key key{};
    BuildID build{};
    auto storage = std::make_unique<SnapshotFile>();
    if (identifier.empty() || guestHome.empty() || !FrameworkID(build) || !LoadKey(key) ||
        !storage->Open(guestHome, identifier, binary.c_str(), build, key)) {
        fprintf(stderr, "LC32: translation storage unavailable, using memory only\n");
        return;
    }
    file = std::move(storage);
    SnapshotFile::Reader reader(*file);
    if (!reader.Bytes()) return;
    if (bank->Restore(reader.Bytes(), SnapshotFile::Reader::Read, &reader))
        saved = reader.Bytes();
    else if (trace)
        fprintf(stderr, "LC32LAUNCH translations ignored stale or invalid snapshot\n");
}
}  // namespace

void Configure(const std::string& home, const std::string& bundle, const char* executable) {
    guestHome = home;
    identifier = bundle;
    binary = executable;
}

void Start(Dynarmic::A32::UserConfig& main) {
    const char* mode = getenv("LC32_JIT_TRANSLATIONS");
    const char* log = getenv("LC32_LAUNCH_LOG");
    trace = !log || strcmp(log, "0");
    const bool disk = mode && !strcmp(mode, "disk");
    if (mode && !disk && strcmp(mode, "shared")) return;
    LC32Launch::Mark("translations-start");
    try {
        bank = std::make_shared<Cache>(main, capacity);
        if (disk) LoadSnapshot();
    } catch (const std::bad_alloc&) {
        file.reset();
        fprintf(stderr, "LC32: insufficient memory for translation cache\n");
    }
    if (!bank) return;
    main.translation_cache = bank;
    if (trace)
        fprintf(stderr, "LC32LAUNCH translations=%s restored=%zu bytes=%zu\n",
            file ? "disk" : "shared", bank->Inspect().blocks, saved);
    LC32Launch::Mark("translations-ready");
}

void Attach(Dynarmic::A32::UserConfig& worker) {
    worker.translation_cache = bank;
}

bool Active() { return bank && (trace || file); }

void MonitorTick() {
    if (!bank || ticks >= 12) return;
    ++ticks;
    if (ticks != 1 && ticks != 3 && ticks != 12) return;
    const auto snapshot = bank->Inspect();
    if (trace)
        fprintf(stderr, "LC32LAUNCH translations blocks=%zu bytes=%zu diskHits=%zu sharedHits=%zu localHits=%zu rejected=%zu batches=%zu ahead=%zu\n",
            snapshot.blocks, snapshot.bytes, snapshot.disk_hits, snapshot.shared_hits,
            snapshot.local_hits, snapshot.rejected, snapshot.batches, snapshot.ahead);

    // Capture launch, then allow a slow title to reach its menu. No disk
    // traffic from the compiler, no saving while the game is shutting down.
    if (!file || !snapshot.blocks ||
        (saved && snapshot.bytes < saved + (256 << 10))) return;
    if (!file->Save(snapshot.data, snapshot.bytes)) {
        fprintf(stderr, "LC32: translation snapshot write failed, using memory only\n");
        file.reset();
        return;
    }
    saved = snapshot.bytes;
    if (trace) fprintf(stderr, "LC32LAUNCH translations saved=%zu\n", saved);
}
}  // namespace LC32Translations
