#include "jit_translations.h"
#include "jit_snapshot.h"
#include "jit_launch.h"

#import <Foundation/Foundation.h>
#import <Security/Security.h>

#include <dlfcn.h>
#include <exception>
#include <mach-o/loader.h>
#include <mutex>
#include <thread>
#include <dynarmic/interface/A32/config.h>
#include <dynarmic/interface/A32/translation_cache.h>

namespace LC32Translations {
namespace {
using Cache = Dynarmic::A32::TranslationCache;
constexpr size_t capacity = 128 << 20;  // Lazy mmap-backed; unused pages cost 0 RAM.
std::shared_ptr<Cache> bank;
std::unique_ptr<SnapshotFile> file;
std::string guestHome, identifier, binary;
bool trace = false;
size_t saved = 0;
unsigned ticks = 0;
std::mutex startupMutex;
std::thread startupLoader;
bool startupPending = false;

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

using Clock = LC32Launch::Clock;
struct LoadTimes {
    Clock::time_point start, opened, read, end;
} times;

bool ReadSnapshot(void* context, std::byte* destination, size_t size) {
    const bool valid = SnapshotFile::Reader::Read(context, destination, size);
    times.read = Clock::now();
    return valid;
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
    times.opened = Clock::now();
    if (!reader.Bytes()) return;
    if (bank->Restore(reader.Bytes(), ReadSnapshot, &reader))
        saved = reader.Bytes();
    else if (trace)
        fprintf(stderr, "LC32LAUNCH translations ignored stale or invalid snapshot\n");
}

// Only this loader touches the mutable bank, file, timing and saved-byte
// state until the join. JIT constructors see just the bank's immutable options.
void Restore() noexcept {
    times.start = Clock::now();
    try {
        LoadSnapshot();
    } catch (const std::bad_alloc&) {
        file.reset();
        fprintf(stderr, "LC32: insufficient memory for snapshot, using memory only\n");
    } catch (const std::exception& err) {
        file.reset();
        fprintf(stderr, "LC32: snapshot restore failed (%s), using memory only\n", err.what());
    } catch (...) {
        file.reset();
        fprintf(stderr, "LC32: snapshot restore failed, using memory only\n");
    }
    times.end = Clock::now();
    if (times.opened == Clock::time_point{}) times.opened = times.end;
    if (times.read == Clock::time_point{}) times.read = times.end;
    LC32Launch::Mark("translations-ready");
}

void Observe(Dynarmic::A32::UserConfig& config) {
    static constexpr Dynarmic::A32::UserConfig::TranslationObserver observer{
        LC32Launch::SampleStart, LC32Launch::RecordTranslation};
    if (LC32Launch::Measuring()) config.translation_observer = &observer;
}
}  // namespace

void Configure(const std::string& home, const std::string& bundle, const char* executable) {
    guestHome = home;
    identifier = bundle;
    binary = executable;
}

void StartStartup(Dynarmic::A32::UserConfig& main, bool nativeThreads) {
    FinishStartup();
    bank.reset();
    file.reset();
    times = {};
    saved = 0;
    ticks = 0;
    Observe(main);
    if (!nativeThreads) return;
    const char* mode = getenv("LC32_JIT_TRANSLATIONS");
    const char* log = getenv("LC32_LAUNCH_LOG");
    trace = !log || strcmp(log, "0");
    const bool disk = mode && !strcmp(mode, "disk");
    if (mode && !disk && strcmp(mode, "shared")) return;
    LC32Launch::Mark("translations-start");
    try {
        bank = std::make_shared<Cache>(main, capacity);
    } catch (const std::bad_alloc&) {
        fprintf(stderr, "LC32: insufficient memory for translation cache\n");
        return;
    }
    main.translation_cache = bank;
    {
        std::lock_guard<std::mutex> lock(startupMutex);
        startupPending = true;
    }
    if (!disk) {
        LC32Launch::Mark("translations-ready");
        return;
    }
    const char* parallel = getenv("LC32_LAUNCH_PARALLEL");
    if (!parallel || !strcmp(parallel, "1")) {
        try {
            std::thread loader(Restore);
            std::lock_guard<std::mutex> lock(startupMutex);
            startupLoader = std::move(loader);
            return;
        } catch (const std::exception&) {
            // Thread creation failed. Use the same authenticated serial path.
            if (trace) fprintf(stderr, "LC32LAUNCH snapshot reader unavailable, loading inline\n");
        }
    }
    Restore();
}

void FinishStartup() {
    std::thread loader;
    bool pending = false;
    {
        std::lock_guard<std::mutex> lock(startupMutex);
        pending = startupPending;
        startupPending = false;
        loader = std::move(startupLoader);
    }
    if (!pending) {
        if (loader.joinable()) loader.join();
        return;
    }
    const bool parallel = loader.joinable();
    const auto wait = Clock::now();
    if (parallel) loader.join();
    if (!bank || !trace) return;
    if (times.start != Clock::time_point{}) {
        auto ms = [](auto duration) {
            return std::chrono::duration<double, std::milli>(duration).count();
        };
        fprintf(stderr, "LC32LAUNCH snapshot parallel=%d open=%.2f verify=%.2f index=%.2f load=%.2f wait=%.2f ms\n",
                parallel, ms(times.opened - times.start), ms(times.read - times.opened),
                ms(times.end - times.read), ms(times.end - times.start),
                parallel ? ms(Clock::now() - wait) : 0.0);
    }
    fprintf(stderr, "LC32LAUNCH translations=%s restored=%zu bytes=%zu\n",
            file ? "disk" : "shared", bank->Inspect().blocks, saved);
}

void Attach(Dynarmic::A32::UserConfig& worker) {
    Observe(worker);
    worker.translation_cache = bank;
}

bool Active() { return bank && ticks < 12 && (file != nullptr || trace); }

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
