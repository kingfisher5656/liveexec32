#include "lc32_profile.h"
#include "jit_launch.h"
#include "guest_yield_backoff.h"
#include <atomic>
#include "../../include/LC32GameProfile.h"
extern "C" double LC32UIKitPhoneCanvasLongEdge(void); // UIKit.mm
extern "C" bool LC32UIKitIPadScreenIsClassicHeight(void); // UIKit.mm
extern "C" bool LC32UIKitGuestGetsClassicIPadScreen(void); // UIKit.mm
#include "dynarmic_internal.h"
#include "dynarmic_syscalls.h"
#include "darwin_file_syscalls.h"
#include "crash_exception.h"
#include "guest_mach_messages.h"
#include <mach/mach_time.h>
#include <mach/thread_switch.h>
#include <map>
#include <memory>
#include <mutex>
#include <string>
#include <semaphore.h>
#include <fcntl.h>
#define PSEMNAMLEN_LC32 31

extern "C" uint32_t LC32_OpenGLES_Dispatch(uint32_t opcode, uint32_t guestCall, uint32_t);
static bool GuestSVCMayPark(int number) {
    switch (number) {
        case SYS___semwait_signal:
        case SYS___semwait_signal_nocancel:
        case SYS_sem_wait:
        case SYS_sem_wait_nocancel:
        case SYS_psynch_cvwait:
        case SYS_psynch_mutexwait:
        case SYS_psynch_rw_rdlock:
        case SYS_psynch_rw_wrlock:
        case SYS_ulock_wait:
        case SYS_kevent:
        case SYS_kevent64:
        case SYS_kevent_qos:
        case SYS_select:
        case SYS_select_nocancel:
        case SYS_poll:
        case SYS_poll_nocancel:
        case SYS_accept:
        case SYS_accept_nocancel:
        case SYS_connect:
        case SYS_connect_nocancel:
        case SYS_recvfrom:
        case SYS_recvfrom_nocancel:
        case SYS_flock:
        case SYS_workq_kernreturn:
        case -31: case -32: // mach_msg traps (host message buffer)
        case -36: case -37: case -38: case -39: // semaphore waits
        case -90: // mach_wait_until (-89 is mach_timebase_info, which writes)
        case 1017: // LC32GuestCallbackExecutorWait
            return true;
        default:
            return false;
    }
}
extern "C" uint32_t LC32_OpenAL_Dispatch(uint32_t opcode, uint32_t guestPacket, uint32_t);
/*
 * Objective-C messages a waiting loop sends on every turn. Modern Combat 4
 * asks whether its view takes touches yet, and makes its GL context current,
 * 60,000 times a second until its intro movie has ended. Making a context
 * current draws nothing; GL calls report their own work.
 */
static bool GuestSelectorIsPolling(uint64_t hostSelector) {
    static const SEL selectors[] = {
        sel_registerName("isUserInteractionEnabled"),
        sel_registerName("setCurrentContext:"),
    };
    const SEL selector = (SEL)(hostSelector & ~LC32_HOST_SELECTOR_FLAG_MASK);
    for (const SEL polling : selectors) {
        if (selector == polling) return true;
    }
    return false;
}
extern "C" uint32_t LC32_OpenGLES_DispatchInline(uint32_t opcode, uint32_t guestCall, uint32_t stack);
extern "C" bool LC32_OpenGLES_InlineDispatchAllowed(void);
extern "C" uint32_t LC32_Metal_DispatchInline(uint32_t opcode, uint32_t guestCall, uint32_t stack);

/*
 * Calls a loop that is only waiting for something also makes: reading the
 * clock, yielding, locking, checking a socket, an OpenAL source or a view.
 * Everything else shows LC32GuestYield() that the thread is doing real work.
 */
static bool GuestSVCIsPolling(int number, const std::array<u32, 16> &regs) {
    const auto wide = [&](int low) {
        return (u64)regs[low] | ((u64)regs[low + 1] << 32);
    };
    switch (number) {
        case -3: case 116: // mach_absolute_time, gettimeofday
        case -59: case -60: case -61: // swtch_pri, swtch, thread_switch
        case 301: case 302: // psynch_mutexwait / mutexdrop
        case 515: case 516: // ulock_wait / ulock_wake
        case 93: case 407: // select, select_nocancel
        case 230: case 417: // poll, poll_nocancel
        case 1022: // LC32LookupHostMapping, before each Objective-C message
            return true;
        case 202: // sysctl that only reads
            return regs[4] == 0;
        case 1002: // LC32InvokeHostCRet32; these report their own work
            return wide(0) == (u64)&LC32_OpenGLES_Dispatch ||
                wide(0) == (u64)&LC32_OpenAL_Dispatch ||
                wide(0) == (u64)&LC32_Metal_DispatchInline;
        case 1006: // LC32InvokeHostSelector
            if (!GuestSelectorIsPolling(wide(2))) return false;
            LC32GuestYieldNoteStatePoll();
            return true;
        default:
            return false;
    }
}
namespace {
static kern_return_t WaitForGuestSemaphore(
        semaphore_t semaphore, const mach_timespec_t *timeout = nullptr) {
    // Do not normalize an invalid timeout into a valid deadline.
    if (timeout != nullptr &&
            (timeout->tv_nsec < 0 || timeout->tv_nsec >= 1000000000)) {
        return semaphore_timedwait_trap(
            semaphore, timeout->tv_sec, timeout->tv_nsec);
    }
    using Clock = std::chrono::steady_clock;
    const auto deadline = timeout != nullptr
        ? Clock::now() + std::chrono::seconds(timeout->tv_sec) +
            std::chrono::nanoseconds(timeout->tv_nsec)
        : Clock::time_point{};
    for (;;) {
        bool threadStateInterrupted = false;
        const kern_return_t result = debugger_aware_host_wait([&] {
            if (timeout == nullptr) return semaphore_wait_trap(semaphore);
            const auto remaining = std::max(
                std::chrono::duration_cast<std::chrono::nanoseconds>(
                    deadline - Clock::now()).count(), int64_t{0});
            return semaphore_timedwait_trap(
                semaphore, static_cast<unsigned>(remaining / 1000000000),
                static_cast<unsigned>(remaining % 1000000000));
        }, static_cast<kern_return_t>(KERN_ABORTED), &threadStateInterrupted);
        // Register inspection/suspension is invisible to the guest wait.
        // Never consume a successful signal twice or swallow unrelated errors,
        // guest interruptions, shutdown, scheduler transitions, or a debugger
        // step's return boundary.
        if (result != KERN_ABORTED || !threadStateInterrupted ||
                nativeShutdownRequested.load(std::memory_order_acquire) ||
                guestProcessExitRequested.load(std::memory_order_acquire) ||
                debuggerAllStopRequested.load(std::memory_order_acquire) ||
                GuestContextTransitionPending() ||
                GuestCallbackExecutorDebuggerStepPending()) {
            return result;
        }
    }
}

/*
 * mach_wait_until_trap. The guest reads the host's mach_absolute_time and
 * timebase unchanged (traps -3 and -89), so its absolute deadline is already
 * a host deadline. Unreal Engine 3's appSleep() (BioShock) sleeps this way.
 * A thread-state interruption only re-arms the same deadline.
 */
static kern_return_t WaitGuestUntil(uint64_t deadline) {
    for (;;) {
        bool threadStateInterrupted = false;
        const kern_return_t result = debugger_aware_host_wait(
            [&] { return mach_wait_until(deadline); },
            static_cast<kern_return_t>(KERN_ABORTED), &threadStateInterrupted);
        if (result != KERN_ABORTED || !threadStateInterrupted ||
                nativeShutdownRequested.load(std::memory_order_acquire) ||
                guestProcessExitRequested.load(std::memory_order_acquire) ||
                debuggerAllStopRequested.load(std::memory_order_acquire) ||
                GuestContextTransitionPending() ||
                GuestCallbackExecutorDebuggerStepPending()) {
            return result;
        }
    }
}

/*
 * POSIX named semaphores (sem_open & co.). XNU hands back a per-process
 * descriptor as the sem_t * value. The iOS sandbox does not reliably allow
 * named host semaphores, and legacy callers only share them inside this
 * process, so model them here with host Mach semaphores. FMOD's semaphore
 * create retries sem_open forever on SEM_FAILED, so an ENOSYS here freezes
 * the game (Top Gear Stunt School).
 */
struct GuestNamedSemaphore {
    semaphore_t semaphore = MACH_PORT_NULL;
    ~GuestNamedSemaphore() {
        if (semaphore != MACH_PORT_NULL) {
            semaphore_destroy(mach_task_self(), semaphore);
        }
    }
};
std::mutex guestNamedSemaphoreMutex;
std::map<std::string, std::shared_ptr<GuestNamedSemaphore>>
    guestNamedSemaphoreNames;
std::map<u32, std::shared_ptr<GuestNamedSemaphore>>
    guestNamedSemaphoreHandles;
u32 guestNamedSemaphoreNextHandle = 0x5E000000;

std::shared_ptr<GuestNamedSemaphore> LookupGuestNamedSemaphore(u32 handle) {
    std::lock_guard<std::mutex> lock(guestNamedSemaphoreMutex);
    const auto found = guestNamedSemaphoreHandles.find(handle);
    return found == guestNamedSemaphoreHandles.end()
        ? nullptr : found->second;
}

int GuestSemOpen(u32 guestName, int oflag, u32 value) {
    char name[PATH_MAX];
    const int copyError = LC32CopyGuestCString(guestName, name);
    if (copyError != 0) {
        return return_with_carry_direct(copyError, true);
    }
    if (name[0] == '\0') {
        return return_with_carry_direct(EINVAL, true);
    }
    if (strlen(name) > PSEMNAMLEN_LC32) {
        return return_with_carry_direct(ENAMETOOLONG, true);
    }
    std::lock_guard<std::mutex> lock(guestNamedSemaphoreMutex);
    std::shared_ptr<GuestNamedSemaphore> entry;
    const auto found = guestNamedSemaphoreNames.find(name);
    if (found != guestNamedSemaphoreNames.end()) {
        if ((oflag & (O_CREAT | O_EXCL)) == (O_CREAT | O_EXCL)) {
            return return_with_carry_direct(EEXIST, true);
        }
        entry = found->second;
    } else {
        if ((oflag & O_CREAT) == 0) {
            return return_with_carry_direct(ENOENT, true);
        }
        if (value > SEM_VALUE_MAX) {
            return return_with_carry_direct(EINVAL, true);
        }
        entry = std::make_shared<GuestNamedSemaphore>();
        if (semaphore_create(mach_task_self(), &entry->semaphore,
                SYNC_POLICY_FIFO, static_cast<int>(value)) !=
                KERN_SUCCESS) {
            entry->semaphore = MACH_PORT_NULL;
            return return_with_carry_direct(ENOSPC, true);
        }
        guestNamedSemaphoreNames.emplace(name, entry);
    }
    u32 handle;
    do {
        handle = guestNamedSemaphoreNextHandle++;
    } while (handle == 0 || handle == 0xffffffffu ||
        guestNamedSemaphoreHandles.count(handle) != 0);
    guestNamedSemaphoreHandles.emplace(handle, entry);
    return return_with_carry_direct(static_cast<int>(handle), false);
}

int GuestSemClose(u32 handle) {
    std::lock_guard<std::mutex> lock(guestNamedSemaphoreMutex);
    if (guestNamedSemaphoreHandles.erase(handle) == 0) {
        return return_with_carry_direct(EINVAL, true);
    }
    return return_with_carry_direct(0, false);
}

int GuestSemUnlink(u32 guestName) {
    char name[PATH_MAX];
    const int copyError = LC32CopyGuestCString(guestName, name);
    if (copyError != 0) {
        return return_with_carry_direct(copyError, true);
    }
    std::lock_guard<std::mutex> lock(guestNamedSemaphoreMutex);
    if (guestNamedSemaphoreNames.erase(name) == 0) {
        return return_with_carry_direct(ENOENT, true);
    }
    return return_with_carry_direct(0, false);
}

int GuestSemPost(u32 handle) {
    const auto entry = LookupGuestNamedSemaphore(handle);
    if (!entry) {
        return return_with_carry_direct(EINVAL, true);
    }
    semaphore_signal(entry->semaphore);
    return return_with_carry_direct(0, false);
}

int GuestSemTryWait(u32 handle) {
    const auto entry = LookupGuestNamedSemaphore(handle);
    if (!entry) {
        return return_with_carry_direct(EINVAL, true);
    }
    const mach_timespec_t zero{0, 0};
    if (semaphore_timedwait(entry->semaphore, zero) == KERN_SUCCESS) {
        return return_with_carry_direct(0, false);
    }
    return return_with_carry_direct(EAGAIN, true);
}

/* Defined after WaitForGuestSemaphore below. */
int GuestSemWait(u32 handle);

struct GuestCrashExceptionPayload {
    std::string report;
    std::string fallbackReason;
    uint32_t fallbackNamespace;
    uint64_t fallbackCode;
};
}

namespace {
int GuestSemWait(u32 handle) {
    const auto entry = LookupGuestNamedSemaphore(handle);
    if (!entry) {
        return return_with_carry_direct(EINVAL, true);
    }
    const semaphore_t semaphore = entry->semaphore;
    if (GuestThreadCanYieldBeforeBlocking()) {
        /* Never block the shared cooperative JIT; report EINTR so the
         * caller retries after another guest thread ran. */
        const mach_timespec_t zero{0, 0};
        if (semaphore_timedwait(semaphore, zero) == KERN_SUCCESS) {
            return return_with_carry_direct(0, false);
        }
        if (GuestThreadYieldBeforeBlocking()) {
            return return_with_carry_direct(EINTR, true);
        }
    }
    const kern_return_t result = WaitForGuestSemaphore(semaphore);
    if (result == KERN_SUCCESS) {
        return return_with_carry_direct(0, false);
    }
    return return_with_carry_direct(EINTR, true);
}
}

static void AppendCrashReportText(
        std::string &report, const std::string &text) {
    constexpr char truncatedMarker[] = "\n[report truncated]\n";
    constexpr size_t markerLength = sizeof(truncatedMarker) - 1;
    constexpr size_t payloadLimit =
        LC32_FULL_CRASH_REPORT_MAX - markerLength;
    if (text.empty()) {
        return;
    }
    if (report.size() >= payloadLimit) {
        if (report.size() == payloadLimit) {
            report.append(truncatedMarker, markerLength);
        }
        return;
    }
    const size_t available = payloadLimit - report.size();
    if (text.size() <= available) {
        report.append(text);
        return;
    }
    report.append(text.data(), available);
    report.append(truncatedMarker, markerLength);
}

static void AppendCrashReportFormat(
        std::string &report, const char *format, ...) {
    va_list arguments;
    va_start(arguments, format);
    const std::string formatted = FormatString(format, arguments);
    va_end(arguments);
    AppendCrashReportText(report, formatted);
}

static const char *GuestSignalName(int signal) {
    switch (signal) {
        case SIGABRT: return "SIGABRT";
        case SIGBUS: return "SIGBUS";
        case SIGILL: return "SIGILL";
        case SIGINT: return "SIGINT";
        case SIGSEGV: return "SIGSEGV";
        case SIGSYS: return "SIGSYS";
        case SIGTRAP: return "SIGTRAP";
        default: return "unknown";
    }
}

static std::string GuestImageBasename(const std::string &path) {
    const size_t separator = path.find_last_of('/');
    return separator == std::string::npos
        ? path
        : path.substr(separator + 1);
}

static std::string SanitizeCompactCrashText(
        const std::string &text, size_t maximumLength) {
    std::string result;
    result.reserve(std::min(text.size(), maximumLength));
    bool previousWasSpace = false;
    bool truncated = false;
    for (const unsigned char character : text) {
        const bool whitespace = character == '\n' || character == '\r' ||
            character == '\t';
        const unsigned char output = whitespace ? ' ' : character;
        if (output == ' ' && previousWasSpace) {
            continue;
        }
        if (output < 0x20 || output == 0x7f) {
            continue;
        }
        if (result.size() == maximumLength) {
            truncated = true;
            break;
        }
        result.push_back(static_cast<char>(output));
        previousWasSpace = output == ' ';
    }
    if (truncated && result.size() >= 3) {
        result.replace(result.size() - 3, 3, "...");
    }
    return result;
}

static bool GuestAbortReasonIsUsable(
        const GuestAbortMetadata &metadata) {
    return metadata.valid && metadata.reasonNamespace > 0 &&
        metadata.reasonNamespace <=
            LC32_OS_REASON_MAX_VALID_NAMESPACE;
}

static uint32_t GuestAbortReasonNamespace(
        const GuestAbortMetadata &metadata) {
    return GuestAbortReasonIsUsable(metadata)
        ? metadata.reasonNamespace
        : LC32_OS_REASON_LIBSYSTEM;
}

static uint64_t GuestAbortReasonCode(
        const GuestAbortMetadata &metadata) {
    return GuestAbortReasonIsUsable(metadata)
        ? metadata.reasonCode
        : LC32_GUEST_CRASH_REASON_CODE;
}

[[noreturn]] static void ThrowGuestCrashExceptionPayload(
        const GuestAbortMetadata &metadata,
        std::string fullReport,
        std::string compactReason) {
    if (compactReason.empty()) {
        compactReason = "LiveExec32 guest process crashed";
    }
    if (compactReason.size() > LC32_OS_REASON_STRING_MAX) {
        compactReason.resize(LC32_OS_REASON_STRING_MAX);
    }

    const uint32_t reasonNamespace =
        GuestAbortReasonNamespace(metadata);
    const uint64_t reasonCode =
        GuestAbortReasonCode(metadata);

    /* DumpCrashReport catches this private transport value before its broad
     * failure handlers, then raises the Objective-C exception from that
     * handler. An NSException raised here would otherwise be swallowed by
     * the catch (...) which protects report construction. */
    throw GuestCrashExceptionPayload{
        std::move(fullReport), std::move(compactReason),
        reasonNamespace, reasonCode};
}

class DynarmicCallbacks32 final : public Dynarmic::A32::UserCallbacks {
private:
    bool dumpingBacktrace = false;
    GuestPendingMemoryFault pendingMemoryFault{};
    ~DynarmicCallbacks32() = default;

public:
    void destroy() {
        this->cp15 = nullptr;
        delete this;
    }

    DynarmicCallbacks32(khash_t(memory) *memory)
        : memory{memory}, cp15(std::make_shared<DynarmicCP15>()) {}

    bool IsReadOnlyMemory(
            u32 vaddr __attribute__((unused)))
            override {
        /*
         * Debugger writes and later mprotect calls can still change a
         * read-only page. Keep this conservative so Dynarmic never embeds a
         * value as permanently immutable.
         */
        return false;
    }

    bool MemoryReadCodeForReplay(u32 vaddr, u32 *words, size_t count) override {
#if TRACE_BRANCH
        return false;
#else
        static const bool enabled = [] {
            const char *value = getenv("LC32_JIT_BATCH");
            return !value || strcmp(value, "1") == 0;
        }();
        if (!enabled || !ReadGuestReplayCode(vaddr, words, count)) return false;
        for (size_t i = 0; i < count; ++i)
            words[i] = SubstituteGuestCode(vaddr + static_cast<u32>(i * 4), words[i]);
        return true;
#endif
    }

    std::optional<uint32_t> MemoryReadCode(u32 vaddr) override {
#if TRACE_BRANCH
        static u32 lastRead;
        if (vaddr - lastRead != 4 && vaddr == cpu->Regs()[15]) {
            lastRead = vaddr;
            DumpBacktrace(false);
        }
#endif
        uint32_t result = 0;
        if (!FastReadGuestCodeWord(vaddr, &result) &&
            !read_guest_memory_with_permissions(
                vaddr, &result, sizeof(result),
                PROT_EXEC)) {
            return std::nullopt;
        }
        return SubstituteGuestCode(vaddr, result);
    }

    /*
     * Instruction fixes for races that real 2012 hardware happened to win.
     * The JIT sees the replacement word; guest memory keeps the original, so
     * the game's own reads of its code are unchanged. Each fix applies only
     * when the word and its neighbours match the shipped binary exactly.
     */
    struct GuestCodeFix {
        u32 address; // unslid Mach-O vmaddr in the main executable
        u32 before, original, after;
        u32 replacement;
        const char *description;
        bool (*enabled)() = nullptr; // optional extra condition
    };
    /* 9mm on the 16:9 fixed canvas rendering above 2x (LC32GameProfile.h). */
    static bool NineMMWidescreenCanvasAboveRetina() {
        return LC32UIKitPhoneCanvasLongEdge() == 568.0 &&
            LC32GameProfileCanvasScale() > 2.0;
    }
    /* Zen Garden on a 1024-point-tall iPad, on the iPad's own screen. */
    static bool ZenGardenNativeIPadSplash() {
        return LC32UIKitIPadScreenIsClassicHeight() &&
            !LC32UIKitGuestGetsClassicIPadScreen();
    }
    /*
     * A fix spread over several words must apply to all of them or none:
     * each entry checks only its own neighbours, so a debugger breakpoint
     * in one of them would leave a mix of patched and shipped halfwords.
     * These compare the whole shipped span (every entry's before..after).
     */
    static bool GuestCodeSpanMatches(u32 vmaddr, const u32 *words,
                                     size_t count) {
        const u64 base = static_cast<u64>(vmaddr) +
            sharedHandle.main_executable_slide;
        for (size_t index = 0; index < count; ++index) {
            const u64 addr = base + 4 * static_cast<u64>(index);
            if (addr > UINT32_MAX) return false;
            u32 word = 0;
            if (!read_guest_memory_with_permissions(
                    static_cast<u32>(addr), &word,
                    sizeof(word), PROT_EXEC) || word != words[index])
                return false;
        }
        return true;
    }
    /* Prince of Persia Classic fullPathFromRelativePath, shipped (iPhone). */
    static bool PrinceOfPersiaClassicPathCodeIntact() {
        static const u32 shipped[] = {
            0x466fb580, 0x9002b083, 0xf72f9802, 0xf7fffff5,
            0x9000fe73, 0x90019800, 0xb0039801};
        return GuestCodeSpanMatches(0x000d3498, shipped,
            sizeof(shipped) / sizeof(shipped[0]));
    }
    /* The same function in Prince of Persia Classic HD (iPad). */
    static bool PrinceOfPersiaClassicHDPathCodeIntact() {
        static const u32 shipped[] = {
            0x466fb580, 0x9002b083, 0xf7299802, 0xf7fff969,
            0x9000fe73, 0x90019800, 0xb0039801};
        return GuestCodeSpanMatches(0x000dab7c, shipped,
            sizeof(shipped) / sizeof(shipped[0]));
    }
    /* PvZ2 (Chinese 1.0.3) Wwise CAkSrcAAC async task base ctor + both callers. */
    static bool PvZ2AsyncAACTaskCodeIntact() {
        static const u32 baseCtor[] = {
            0x91033008, 0xe8842102, 0x46280003, 0xece8f291};
        static const u32 baseExCaller[] = {
            0x25024606, 0x4630b1ce, 0xfc1ef7ff, 0x5090f64c, 0x002ef2c0,
            0x68004478, 0x60303008, 0x676663f4, 0x7c2168e0};
        static const u32 hwDecCaller[] = {
            0x25024606, 0x4630b1d6, 0xff94f7fd, 0x40a4f24b, 0x002ef2c0,
            0x68004478, 0x60303008, 0xf8c463f4, 0x68e06094};
        return GuestCodeSpanMatches(0x002d77d8, baseCtor,
                sizeof(baseCtor) / sizeof(baseCtor[0])) &&
            GuestCodeSpanMatches(0x002d7f68, baseExCaller,
                sizeof(baseExCaller) / sizeof(baseExCaller[0])) &&
            GuestCodeSpanMatches(0x002d987c, hwDecCaller,
                sizeof(hwDecCaller) / sizeof(hwDecCaller[0]));
    }
    /* PvZ2 (International 3.0.1) Wwise CAkSrcAAC async task base ctor + both callers. */
    static bool PvZ2_301AsyncAACTaskCodeIntact() {
        static const u32 baseCtor[] = {
            0x91033008, 0xe8842102, 0x46280003, 0xee9ef362};
        static const u32 baseExCaller[] = {
            0x25024606, 0x4630b1ce, 0xfc1ef7ff, 0x2034f246, 0x0043f2c0,
            0x68004478, 0x60303008, 0x676663f4, 0x7c2168e0};
        static const u32 hwDecCaller[] = {
            0x25024606, 0x4630b1d6, 0xff94f7fd, 0x104cf644, 0x0043f2c0,
            0x68004478, 0x60303008, 0xf8c463f4, 0x68e06094};
        return GuestCodeSpanMatches(0x0046e228, baseCtor,
                sizeof(baseCtor) / sizeof(baseCtor[0])) &&
            GuestCodeSpanMatches(0x0046e9b8, baseExCaller,
                sizeof(baseExCaller) / sizeof(baseExCaller[0])) &&
            GuestCodeSpanMatches(0x004702cc, hwDecCaller,
                sizeof(hwDecCaller) / sizeof(hwDecCaller[0]));
    }
    /* Monster Hunter Freedom Unite's wait for its display list, shipped. */
    static bool MonsterHunterDrawSyncCodeIntact() {
        static const u32 shipped[] = {
            0xb1507960, 0x0534f104, 0xf1194628, 0x4628ed5a, 0xed5ef119,
            0x28007960, 0x6fe0d1f6, 0x67e03801};
        return GuestCodeSpanMatches(0x002a5d88, shipped,
            sizeof(shipped) / sizeof(shipped[0]));
    }
    /* Snoopy's Street Fair 1.28.2 BeelineAnalyticsString UTF-8 conversion, shipped. */
    static bool SnoopysFairBeelineToCStringCodeIntact() {
        static const u32 shipped[] = {
            0xf646ee98, 0xf2c071f2, 0xe9d40115, 0x44792300, 0x1400f240,
            0x4400f6c9, 0x68096812, 0x0283eb02, 0x940000b3, 0xee84f01c};
        return GuestCodeSpanMatches(0x006edbd0, shipped,
            sizeof(shipped) / sizeof(shipped[0]));
    }
    /* Super Hexagon 1.3.0 (Adobe AIR 13, ARM, PIE) Main.mainloop, shipped. */
    static bool SuperHexagonMainloopCodeIntact() {
        static const u32 shipped[] = {
            0xeef1fa10, 0x4d850b5b, 0x4eb01b40, 0xee301b41,
            0xed952b5f, 0xee321b01, 0xed851b5f, 0xed850b5b,
            0xed958b57, 0xeeb41bc8, 0xeef1fa10, 0xba000035,
            0xed950b59, 0xec510b11, 0xec532b10, 0xe3a0b000,
            0xeb17b0fc, 0xec410b10, 0xe59f10e4, 0xed850b5f,
            0xe79fa001, 0xeeb40bc8, 0xeef1fa10, 0xba000012,
            0xee300b48, 0xed850b5f, 0xe59a0000, 0xe590117c,
            0xe1a00005, 0xebfffc16, 0xe59a0000, 0xe5901180,
            0xe1a00005, 0xebfffcee, 0xe59500bc, 0xe3500000,
            0x0a000023, 0xe5901018, 0xe3510001, 0x0580b010,
            0xed958b57, 0xed950b5f, 0xeaffffe9, 0xe59f0084};
        return GuestCodeSpanMatches(0x002d3db0, shipped,
            sizeof(shipped) / sizeof(shipped[0]));
    }
    u32 SubstituteGuestCode(u32 vaddr, u32 word) {
        static const GuestCodeFix fixes[] = {
            /*
             * Modern Combat 4 1.2.1: 0x58eb00 attaches a streamed resource
             * (Havok-style header with a self-relative pointer). When the
             * header's refcount is already positive it relocates the pointer
             * and swaps references without its lock. The loader thread and
             * the game thread both reach it on Continue; the game thread
             * sees the relocated pointer with the old flag and adds the base
             * again, then crashes on the doubled pointer. "ble" at 0x58eb26
             * becomes "b": every caller takes the locked path (0x58eb72),
             * which repeats the same steps under the mutex.
             */
            {0x0058eb24, 0x68810f1c, 0xdd242900, 0x21dcf641, 0xe0242900,
             "Modern Combat 4 resource attach always takes its lock"},
            /*
             * Modern Combat 4 1.2.1: 0xbab14 loops over a mission object's
             * list of entity IDs, looks each one up with 0x578e8 and reads
             * the entity's type at +8 without checking for NULL (the other
             * caller, 0xbabb8, does check). After "restart from checkpoint"
             * an ID can name an entity that is not there and the game reads
             * address 8. Skip a missing entity like a non-matching one:
             *   bab2c movs r5, r0        (was mov r5, r0)
             *   bab2e beq  0xbab4c       (next ID)
             *   bab30 ldr  r0, [r5, #8]
             *   bab32 lsrs r0, r0, #1    ((type & ~1) == 8  <=>
             *   bab34 cmp  r0, #4         (type >> 1) == 4)
             */
            {0x000bab2c, 0xfedef79c, 0x68a84605, 0x0001f020, 0xd00d0005,
             "Modern Combat 4 mission entity check skips missing entities"},
            {0x000bab30, 0x68a84605, 0x0001f020, 0xd1092808, 0x084068a8,
             "Modern Combat 4 mission entity check skips missing entities"},
            {0x000bab34, 0x0001f020, 0xd1092808, 0xf79c4628, 0xd1092804,
             "Modern Combat 4 mission entity check skips missing entities"},
            /*
             * Modern Combat 4 1.2.1: the first unlock of any trophy calls
             * 0x113f0(trophyId), which dispatch_asyncs a main-queue block
             * (0x11448) that shows Gameloft's NotifyTrophyView banner with
             * the game version and GGI read from a GameView global
             * (0x9ed094). Nothing in the binary ever stores that global, so
             * the block reads address 0x108 and the game dies mid-mission.
             * All 49 callers ignore the result, then set their own "unlocked"
             * flag and save (0x20823c, SaveGame.bin), so return at once
             * ("bx lr" in place of "push {r4, r7, lr}"): trophies still
             * unlock and save, without a banner. The skipped block's
             * showNotifyTrophy: would also have sent the trophy ID to
             * Gameloft Live's unlock.php (long offline); it crashed before
             * that send anyway.
             */
            {0x000113f0, 0xbf004770, 0xaf01b590, 0xf646b086, 0xaf014770,
             "Modern Combat 4 trophy unlocks skip the banner that crashes"},
            /*
             * Modern Combat 4 1.2.1 (ARM NEON, 0x45c1fc): the 3D binaural
             * mono resampler holds Q15 linear-interpolation weights in d24
             * ([1-f0, f0, 1-f1, f1], range 0..0x7fff) and advances them each
             * 2-sample iteration with "vadd.i16 d24, d24, d25; vand d24, d24,
             * d26". The caller (0x44fb8a..0x44fbd6) initializes d24/d25 for a
             * 15-bit 0x7fff mask, but 0x45c21c loads "vmov.i16 d26, #0x7f00"
             * (0xf2c7aa1f), clearing the low 8 bits of the running accumulator
             * on every iteration. Whenever the 2-sample fractional step has
             * non-zero low bits (e.g. Doppler/RPM on the Mission 11 UGV's
             * sfx_tank_drone_loop), w0 and w1 drift apart and snap across
             * 0x8000 wraparound, turning engine rumble into a ~1.8 kHz
             * electrical whine. Load 0x7fff instead ("vmvn.i16 d26, #0x8000"
             * = 0xf3c0aa30), which keeps d24 bit-exact with the Q14 sample
             * phase.
             */
            {0x0045c21c, 0xf4608a4d, 0xf2c7aa1f, 0xf460b74d, 0xf3c0aa30,
             "Modern Combat 4 3D binaural resampler uses 0x7fff phase mask"},
            /*
             * Gangstar Rio 1.4.11: the world streamer (0xee1d4) copies
             * streamed vertex data into one big VBO. In its "mapped" mode
             * (flag at +0x2c4) it maps the VBO with glMapBufferOES, drops
             * its lock at once (lock count 1 -> glUnmapBufferOES) and keeps
             * writing through the stale pointer for as long as updates come
             * less than 250 ms apart. Old iOS drivers left buffer storage
             * mapped after unmap; our map is a guest copy that unmap uploads
             * and frees, so the next copy (memcpy at 0xee34a) hits freed
             * pages right after the main menu. Take the game's own non-mapped
             * path instead: 0x3d2cc4 updates the buffer's CPU copy and
             * uploads the range at once. Both flag tests branch always:
             *   ee216 beq 0xee25e -> b 0xee25e   (no map)
             *   ee336 cbz r0, 0xee35e -> b 0xee35e (sub-data copy)
             */
            {0x000ee214, 0x02c4f896, 0xd0222800, 0x781cf506, 0xe0222800,
             "Gangstar Rio world streaming skips its stale mapped pointer"},
            {0x000ee334, 0xf896d021, 0xb19002c4, 0x9c069d05, 0xe01202c4,
             "Gangstar Rio world streaming skips its stale mapped pointer"},
            /*
             * 9mm 1.0.3: 0x105094 asks "is the screen exactly 1136x640
             * pixels?" (points x UIScreen.scale) and only then loads the
             * 16:9 "_iPhone5.swf" menus/HUD; anything else gets the 3:2
             * layouts, which gameswf stretches over the 16:9 canvas. The
             * movies scale to any viewport, so on the 568x320 canvas at 3x
             * (1704x960) answer yes: "movs r0, #1; bx lr" at its entry.
             */
            {0x00105094, 0xbf00bdb0, 0xaf01b590, 0x8b02ed2d, 0x47702001,
             "9mm uses its 16:9 layouts on the 3x widescreen canvas",
             NineMMWidescreenCanvasAboveRetina},
            /*
             * Ace Combat Xi 1.1.3 (ARM, not slid): -[EAGLView MemoryClean]
             * (0x5d37c), called once from applicationDidFinishLaunching:,
             * purges memory the 2010 way: it allocates and zeroes
             * (hw.memsize - 2*wired - active - inactive) / 256000 blocks of
             * 256000 bytes, then frees them all. It reads hw.memsize into 4
             * bytes and treats host_statistics counts as 4 KiB pages, so on
             * a modern phone (6 GiB, 16 KiB pages) the count is thousands:
             * on an iPhone 14 Pro the loop ran ~60 s with no frame drawn and
             * pushed the app to 3.2 GB. The purge buys nothing here. Store
             * r11 (zeroed at 0x5d3ac) as the block limit instead of the
             * quotient: "str r3, [r5, r12]" -> "str r11, [r5, r12]", so the
             * loop takes its minimum two blocks and frees them.
             */
            {0x0005d464, 0xe1a03723, 0xe785300c, 0xe59f30c0, 0xe785b00c,
             "Ace Combat Xi skips its startup memory purge"},
            /*
             * Epic Zen Garden 1.1.0 (Thumb, not slid): -[IOSAppDelegate
             * application:didFinishLaunchingWithOptions:] picks its launch
             * image from the device type (0x58eaa0, from hw.machine) and the
             * screen height. It runs as an iPhone 6 (dynarmic_syscalls.cpp),
             * which shows the 16:9 iPhone 6 art stretched over an iPad. On an
             * iPad whose landscape screen is 1024 points tall, "not an
             * iPhone 6" takes the height branch: 0x58e6d0 "bl 0x58eaa0" ->
             * "movs r0, #0; nop". That branch loads Default-Landscape@2x but
             * turns it a quarter (UIImageOrientationRight, the iOS 7 portrait
             * window); 0x58ea4e "movs r0, #3" -> "movs r0, #0" keeps it
             * upright in the iOS 8 landscape window. The engine's own device
             * profile still sees the iPhone 6 (full resolution).
             */
            {0x0058e6d0, 0xc800f07c, 0xf9e6f000, 0xd116280c, 0xbf002000,
             "Zen Garden takes its iPad launch image on this iPad",
             ZenGardenNativeIPadSplash},
            {0x0058ea4c, 0xf07b4621, 0x2003ce42, 0xed9fe6cc, 0x2000ce42,
             "Zen Garden shows its iPad launch image upright",
             ZenGardenNativeIPadSplash},
            /*
             * Prince of Persia Classic 2.0.1 (iPhone UBI-050-WW at 0xd3498,
             * iPad HD UBI-048-WW at 0xdab7c; Thumb): cocos2d-x
             * CCFileUtils::fullPathFromRelativePath first passes every path
             * through getDataFolderName, which replaces EVERY "Data/" with
             * "Data_iPhone/" ("Data_iPad/"). cocos2d sends absolute paths
             * through it again (a sprite sheet's texture, built from the
             * resolved .plist path), and under LiveContainer the bundle
             * lives in .../Containers/Data/Application/<uuid>/Documents/
             * Applications/, so that becomes Containers/Data_iPhone/...: the
             * texture never opens, the menu's button sheet gets no frames,
             * and MainMenuLayer asserts pFrame != NULL right after the logo.
             * (Real iOS keeps bundles under /var/containers/Bundle/, with no
             * "Data/".) Rewrite only relative paths; the bundle has no
             * "Data/" folder of its own:
             *   cbz r0, 1f; ldrb r1, [r0]; cmp r1, #'/'; it ne;
             *   blne getDataFolderName; 1: bl <resolve>
             * then the shipped epilogue (str/ldr r0, add sp, pop). While the
             * function's code is unchanged, all five words apply together or
             * not at all (*PathCodeIntact). A breakpoint set and removed
             * inside it can leave blocks translated either way cached
             * together (debugger only).
             */
            {0x000d349c, 0x466fb580, 0x9002b083, 0xf72f9802, 0xb120b083,
             "Prince of Persia Classic keeps absolute paths out of Data/ rewriting",
             PrinceOfPersiaClassicPathCodeIntact},
            {0x000d34a0, 0x9002b083, 0xf72f9802, 0xf7fffff5, 0x292f7801,
             "Prince of Persia Classic keeps absolute paths out of Data/ rewriting",
             PrinceOfPersiaClassicPathCodeIntact},
            {0x000d34a4, 0xf72f9802, 0xf7fffff5, 0x9000fe73, 0xf72fbf18,
             "Prince of Persia Classic keeps absolute paths out of Data/ rewriting",
             PrinceOfPersiaClassicPathCodeIntact},
            {0x000d34a8, 0xf7fffff5, 0x9000fe73, 0x90019800, 0xf7fffff3,
             "Prince of Persia Classic keeps absolute paths out of Data/ rewriting",
             PrinceOfPersiaClassicPathCodeIntact},
            {0x000d34ac, 0x9000fe73, 0x90019800, 0xb0039801, 0x9001fe71,
             "Prince of Persia Classic keeps absolute paths out of Data/ rewriting",
             PrinceOfPersiaClassicPathCodeIntact},
            {0x000dab80, 0x466fb580, 0x9002b083, 0xf7299802, 0xb120b083,
             "Prince of Persia Classic HD keeps absolute paths out of Data/ rewriting",
             PrinceOfPersiaClassicHDPathCodeIntact},
            {0x000dab84, 0x9002b083, 0xf7299802, 0xf7fff969, 0x292f7801,
             "Prince of Persia Classic HD keeps absolute paths out of Data/ rewriting",
             PrinceOfPersiaClassicHDPathCodeIntact},
            {0x000dab88, 0xf7299802, 0xf7fff969, 0x9000fe73, 0xf729bf18,
             "Prince of Persia Classic HD keeps absolute paths out of Data/ rewriting",
             PrinceOfPersiaClassicHDPathCodeIntact},
            {0x000dab8c, 0xf7fff969, 0x9000fe73, 0x90019800, 0xf7fff967,
             "Prince of Persia Classic HD keeps absolute paths out of Data/ rewriting",
             PrinceOfPersiaClassicHDPathCodeIntact},
            {0x000dab90, 0x9000fe73, 0x90019800, 0xb0039801, 0x9001fe71,
             "Prince of Persia Classic HD keeps absolute paths out of Data/ rewriting",
             PrinceOfPersiaClassicHDPathCodeIntact},
            /*
             * Plants vs. Zombies 2 Chinese 1.0.3 (Thumb, PIE):
             * Wwise's CAkSrcAAC async header-decode task base constructor
             * (0x2d77b0) installs the abstract base vtable (vtable[0] ==
             * __cxa_pure_virtual), appends `this` to the global queue and
             * calls semaphore_signal + pthread_mutex_unlock BEFORE returning
             * to its only two callers (CAkSrcAAC<CAkSrcBaseEx> at 0x2d7f70 and
             * CAkSrcAAC<CAkSrcFileBaseHWDecoder> at 0x2d9884), which install
             * the derived vtable and owner pointer immediately afterward.
             * Under JIT compilation (cold return block) and multi-core host
             * scheduling, the worker thread (0x2d7990) wakes and invokes
             * vtable[0] before the caller writes the derived vptr -> SIGABRT
             * (__cxa_pure_virtual) as soon as gameplay audio starts.
             *
             * Initialize the derived vtable ([r6]) and owner ([r6, #0x3c])
             * BEFORE calling 0x2d77b0 in both callers (adjusting each
             * PC-relative movw offset by +6 and the BL offset by -18), and
             * change 0x2d77de "stm.w r4, {r0, r1}" to "str.w r1, [r4, #4]" so
             * the base ctor writes result=2 without clobbering the derived
             * vtable. All 3 spans are checked together so all 16 words apply
             * atomically or not at all.
             */
            {0x002d77dc, 0x91033008, 0xe8842102, 0x46280003, 0xf8c42102,
             "PvZ2 Wwise AAC task keeps derived vtable before enqueuing",
             PvZ2AsyncAACTaskCodeIntact},
            {0x002d77e0, 0xe8842102, 0x46280003, 0xece8f291, 0x46281004,
             "PvZ2 Wwise AAC task keeps derived vtable before enqueuing",
             PvZ2AsyncAACTaskCodeIntact},
            {0x002d7f6c, 0x25024606, 0x4630b1ce, 0xfc1ef7ff, 0xf64cb1ce,
             "PvZ2 Wwise AAC task keeps derived vtable before enqueuing",
             PvZ2AsyncAACTaskCodeIntact},
            {0x002d7f70, 0x4630b1ce, 0xfc1ef7ff, 0x5090f64c, 0xf2c05096,
             "PvZ2 Wwise AAC task keeps derived vtable before enqueuing",
             PvZ2AsyncAACTaskCodeIntact},
            {0x002d7f74, 0xfc1ef7ff, 0x5090f64c, 0x002ef2c0, 0x4478002e,
             "PvZ2 Wwise AAC task keeps derived vtable before enqueuing",
             PvZ2AsyncAACTaskCodeIntact},
            {0x002d7f78, 0x5090f64c, 0x002ef2c0, 0x68004478, 0x30086800,
             "PvZ2 Wwise AAC task keeps derived vtable before enqueuing",
             PvZ2AsyncAACTaskCodeIntact},
            {0x002d7f7c, 0x002ef2c0, 0x68004478, 0x60303008, 0x63f46030,
             "PvZ2 Wwise AAC task keeps derived vtable before enqueuing",
             PvZ2AsyncAACTaskCodeIntact},
            {0x002d7f80, 0x68004478, 0x60303008, 0x676663f4, 0xf7ff4630,
             "PvZ2 Wwise AAC task keeps derived vtable before enqueuing",
             PvZ2AsyncAACTaskCodeIntact},
            {0x002d7f84, 0x60303008, 0x676663f4, 0x7c2168e0, 0x6766fc15,
             "PvZ2 Wwise AAC task keeps derived vtable before enqueuing",
             PvZ2AsyncAACTaskCodeIntact},
            {0x002d9880, 0x25024606, 0x4630b1d6, 0xff94f7fd, 0xf24bb1d6,
             "PvZ2 Wwise AAC task keeps derived vtable before enqueuing",
             PvZ2AsyncAACTaskCodeIntact},
            {0x002d9884, 0x4630b1d6, 0xff94f7fd, 0x40a4f24b, 0xf2c040aa,
             "PvZ2 Wwise AAC task keeps derived vtable before enqueuing",
             PvZ2AsyncAACTaskCodeIntact},
            {0x002d9888, 0xff94f7fd, 0x40a4f24b, 0x002ef2c0, 0x4478002e,
             "PvZ2 Wwise AAC task keeps derived vtable before enqueuing",
             PvZ2AsyncAACTaskCodeIntact},
            {0x002d988c, 0x40a4f24b, 0x002ef2c0, 0x68004478, 0x30086800,
             "PvZ2 Wwise AAC task keeps derived vtable before enqueuing",
             PvZ2AsyncAACTaskCodeIntact},
            {0x002d9890, 0x002ef2c0, 0x68004478, 0x60303008, 0x63f46030,
             "PvZ2 Wwise AAC task keeps derived vtable before enqueuing",
             PvZ2AsyncAACTaskCodeIntact},
            {0x002d9894, 0x68004478, 0x60303008, 0xf8c463f4, 0xf7fd4630,
             "PvZ2 Wwise AAC task keeps derived vtable before enqueuing",
             PvZ2AsyncAACTaskCodeIntact},
            {0x002d9898, 0x60303008, 0xf8c463f4, 0x68e06094, 0xf8c4ff8b,
             "PvZ2 Wwise AAC task keeps derived vtable before enqueuing",
             PvZ2AsyncAACTaskCodeIntact},
            /*
             * Plants vs. Zombies 2 International 3.0.1 (Thumb, PIE): the exact same Wwise CAkSrcAAC async header-decode
             * task constructor race as Chinese 1.0.3 (base ctor 0x46e200,
             * callers CAkSrcAAC<CAkSrcBaseEx> at 0x46e9be and
             * CAkSrcAAC<CAkSrcFileBaseHWDecoder> at 0x4702d2).
             */
            {0x0046e22c, 0x91033008, 0xe8842102, 0x46280003, 0xf8c42102,
             "PvZ2 3.0.1 Wwise AAC task keeps derived vtable before enqueuing",
             PvZ2_301AsyncAACTaskCodeIntact},
            {0x0046e230, 0xe8842102, 0x46280003, 0xee9ef362, 0x46281004,
             "PvZ2 3.0.1 Wwise AAC task keeps derived vtable before enqueuing",
             PvZ2_301AsyncAACTaskCodeIntact},
            {0x0046e9bc, 0x25024606, 0x4630b1ce, 0xfc1ef7ff, 0xf246b1ce,
             "PvZ2 3.0.1 Wwise AAC task keeps derived vtable before enqueuing",
             PvZ2_301AsyncAACTaskCodeIntact},
            {0x0046e9c0, 0x4630b1ce, 0xfc1ef7ff, 0x2034f246, 0xf2c0203a,
             "PvZ2 3.0.1 Wwise AAC task keeps derived vtable before enqueuing",
             PvZ2_301AsyncAACTaskCodeIntact},
            {0x0046e9c4, 0xfc1ef7ff, 0x2034f246, 0x0043f2c0, 0x44780043,
             "PvZ2 3.0.1 Wwise AAC task keeps derived vtable before enqueuing",
             PvZ2_301AsyncAACTaskCodeIntact},
            {0x0046e9c8, 0x2034f246, 0x0043f2c0, 0x68004478, 0x30086800,
             "PvZ2 3.0.1 Wwise AAC task keeps derived vtable before enqueuing",
             PvZ2_301AsyncAACTaskCodeIntact},
            {0x0046e9cc, 0x0043f2c0, 0x68004478, 0x60303008, 0x63f46030,
             "PvZ2 3.0.1 Wwise AAC task keeps derived vtable before enqueuing",
             PvZ2_301AsyncAACTaskCodeIntact},
            {0x0046e9d0, 0x68004478, 0x60303008, 0x676663f4, 0xf7ff4630,
             "PvZ2 3.0.1 Wwise AAC task keeps derived vtable before enqueuing",
             PvZ2_301AsyncAACTaskCodeIntact},
            {0x0046e9d4, 0x60303008, 0x676663f4, 0x7c2168e0, 0x6766fc15,
             "PvZ2 3.0.1 Wwise AAC task keeps derived vtable before enqueuing",
             PvZ2_301AsyncAACTaskCodeIntact},
            {0x004702d0, 0x25024606, 0x4630b1d6, 0xff94f7fd, 0xf644b1d6,
             "PvZ2 3.0.1 Wwise AAC task keeps derived vtable before enqueuing",
             PvZ2_301AsyncAACTaskCodeIntact},
            {0x004702d4, 0x4630b1d6, 0xff94f7fd, 0x104cf644, 0xf2c01052,
             "PvZ2 3.0.1 Wwise AAC task keeps derived vtable before enqueuing",
             PvZ2_301AsyncAACTaskCodeIntact},
            {0x004702d8, 0xff94f7fd, 0x104cf644, 0x0043f2c0, 0x44780043,
             "PvZ2 3.0.1 Wwise AAC task keeps derived vtable before enqueuing",
             PvZ2_301AsyncAACTaskCodeIntact},
            {0x004702dc, 0x104cf644, 0x0043f2c0, 0x68004478, 0x30086800,
             "PvZ2 3.0.1 Wwise AAC task keeps derived vtable before enqueuing",
             PvZ2_301AsyncAACTaskCodeIntact},
            {0x004702e0, 0x0043f2c0, 0x68004478, 0x60303008, 0x63f46030,
             "PvZ2 3.0.1 Wwise AAC task keeps derived vtable before enqueuing",
             PvZ2_301AsyncAACTaskCodeIntact},
            {0x004702e4, 0x68004478, 0x60303008, 0xf8c463f4, 0xf7fd4630,
             "PvZ2 3.0.1 Wwise AAC task keeps derived vtable before enqueuing",
             PvZ2_301AsyncAACTaskCodeIntact},
            {0x004702e8, 0x60303008, 0xf8c463f4, 0x68e06094, 0xf8c4ff8b,
             "PvZ2 3.0.1 Wwise AAC task keeps derived vtable before enqueuing",
             PvZ2_301AsyncAACTaskCodeIntact},
            /*
             * PvZ2 (Chinese 1.0.3): 0x51bab8 splits the system version into
             * numbers. It copies the text into a stack buffer of its length
             * rounded up to 4, with no room for the terminating zero. Four
             * characters ("27.2") fill the buffer, and the zero clears the
             * low byte of the std::string pointer above it. Freeing that
             * string then usually aborts at launch ("pointer being freed was
             * not allocated"). Versions of its time had 3 or 5 characters.
             * Make room for the zero:
             *   51baf4 adds r0, #4       (was adds r0, #3)
             *   51baf6 bic  r0, r0, #3   (as shipped)
             */
            {0x0051baf4, 0x0c0cf850, 0xf0203003, 0xebad0003, 0xf0203004,
             "PvZ2 system version buffer has room for its terminating zero"},
            /*
             * Time Tangle 1.0.1 (Unity 4.5.2, ARM, iOS 7 SDK): OrientView
             * (0x6a4ef4) turns the GL view to the launch side before the
             * first level loads. On a system version of 8 or later it turns
             * the view relative to its controller. That is wrong for an app
             * built with the iOS 7 SDK, which keeps the old rotation rules:
             * the controller is landscape already, so the 320x568 view stayed
             * upright, and the main menu placed its corner buttons for an
             * upright screen. Always take the iOS 7 branch:
             *   6a4f64 cmp r0, #0        (_ios80orNewer)
             *   6a4f68 b   0x6a4f7c      (was beq)
             */
            {0x006a4f68, 0xe3500000, 0x0a000003, 0xe28d0088, 0xea000003,
             "Time Tangle turns its view by the iOS 7 rules it was built for"},
            /*
             * LEGO Ninjago: Skybound 12.6.38: DownloadRequest.parseDownloadTime
             * loops over the Cache-Control directives, but on "max-age=N" it
             * stores the split "max-age", "N" in the array it is looping
             * over. A third directive is then out of range, and the uncaught
             * exception leaves the game on its logo for good; LEGO's server
             * now sends "max-age=0, no-cache, no-store". Leave the loop there
             * (the age is already stored) instead of throwing:
             *   12ec5a b 0x12ed88        (was bl <make exception>)
             */
            {0x0012ec58, 0x458268e8, 0xf0e2d303, 0xf0e2d52b, 0xe095d303,
             "LEGO Skybound Cache-Control parser stops after max-age"},
            /*
             * Monster Hunter Freedom Unite 1.00.11 (Thumb): the game thread
             * hands each display list to the main thread and waits for it
             * (0x2a5d7c) with
             *     while (busy) { lock(mutex); unlock(mutex); }
             * The main thread holds that mutex only while it draws the list,
             * which it picks up on its next 30 fps tick. Until then the lock
             * is free and the loop spins a performance core without a single
             * system call: about 3 W on an iPhone 14 Pro for the whole game.
             * Yield before each try, so guest_yield_backoff.h lets the thread
             * sleep (200 us at a time). Once the main thread is drawing, the
             * lock blocks and wakes it as before. As above, a breakpoint set
             * inside the loop can mix old and new blocks (debugger only):
             *   2a5d88 ldrb r0, [r4, #5]; cbz r0, 0x2a5da2   (as shipped)
             *   2a5d8c blx  sched_yield
             *   2a5d90 add  r0, r4, #0x34; blx pthread_mutex_lock
             *   2a5d98 add  r0, r4, #0x34; blx pthread_mutex_unlock
             *   2a5da0 b    0x2a5d88
             */
            {0x002a5d8c, 0xb1507960, 0x0534f104, 0xf1194628, 0xedacf119,
             "Monster Hunter Freedom Unite yields while it waits for drawing",
             MonsterHunterDrawSyncCodeIntact},
            {0x002a5d90, 0x0534f104, 0xf1194628, 0x4628ed5a, 0x0034f104,
             "Monster Hunter Freedom Unite yields while it waits for drawing",
             MonsterHunterDrawSyncCodeIntact},
            {0x002a5d94, 0xf1194628, 0x4628ed5a, 0xed5ef119, 0xed58f119,
             "Monster Hunter Freedom Unite yields while it waits for drawing",
             MonsterHunterDrawSyncCodeIntact},
            {0x002a5d98, 0x4628ed5a, 0xed5ef119, 0x28007960, 0x0034f104,
             "Monster Hunter Freedom Unite yields while it waits for drawing",
             MonsterHunterDrawSyncCodeIntact},
            {0x002a5d9c, 0xed5ef119, 0x28007960, 0x6fe0d1f6, 0xed5cf119,
             "Monster Hunter Freedom Unite yields while it waits for drawing",
             MonsterHunterDrawSyncCodeIntact},
            {0x002a5da0, 0x28007960, 0x6fe0d1f6, 0x67e03801, 0x6fe0e7f2,
             "Monster Hunter Freedom Unite yields while it waits for drawing",
             MonsterHunterDrawSyncCodeIntact},
            /*
             * Snoopy's Street Fair 1.28.2 (Thumb, PIE):
             * BeelineAnalyticsHoover fetches its manifest from
             * http://ba.capcomcanada.com/ba/hoover_manifest.php. The retired
             * domain now returns HTTP 200 HTML, so parseManifest (0x6f413c)
             * fails JSON parsing and leaves manifestHash default-constructed
             * ({buf = NULL, offset = 0, length = 0}), then 0x6f408c still
             * saves hoover5data (0x6f4510 -> 0x6f5cec -> 0x6f65cc -> 0x6edaa0).
             * In 0x6edaa0's UTF-8 branch (0x6edbd2..0x6edbf4), it unconditionally
             * dereferences this->buf ("ldrd r2, r3, [r4]; ldr r2, [r2]") even
             * when buf is NULL and length is 0 -> SIGSEGV at 0x0. Replace the
             * 4-byte "ldrd r2, r3, [r4]" with 2-byte "ldmia r4!, {r2, r3}"
             * (r4 is immediately overwritten with NSUTF32LittleEndianStringEncoding,
             * shifting "add r1, pc" by -2 and adjusting movw #0x6ff2 -> #0x6ff4)
             * to make room for "cbz r2, 0x6edbf2" skipping the NULL deref so
             * initWithBytes:NULL length:0 returns @"" cleanly:
             *   6edbd2 movw  r1, #0x6ff4
             *   6edbd6 movt  r1, #0x15
             *   6edbda ldmia r4!, {r2, r3}
             *   6edbdc add   r1, pc
             *   6edbde ldr   r1, [r1]
             *   6edbe0 movw  r4, #0x100
             *   6edbe4 movt  r4, #0x9c00
             *   6edbe8 str   r4, [sp]
             *   6edbea cbz   r2, 0x6edbf2
             *   6edbec ldr   r2, [r2]
             *   6edbee add.w r2, r2, r3, lsl #2
             *   6edbf2 lsls  r3, r6, #2
             */
            {0x006edbd4, 0xf646ee98, 0xf2c071f2, 0xe9d40115, 0xf2c071f4,
             "Snoopy's Street Fair guards NULL buffer in BeelineAnalyticsString UTF-8 conversion",
             SnoopysFairBeelineToCStringCodeIntact},
            {0x006edbd8, 0xf2c071f2, 0xe9d40115, 0x44792300, 0xcc0c0115,
             "Snoopy's Street Fair guards NULL buffer in BeelineAnalyticsString UTF-8 conversion",
             SnoopysFairBeelineToCStringCodeIntact},
            {0x006edbdc, 0xe9d40115, 0x44792300, 0x1400f240, 0x68094479,
             "Snoopy's Street Fair guards NULL buffer in BeelineAnalyticsString UTF-8 conversion",
             SnoopysFairBeelineToCStringCodeIntact},
            {0x006edbe8, 0x4400f6c9, 0x68096812, 0x0283eb02, 0xb1129400,
             "Snoopy's Street Fair guards NULL buffer in BeelineAnalyticsString UTF-8 conversion",
             SnoopysFairBeelineToCStringCodeIntact},
            {0x006edbec, 0x68096812, 0x0283eb02, 0x940000b3, 0xeb026812,
             "Snoopy's Street Fair guards NULL buffer in BeelineAnalyticsString UTF-8 conversion",
             SnoopysFairBeelineToCStringCodeIntact},
            {0x006edbf0, 0x0283eb02, 0x940000b3, 0xee84f01c, 0x00b30283,
             "Snoopy's Street Fair guards NULL buffer in BeelineAnalyticsString UTF-8 conversion",
             SnoopysFairBeelineToCStringCodeIntact},
            /*
             * N.O.V.A. 2 HD 1.4.9 (ARM, not slid): the render thread locks the
             * global lifecycle mutex (0x4b8fdc, at 0x11a46c around GameInit and
             * 0x11a4e0 around every frame), while -[AppController
             * applicationDidBecomeActive:] (0xb9384) and the other lifecycle
             * callbacks lock 0x4b8fdc on the main thread (via 0x11ae2c).
             * On the first movie in PlayMovie (0xbb6e0), while still holding
             * 0x4b8fdc, the render thread sees *(uint8_t*)0x476af0 == 1 and
             * calls performSelectorOnMainThread:@selector(handleDisplayConnect:)
             * withObject:nil waitUntilDone:YES (0xbb754) right before queuing
             * startMovie: with waitUntilDone:NO (0xbb804). When modern UIScene
             * delivers applicationDidBecomeActive: asynchronously while GameInit
             * holds 0x4b8fdc (exposed once shared JIT translations let the
             * render thread beat scene activation), main blocks on 0x4b8fdc and
             * render blocks in -[_NSThreadPerformInfo wait]: permanent AB/BA
             * deadlock on a black screen. Pass waitUntilDone:NO (mov r3, #0) so
             * handleDisplayConnect: still runs on main FIFO before startMovie:
             * (and returns early when no external display is attached) without
             * blocking under 0x4b8fdc. Apply the same waitUntilDone:NO fix to
             * the orientationFix helper (0xba83c, called under 0x4b8fdc at
             * 0x2fe84).
             */
            {0x000bb734, 0xe30412f0, 0xe3a03001, 0xe3401047, 0xe3a03000,
             "N.O.V.A. 2 HD queues first-movie handleDisplayConnect: asynchronously"},
            {0x000ba868, 0xe30413dc, 0xe3a03001, 0xe3401047, 0xe3a03000,
             "N.O.V.A. 2 HD queues orientationFix asynchronously"},
            /*
             * Mirror's Edge 1.5.7 (iPhone, Thumb, PIE) and
             * Mirror's Edge for iPad 1.1.52 (ARM, non-PIE at 0x1000):
             * Mayhem::Request::HandleError converts [error localizedDescription]
             * and two error-dict strings via
             * [str cStringUsingEncoding:[NSString defaultCStringEncoding]]
             * (NSMacOSRomanStringEncoding = 30) and assigns the result straight
             * to std::string::operator=(const char *). Because EA's Mayhem
             * servers are retired, GetUserRequest::RequestIndirect hits an
             * NSXMLParser error on launch; on non-Latin iOS locales (Korean,
             * Japanese, Chinese, etc.) localizedDescription contains non-MacRoman
             * characters, so cStringUsingEncoding:30 returns NULL and
             * std::string::operator= crashes in strlen(NULL). Pass
             * NSUTF8StringEncoding (4) instead of [NSString defaultCStringEncoding]
             * ("mov r2, r0" -> "movs r2, #4" / "mov r2, #4") at all three sites.
             */
            {0x000d7204, 0xed6af178, 0xf6424602, 0xf2c050b2, 0xf6422204,
             "Mirror's Edge uses UTF-8 in Mayhem::Request::HandleError"},
            {0x000d72f0, 0xf1786810, 0x4602ecf4, 0x40c4f642, 0x2204ecf4,
             "Mirror's Edge uses UTF-8 in Mayhem::Request::HandleError"},
            {0x000d7330, 0xecd4f178, 0xf6424602, 0xf2c04086, 0xf6422204,
             "Mirror's Edge uses UTF-8 in Mayhem::Request::HandleError"},
            {0x000be828, 0xe1a0100a, 0xe1a02000, 0xe1a00008, 0xe3a02004,
             "Mirror's Edge for iPad uses UTF-8 in Mayhem::Request::HandleError"},
            {0x000be978, 0xe1a0100a, 0xe1a02000, 0xe1a00008, 0xe3a02004,
             "Mirror's Edge for iPad uses UTF-8 in Mayhem::Request::HandleError"},
            {0x000be9c8, 0xe1a01006, 0xe1a02000, 0xe1a00004, 0xe3a02004,
             "Mirror's Edge for iPad uses UTF-8 in Mayhem::Request::HandleError"},
            /*
             * Spore Origins 1.0.78 (armv6 Thumb, non-PIE at 0x1000): EA's
             * retired Synergy server (https://synergy.eamobile.com) now hits
             * AWS API Gateway and answers /m2u/api/core/getMessage with HTTP
             * 403 JSON {"message":"Missing Authentication Token"} (no
             * resultCode or messageId). EAMTX_Network never checks the HTTP
             * status code, so NetworkHandler_CallBack (0x88d1c) sees
             * [nil intValue] == 0 >= 0, builds an EAMTX_Message with
             * messageId == nil, and -[EAMTX_UserInfo showMessages] pops up a
             * "Missing Authentication Token" UIAlertView. Dismissing that alert
             * calls -[EAMTX_UserInfo messageFinished:keep:NO] (0x8bd30), which
             * does [m_ExcludedMessageIds addObject:nil] and crashes with
             * NSInvalidArgumentException. Skip building the dead-server
             * message at 0x89388 ("bne 0x8938c; b 0x896ec" -> "mov r8, r8;
             * b 0x896ec") and return immediately from -[EAMTX_UserInfo
             * showMessages] at 0x8bdac ("push {r4,r5,r7,lr}" -> "bx lr") so
             * any previously archived bogus message cannot crash either.
             */
            {0x00089388, 0x2e00e1b5, 0xe1afd100, 0x465948e3, 0xe1af46c0,
             "Spore Origins skips dead-server EAMTX getMessage popups"},
            {0x0008bdac, 0x0001a066, 0xaf02b5b0, 0x49114c10, 0xaf024770,
             "Spore Origins skips dead-server EAMTX showMessages alerts"},
            /*
             * ZombieSmash 2.2 (armv7 Thumb, PIE):
             * -[ZMTransactionManager flushQueue:] checks
             *   elapsed >= minIntervalBetweenComms && [force boolValue] && !isPaused
             * before calling -flushQueueImp, and otherwise reschedules itself
             * with force=nil and delay=max(0.0, minIntervalBetweenComms - elapsed).
             * Once 60s elapse (or a dead-server failure sets lastFlushDate to
             * +distantPast), scheduled flushQueue:nil callbacks fail the
             * [force boolValue] check at 0xbcc12 ("beq 0xbcc30") and reschedule
             * with delay=0.0 in an infinite main-runloop timer storm. Replacing
             * "beq 0xbcc30" (0xd00d) with "nop" (0xbf00) lets elapsed
             * non-forced flushes enter -flushQueueImp (which updates
             * lastFlushDate and backs off/stops cleanly).
             */
            {0x000bcc10, 0xf010e924, 0xd00d0fff, 0x20b6f242, 0xbf000fff,
             "ZombieSmash flushQueue:nil stops spinning at delay 0.0"},
            /*
             * Super Hexagon 1.3.0 (Adobe AIR 13, ARM, PIE):
             * Main.mainloop (0x2d3cd4) runs from flash.utils.Timer(4) inside
             * AIR's 60 Hz CADisplayLink tick and accumulates integer-ms
             * getTimer() deltas (16/17/17 ms) against _rate = 1000/60
             * (16.666666666666668 ms):
             *   if (_delta < _rate) return;
             *   _delta = fmod(_delta, _rate * 10);
             *   while (_delta >= _rate) { _delta -= _rate; update(); }
             *   render();
             * Whenever _delta wraps into [0, 0.667) (every ~22-30 s on a
             * ~59.96 Hz ProMotion 60 Hz panel, or permanently on ~2/3 of
             * launches at exact 60.000 Hz), every 16 ms tick fails
             * _delta < _rate and skips render(), locking the game into a
             * 40 FPS skip-every-3rd-frame burst for ~1.5 s (~25-30 frames).
             * Add first-update hysteresis (10.0 ms entry threshold) while
             * keeping exact _rate subtraction and _rate catch-up threshold
             * on subsequent loop iterations, so signed _delta repays any
             * sub-frame borrow on the next 17 ms tick with zero speed drift:
             *   2d3db4 ldr r10, [pc, #0x128]   (replaces redundant vstrmi _last;
             *                                   2d3dcc stores _last unconditionally;
             *                                   APSR untouched for 2d3db8 vmovmi)
             *   2d3dd0 vmov.f64 d8, #10.0      (first-update threshold = 10 ms)
             *   2d3df8 vcmpe.f64 d0, d8        (compare fmod result vs 10 ms)
             *   2d3e00 ldr r10, [pc, r10]      (uses preloaded literal offset)
             *   2d3e04 vldr d8, [r5, #348]     (reload exact _rate; flags intact)
             *   2d3e50 vldr d0, [r5, #380]     (reload _delta for back-edge)
             *   2d3e54 vcmpe.f64 d0, d8        (compare _delta vs exact _rate)
             */
            {0x002d3db4, 0xeef1fa10, 0x4d850b5b, 0x4eb01b40, 0xe59fa128,
             "Super Hexagon mainloop uses first-update hysteresis to avoid 40 FPS bursts",
             SuperHexagonMainloopCodeIntact},
            {0x002d3dd0, 0xed850b5b, 0xed958b57, 0xeeb41bc8, 0xeeb28b04,
             "Super Hexagon mainloop uses first-update hysteresis to avoid 40 FPS bursts",
             SuperHexagonMainloopCodeIntact},
            {0x002d3df8, 0xec410b10, 0xe59f10e4, 0xed850b5f, 0xeeb40bc8,
             "Super Hexagon mainloop uses first-update hysteresis to avoid 40 FPS bursts",
             SuperHexagonMainloopCodeIntact},
            {0x002d3e00, 0xed850b5f, 0xe79fa001, 0xeeb40bc8, 0xe79fa00a,
             "Super Hexagon mainloop uses first-update hysteresis to avoid 40 FPS bursts",
             SuperHexagonMainloopCodeIntact},
            {0x002d3e04, 0xe79fa001, 0xeeb40bc8, 0xeef1fa10, 0xed958b57,
             "Super Hexagon mainloop uses first-update hysteresis to avoid 40 FPS bursts",
             SuperHexagonMainloopCodeIntact},
            {0x002d3e50, 0x0580b010, 0xed958b57, 0xed950b5f, 0xed950b5f,
             "Super Hexagon mainloop uses first-update hysteresis to avoid 40 FPS bursts",
             SuperHexagonMainloopCodeIntact},
            {0x002d3e54, 0xed958b57, 0xed950b5f, 0xeaffffe9, 0xeeb40bc8,
             "Super Hexagon mainloop uses first-update hysteresis to avoid 40 FPS bursts",
             SuperHexagonMainloopCodeIntact},
            /*
             * Land Air Sea Warfare HD 2.2 (armv7 Thumb, non-PIE at 0x1000):
             * When Documents/settings.xml does not yet exist on first launch,
             * InitializeGame (0x6dc58 -> 0xb6430 -> 0x2cddc) calls
             * +[NSString stringWithContentsOfURL:encoding:error:] synchronously
             * on the main thread during MainWindow.nib decoding for
             * http://www.isotope244.com/list.html?install=true&product=35&source=i244-full.
             * That URL redirects to HTTPS and stalls until NSURLConnection's
             * 60 s default timeout, exceeding iOS's 20 s launch watchdog so
             * the app is killed before settings.xml is ever written (crashing
             * every launch). The only other caller of 0x2cddc (0xae720, the
             * coupon button) synchronously fetches dead host
             * http://www.isotope244order.com/getcpn.asp with the same 60 s
             * main-thread hang. Replace the blx objc_msgSend at 0x2cea0 with
             * "mov.w r0, #0" (0x0000f04f) so 0x2cddc releases its temporary
             * NSString and takes its normal offline failure path at 0x2cf94.
             */
            {0x0002cea0, 0x9500940c, 0xefd4f09e, 0xf64f4605, 0x0000f04f,
             "Land Air Sea Warfare HD skips dead synchronous install/coupon HTTP requests"},
            /*
             * Machines at War 3 1.0 (armv7 Thumb, PIE):
             * Same Isotope 244 synchronous URL helper (0xe83b4) as Land Air Sea
             * Warfare HD. During applicationDidFinishLaunching: ->
             * setRootViewController: -> -[EAGLView layoutSubviews], 0xd99f8
             * calls 0xe83b4 synchronously on the main thread for
             * http://www.isotope244.com/list.html?..., stalling in
             * +[NSString stringWithContentsOfURL:encoding:error:] until iOS's
             * 20 s launch watchdog kills the app. The only other caller of
             * 0xe83b4 (0xd2f14) synchronously fetches dead host
             * http://www.isotope244order.com/getcpn.asp (the background
             * metrics.html and notify- threads use separate helpers at 0xe81d4
             * and 0xe85e8). Replace the blx objc_msgSend at 0xe8478 with
             * "mov.w r0, #0" (0x0000f04f) so 0xe83b4 releases its temporary
             * NSString and takes its normal offline failure path at 0xe856c.
             */
            {0x000e8478, 0x9500940c, 0xec96f03d, 0xf6454605, 0x0000f04f,
             "Machines at War 3 skips dead synchronous install/coupon HTTP requests"},
        };
        constexpr size_t fixCount = sizeof(fixes) / sizeof(fixes[0]);
        static std::atomic<bool> logged[fixCount];
        /* Diagnostics: LC32_CODE_FIXES=0 runs every game's code as shipped. */
        static const bool fixesEnabled = [] {
            const char *value = getenv("LC32_CODE_FIXES");
            const bool enabled = !value || strcmp(value, "0") != 0;
            if (!enabled)
                fprintf(stderr, "LC32: code fixes disabled (LC32_CODE_FIXES=0)\n");
            return enabled;
        }();
        if (!fixesEnabled) return word;
        struct FixBloomFilter {
            uint64_t mask1 = 0;
            uint64_t mask2 = 0;
            static constexpr uint64_t Bit1(u32 addr) {
                return UINT64_C(1) << (((addr >> 2) ^ (addr >> 10)) & 63u);
            }
            static constexpr uint64_t Bit2(u32 addr) {
                return UINT64_C(1) << (((addr >> 6) ^ (addr >> 16)) & 63u);
            }
        };
        static const FixBloomFilter fixFilter = [] {
            FixBloomFilter filter;
            for (const GuestCodeFix &fix : fixes) {
                filter.mask1 |= FixBloomFilter::Bit1(fix.address);
                filter.mask2 |= FixBloomFilter::Bit2(fix.address);
            }
            return filter;
        }();
        const u32 mainSlide = sharedHandle.main_executable_slide;
        if (vaddr < mainSlide) return word;
        const u32 unslid = vaddr - mainSlide;
        if ((fixFilter.mask1 & FixBloomFilter::Bit1(unslid)) == 0 ||
                (fixFilter.mask2 & FixBloomFilter::Bit2(unslid)) == 0) {
            return word;
        }
        for (size_t index = 0; index < fixCount; ++index) {
            const GuestCodeFix &fix = fixes[index];
            if (unslid != fix.address || word != fix.original) continue;
            if (vaddr < 4 || vaddr > UINT32_MAX - 4) continue;
            u32 before = 0, after = 0;
            if (!read_guest_memory_with_permissions(vaddr - 4, &before,
                    sizeof(before), PROT_EXEC) ||
                !read_guest_memory_with_permissions(vaddr + 4, &after,
                    sizeof(after), PROT_EXEC) ||
                before != fix.before || after != fix.after) continue;
            if (fix.enabled && !fix.enabled()) continue;
            if (!logged[index].exchange(true))
                fprintf(stderr, "LC32: code fix at 0x%08x: %s\n", vaddr,
                    fix.description);
            return fix.replacement;
        }
        return word;
    }
    u16 MemoryReadThumbCode(u32 vaddr) {
        u16 code = 0;
        if (!read_guest_memory_with_permissions(
                vaddr, &code, sizeof(code),
                PROT_EXEC)) {
            return 0;
        }
//        printf("MemoryReadThumbCode[%s->%s:%d]: vaddr=0x%x, code=0x%04x\n", __FILE__, __func__, __LINE__, vaddr, code);
        return code;
    }

    /*
     * Yield to the remote debugger without running the built-in backtrace.
     * The latter reads more guest memory and can recursively fault before
     * gdbstub gets a chance to report the original stop.
     */
    void StopForDebugger(int signal, bool pendingSignal) {
        RecordGuestStopSignal(signal, pendingSignal);
        cpu->HaltExecution(LC32HaltReasonTrap);
    }

// FIXME: sometimes it will try to access 0x4, 0x8 and 0xc, I disassembled and found nothing, is there something to do with cpsr? For now let it do stuff in an empty page...
    void HandleBadMemoryAccess(
            const char *operation, u32 address) {
#if !IGNORE_BAD_MEM_ACCESS
        SetPendingGuestCrashMessage(
            "%s at guest address 0x%08x", operation, address);
        // Diagnostic frame walking is not guest execution.  A failed unwind
        // read must not replace the original debugger stop with SIGSEGV.
        if (!dumpingBacktrace) {
            if (guestDebuggerEnabled.load(std::memory_order_relaxed)) {
                StopForDebugger(SIGSEGV, true);
            } else {
                DumpCrashReport(SIGSEGV);
            }
        }
#endif
    }

    /*
     * Guest atomics (LDREX/STREX) always reach these callbacks: Dynarmic's
     * exclusive monitor reads through MemoryRead* and commits through
     * MemoryWriteExclusive*. The generic path takes the process-wide
     * guestVmMutex and a page lookup for each one, so every guest thread's
     * atomics serialized on one lock (~500k per second in Modern Combat 4).
     * While the JIT is running, an aligned access to a page published in
     * the JIT page table is exactly what the JIT itself would access
     * directly: use the host pointer and a real atomic instead.
     */
    template <typename T>
    T *DirectGuestPointerFromTable(void **table, u32 vaddr) {
        if ((vaddr & (sizeof(T) - 1)) != 0 || table == nullptr ||
                !CurrentThreadInGuestVmEpoch()) {
            return nullptr;
        }
        const u64 index = vaddr >> DYN_PAGE_BITS;
        if (index >= num_page_table_entries) {
            return nullptr;
        }
        const uintptr_t entry = reinterpret_cast<uintptr_t>(
            __atomic_load_n(&table[index], __ATOMIC_ACQUIRE));
        if (entry == 0 || GuestPageEverExternal(index)) {
            return nullptr;
        }
        const uintptr_t hostAddr = entry + static_cast<uintptr_t>(vaddr);
        if ((hostAddr & (sizeof(T) - 1)) != 0) {
            return nullptr;
        }
        return reinterpret_cast<T *>(hostAddr);
    }
    template <typename T>
    T *DirectGuestReadPointer(u32 vaddr) {
        return DirectGuestPointerFromTable<T>(page_table, vaddr);
    }
    template <typename T>
    T *DirectGuestWritePointer(u32 vaddr) {
        return DirectGuestPointerFromTable<T>(write_page_table, vaddr);
    }
    template <typename T>
    bool DirectExclusiveWrite(u32 vaddr, T value, T expected, bool &committed) {
        T *pointer = DirectGuestWritePointer<T>(vaddr);
        if (pointer == nullptr) {
            return false;
        }
        committed = __atomic_compare_exchange_n(pointer, &expected, value,
            false, __ATOMIC_ACQ_REL, __ATOMIC_RELAXED);
        return true;
    }

    bool TryQueueGuestBadAccessFault(
            const char *operation, u32 address, u32 size, bool isWrite) {
        if (dumpingBacktrace || !HasAnyGuestBadAccessExceptionPort()) {
            return false;
        }
        const mach_port_t threadPort = CurrentGuestThreadPortForExceptions();
        if (!GuestThreadHasBadAccessExceptionPort(threadPort)) {
            return false;
        }
        pendingMemoryFault.active = true;
        pendingMemoryFault.address = address;
        pendingMemoryFault.size = size;
        pendingMemoryFault.isWrite = isWrite;
        pendingMemoryFault.kernCode = GuestRangeHasAnyMappedPage(address, size)
            ? KERN_PROTECTION_FAILURE
            : KERN_INVALID_ADDRESS;
        pendingMemoryFault.operation = operation;
        cpu->HaltExecution(Dynarmic::HaltReason::MemoryAbort);
        return true;
    }

    bool ConsumePendingMemoryFault(GuestPendingMemoryFault *fault) {
        if (!pendingMemoryFault.active) {
            return false;
        }
        if (fault != nullptr) {
            *fault = pendingMemoryFault;
        }
        pendingMemoryFault = {};
        return true;
    }

    void ReportUnhandledMemoryFault(const GuestPendingMemoryFault &fault) {
        const char *op = fault.operation ? fault.operation : "MemoryAccess";
        fprintf(stderr, "%s[%s->%s:%d]: vaddr=0x%x\n",
            op, __FILE__, __func__, __LINE__, fault.address);
        HandleBadMemoryAccess(op, fault.address);
    }

    u8 MemoryRead8(u32 vaddr) override {
        if (u8 *direct = DirectGuestReadPointer<u8>(vaddr))
            return __atomic_load_n(direct, __ATOMIC_ACQUIRE);
        if (LC32ProfileActive) LC32ProfileAddSlowMemory(vaddr, 1, 0, cpu->IsExecuting(), __builtin_return_address(0));
        u8 value = 0;
        if (read_guest_memory_with_permissions(
                vaddr, &value, sizeof(value),
                PROT_READ)) {
#if TRACE_RW
            printf("Trace: read08(0x%04x) = 0x%01x\n", vaddr, value);
#endif
            return value;
        } else {
            if (TryQueueGuestBadAccessFault("MemoryRead8", vaddr, 1, false)) {
                return 0;
            }
            fprintf(stderr, "MemoryRead8[%s->%s:%d]: vaddr=0x%x\n", __FILE__, __func__, __LINE__, vaddr);
            HandleBadMemoryAccess("MemoryRead8", vaddr);
            return 0;
        }
    }
    u16 MemoryRead16(u32 vaddr, bool trace) {
        u16 value = 0;
        if (read_guest_memory_with_permissions(
                vaddr, &value, sizeof(value),
                PROT_READ)) {
#if TRACE_RW
            if (trace)
            printf("Trace: read16(0x%04x) = 0x%02x\n", vaddr, value);
#endif
            return value;
        } else {
            if (trace && TryQueueGuestBadAccessFault("MemoryRead16", vaddr, 2, false)) {
                return 0;
            }
            fprintf(stderr, "MemoryRead16[%s->%s:%d]: vaddr=0x%x\n", __FILE__, __func__, __LINE__, vaddr);
            // trace = tolerance bad mem access, else crash
            if(trace) {
                HandleBadMemoryAccess("MemoryRead16", vaddr);
            } else {
                SetPendingGuestCrashMessage(
                    "MemoryRead16 at guest address 0x%08x", vaddr);
                DumpCrashReport(SIGSEGV);
            }
            return 0;
        }
    }
    u16 MemoryRead16(u32 vaddr) override {
        if (u16 *direct = DirectGuestReadPointer<u16>(vaddr))
            return __atomic_load_n(direct, __ATOMIC_ACQUIRE);
        if (LC32ProfileActive) LC32ProfileAddSlowMemory(vaddr, 2, 0, cpu->IsExecuting(), __builtin_return_address(0));
        return MemoryRead16(vaddr, true);
    }
    u32 MemoryRead32(u32 vaddr, bool trace) {
        u32 value = 0;
        if (read_guest_memory_with_permissions(
                vaddr, &value, sizeof(value),
                PROT_READ)) {
            //printf("MemoryRead32[%s->%s:%d]: vaddr=0x%x, value=0x%x\n", __FILE__, __func__, __LINE__, vaddr, dest[0]);
#if TRACE_RW
            if (trace)
            printf("Trace: read32(0x%04x) = 0x%04x\n", vaddr, value);
#endif
            return value;
        } else {
            if (trace && TryQueueGuestBadAccessFault("MemoryRead32", vaddr, 4, false)) {
                return 0;
            }
            fprintf(stderr, "MemoryRead32[%s->%s:%d]: vaddr=0x%x\n", __FILE__, __func__, __LINE__, vaddr);
            // trace = tolerance bad mem access, else crash
            if(trace) {
                HandleBadMemoryAccess("MemoryRead32", vaddr);
            } else {
                SetPendingGuestCrashMessage(
                    "MemoryRead32 at guest address 0x%08x", vaddr);
                DumpCrashReport(SIGSEGV);
            }
            return 0;
        }
    }
    u32 MemoryRead32(u32 vaddr) override {
        if (u32 *direct = DirectGuestReadPointer<u32>(vaddr))
            return __atomic_load_n(direct, __ATOMIC_ACQUIRE);
        if (LC32ProfileActive) LC32ProfileAddSlowMemory(vaddr, 4, 0, cpu->IsExecuting(), __builtin_return_address(0));
        return MemoryRead32(vaddr, true);
    }
    u64 MemoryRead64(u32 vaddr) override {
        if (u64 *direct = DirectGuestReadPointer<u64>(vaddr))
            return __atomic_load_n(direct, __ATOMIC_ACQUIRE);
        if (LC32ProfileActive) LC32ProfileAddSlowMemory(vaddr, 8, 0, cpu->IsExecuting(), __builtin_return_address(0));
        u64 value = 0;
        if (read_guest_memory_with_permissions(
                vaddr, &value, sizeof(value),
                PROT_READ)) {
#if TRACE_RW
            printf("Trace: read64(0x%04x) = 0x%08llx\n", vaddr, value);
#endif
            return value;
        } else {
            if (TryQueueGuestBadAccessFault("MemoryRead64", vaddr, 8, false)) {
                return 0;
            }
            fprintf(stderr, "MemoryRead64[%s->%s:%d]: vaddr=0x%x\n", __FILE__, __func__, __LINE__, vaddr);
            HandleBadMemoryAccess("MemoryRead64", vaddr);
            return 0;
        }
    }

    void MemoryWrite8(u32 vaddr, u8 value) override {
#ifndef LC32_GUEST_MEMORY_WATCH_ADDRESS
        if (u8 *direct = DirectGuestWritePointer<u8>(vaddr)) {
            __atomic_store_n(direct, value, __ATOMIC_RELEASE);
            return;
        }
#endif
        if (LC32ProfileActive) LC32ProfileAddSlowMemory(vaddr, 1, 1, cpu->IsExecuting(), __builtin_return_address(0));
        if (write_guest_memory_with_permissions(
                vaddr, &value, sizeof(value),
                PROT_WRITE)) {
#if TRACE_RW
            printf("Trace: write08(0x%04x) = 0x%01x\n", vaddr, value);
#endif
        } else {
            if (TryQueueGuestBadAccessFault("MemoryWrite8", vaddr, 1, true)) {
                return;
            }
            fprintf(stderr, "MemoryWrite8[%s->%s:%d]: vaddr=0x%x\n", __FILE__, __func__, __LINE__, vaddr);
            HandleBadMemoryAccess("MemoryWrite8", vaddr);
        }
    }
    void MemoryWrite16(u32 vaddr, u16 value) override {
#ifndef LC32_GUEST_MEMORY_WATCH_ADDRESS
        if (u16 *direct = DirectGuestWritePointer<u16>(vaddr)) {
            __atomic_store_n(direct, value, __ATOMIC_RELEASE);
            return;
        }
#endif
        if (LC32ProfileActive) LC32ProfileAddSlowMemory(vaddr, 2, 1, cpu->IsExecuting(), __builtin_return_address(0));
        if (write_guest_memory_with_permissions(
                vaddr, &value, sizeof(value),
                PROT_WRITE)) {
#if TRACE_RW
            printf("Trace: write16(0x%04x) = 0x%02x\n", vaddr, value);
#endif
        } else {
            if (TryQueueGuestBadAccessFault("MemoryWrite16", vaddr, 2, true)) {
                return;
            }
            fprintf(stderr, "MemoryWrite16[%s->%s:%d]: vaddr=0x%x\n", __FILE__, __func__, __LINE__, vaddr);
            HandleBadMemoryAccess("MemoryWrite16", vaddr);
        }
    }
    void MemoryWrite32(u32 vaddr, u32 value) override {
#ifndef LC32_GUEST_MEMORY_WATCH_ADDRESS
        if (u32 *direct = DirectGuestWritePointer<u32>(vaddr)) {
            __atomic_store_n(direct, value, __ATOMIC_RELEASE);
            return;
        }
#endif
        if (LC32ProfileActive) LC32ProfileAddSlowMemory(vaddr, 4, 1, cpu->IsExecuting(), __builtin_return_address(0));
        if (write_guest_memory_with_permissions(
                vaddr, &value, sizeof(value),
                PROT_WRITE)) {
#if TRACE_RW
            printf("Trace: write32(0x%04x) = 0x%04x\n", vaddr, value);
#endif
        } else {
            if (TryQueueGuestBadAccessFault("MemoryWrite32", vaddr, 4, true)) {
                return;
            }
            fprintf(stderr, "MemoryWrite32[%s->%s:%d]: vaddr=0x%x\n", __FILE__, __func__, __LINE__, vaddr);
            HandleBadMemoryAccess("MemoryWrite32", vaddr);
        }
    }
    void MemoryWrite64(u32 vaddr, u64 value) override {
#ifndef LC32_GUEST_MEMORY_WATCH_ADDRESS
        if (u64 *direct = DirectGuestWritePointer<u64>(vaddr)) {
            __atomic_store_n(direct, value, __ATOMIC_RELEASE);
            return;
        }
#endif
        if (LC32ProfileActive) LC32ProfileAddSlowMemory(vaddr, 8, 1, cpu->IsExecuting(), __builtin_return_address(0));
        if (write_guest_memory_with_permissions(
                vaddr, &value, sizeof(value),
                PROT_WRITE)) {
#if TRACE_RW
            printf("Trace: write64(0x%04x) = 0x%08llx\n", vaddr, value);
#endif
        } else {
            if (TryQueueGuestBadAccessFault("MemoryWrite64", vaddr, 8, true)) {
                return;
            }
            fprintf(stderr, "MemoryWrite64[%s->%s:%d]: vaddr=0x%x\n", __FILE__, __func__, __LINE__, vaddr);
            HandleBadMemoryAccess("MemoryWrite64", vaddr);
        }
    }

    bool MemoryWriteExclusive8(u32 vaddr, u8 value, u8 expected) override {
        if (LC32ProfileActive) LC32ProfileAddExclusiveWrite();
        bool committed = false;
        if (DirectExclusiveWrite<u8>(vaddr, value, expected, committed))
            return committed;
        const ExclusiveGuestWriteResult result =
            compare_exchange_guest_memory_with_permissions(
                vaddr, value, expected);
        if (result == ExclusiveGuestWriteResult::Fault) {
            if (TryQueueGuestBadAccessFault("MemoryWriteExclusive8", vaddr, 1, true)) {
                return false;
            }
            fprintf(stderr, "MemoryWriteExclusive8[%s->%s:%d]: vaddr=0x%x\n", __FILE__, __func__, __LINE__, vaddr);
            HandleBadMemoryAccess("MemoryWriteExclusive8", vaddr);
        }
        return result ==
            ExclusiveGuestWriteResult::Committed;
    }
    bool MemoryWriteExclusive16(u32 vaddr, u16 value, u16 expected) override {
        if (LC32ProfileActive) LC32ProfileAddExclusiveWrite();
        bool committed = false;
        if (DirectExclusiveWrite<u16>(vaddr, value, expected, committed))
            return committed;
        const ExclusiveGuestWriteResult result =
            compare_exchange_guest_memory_with_permissions(
                vaddr, value, expected);
        if (result == ExclusiveGuestWriteResult::Fault) {
            if (TryQueueGuestBadAccessFault("MemoryWriteExclusive16", vaddr, 2, true)) {
                return false;
            }
            fprintf(stderr, "MemoryWriteExclusive16[%s->%s:%d]: vaddr=0x%x\n", __FILE__, __func__, __LINE__, vaddr);
            HandleBadMemoryAccess("MemoryWriteExclusive16", vaddr);
        }
        return result ==
            ExclusiveGuestWriteResult::Committed;
    }
    bool MemoryWriteExclusive32(u32 vaddr, u32 value, u32 expected) override {
        if (LC32ProfileActive) LC32ProfileAddExclusiveWrite();
        bool committed = false;
        if (DirectExclusiveWrite<u32>(vaddr, value, expected, committed))
            return committed;
        const ExclusiveGuestWriteResult result =
            compare_exchange_guest_memory_with_permissions(
                vaddr, value, expected);
        if (result == ExclusiveGuestWriteResult::Fault) {
            if (TryQueueGuestBadAccessFault("MemoryWriteExclusive32", vaddr, 4, true)) {
                return false;
            }
            fprintf(stderr, "MemoryWriteExclusive32[%s->%s:%d]: vaddr=0x%x\n", __FILE__, __func__, __LINE__, vaddr);
            HandleBadMemoryAccess("MemoryWriteExclusive32", vaddr);
        }
        return result ==
            ExclusiveGuestWriteResult::Committed;
    }
    bool MemoryWriteExclusive64(u32 vaddr, u64 value, u64 expected) override {
        if (LC32ProfileActive) LC32ProfileAddExclusiveWrite();
        bool committed = false;
        if (DirectExclusiveWrite<u64>(vaddr, value, expected, committed))
            return committed;
        const ExclusiveGuestWriteResult result =
            compare_exchange_guest_memory_with_permissions(
                vaddr, value, expected);
        if (result == ExclusiveGuestWriteResult::Fault) {
            if (TryQueueGuestBadAccessFault("MemoryWriteExclusive64", vaddr, 8, true)) {
                return false;
            }
            fprintf(stderr, "MemoryWriteExclusive64[%s->%s:%d]: vaddr=0x%x\n", __FILE__, __func__, __LINE__, vaddr);
            HandleBadMemoryAccess("MemoryWriteExclusive64", vaddr);
        }
        return result ==
            ExclusiveGuestWriteResult::Committed;
    }

    void InterpreterFallback(u32 pc, std::size_t num_instructions) override {
        cpu->HaltExecution();
        std::optional<std::uint32_t> code = MemoryReadCode(pc);
        SetPendingGuestCrashMessage(
            "Interpreter fallback at 0x%08x for %zu instruction(s)%s0x%08x",
            pc, num_instructions, code ? ", instruction=" : ", unreadable instruction ",
            code.value_or(0));
        if(code) {
            fprintf(stderr, "Unicorn fallback @ 0x%x for %lu instructions (instr = 0x%08X)", pc, num_instructions, *(cpsr->isThumb() ? MemoryReadThumbCode(pc) : MemoryReadCode(pc)));
        }
        cpu->Regs()[Reg::PC] = pc;
        DumpCrashReport(SIGILL);
    }

    void ExceptionRaised(u32 pc, Dynarmic::A32::Exception exception) override {
        const bool isBkpt =
            exception == Dynarmic::A32::Exception::Breakpoint;
        if (isBkpt && ConsumeGuestSoftwareTracepoint(pc, cpu)) {
            return;
        }
        const bool isDebuggerBreakpoint =
            isBkpt && Dynarmic_debugger_has_breakpoint(pc);
        const bool inspectInstruction =
            isBkpt ||
            exception == Dynarmic::A32::Exception::UndefinedInstruction ||
            exception == Dynarmic::A32::Exception::UnpredictableInstruction ||
            exception == Dynarmic::A32::Exception::DecodeError;
        u32 code = 0;
        if (inspectInstruction) {
            code = cpsr->isThumb() ? MemoryReadThumbCode(pc)
                                   : MemoryReadCode(pc).value_or(0);
        }
        int signal = SIGABRT;
        bool replayInstruction = false;

        switch (exception) {
        case Dynarmic::A32::Exception::Breakpoint:
            signal = SIGTRAP;
            break;
        case Dynarmic::A32::Exception::UndefinedInstruction:
        case Dynarmic::A32::Exception::UnpredictableInstruction:
        case Dynarmic::A32::Exception::DecodeError:
            signal = SIGILL;
            replayInstruction = true;
            break;
        case Dynarmic::A32::Exception::NoExecuteFault:
            signal = SIGSEGV;
            replayInstruction = true;
            break;
        default:
            break;
        }

        // LLVM uses UDF #0xDEFE for an explicit trap. It is a bad-instruction
        // fault, not a debugger breakpoint.
        if ((code & 0xFFFF) == 0xDEFE) {
            signal = SIGILL;
            replayInstruction = true;
        }

        /*
         * Dynarmic has already advanced r15 when it invokes ExceptionRaised.
         * Synchronous faults must replay the faulting instruction.  A
         * debugger-planted BKPT must also report the breakpoint's address so
         * LLDB can match it and temporarily restore/step the original
         * instruction.  A BKPT that belongs to the guest itself keeps the
         * architectural post-instruction PC.
         */
        if (replayInstruction || isDebuggerBreakpoint) {
            cpu->Regs()[Reg::PC] = pc;
        }

        if (isBkpt) {
            if (guestDebuggerEnabled.load(std::memory_order_relaxed)) {
                fprintf(stderr, "%s breakpoint at 0x%08x\n",
                        isDebuggerBreakpoint ? "Debugger-managed" : "Guest",
                        pc);
                StopForDebugger(SIGTRAP, false);
            } else {
                printf("Breakpoint!\n");
                SetPendingGuestCrashMessage(
                    "Guest breakpoint at 0x%08x", pc);
                DumpCrashReport(SIGTRAP, false);
            }
            return;
        }

        if ((code & 0xFFFF) == 0xDEFE) {
            SetPendingGuestCrashMessageIfEmpty(
                "Guest trap at pc=0x%08x, exception=%d, instruction=0x%08x",
                pc, static_cast<int>(exception), code);
            printf("ExceptionRaised[%s->%s:%d]: pc=0x%x, exception=%d, code=TRAP\n", __FILE__, __func__, __LINE__, pc, exception);
            DumpCrashReport(signal);
        } else {
            SetPendingGuestCrashMessageIfEmpty(
                "Guest exception at pc=0x%08x, exception=%d, instruction=0x%08x",
                pc, static_cast<int>(exception), code);
            printf("ExceptionRaised[%s->%s:%d]: pc=0x%x, exception=%d, code=0x%08X\n", __FILE__, __func__, __LINE__, pc, exception, code);
            DumpCrashReport(signal);
        }
    }

    void DumpCrashReport(int signal = SIGABRT, bool pendingSignal = true) {
#ifdef LC32_GUEST_MEMORY_WATCH_ADDRESS
        LogGuestMemoryWatchConsistency("crash");
#endif
        if (guestDebuggerEnabled.load(std::memory_order_acquire)) {
            pendingGuestAbortMetadata = {};
            pendingGuestCrashMessage.clear();
            StopForDebugger(signal, pendingSignal);
            return;
        }

        const GuestAbortMetadata &metadata =
            pendingGuestAbortMetadata;
        const char *fallbackError = !metadata.reason.empty()
            ? metadata.reason.c_str()
            : (!pendingGuestCrashMessage.empty()
                ? pendingGuestCrashMessage.c_str()
                : "(no guest error text)");
        const auto registers = cpu->Regs();
        char fallbackReason[LC32_OS_REASON_STRING_MAX + 1];
        snprintf(fallbackReason, sizeof(fallbackReason),
            "LiveExec32 guest %s (%d); crash report construction failed\n"
            "Error: %.*s\n"
            "Registers: r0=%08x r1=%08x r2=%08x r3=%08x "
            "r4=%08x r5=%08x r6=%08x r7=%08x "
            "r8=%08x r9=%08x r10=%08x r11=%08x r12=%08x "
            "sp=%08x lr=%08x pc=%08x cpsr=%08x",
            GuestSignalName(signal), signal,
            static_cast<int>(LC32_GUEST_ERROR_IN_COMPACT_REASON_MAX),
            fallbackError,
            registers[0], registers[1], registers[2], registers[3],
            registers[4], registers[5], registers[6], registers[7],
            registers[8], registers[9], registers[10], registers[11],
            registers[12], registers[13], registers[14], registers[15],
            cpu->Cpsr());
        const uint32_t fallbackNamespace =
            GuestAbortReasonNamespace(metadata);
        const uint64_t fallbackCode =
            GuestAbortReasonCode(metadata);

        try {
            DumpBacktrace(true, signal, pendingSignal);
        } catch (const GuestCrashExceptionPayload &crash) {
            dumpingBacktrace = false;
            LC32ThrowGuestCrashException(
                crash.report.data(), crash.report.size(),
                crash.fallbackNamespace, crash.fallbackCode,
                crash.fallbackReason.c_str());
        } catch (const std::exception &exception) {
            dumpingBacktrace = false;
            HaltAllGuestJits(LC32HaltReasonTrap);
            fprintf(stderr,
                "LiveExec32 failed to construct guest crash report: %s\n%s\n",
                exception.what(), fallbackReason);
            fflush(stderr);
            abort_with_reason(fallbackNamespace, fallbackCode,
                fallbackReason, 0);
        } catch (...) {
            dumpingBacktrace = false;
            HaltAllGuestJits(LC32HaltReasonTrap);
            fprintf(stderr,
                "LiveExec32 failed to construct guest crash report\n%s\n",
                fallbackReason);
            fflush(stderr);
            abort_with_reason(fallbackNamespace, fallbackCode,
                fallbackReason, 0);
        }
    }

    void DumpBacktrace(bool crash,
                       int signal = SIGABRT,
                       bool pendingSignal = true) {
        if (dumpingBacktrace) {
            fprintf(stderr, "Caught error while dumping call stack\n");
            if (crash) {
                HaltAllGuestJits(LC32HaltReasonTrap);
            }
            return;
        }
        if (crash) {
            CommitGuestStopSignal(signal, pendingSignal);
            HaltAllGuestJits(LC32HaltReasonTrap);
            if (guestCrashTerminationStarted.exchange(
                    true, std::memory_order_acq_rel)) {
                return;
            }
        }
        dumpingBacktrace = true;

        GuestAbortMetadata abortMetadata;
        std::string crashMessage;
        if (crash) {
            abortMetadata = std::move(pendingGuestAbortMetadata);
            pendingGuestAbortMetadata = {};
            crashMessage = std::move(pendingGuestCrashMessage);
            pendingGuestCrashMessage.clear();
        }

        const auto registers = cpu->Regs();
        const u32 cpsrValue = cpu->Cpsr();
        const std::vector<GuestImageSnapshot> images =
            SnapshotGuestImages();
        const std::vector<GuestCrashAnnotation> annotations =
            CollectGuestCrashAnnotations(images);

        std::array<symbolicated_call, 0x100> callStack{};
        int callStackLength = 0;
        const auto appendAddress = [&](u32 address) {
            if (address == 0 || callStackLength >=
                    static_cast<int>(callStack.size())) {
                return;
            }
            callStack[callStackLength++].address = address & ~1u;
        };
        const auto appendReturnAddress = [&](u32 returnAddress) {
            if (returnAddress == 0) {
                return;
            }
            const u32 instructionSize =
                (returnAddress & 1u) != 0 ? 2u : 4u;
            const u32 normalizedAddress = returnAddress & ~1u;
            appendAddress(normalizedAddress >= instructionSize
                ? normalizedAddress - instructionSize
                : normalizedAddress);
        };
        // The register dump should agree with frame zero: PC is the current
        // architectural location, while LR and frame-chain entries are
        // return addresses and need to be moved back to their ARM/Thumb call.
        appendAddress(registers[Reg::PC]);
        appendReturnAddress(registers[Reg::LR]);

        u32 framePointer = registers[7];
        std::unordered_set<u32> visitedFramePointers;
        std::string unwindMessage;
        while (framePointer != 0 &&
                callStackLength < static_cast<int>(callStack.size())) {
            if ((framePointer & 3) != 0 ||
                    framePointer > UINT32_MAX - 8) {
                AppendCrashReportFormat(unwindMessage,
                    "unwind stopped at invalid frame pointer 0x%08x",
                    framePointer);
                break;
            }
            if (!visitedFramePointers.insert(framePointer).second) {
                AppendCrashReportFormat(unwindMessage,
                    "unwind stopped at cyclic frame pointer 0x%08x",
                    framePointer);
                break;
            }
            u32 nextFramePointer = 0;
            u32 returnAddress = 0;
            if (!read_guest_memory_with_permissions(
                    framePointer, &nextFramePointer,
                    sizeof(nextFramePointer), PROT_READ) ||
                    !read_guest_memory_with_permissions(
                    framePointer + 4, &returnAddress,
                    sizeof(returnAddress), PROT_READ)) {
                AppendCrashReportFormat(unwindMessage,
                    "unwind stopped at unreadable frame pointer 0x%08x",
                    framePointer);
                break;
            }
            appendReturnAddress(returnAddress);
            framePointer = nextFramePointer;
        }
        if (framePointer != 0 &&
                callStackLength == static_cast<int>(callStack.size()) &&
                unwindMessage.empty()) {
            unwindMessage = "unwind stopped at the 256-frame limit";
        }
        symbolicate_call_stack(
            callStack.data(), callStackLength, images);

        std::string report;
        AppendCrashReportFormat(report,
            "LiveExec32 guest %s report\n"
            "Signal: %s (%d)\n",
            crash ? "crash" : "branch",
            GuestSignalName(signal), signal);
        if (abortMetadata.valid) {
            AppendCrashReportFormat(report,
                "Guest abort: namespace=%u, code=0x%llx, "
                "payload_size=0x%x, flags=0x%llx\n",
                abortMetadata.reasonNamespace,
                static_cast<unsigned long long>(
                    abortMetadata.reasonCode),
                abortMetadata.payloadSize,
                static_cast<unsigned long long>(
                    abortMetadata.reasonFlags));
            if (!abortMetadata.reason.empty()) {
                AppendCrashReportFormat(report,
                    "Guest error: %s\n",
                    abortMetadata.reason.c_str());
            }
        }
        if (!crashMessage.empty()) {
            AppendCrashReportFormat(report,
                "Emulator error: %s\n", crashMessage.c_str());
        }
        AppendCrashReportFormat(report,
            "Registers:\n"
            " r0 0x%08x  r1 0x%08x  r2 0x%08x  r3 0x%08x\n"
            " r4 0x%08x  r5 0x%08x  r6 0x%08x  r7 0x%08x\n"
            " r8 0x%08x  r9 0x%08x r10 0x%08x r11 0x%08x\n"
            "r12 0x%08x  sp 0x%08x  lr 0x%08x  pc 0x%08x\n"
            "CPSR: 0x%08x thumb(%d) N(%d) Z(%d) C(%d) V(%d)\n",
            registers[0], registers[1], registers[2], registers[3],
            registers[4], registers[5], registers[6], registers[7],
            registers[8], registers[9], registers[10], registers[11],
            registers[12], registers[13], registers[14], registers[15],
            cpsrValue, threadHandle.cpsr->isThumb(),
            threadHandle.cpsr->isNegative(), threadHandle.cpsr->isZero(),
            threadHandle.cpsr->hasCarry(), threadHandle.cpsr->isOverflow());

        AppendCrashReportText(report, "Call stack:\n");
        for (int index = 0; index < callStackLength; ++index) {
            const symbolicated_call &call = callStack[index];
            AppendCrashReportFormat(report,
                "%3d: 0x%08x", index, call.address);
            if (!call.imageName.empty()) {
                const char *symbolName = call.symbolName.c_str();
                if (symbolName[0] == '_') {
                    ++symbolName;
                }
                AppendCrashReportFormat(report,
                    " %s`%s + 0x%x",
                    call.imageName.c_str(),
                    call.symbolName.empty()
                        ? "(unknown symbol)"
                        : symbolName,
                    call.symbolOffset);
            }
            AppendCrashReportText(report, "\n");
        }
        if (!unwindMessage.empty()) {
            AppendCrashReportFormat(report,
                "  [%s]\n", unwindMessage.c_str());
        }

        AppendCrashReportText(report, "Binary images:\n");
        for (size_t index = 0; index < images.size(); ++index) {
            AppendCrashReportFormat(report,
                "%3zu: 0x%08x-0x%08x %s\n",
                index, images[index].start, images[index].end,
                images[index].name.c_str());
        }
        for (const GuestCrashAnnotation &annotation : annotations) {
            if (annotation.message == abortMetadata.reason) {
                continue;
            }
            AppendCrashReportFormat(report,
                "Crash message from %s: %s (cause: 0x%llx)\n",
                annotation.imageName.c_str(),
                annotation.message.c_str(),
                static_cast<unsigned long long>(annotation.abortCause));
        }

        if (!crash) {
            fwrite(report.data(), 1, report.size(), stderr);
            fflush(stderr);
            dumpingBacktrace = false;
            return;
        }

        std::string compactError;
        if (!abortMetadata.reason.empty()) {
            compactError = abortMetadata.reason;
        } else if (!annotations.empty()) {
            compactError = annotations.front().message;
            if (!crashMessage.empty() &&
                    crashMessage != compactError) {
                compactError += " | Emulator: ";
                compactError += crashMessage;
            }
        } else if (!crashMessage.empty()) {
            compactError = crashMessage;
        }

        std::string compactReason;
        AppendCrashReportFormat(compactReason,
            "LiveExec32 guest %s (%d)",
            GuestSignalName(signal), signal);
        if (abortMetadata.valid) {
            AppendCrashReportFormat(compactReason,
                "; abort ns=%u code=0x%llx",
                abortMetadata.reasonNamespace,
                static_cast<unsigned long long>(
                    abortMetadata.reasonCode));
        }
        compactReason += '\n';
        if (!compactError.empty()) {
            compactReason += "Error: ";
            compactReason += SanitizeCompactCrashText(
                compactError,
                LC32_GUEST_ERROR_IN_COMPACT_REASON_MAX);
            compactReason += '\n';
        }
        AppendCrashReportFormat(compactReason,
            "Registers: r0=%08x r1=%08x r2=%08x r3=%08x "
            "r4=%08x r5=%08x r6=%08x r7=%08x\n"
            "r8=%08x r9=%08x r10=%08x r11=%08x r12=%08x "
            "sp=%08x lr=%08x pc=%08x cpsr=%08x\n",
            registers[0], registers[1], registers[2], registers[3],
            registers[4], registers[5], registers[6], registers[7],
            registers[8], registers[9], registers[10], registers[11],
            registers[12], registers[13], registers[14], registers[15],
            cpsrValue);

        std::string compactFrames = "Call stack:";
        for (int index = 0; index < callStackLength; ++index) {
            std::string entry;
            AppendCrashReportFormat(entry, " %d=%08x", index,
                callStack[index].address);
            if (!callStack[index].imageName.empty()) {
                entry += '@';
                entry += SanitizeCompactCrashText(
                    GuestImageBasename(callStack[index].imageName), 40);
            }
            if (compactFrames.size() + entry.size() > 180) {
                compactFrames += " ...";
                break;
            }
            compactFrames += entry;
        }
        compactReason += compactFrames;
        compactReason += '\n';

        std::string compactImages = "Binary images:";
        std::unordered_set<std::string> emittedImageNames;
        const auto appendCompactImage = [&](
                const GuestImageSnapshot &image) {
            if (emittedImageNames.count(image.name) != 0) {
                return true;
            }
            std::string entry;
            const std::string imageName = SanitizeCompactCrashText(
                GuestImageBasename(image.name), 48);
            AppendCrashReportFormat(entry,
                " %08x-%08x=%s", image.start, image.end,
                imageName.c_str());
            if (compactImages.size() + entry.size() > 130) {
                return false;
            }
            emittedImageNames.insert(image.name);
            compactImages += entry;
            return true;
        };
        bool imageSpaceAvailable = true;
        if (!images.empty()) {
            imageSpaceAvailable = appendCompactImage(images.front());
        }
        for (int frameIndex = 0;
                frameIndex < callStackLength && imageSpaceAvailable;
                ++frameIndex) {
            const u32 address = callStack[frameIndex].address;
            for (const GuestImageSnapshot &image : images) {
                if (address >= image.start && address < image.end) {
                    imageSpaceAvailable = appendCompactImage(image);
                    break;
                }
            }
        }
        if (!imageSpaceAvailable) {
            compactImages += " ...";
        }
        compactReason += compactImages;

        dumpingBacktrace = false;
        ThrowGuestCrashExceptionPayload(
            abortMetadata, std::move(report), std::move(compactReason));
    }

    void CallSVC(u32 swi) override {
        // Blocking waits hold no raw guest pointers (they copy, or use guest
        // addresses only as keys): let unmapped guest memory be reclaimed
        // meanwhile (see GuestVmEpochPark).
        const int number = (int)cpu->Regs()[12];
        if (!GuestSVCIsPolling(number, cpu->Regs())) {
            LC32GuestYieldNoteWork();
        }
        // Time blocked on a lock is not spent computing.
        struct LockWait {
            const uint64_t start;
            ~LockWait() {
                if (start)
                    LC32GuestYieldNoteLockWait(mach_absolute_time() - start);
            }
        } lockWait{number == 301 || number == 515 ? mach_absolute_time() : 0};
        if (GuestSVCMayPark(number)) {
            GuestVmEpochPark park(CurrentGuestVmEpochParticipantForThread());
            CallSVCProfiled(swi);
            return;
        }
        CallSVCProfiled(swi);
    }

    bool guestYieldSlept = false; // for the profiler
    static LC32Launch::Work LaunchWork(int number, bool inJit) {
        using Work = LC32Launch::Work;
        // Indirect SYS_syscall recurses into the target, so count only
        // the inner invocation. A bridge halt inside the JIT does no work.
        switch (number) {
        case SYS_read: case SYS_read_nocancel: case SYS_readv: case SYS_readv_nocancel:
        case SYS_pread: case SYS_pread_nocancel:
            return Work::FileRead;
        case SYS_write: case SYS_write_nocancel: case SYS_writev: case SYS_writev_nocancel:
        case SYS_pwrite: case SYS_pwrite_nocancel:
            return Work::FileWrite;
        case SYS_open: case SYS_open_nocancel: case SYS_close: case SYS_close_nocancel:
        case SYS_stat64: case SYS_fstat64: case SYS_lstat64: case SYS_access:
        case SYS_readlink: case SYS_getdirentries64: case SYS_lseek:
        case SYS_statfs64: case SYS_fstatfs64:
            return Work::FileMetadata;
        case SYS_mmap:
            return Work::FileMap;
        case 1002: case 1006:
            if (!inJit) return Work::Bridge;
            break;
        }
        return Work::Count;
    }

    void CallSVCProfiled(u32 swi) {
        if (LC32Launch::Measuring()) {
            const int number = (int)cpu->Regs()[12];
            const bool inJit = cpu->IsExecuting();
            const auto work = LaunchWork(number, inJit);
            if (work != LC32Launch::Work::Count) {
                const char* detail = nullptr;
                if (!inJit && number == 1006) {
                    const u64 rawSel = (u64)cpu->Regs()[2] | ((u64)cpu->Regs()[3] << 32);
                    const SEL sel = (SEL)(rawSel & ~LC32_HOST_SELECTOR_FLAG_MASK);
                    if (sel) detail = sel_getName(sel);
                }
                LC32Launch::Sample sample(work, detail);
                CallSVCWithThreadProfile(swi);
                const bool transfer = work == LC32Launch::Work::FileRead ||
                                      work == LC32Launch::Work::FileWrite;
                if (transfer) sample.SetUnits(cpsr->hasCarry() ? 0 : cpu->Regs()[0]);
                return;
            }
        }
        CallSVCWithThreadProfile(swi);
    }

    void CallSVCWithThreadProfile(u32 swi) {
        if (!LC32ProfileActive) {
            CallSVCImpl(swi);
            return;
        }
        const int number = (int)cpu->Regs()[12];
        const bool insideRun = cpu->IsExecuting();
        // Host calls run outside the JIT (inside, they only halt it).
        const void *hostKey = nullptr;
        int hostSelector = 0;
        if (!insideRun && (number == 1002 || number == 1006)) {
            const int base = number == 1002 ? 0 : 2;
            hostKey = (const void *)((u64)cpu->Regs()[base] |
                ((u64)cpu->Regs()[base + 1] << 32));
            hostSelector = number == 1006;
        }
        const u32 mutexWaitAddr =
            (number == SYS_psynch_mutexwait) ? cpu->Regs()[0] : 0;
        const uint64_t start = mach_absolute_time();
        CallSVCImpl(swi);
        const uint64_t ticks = mach_absolute_time() - start;
        LC32ProfileAddSVC(guestYieldSlept
            ? LC32ProfileYieldSleepNumber : number, insideRun, ticks);
        guestYieldSlept = false;
        if (mutexWaitAddr) LC32ProfileNoteSlowMutexWait(mutexWaitAddr, ticks);
        if (hostKey) LC32ProfileAddHostCall(hostKey, hostSelector, ticks);
        if (insideRun) LC32ProfileNoteFpscr(cpu->Fpscr());
    }
    void CallSVCImpl(u32 swi) {
        int NR = cpu->Regs()[12];
        if (swi == 0 && cpu->Regs()[5] == POST_CALLBACK_SYSCALL_NUMBER && cpu->Regs()[7] == 0) { // postCallback
            int number = cpu->Regs()[4];
/*
            Svc svc = svcMemory.getSvc(number);
            if (svc != null) {
                svc.handlePostCallback(emulator);
                    return;
            }
            backend.emu_stop();
*/
            printf("svc number: %d\n", number);
            SetPendingGuestCrashMessage(
                "Unhandled post-callback SVC number %d", number);
            DumpCrashReport();
            return;
        }
        if (swi == 0 && cpu->Regs()[5] == PRE_CALLBACK_SYSCALL_NUMBER && cpu->Regs()[7] == 0) { // preCallback
            int number = cpu->Regs()[4];
/*
            Svc svc = svcMemory.getSvc(number);
            if (svc != null) {
                svc.handlePreCallback(emulator);
                return;
             }
            backend.emu_stop();
*/
            printf("Unhandled svc number: %d\n", number);
            SetPendingGuestCrashMessage(
                "Unhandled pre-callback SVC number %d", number);
            DumpCrashReport();
            return;
        }
        if (swi != DARWIN_SWI_SYSCALL) {
            if (swi == (cpsr->isThumb() ? 0xff : 0xffffff)) {
                printf("LC32: throw: PopContextException\n");
                SetPendingGuestCrashMessage(
                    "Unhandled PopContextException SVC 0x%x", swi);
                DumpCrashReport();
                return;
            }
            if (swi == (cpsr->isThumb() ? 0xff : 0xffffff) - 1) {
                printf("LC32: throw: ThreadContextSwitchException\n");
                SetPendingGuestCrashMessage(
                    "Unhandled ThreadContextSwitchException SVC 0x%x", swi);
                DumpCrashReport();
                return;
            }
            printf("Unhandled svc number: %d\n", swi);
            SetPendingGuestCrashMessage(
                "Unhandled non-Darwin SVC number %u (syscall r12=%d)",
                swi, NR);
            DumpCrashReport();
            return;
/*
            Svc svc = svcMemory.getSvc(swi);
            if (svc != null) {
                backend.reg_write(ArmConst.UC_ARM_REG_R0, (int) svc.handle(emulator));
                return;
            }
            backend.emu_stop();
            throw new IllegalStateException("svc number: " + swi + ", NR=" + NR);
*/
        }

#if TRACE_SVC
        printf("CallSVC(NR=%d)\n", NR);
#endif

        cpsr->setCarry(false);
/*
BE CAREFUL WHEN MOVING SYSCALL. Checklist:
- Declared max args of the category
- Arg contains 64bit value? (must not)
- Exclude pointer-involved (guest_*)
*/
        switch (NR) {
            // direct calls with 0-4 arguments, returns 32bit value
            case -91: // mk_timer_create
            case -29: // host_self_trap
            case -28: // task_self_trap
            case -26: // mach_reply_port
            case -21: // _kernelrpc_mach_port_insert_right_trap
            case -19: // _kernelrpc_mach_port_mod_refs_trap
            case SYS_getpid: // 20
            case SYS_getuid: // 24
            case SYS_geteuid: // 25
            case SYS_getppid: // 39
            case SYS_getegid: // 43
            case SYS_getgid: // 47
            case SYS_issetugid: // 327
                cpu->Regs()[0] = syscallRetCarry(NR, cpu->Regs()[0], cpu->Regs()[1], cpu->Regs()[2], cpu->Regs()[3]);
                cpsr->setCarry(false); // FIXME: mach_reply_port sets carry to true, idk why
                break;
            case -18: { // _kernelrpc_mach_port_deallocate_trap
                const u64 result = syscallRetCarry(
                    (long)NR, cpu->Regs()[0], cpu->Regs()[1]);
                cpu->Regs()[0] = (u32)result;
                cpu->Regs()[1] = (u32)(result >> 32);
            } break;
            // direct call returning a 64-bit value
            case -3: { // mach_absolute_time
                const u64 result = mach_absolute_time();
                cpu->Regs()[0] = (u32)result;
                cpu->Regs()[1] = (u32)(result >> 32);
                cpsr->setCarry(false);
            } break;
            // direct call with custom args
            case SYS___pthread_canceled:
                /*
                 * Guest pthread cancellation requests are not modeled yet.
                 * XNU accepts actions 1 and 2 (enable/disable) unconditionally;
                 * action 0 reports EINVAL when there is no pending enabled
                 * cancellation. Handle this at the guest ABI instead of
                 * mutating cancellation state on the emulator's host thread.
                 */
                if (cpu->Regs()[0] == 1 || cpu->Regs()[0] == 2) {
                    cpu->Regs()[0] =
                        return_with_carry_direct(0, false);
                } else {
                    cpu->Regs()[0] =
                        return_with_carry_direct(EINVAL, true);
                }
                break;
            case SYS___semwait_signal:
            case SYS___semwait_signal_nocancel:
                if (cpu->Regs()[1] == 0 && cpu->Regs()[2] == 0 &&
                        GuestThreadYieldBeforeBlocking()) {
                    /*
                     * pthread_join uses an untimed wait without a paired
                     * signal semaphore. Do not block the sole cooperative
                     * JIT; libpthread retries after EINTR, by which time the
                     * terminating guest thread can signal the host semaphore.
                     */
                    cpu->Regs()[0] =
                        return_with_carry_direct(EINTR, true);
                } else {
                    cpu->Regs()[0] = debugger_aware_host_wait(
                        [&] {
                            return syscallRetCarry(
                                NR, cpu->Regs()[0], cpu->Regs()[1],
                                cpu->Regs()[2], cpu->Regs()[3],
                                cpu->Regs()[4] |
                                    (static_cast<u64>(
                                        cpu->Regs()[5]) << 32),
                                cpu->Regs()[6]);
                        },
                        return_with_carry_direct(EINTR, true));
                }
                break;
            case SYS_fsync:
            case SYS_fsync_nocancel:
            case SYS_fdatasync:
                cpu->Regs()[0] = debugger_aware_host_wait(
                    [&] {
                        const int hostSyscall = NR == SYS_fdatasync
                            ? SYS_fdatasync
                            : (NativeGuestThreadsEnabled()
                                ? SYS_fsync : NR);
                        return syscallRetCarry(
                            hostSyscall,
                            cpu->Regs()[0],
                            0, 0, 0, 0, 0, 0);
                    },
                    return_with_carry_direct(EINTR, true));
                break;
            /* These BSD calls contain only scalar or native descriptor
             * arguments. Keep the carry produced by the host syscall so
             * fallible operations report errno through the guest ABI. */
            case SYS_umask:
            case SYS_getdtablesize:
            case SYS_getpgrp:
            case SYS_getpgid:
            case SYS_getsid:
            case SYS_getpriority:
            case SYS_fchown:
            case SYS_fchmod:
            case SYS_fchflags:
            case SYS_socket:
            case SYS_listen:
            case SYS_shutdown:
            case SYS_fpathconf:
                cpu->Regs()[0] = syscallRetCarry(
                    NR, cpu->Regs()[0], cpu->Regs()[1],
                    cpu->Regs()[2], 0, 0, 0, 0);
                break;
            case SYS_flock: {
                const int operation = static_cast<int>(cpu->Regs()[1]);
                const bool mayBlock =
                    (operation & (LOCK_SH | LOCK_EX)) != 0 &&
                    (operation & LOCK_NB) == 0;
                if (mayBlock &&
                        GuestThreadYieldBeforeBlocking()) {
                    cpu->Regs()[0] =
                        return_with_carry_direct(EINTR, true);
                    break;
                }
                const bool workqueueMayBlock =
                    mayBlock &&
                    NativeGuestWorkqueueIsCurrent();
                if (workqueueMayBlock) {
                    NativeGuestWorkqueueHostBlockEnter();
                }
                cpu->Regs()[0] = debugger_aware_host_wait(
                    [&] {
                        return syscallRetCarry(
                            SYS_flock, cpu->Regs()[0], operation,
                            0, 0, 0, 0, 0);
                    },
                    return_with_carry_direct(EINTR, true));
                if (workqueueMayBlock) {
                    NativeGuestWorkqueueHostBlockExit();
                }
                break;
            }
            case SYS_pipe: {
                /* Darwin returns the two descriptors in r0/r1; libsystem's
                 * ARM veneer copies them to the caller-provided int[2]. */
                int descriptors[2] = {-1, -1};
                if (::pipe(descriptors) == -1) {
                    const int error = errno;
                    for (int descriptor : descriptors) {
                        if (descriptor >= 0) {
                            (void)::close(descriptor);
                        }
                    }
                    cpu->Regs()[0] =
                        return_with_carry_direct(error, true);
                    cpu->Regs()[1] = 0;
                } else {
                    cpu->Regs()[0] =
                        static_cast<u32>(descriptors[0]);
                    cpu->Regs()[1] =
                        static_cast<u32>(descriptors[1]);
                    cpsr->setCarry(false);
                }
                break;
            }
            // the rest are indirect calls
            case -17:
                cpu->Regs()[0] = mach_port_destroy(
                    cpu->Regs()[0], cpu->Regs()[1]);
                break;
            case -20:
                cpu->Regs()[0] =
                    _kernelrpc_mach_port_move_member_trap(
                        cpu->Regs()[0], cpu->Regs()[1], cpu->Regs()[2]);
                break;
            case -27: { // thread_self_trap
                const mach_port_t syntheticPort =
                    GuestCurrentSyntheticThreadPort();
                if (MACH_PORT_VALID(syntheticPort)) {
                    const kern_return_t result = mach_port_mod_refs(
                        mach_task_self(), syntheticPort,
                        MACH_PORT_RIGHT_SEND, 1);
                    cpu->Regs()[0] = result == KERN_SUCCESS
                        ? syntheticPort
                        : MACH_PORT_NULL;
                } else {
                    cpu->Regs()[0] = syscallRetCarry(
                        NR, cpu->Regs()[0], cpu->Regs()[1],
                        cpu->Regs()[2], cpu->Regs()[3]);
                    cpsr->setCarry(false);
                }
                break;
            }
            case -22:
                cpu->Regs()[0] =
                    _kernelrpc_mach_port_insert_member_trap(
                        cpu->Regs()[0], cpu->Regs()[1], cpu->Regs()[2]);
                break;
            case -23:
                cpu->Regs()[0] =
                    _kernelrpc_mach_port_extract_member_trap(
                        cpu->Regs()[0], cpu->Regs()[1], cpu->Regs()[2]);
                break;
            case -25:
                cpu->Regs()[0] = _kernelrpc_mach_port_destruct_trap(
                    cpu->Regs()[0], cpu->Regs()[1], cpu->Regs()[2],
                    cpu->Regs()[3] | (static_cast<uint64_t>(
                        cpu->Regs()[4]) << 32));
                break;
            case -33:
                cpu->Regs()[0] =
                    semaphore_signal_trap(cpu->Regs()[0]);
                break;
            case -36:
                if (GuestThreadCanYieldBeforeBlocking()) {
                    const kern_return_t probe =
                        semaphore_timedwait_trap(
                            cpu->Regs()[0], 0, 0);
                    if (probe == KERN_OPERATION_TIMED_OUT &&
                            GuestThreadYieldBeforeBlocking()) {
                        cpu->Regs()[0] = KERN_ABORTED;
                    } else {
                        cpu->Regs()[0] = probe;
                    }
                } else {
                    cpu->Regs()[0] = WaitForGuestSemaphore(cpu->Regs()[0]);
                }
                break;
            case -38:
                if (GuestThreadCanYieldBeforeBlocking()) {
                    const kern_return_t probe =
                        semaphore_timedwait_trap(
                            cpu->Regs()[0], 0, 0);
                    if (probe == KERN_OPERATION_TIMED_OUT &&
                            (cpu->Regs()[1] != 0 || cpu->Regs()[2] != 0) &&
                            GuestThreadYieldBeforeBlocking()) {
                        cpu->Regs()[0] = KERN_ABORTED;
                    } else {
                        cpu->Regs()[0] = probe;
                    }
                } else {
                    const mach_timespec_t timeout = {
                        cpu->Regs()[1],
                        static_cast<clock_res_t>(cpu->Regs()[2])};
                    cpu->Regs()[0] = WaitForGuestSemaphore(
                        cpu->Regs()[0], &timeout);
                }
                break;
            case -41:
                cpu->Regs()[0] = _kernelrpc_mach_port_guard_trap(
                    cpu->Regs()[0], cpu->Regs()[1],
                    cpu->Regs()[2] | (static_cast<uint64_t>(
                        cpu->Regs()[3]) << 32),
                    cpu->Regs()[4]);
                break;
            case -43:
                cpu->Regs()[0] = guest_mach_generate_activity_id(
                    cpu->Regs()[0], static_cast<int>(cpu->Regs()[1]),
                    cpu->Regs()[2]);
                break;
            case -59: // swtch_pri
            case -60: // swtch
                /*
                 * These are scheduler hints used by libpthread's spin paths.
                 * Yield the real host pthread in native mode and retain the
                 * same call as a cooperative rotation point otherwise. A
                 * native thread that only polls sleeps instead.
                 */
                if (NativeGuestThreadsEnabled()) {
                    guestYieldSlept = LC32GuestYield();
                } else {
                    (void)sched_yield();
                }
                cpu->Regs()[0] = 0;
                GuestThreadRequestRotation();
                break;
            case -61:
                if (NativeGuestThreadsEnabled()) {
                    /*
                     * Every guest pthread is a real host thread here. Legacy
                     * OSSpinLock/os_unfair_lock back off with
                     * thread_switch(…, DEPRESS/WAIT, ms); returning at once
                     * turned each contended lock into a full-speed spin on a
                     * second core. Keep the kernel's depress/wait semantics.
                     * The handoff hint names a guest-visible thread, so it is
                     * dropped; the kernel then just yields for option_time.
                     */
                    cpu->Regs()[0] = thread_switch(MACH_PORT_NULL,
                        static_cast<int>(cpu->Regs()[1]),
                        static_cast<mach_msg_timeout_t>(cpu->Regs()[2]));
                    break;
                }
                /*
                 * The host emulator thread is not the logical guest thread.
                 * Treat thread_switch as a cooperative scheduling point.
                 */
                cpu->Regs()[0] = KERN_SUCCESS;
                GuestThreadRequestRotation();
                break;
            case -89: // mach_timebase_info_trap
                cpu->Regs()[0] = guest_mach_timebase_info(cpu->Regs()[0]);
                break;
            case -90: // mach_wait_until_trap (64-bit deadline in r0:r1)
                cpu->Regs()[0] = WaitGuestUntil(
                    cpu->Regs()[0] |
                    (static_cast<uint64_t>(cpu->Regs()[1]) << 32));
                break;
            case -92:
                cpu->Regs()[0] = mk_timer_destroy(cpu->Regs()[0]);
                break;
            case -93:
                cpu->Regs()[0] = mk_timer_arm(
                    cpu->Regs()[0],
                    cpu->Regs()[1] | (static_cast<uint64_t>(
                        cpu->Regs()[2]) << 32));
                break;
            case -94:
                cpu->Regs()[0] = guest_mk_timer_cancel(
                    cpu->Regs()[0], cpu->Regs()[1]);
                break;
            case -70:
                cpu->Regs()[0] = guest_host_create_mach_voucher_trap(cpu->Regs()[0], cpu->Regs()[1], cpu->Regs()[2], cpu->Regs()[3]);
                break;
            case -72:
                cpu->Regs()[0] =
                    guest_mach_voucher_extract_attr_recipe_trap(
                        cpu->Regs()[0], cpu->Regs()[1], cpu->Regs()[2],
                        cpu->Regs()[3]);
                break;
            case -31:
                cpu->Regs()[0] = guest_mach_msg_trap(cpu->Regs()[0], cpu->Regs()[1], cpu->Regs()[2], cpu->Regs()[3], cpu->Regs()[4], cpu->Regs()[5], cpu->Regs()[6]);
                break;
            case -24:
                cpu->Regs()[0] = guest__kernelrpc_mach_port_construct_trap(cpu->Regs()[0], cpu->Regs()[1], cpu->Regs()[2] | ((u64)cpu->Regs()[3] << 32), cpu->Regs()[4]);
                break;
            case -16: // _kernelrpc_mach_port_allocate_trap
                cpu->Regs()[0] = guest__kernelrpc_mach_port_allocate_trap(cpu->Regs()[0], cpu->Regs()[1], cpu->Regs()[2]);
                break;
            case -15:
                // NOTE: skip r7 since it's frame pointer
                cpu->Regs()[0] = guest__kernelrpc_mach_vm_map_trap(cpu->Regs()[0], cpu->Regs()[1], cpu->Regs()[2] | ((u64)cpu->Regs()[3] << 32), cpu->Regs()[4] | ((u64)cpu->Regs()[5] << 32), cpu->Regs()[6], cpu->Regs()[8]);
                break;
            case -14: // _kernelrpc_mach_vm_protect_trap (ARM32: wllww)
                cpu->Regs()[0] = guest__kernelrpc_mach_vm_protect_trap(
                    cpu->Regs()[0], cpu->Regs()[1] | ((u64)cpu->Regs()[2] << 32),
                    cpu->Regs()[3] | ((u64)cpu->Regs()[4] << 32),
                    cpu->Regs()[5], cpu->Regs()[6]);
                break;
            case -12:
                cpu->Regs()[0] = guest__kernelrpc_mach_vm_deallocate_trap(cpu->Regs()[0], cpu->Regs()[1] | ((u64)cpu->Regs()[2] << 32), cpu->Regs()[3] | ((u64)cpu->Regs()[4] << 32));
                break;
            case -11: // _kernelrpc_mach_vm_purgable_control_trap
                cpu->Regs()[0] =
                    guest__kernelrpc_mach_vm_purgable_control_trap(
                        cpu->Regs()[0],
                        cpu->Regs()[1] |
                            (static_cast<u64>(cpu->Regs()[2]) << 32),
                        static_cast<vm_purgable_t>(cpu->Regs()[3]),
                        cpu->Regs()[4]);
                break;
            case -10:
                cpu->Regs()[0] = guest__kernelrpc_mach_vm_allocate_trap(cpu->Regs()[0], cpu->Regs()[1], cpu->Regs()[2] | ((u64)cpu->Regs()[3] << 32), cpu->Regs()[4]);
                break;
            case SYS_syscall: {
                /* The ARMv7 indirect-syscall veneer leaves the requested
                 * number in r0 and its first six argument words in r1-r6.
                 * XNU treats the saved r12 == 0 as a one-register argument
                 * offset; a seventh word comes from the veneer stack at
                 * sp+28.  Repack that state to the direct layout consumed by
                 * the handlers below. */
                const u32 target = static_cast<uint16_t>(cpu->Regs()[0]);
                if (target == SYS_syscall ||
                        target > SYS_abort_with_payload) {
                    cpu->Regs()[0] =
                        return_with_carry_direct(ENOSYS, true);
                    break;
                }

                size_t spilledWords = 0;
                switch (target) {
                    case SYS___semwait_signal:
                    case SYS___semwait_signal_nocancel:
                    case SYS_mmap:
                    case SYS_proc_info:
                    case SYS_bsdthread_register:
                        spilledWords = 1;
                        break;
                    case SYS_kevent_qos:
                    case SYS_abort_with_payload:
                        spilledWords = 2;
                        break;
                    default:
                        break;
                }

                const u32 originalStack = cpu->Regs()[Reg::SP];
                std::array<u32, 2> spilled{};
                if (spilledWords != 0 &&
                        !read_guest_memory_with_permissions(
                            static_cast<u64>(originalStack) + 28,
                            spilled.data(),
                            spilledWords * sizeof(spilled[0]),
                            PROT_READ)) {
                    cpu->Regs()[0] =
                        return_with_carry_direct(EFAULT, true);
                    break;
                }

                for (size_t index = 0; index < 6; ++index) {
                    cpu->Regs()[index] = cpu->Regs()[index + 1];
                }
                if (spilledWords != 0) {
                    cpu->Regs()[6] = spilled[0];
                }
                cpu->Regs()[12] = target;
                const u32 directStack = originalStack + sizeof(u32);
                cpu->Regs()[Reg::SP] = directStack;
                CallSVC(DARWIN_SWI_SYSCALL);
                if (cpu->Regs()[Reg::SP] == directStack) {
                    cpu->Regs()[Reg::SP] = originalStack;
                }
                /* The nested dispatch already performed syscall-boundary
                 * scheduling and any pending context-transition halt. */
                return;
            }
            case SYS_exit: // 1
                printf("Guest exited with code %d\n", cpu->Regs()[0]);
                guestProcessExitCode.store(
                    static_cast<int>(
                        cpu->Regs()[0] & 0xff),
                    std::memory_order_release);
                guestProcessExitRequested.store(
                    true, std::memory_order_release);
                StopGuestCallbackExecutor();
                HaltAllGuestJits(LC32HaltReasonExit);
                InterruptDebuggerMachCalls();
                NotifyNativeDebuggerWaiters();
                NotifyNativeDebuggerCoordinator();
                break;
            case SYS_read: // 3
            case SYS_read_nocancel: // 396
                /*
                 * Native guest pthreads need an interruptible host call so
                 * debugger all-stop and process teardown can abort a blocked
                 * read. Cooperative mode retains the historical nocancel
                 * behavior.
                 */
                cpu->Regs()[0] = guest_read(
                    NativeGuestThreadsEnabled()
                        ? SYS_read
                        : SYS_read_nocancel,
                    cpu->Regs()[0], cpu->Regs()[1],
                    cpu->Regs()[2]);
                break;
            case SYS_write: // 4
            case SYS_write_nocancel:
                cpu->Regs()[0] = guest_write(
                    NativeGuestThreadsEnabled()
                        ? SYS_write
                        : NR,
                    cpu->Regs()[0], cpu->Regs()[1],
                    cpu->Regs()[2]);
                break;
            case SYS_open: // 5
            case SYS_open_nocancel:
                cpu->Regs()[0] = guest_open(
                    NativeGuestThreadsEnabled()
                        ? SYS_open
                        : SYS_open_nocancel,
                    cpu->Regs()[0], cpu->Regs()[1],
                    cpu->Regs()[2]);
                break;
            case SYS_close: // 6
            case SYS_close_nocancel: // 399
                cpu->Regs()[0] = guest_close(
                    NR, static_cast<int>(cpu->Regs()[0]));
                break;
            case SYS_link:
                cpu->Regs()[0] = guest_link(
                    cpu->Regs()[0], cpu->Regs()[1]);
                break;
            case SYS_chdir:
                cpu->Regs()[0] = guest_chdir(cpu->Regs()[0]);
                break;
            case SYS_fchdir:
                cpu->Regs()[0] = guest_fchdir(
                    static_cast<int>(cpu->Regs()[0]));
                break;
            case SYS_dup: // 41
                cpu->Regs()[0] = guest_dup(
                    static_cast<int>(cpu->Regs()[0]));
                break;
            case SYS_dup2: // 90
                cpu->Regs()[0] = guest_dup2(
                    static_cast<int>(cpu->Regs()[0]),
                    static_cast<int>(cpu->Regs()[1]));
                break;
            case SYS_unlink: // 10
                cpu->Regs()[0] = guest_unlink(cpu->Regs()[0]);
                break;
            case SYS_chmod: // 15
                cpu->Regs()[0] = guest_chmod(cpu->Regs()[0], cpu->Regs()[1]);
                break;
            case SYS_chown: // 16
                cpu->Regs()[0] = guest_chown(cpu->Regs()[0], cpu->Regs()[1], cpu->Regs()[2]);
                break;
            case SYS_recvfrom: // 29
            case SYS_recvfrom_nocancel: // 403
                /*
                 * Match guest_read: native pthreads use the cancellable
                 * syscall so debugger all-stop can abort a blocked receive;
                 * cooperative mode retains the nocancel entry point.
                 */
                cpu->Regs()[0] = static_cast<u32>(guest_recvfrom(
                    NativeGuestThreadsEnabled()
                        ? SYS_recvfrom
                        : SYS_recvfrom_nocancel,
                    static_cast<int>(cpu->Regs()[0]),
                    cpu->Regs()[1], cpu->Regs()[2],
                    static_cast<int>(cpu->Regs()[3]),
                    cpu->Regs()[4], cpu->Regs()[5]));
                break;
            case SYS_getsockname: // 32
                cpu->Regs()[0] = guest_getsockname(
                    cpu->Regs()[0], cpu->Regs()[1], cpu->Regs()[2]);
                break;
            case SYS_getpeername:
                cpu->Regs()[0] = guest_getpeername(
                    static_cast<int>(cpu->Regs()[0]),
                    cpu->Regs()[1], cpu->Regs()[2]);
                break;
            case SYS_accept:
            case SYS_accept_nocancel:
                cpu->Regs()[0] = guest_accept(
                    NR, static_cast<int>(cpu->Regs()[0]),
                    cpu->Regs()[1], cpu->Regs()[2]);
                break;
            case SYS_access:
                cpu->Regs()[0] = guest_access(cpu->Regs()[0], cpu->Regs()[1]);
                break;
            case SYS_chflags:
                cpu->Regs()[0] = guest_chflags(
                    cpu->Regs()[0], cpu->Regs()[1]);
                break;
            case SYS_sigaction:
                cpu->Regs()[0] = guest_sigaction(cpu->Regs()[0], cpu->Regs()[1], cpu->Regs()[2]);
                break;
            case SYS_sigprocmask:
                cpu->Regs()[0] = guest_sigprocmask(cpu->Regs()[0], cpu->Regs()[1], cpu->Regs()[2]);
                break;
            case SYS_sigaltstack: // 53
                cpu->Regs()[0] = GuestSigaltstack(
                    cpu->Regs()[0], cpu->Regs()[1]);
                break;
            case SYS_ioctl:
                cpu->Regs()[0] = guest_ioctl(cpu->Regs()[0], cpu->Regs()[1], cpu->Regs()[2]);
                break;
            case SYS_readlink:
                cpu->Regs()[0] = static_cast<u32>(guest_readlink(
                    cpu->Regs()[0], cpu->Regs()[1], cpu->Regs()[2]));
                break;
            case SYS_symlink:
                cpu->Regs()[0] = guest_symlink(
                    cpu->Regs()[0], cpu->Regs()[1]);
                break;
            case SYS_munmap:
                cpu->Regs()[0] = guest_munmap(cpu->Regs()[0], cpu->Regs()[1]);
                break;
            case SYS_mprotect:
                cpu->Regs()[0] = guest_mprotect(cpu->Regs()[0], cpu->Regs()[1], cpu->Regs()[2]);
                break;
            case SYS_madvise:
                cpu->Regs()[0] = 0;
                break;
            case SYS_msync: // 65
            case SYS_msync_nocancel: // 405
                cpu->Regs()[0] = static_cast<u32>(guest_msync(
                    cpu->Regs()[0], cpu->Regs()[1],
                    static_cast<int>(cpu->Regs()[2])));
                break;
            case SYS_fcntl:
            case SYS_fcntl_nocancel:
                cpu->Regs()[0] = guest_fcntl(cpu->Regs()[0], cpu->Regs()[1], cpu->Regs()[2]);
                break;
            case SYS_aio_return:
                cpu->Regs()[0] = guest_aio_return(cpu->Regs()[0]);
                break;
            case SYS_aio_error:
                cpu->Regs()[0] = guest_aio_error(cpu->Regs()[0]);
                break;
            case SYS_aio_read:
                cpu->Regs()[0] = guest_aio_read(cpu->Regs()[0]);
                break;
            case SYS_connect: // 98
            case SYS_connect_nocancel: // 409
                cpu->Regs()[0] = guest_connect(
                    NR, static_cast<int>(cpu->Regs()[0]),
                    cpu->Regs()[1], cpu->Regs()[2]);
                break;
            case SYS_select: // 93
            case SYS_select_nocancel: // 407
                /* The armv7 wrapper places timeval * in r4. */
                cpu->Regs()[0] = guest_select(
                    NR, static_cast<int>(cpu->Regs()[0]),
                    cpu->Regs()[1], cpu->Regs()[2],
                    cpu->Regs()[3], cpu->Regs()[4]);
                break;
            case SYS_bind: // 104
                cpu->Regs()[0] = guest_bind(
                    cpu->Regs()[0], cpu->Regs()[1], cpu->Regs()[2]);
                break;
            case SYS_setsockopt: // 105
                /*
                 * The armv7 libsystem_kernel wrapper moves the fifth
                 * stack argument (optlen) into r4 before entering XNU.
                 */
                cpu->Regs()[0] = guest_setsockopt(
                    static_cast<int>(cpu->Regs()[0]),
                    static_cast<int>(cpu->Regs()[1]),
                    static_cast<int>(cpu->Regs()[2]),
                    cpu->Regs()[3], cpu->Regs()[4]);
                break;
            case SYS_getsockopt: // 118
                /*
                 * The fifth argument is a guest socklen_t pointer which the
                 * armv7 wrapper has moved from its caller's stack into r4.
                 */
                cpu->Regs()[0] = guest_getsockopt(
                    static_cast<int>(cpu->Regs()[0]),
                    static_cast<int>(cpu->Regs()[1]),
                    static_cast<int>(cpu->Regs()[2]),
                    cpu->Regs()[3], cpu->Regs()[4]);
                break;
            case SYS_gettimeofday:
                cpu->Regs()[0] = guest_gettimeofday(cpu->Regs()[0], cpu->Regs()[1]);
                break;
            case SYS_getgroups:
                cpu->Regs()[0] = guest_getgroups(
                    static_cast<int>(cpu->Regs()[0]), cpu->Regs()[1]);
                break;
            case SYS_getlogin:
                cpu->Regs()[0] = guest_getlogin(
                    cpu->Regs()[0], cpu->Regs()[1]);
                break;
            case SYS_readv:
            case SYS_readv_nocancel:
                cpu->Regs()[0] = static_cast<u32>(guest_readv(
                    NativeGuestThreadsEnabled()
                        ? SYS_readv : NR,
                    static_cast<int>(cpu->Regs()[0]),
                    cpu->Regs()[1], static_cast<int>(cpu->Regs()[2])));
                break;
            case SYS_writev:
            case SYS_writev_nocancel:
                cpu->Regs()[0] = guest_writev(
                    NativeGuestThreadsEnabled()
                        ? SYS_writev
                        : NR,
                    cpu->Regs()[0], cpu->Regs()[1],
                    cpu->Regs()[2]);
                break;
            case SYS_rename:
                cpu->Regs()[0] = guest_rename(cpu->Regs()[0], cpu->Regs()[1]);
                break;
            case SYS_mkfifo:
                cpu->Regs()[0] = guest_mkfifo(
                    cpu->Regs()[0], cpu->Regs()[1]);
                break;
            case SYS_sendto: // 133
            case SYS_sendto_nocancel: // 413
                /* The armv7 wrapper places destination/length in r4/r5. */
                cpu->Regs()[0] = static_cast<u32>(guest_sendto(
                    NR, static_cast<int>(cpu->Regs()[0]),
                    cpu->Regs()[1], cpu->Regs()[2],
                    static_cast<int>(cpu->Regs()[3]),
                    cpu->Regs()[4], cpu->Regs()[5]));
                break;
            case SYS_socketpair: // 135
                cpu->Regs()[0] = guest_socketpair(
                    static_cast<int>(cpu->Regs()[0]),
                    static_cast<int>(cpu->Regs()[1]),
                    static_cast<int>(cpu->Regs()[2]),
                    cpu->Regs()[3]);
                break;
            case SYS_sendmsg: // 28
            case SYS_sendmsg_nocancel: // 402
                cpu->Regs()[0] = static_cast<u32>(guest_sendmsg(
                    NR, static_cast<int>(cpu->Regs()[0]),
                    cpu->Regs()[1],
                    static_cast<int>(cpu->Regs()[2])));
                break;
            case SYS_mkdir: // 136
                cpu->Regs()[0] = guest_mkdir(
                    cpu->Regs()[0], cpu->Regs()[1]);
                break;
            case SYS_rmdir:
                cpu->Regs()[0] = guest_rmdir(cpu->Regs()[0]);
                break;
            case SYS_utimes:
                cpu->Regs()[0] = guest_utimes(
                    cpu->Regs()[0], cpu->Regs()[1]);
                break;
            case SYS_futimes:
                cpu->Regs()[0] = guest_futimes(
                    static_cast<int>(cpu->Regs()[0]), cpu->Regs()[1]);
                break;
            case SYS_setxattr: // 236
                /* libsystem_kernel's ARM wrapper moves arguments five and
                 * six (position and options) from the caller stack into
                 * r4/r5 before issuing the SVC. */
                cpu->Regs()[0] = guest_setxattr(
                    cpu->Regs()[0], cpu->Regs()[1],
                    cpu->Regs()[2], cpu->Regs()[3],
                    cpu->Regs()[4], cpu->Regs()[5]);
                break;
            case SYS_getxattr:
                cpu->Regs()[0] = static_cast<u32>(guest_getxattr(
                    cpu->Regs()[0], cpu->Regs()[1],
                    cpu->Regs()[2], cpu->Regs()[3],
                    cpu->Regs()[4], cpu->Regs()[5]));
                break;
            case SYS_fgetxattr:
                cpu->Regs()[0] = static_cast<u32>(guest_fgetxattr(
                    static_cast<int>(cpu->Regs()[0]), cpu->Regs()[1],
                    cpu->Regs()[2], cpu->Regs()[3],
                    cpu->Regs()[4], cpu->Regs()[5]));
                break;
            case SYS_fsetxattr:
                cpu->Regs()[0] = guest_fsetxattr(
                    static_cast<int>(cpu->Regs()[0]), cpu->Regs()[1],
                    cpu->Regs()[2], cpu->Regs()[3],
                    cpu->Regs()[4], cpu->Regs()[5]);
                break;
            case SYS_removexattr:
                cpu->Regs()[0] = guest_removexattr(
                    cpu->Regs()[0], cpu->Regs()[1], cpu->Regs()[2]);
                break;
            case SYS_fremovexattr:
                cpu->Regs()[0] = guest_fremovexattr(
                    static_cast<int>(cpu->Regs()[0]),
                    cpu->Regs()[1], cpu->Regs()[2]);
                break;
            case SYS_listxattr:
                cpu->Regs()[0] = static_cast<u32>(guest_listxattr(
                    cpu->Regs()[0], cpu->Regs()[1],
                    cpu->Regs()[2], cpu->Regs()[3]));
                break;
            case SYS_flistxattr:
                cpu->Regs()[0] = static_cast<u32>(guest_flistxattr(
                    static_cast<int>(cpu->Regs()[0]),
                    cpu->Regs()[1], cpu->Regs()[2], cpu->Regs()[3]));
                break;
            case SYS_pread:
            case SYS_pread_nocancel:
                cpu->Regs()[0] = guest_pread(
                    NativeGuestThreadsEnabled()
                        ? SYS_pread
                        : NR,
                    cpu->Regs()[0], cpu->Regs()[1],
                    cpu->Regs()[2],
                    cpu->Regs()[3] |
                        (static_cast<u64>(
                            cpu->Regs()[4]) << 32));
                break;
            case SYS_pwrite:
            case SYS_pwrite_nocancel:
                cpu->Regs()[0] = static_cast<u32>(guest_pwrite(
                    NativeGuestThreadsEnabled()
                        ? SYS_pwrite : NR,
                    static_cast<int>(cpu->Regs()[0]),
                    cpu->Regs()[1], cpu->Regs()[2],
                    static_cast<off_t>(
                        static_cast<u64>(cpu->Regs()[3]) |
                        (static_cast<u64>(cpu->Regs()[4]) << 32))));
                break;
            case SYS_csops:
                cpu->Regs()[0] = guest_csops(cpu->Regs()[0], cpu->Regs()[1], cpu->Regs()[2], cpu->Regs()[3]);
                break;
            case SYS_csops_audittoken:
                cpu->Regs()[0] = guest_csops_audittoken(
                    cpu->Regs()[0], cpu->Regs()[1], cpu->Regs()[2],
                    cpu->Regs()[3], cpu->Regs()[4]);
                break;
            case SYS_getrlimit:
                cpu->Regs()[0] = guest_getrlimit(cpu->Regs()[0], cpu->Regs()[1]);
                break;
            case SYS_mmap:
                cpu->Regs()[0] = guest_mmap(cpu->Regs()[0], cpu->Regs()[1], cpu->Regs()[2], cpu->Regs()[3], cpu->Regs()[4], cpu->Regs()[5] | ((u64)cpu->Regs()[6] << 32));
                break;
            case SYS_lseek: { // 199
                /*
                 * Darwin's armv7 syscall ABI packs off_t into r1:r2 without
                 * an AAPCS alignment hole.  Use the typed host API so the
                 * combined value is passed as one arm64 off_t argument.
                 */
                const u64 offsetBits =
                    static_cast<u64>(cpu->Regs()[1]) |
                    (static_cast<u64>(cpu->Regs()[2]) << 32);
                const off_t result = ::lseek(
                    static_cast<int>(cpu->Regs()[0]),
                    static_cast<off_t>(offsetBits),
                    static_cast<int>(cpu->Regs()[3]));
                if (result == static_cast<off_t>(-1)) {
                    const int error = errno;
                    cpu->Regs()[0] =
                        return_with_carry_direct(error, true);
                    cpu->Regs()[1] = 0;
                } else {
                    const u64 resultBits = static_cast<u64>(result);
                    cpu->Regs()[0] = static_cast<u32>(resultBits);
                    cpu->Regs()[1] = static_cast<u32>(resultBits >> 32);
                    cpsr->setCarry(false);
                }
                break;
            }
            case SYS_pathconf:
                cpu->Regs()[0] = guest_pathconf(
                    cpu->Regs()[0], static_cast<int>(cpu->Regs()[1]));
                break;
            case SYS_truncate:
                cpu->Regs()[0] = guest_truncate(
                    cpu->Regs()[0], static_cast<off_t>(
                        static_cast<u64>(cpu->Regs()[1]) |
                        (static_cast<u64>(cpu->Regs()[2]) << 32)));
                break;
            case SYS_ftruncate:
                cpu->Regs()[0] = syscallRetCarry(
                    SYS_ftruncate, cpu->Regs()[0],
                    static_cast<off_t>(
                        static_cast<u64>(cpu->Regs()[1]) |
                        (static_cast<u64>(cpu->Regs()[2]) << 32)),
                    0, 0, 0, 0, 0);
                break;
            case SYS_sysctl:
                cpu->Regs()[0] = guest___sysctl(cpu->Regs()[0], cpu->Regs()[1], cpu->Regs()[2], cpu->Regs()[3], cpu->Regs()[4], cpu->Regs()[5]);
                break;
            case SYS_getattrlist:
                cpu->Regs()[0] = guest_getattrlist(cpu->Regs()[0], cpu->Regs()[1], cpu->Regs()[2], cpu->Regs()[3], cpu->Regs()[4]);
                break;
            case SYS_sem_open:
                cpu->Regs()[0] = GuestSemOpen(cpu->Regs()[0],
                    static_cast<int>(cpu->Regs()[1]), cpu->Regs()[3]);
                break;
            case SYS_sem_close:
                cpu->Regs()[0] = GuestSemClose(cpu->Regs()[0]);
                break;
            case SYS_sem_unlink:
                cpu->Regs()[0] = GuestSemUnlink(cpu->Regs()[0]);
                break;
            case SYS_sem_post:
                cpu->Regs()[0] = GuestSemPost(cpu->Regs()[0]);
                break;
            case SYS_sem_trywait:
                cpu->Regs()[0] = GuestSemTryWait(cpu->Regs()[0]);
                break;
            case SYS_sem_wait:
            case SYS_sem_wait_nocancel:
                cpu->Regs()[0] = GuestSemWait(cpu->Regs()[0]);
                break;
            case SYS_shm_open:
                cpu->Regs()[0] = guest_shm_open(cpu->Regs()[0], cpu->Regs()[1], cpu->Regs()[2]);
                break;
            case SYS_shm_unlink:
                cpu->Regs()[0] = guest_shm_unlink(cpu->Regs()[0]);
                break;
            case SYS_poll:
            case SYS_poll_nocancel:
                cpu->Regs()[0] = guest_poll(
                    NR, cpu->Regs()[0], cpu->Regs()[1],
                    static_cast<int>(cpu->Regs()[2]));
                break;
            case SYS_sysctlbyname:
                cpu->Regs()[0] = guest___sysctlbyname(cpu->Regs()[0], cpu->Regs()[1], cpu->Regs()[2], cpu->Regs()[3], cpu->Regs()[4], cpu->Regs()[5]);
                break;
            case SYS_gettid:
                cpu->Regs()[0] = guest_pthread_getugid_np(cpu->Regs()[0], cpu->Regs()[1]);
                break;
            case SYS_shared_region_check_np:
                cpu->Regs()[0] = return_with_carry_direct(EINVAL, true);
                break;
            case SYS_psynch_rw_upgrade:
            case SYS_psynch_rw_rdlock:
            case SYS_psynch_rw_wrlock: {
                const bool tracePsynchRw =
                    getenv("LC32_TRACE_PSYNCH_RW") != nullptr;
                if(tracePsynchRw) {
                    fprintf(stderr,
                        "LC32: psynch_rw enter tid=%llu nr=%d "
                        "r0=%08x r1=%08x r2=%08x r3=%08x "
                        "r4=%08x r5=%08x r6=%08x\n",
                        CurrentGuestThreadId(), NR,
                        cpu->Regs()[0], cpu->Regs()[1],
                        cpu->Regs()[2], cpu->Regs()[3],
                        cpu->Regs()[4], cpu->Regs()[5],
                        cpu->Regs()[6]);
                    fflush(stderr);
                }
                cpu->Regs()[0] =
                    GuestPsynchRwWait(
                        cpu->Regs()[0], cpu->Regs()[1],
                        cpu->Regs()[3], NR != SYS_psynch_rw_rdlock);
                if(tracePsynchRw) {
                    fprintf(stderr,
                        "LC32: psynch_rw return tid=%llu nr=%d "
                        "result=%08x carry=%u\n",
                        CurrentGuestThreadId(), NR,
                        cpu->Regs()[0], cpsr->hasCarry());
                    fflush(stderr);
                }
                break;
            }
            case SYS_psynch_mutexwait:
                cpu->Regs()[0] = GuestPsynchMutexWait(
                    cpu->Regs()[0], cpu->Regs()[1],
                    cpu->Regs()[2], cpu->Regs()[5]);
                break;
            case SYS_psynch_mutexdrop:
                cpu->Regs()[0] = GuestPsynchMutexDrop(
                    cpu->Regs()[0], cpu->Regs()[1],
                    cpu->Regs()[2], cpu->Regs()[5]);
                break;
            case SYS_psynch_cvbroad:
                cpu->Regs()[0] = GuestPsynchConditionSignal(
                    cpu->Regs()[0], cpu->Regs()[1],
                    cpu->Regs()[2], cpu->Regs()[3],
                    MACH_PORT_NULL, true);
                break;
            case SYS_psynch_cvsignal:
                cpu->Regs()[0] = GuestPsynchConditionSignal(
                    cpu->Regs()[0], cpu->Regs()[1],
                    cpu->Regs()[2], cpu->Regs()[3],
                    static_cast<mach_port_t>(cpu->Regs()[4]),
                    false);
                break;
            case SYS_psynch_cvwait: {
                /* The ARMv7 veneer saves r4-r6/r8, then loads the mutex and
                 * both mugen words into r4-r6. Flags stay at sp+28, followed
                 * by relative timeout seconds at sp+32 and nsec at sp+40. */
                const u32 stack = cpu->Regs()[Reg::SP];
                const u64 timeoutSecondsBits =
                    static_cast<u64>(MemoryRead32(
                        stack + 32, false)) |
                    (static_cast<u64>(MemoryRead32(
                        stack + 36, false)) << 32);
                cpu->Regs()[0] = GuestPsynchConditionWait(
                    cpu->Regs()[0], cpu->Regs()[1],
                    cpu->Regs()[2], cpu->Regs()[4],
                    cpu->Regs()[5], cpu->Regs()[6],
                    MemoryRead32(stack + 28, false),
                    static_cast<int64_t>(timeoutSecondsBits),
                    MemoryRead32(stack + 40, false));
                break;
            }
            case SYS_psynch_rw_unlock:
            case SYS_psynch_rw_unlock2: {
                const bool tracePsynchRw =
                    getenv("LC32_TRACE_PSYNCH_RW") != nullptr;
                if(tracePsynchRw) {
                    fprintf(stderr,
                        "LC32: psynch_rw enter tid=%llu nr=%d "
                        "r0=%08x r1=%08x r2=%08x r3=%08x "
                        "r4=%08x r5=%08x r6=%08x\n",
                        CurrentGuestThreadId(), NR,
                        cpu->Regs()[0], cpu->Regs()[1],
                        cpu->Regs()[2], cpu->Regs()[3],
                        cpu->Regs()[4], cpu->Regs()[5],
                        cpu->Regs()[6]);
                    fflush(stderr);
                }
                cpu->Regs()[0] =
                    GuestPsynchRwUnlock(
                        cpu->Regs()[0], cpu->Regs()[1],
                        cpu->Regs()[2], cpu->Regs()[3]);
                if(tracePsynchRw) {
                    fprintf(stderr,
                        "LC32: psynch_rw return tid=%llu nr=%d "
                        "result=%08x carry=%u\n",
                        CurrentGuestThreadId(), NR,
                        cpu->Regs()[0], cpsr->hasCarry());
                    fflush(stderr);
                }
                break;
            }
            case SYS_psynch_cvclrprepost:
                cpu->Regs()[0] =
                    return_with_carry_direct(0, false);
                break;
            case SYS___pthread_kill: {
                bool shouldCrash = false;
                const int result = guest_pthread_kill(
                    static_cast<mach_port_t>(cpu->Regs()[0]),
                    cpu->Regs()[1], &shouldCrash);
                if (shouldCrash) {
                    printf("pthread_kill called with signal %u\n",
                        cpu->Regs()[1]);
                    cpu->Regs()[0] = 0;
                    SetPendingGuestCrashMessage(
                        "Guest pthread_kill requested signal %u",
                        cpu->Regs()[1]);
                    DumpCrashReport(static_cast<int>(cpu->Regs()[1]));
                    return;
                }
                cpu->Regs()[0] = static_cast<u32>(result);
                break;
            }
            case SYS___pthread_sigmask:
                cpu->Regs()[0] = guest_pthread_sigmask(cpu->Regs()[0], cpu->Regs()[1], cpu->Regs()[2]);
                break;
            case SYS___disable_threadsignal:
                /*
                 * XNU marks the terminating uthread as unable to receive
                 * signals or cancellation. Guest signal delivery is already
                 * virtualized here, and bsdthread_terminate immediately
                 * retires the guest execution context, so no additional host
                 * state is needed.
                 */
                cpu->Regs()[0] =
                    return_with_carry_direct(0, false);
                break;
#if 0
                case SYS___sigwait:
                    backend.reg_write(ArmConst.UC_ARM_REG_R0, sigwait(emulator));
                    break;
#endif
            case SYS_proc_info:
                cpu->Regs()[0] = guest_proc_info(cpu->Regs()[0], cpu->Regs()[1], cpu->Regs()[2], cpu->Regs()[3] | ((u64)cpu->Regs()[4] << 32), cpu->Regs()[5], cpu->Regs()[6]);
                break;
            case SYS_stat64:
                cpu->Regs()[0] = guest_stat64(cpu->Regs()[0], cpu->Regs()[1]);
                break;
            case SYS_fstat64:
                cpu->Regs()[0] = guest_fstat(cpu->Regs()[0], cpu->Regs()[1]);
                break;
            case SYS_lstat64:
                cpu->Regs()[0] = guest_lstat(cpu->Regs()[0], cpu->Regs()[1]);
                break;
            case SYS_getdirentries64:
                cpu->Regs()[0] = guest_getdirentries64(
                    static_cast<int>(cpu->Regs()[0]), cpu->Regs()[1],
                    cpu->Regs()[2], cpu->Regs()[3]);
                break;
            case SYS_statfs64:
                cpu->Regs()[0] = guest_statfs64(cpu->Regs()[0], cpu->Regs()[1]);
                break;
            case SYS_fstatfs64:
                cpu->Regs()[0] = guest_fstatfs64(cpu->Regs()[0], cpu->Regs()[1]);
                break;
            case SYS___pthread_chdir:
                cpu->Regs()[0] = guest_pthread_chdir(cpu->Regs()[0]);
                break;
            case SYS___pthread_fchdir:
                cpu->Regs()[0] = guest_pthread_fchdir(
                    static_cast<int>(cpu->Regs()[0]));
                break;
            case SYS_lchown:
                cpu->Regs()[0] = guest_lchown(
                    cpu->Regs()[0], cpu->Regs()[1], cpu->Regs()[2]);
                break;
            case SYS_bsdthread_create:
                cpu->Regs()[0] = GuestBsdthreadCreate(
                    cpu->Regs()[0], cpu->Regs()[1], cpu->Regs()[2],
                    cpu->Regs()[3], cpu->Regs()[4]);
                break;
            case SYS_bsdthread_terminate:
                if(NativeGuestThreadIsCurrent() && cpu->IsExecuting()) {
                    // The final native transaction flush may draw into guest code.
                    cpu->HaltExecution(LC32HaltReasonSVC);
                    return;
                }
                cpu->Regs()[0] = GuestBsdthreadTerminate(
                    cpu->Regs()[0], cpu->Regs()[1],
                    static_cast<mach_port_t>(cpu->Regs()[2]),
                    static_cast<mach_port_t>(cpu->Regs()[3]));
                break;
            case SYS_kqueue: // 362
                /*
                 * Guest file descriptors are native descriptors throughout
                 * the syscall bridge. kqueue has no arguments, so unlike
                 * kevent there are no pointer-width-dependent structures to
                 * translate here.
                 */
                cpu->Regs()[0] = syscallRetCarry(
                    SYS_kqueue, 0, 0, 0, 0, 0, 0, 0);
                break;
            case SYS_kevent: // 363
                /* r4/r5 hold arguments five and six in the armv7 SVC ABI. */
                cpu->Regs()[0] = guest_kevent(
                    static_cast<int>(cpu->Regs()[0]),
                    cpu->Regs()[1], static_cast<int>(cpu->Regs()[2]),
                    cpu->Regs()[3], static_cast<int>(cpu->Regs()[4]),
                    cpu->Regs()[5]);
                break;
            case SYS_bsdthread_register:
                cpu->Regs()[0] = guest_bsdthread_register(cpu->Regs()[0], cpu->Regs()[1], cpu->Regs()[2], cpu->Regs()[3], cpu->Regs()[4], cpu->Regs()[5] | ((u64)cpu->Regs()[6] << 32));
                break;
            case SYS_workq_open:
                cpu->Regs()[0] = guest_workq_open();
                break;
            case SYS_workq_kernreturn: {
                const int operation = static_cast<int>(cpu->Regs()[0]);
                cpu->Regs()[0] = guest_workq_kernreturn(
                    operation, cpu->Regs()[1], cpu->Regs()[2],
                    cpu->Regs()[3]);
                if (GuestWorkqueueActiveForCurrentThread() &&
                        !NativeGuestWorkqueueIsCurrent() &&
                        cpu->Regs()[0] == 0 &&
                        (operation == WQOPS_THREAD_RETURN ||
                         operation == WQOPS_THREAD_KEVENT_RETURN)) {
                    /*
                     * A cooperative worker overlays the main JIT, so restore
                     * its saved context instead of returning on the worker
                     * stack. A one-shot native worker intentionally receives
                     * a zero return: iOS 10 libpthread then follows its
                     * thexit path and performs normal pthread cleanup before
                     * bsdthread_terminate retires the host-backed JIT.
                     */
                    std::lock_guard<std::recursive_mutex> lock(
                        guestWorkqueueMutex);
                    guestWorkqueueRestoreRequested = true;
                }
            }
                break;
            case SYS_thread_selfid: {
                const u64 result = GuestCurrentThreadSelfId();
                cpu->Regs()[0] = static_cast<u32>(result);
                cpu->Regs()[1] = static_cast<u32>(result >> 32);
                cpsr->setCarry(false);
                break;
            }
            case SYS_kevent_qos: {
                /*
                 * libsystem_kernel's ARM wrapper loads arguments 5-7 into
                 * r4-r6 and leaves argument 8 in its caller's stack. It has
                 * pushed r4-r6/r8 by the time SVC executes, hence sp + 28.
                 */
                u32 flags = 0;
                if (!read_guest_memory_with_permissions(
                        static_cast<u64>(cpu->Regs()[Reg::SP]) + 28,
                        &flags, sizeof(flags), PROT_READ)) {
                    cpu->Regs()[0] =
                        return_with_carry_direct(EFAULT, true);
                    break;
                }
                cpu->Regs()[0] = guest_kevent_qos(
                    cpu->Regs()[0], cpu->Regs()[1], cpu->Regs()[2],
                    cpu->Regs()[3], cpu->Regs()[4], cpu->Regs()[5],
                    cpu->Regs()[6], flags);
                break;
            }
            case SYS_bsdthread_ctl:
                cpu->Regs()[0] = guest_bsdthread_ctl(
                    cpu->Regs()[0], cpu->Regs()[1], cpu->Regs()[2],
                    cpu->Regs()[3]);
                break;
            case SYS___mac_syscall:
                cpu->Regs()[0] = guest_sandbox_ms(cpu->Regs()[0], cpu->Regs()[1], cpu->Regs()[2]);
                break;
            case SYS_mremap_encrypted:
                cpu->Regs()[0] = guest_mremap_encrypted(
                    cpu->Regs()[0], cpu->Regs()[1], cpu->Regs()[2],
                    cpu->Regs()[3], cpu->Regs()[4]);
                break;
            case SYS_getentropy:
                cpu->Regs()[0] = guest_getentropy(cpu->Regs()[0], cpu->Regs()[1]);
                break;
            case SYS_ulock_wait:
                cpu->Regs()[0] = GuestUlockWait(
                    cpu->Regs()[0], cpu->Regs()[1],
                    cpu->Regs()[2] |
                        (static_cast<u64>(cpu->Regs()[3]) << 32),
                    cpu->Regs()[4]);
                break;
            case SYS_ulock_wake:
                cpu->Regs()[0] = GuestUlockWake(
                    cpu->Regs()[0], cpu->Regs()[1],
                    cpu->Regs()[2] |
                        (static_cast<u64>(cpu->Regs()[3]) << 32));
                break;
            /* These operations cannot be honored by an iOS app sandbox and
             * must never be forwarded into the process hosting LiveExec32.
             * Return the kernel-visible sandbox failure instead of turning a
             * guest feature probe into an emulator crash. */
            case SYS_fork:
            case SYS_vfork:
            case SYS_execve:
            case SYS_posix_spawn:
            case SYS_ptrace:
            case SYS_kill:
            case SYS_setlogin:
            case SYS_setuid:
            case SYS_revoke:
            case SYS_setgroups:
            case SYS_setpgid:
            case SYS_setpriority:
            case SYS_setreuid:
            case SYS_setregid:
            case SYS_setsid:
            case SYS_setprivexec:
            case SYS_setgid:
            case SYS_setegid:
            case SYS_seteuid:
            case SYS_setrlimit:
            case SYS_mknod:
            case SYS_reboot:
            case SYS_chroot:
            case SYS_swapon:
            case SYS_acct:
            case SYS_settimeofday:
            case SYS_adjtime:
            case SYS_nfssvc:
            case SYS_unmount:
            case SYS_quotactl:
            case SYS_mount:
            case SYS_initgroups:
            case SYS_audit:
            case SYS_auditon:
            case SYS_getauid:
            case SYS_setauid:
            case SYS_getaudit_addr:
            case SYS_setaudit_addr:
            case SYS_auditctl:
            case SYS___mac_execve:
            case SYS___mac_mount:
            case SYS___mac_set_file:
            case SYS___mac_set_link:
            case SYS___mac_set_proc:
            case SYS___mac_set_fd:
                cpu->Regs()[0] =
                    return_with_carry_direct(EPERM, true);
                break;
            case SYS_abort_with_payload: {
                u32 reasonFlagsHigh = 0;
                if (!read_guest_memory_with_permissions(
                        static_cast<u64>(cpu->Regs()[Reg::SP]) + 28,
                        &reasonFlagsHigh, sizeof(reasonFlagsHigh),
                        PROT_READ)) {
                    cpu->Regs()[0] =
                        return_with_carry_direct(EFAULT, true);
                    break;
                }
                cpu->Regs()[0] = guest_abort_with_payload(
                    cpu->Regs()[0],
                    cpu->Regs()[1] |
                        (static_cast<u64>(cpu->Regs()[2]) << 32),
                    cpu->Regs()[3], cpu->Regs()[4], cpu->Regs()[5],
                    cpu->Regs()[6] |
                        (static_cast<u64>(reasonFlagsHigh) << 32));
                DumpCrashReport(SIGABRT);
                return;
            }
            case (int)0x80000000:
                NR = cpu->Regs()[3];
                if(handleMachineDependentSyscall(NR)) {
                    break;
                }
            case 1001: { // LC32Dlsym
                u64 result = LC32Dlsym(cpu->Regs()[0], cpu->Regs()[1]);
                cpu->Regs()[0] = (u32)result;
                cpu->Regs()[1] = (u32)(result >> 32);
                break;
            }
            case 1002: { // LC32InvokeHostCRet32
                if(cpu->IsExecuting()) {
                    /*
                     * GL calls never run guest code, so make them right
                     * here instead of halting the JIT and re-entering it
                     * for each one (thousands per frame).
                     */
                    const u64 target = (u64)cpu->Regs()[0] |
                        ((u64)cpu->Regs()[1] << 32);
                    if (target == (u64)&LC32_OpenGLES_Dispatch &&
                            LC32_OpenGLES_InlineDispatchAllowed()) {
                        cpu->Regs()[0] = LC32_OpenGLES_DispatchInline(
                            cpu->Regs()[2], cpu->Regs()[3],
                            cpu->Regs()[Reg::SP]);
                        break;
                    }
                    /* Metal state/draw calls likewise (the guest picks
                     * this entry only for calls that run no guest code). */
                    if (target == (u64)&LC32_Metal_DispatchInline) {
                        cpu->Regs()[0] = LC32_Metal_DispatchInline(
                            cpu->Regs()[2], cpu->Regs()[3],
                            cpu->Regs()[Reg::SP]);
                        break;
                    }
                    // Get out of the callback first, since host may call other guest functions
                    cpu->HaltExecution(LC32HaltReasonSVC);
                    return;
                }
                typedef u32(*HostCall)(u32, u32, u32);
                HostCall hostCall = (HostCall)((u64)cpu->Regs()[0] | ((u64)cpu->Regs()[1] << 32));
                const u32 result = InvokeNativeGuestHostCall([&] {
                    return hostCall(cpu->Regs()[2], cpu->Regs()[3],
                        cpu->Regs()[Reg::SP]);
                });
                cpu->Regs()[0] = result;
                break;
            }
            case 1003: { // LC32GuestToHostCString
                DynarmicHostString host_pointer(cpu->Regs()[0], cpu->Regs()[1]);
                u64 result = (u64)host_pointer.hostPtrForGuest();
                cpu->Regs()[0] = (u32)result;
                cpu->Regs()[1] = (u32)(result >> 32);
                break;
            }
            case 1004: { // LC32GuestToHostCStringFree
                u64 pointer = cpu->Regs()[0] | ((u64)cpu->Regs()[1] << 32);
                // TODO: maybe move the check to guest
                if(pointer & DynarmicHostString_NEED_FREE) {
                    free((void *)((u64)pointer & ~DynarmicHostString_NEED_FREE));
                }
                break;
            }
            case 1005: { // LC32GetHostSelector
                u64 result = LC32GetHostSelector(cpu->Regs()[0]);
                cpu->Regs()[0] = (u32)result;
                cpu->Regs()[1] = (u32)(result >> 32);
                break;
            }
            case 1006: { // LC32InvokeHostSelector
                if(cpu->IsExecuting()) {
                    // Get out of the callback first, since host may call other guest functions
                    cpu->HaltExecution(LC32HaltReasonSVC);
                    return;
                }
                u64 host_self = (u64)cpu->Regs()[0] | ((u64)cpu->Regs()[1] << 32);
                u64 host_cmd = (u64)cpu->Regs()[2] | ((u64)cpu->Regs()[3] << 32);
                u32 guestException = 0;
                u64 result = InvokeNativeGuestHostCall([&] {
                    return LC32InvokeHostSelectorFromGuest(
                        host_self, host_cmd, cpu->Regs()[Reg::SP],
                        &guestException);
                });
                if(guestException) {
                    // The guest stub is `svc; bx lr`, so resuming in
                    // objc_exception_throw(exception) with LR untouched is a
                    // tail call from the stub. SjLj unwinding then reaches
                    // the guest's own @catch.
                    const u32 throwFunction = (u32)result;
                    const u32 cpsr = cpu->Cpsr();
                    cpu->Regs()[0] = guestException;
                    cpu->Regs()[15] = throwFunction & ~1u;
                    cpu->SetCpsr((throwFunction & 1) ?
                        (cpsr | 0x20) : (cpsr & ~0x20u));
                    break;
                }
                cpu->Regs()[0] = (u32)result;
                cpu->Regs()[1] = (u32)(result >> 32);
                break;
            }
            case 1007: { // LC32GetHostObject
                if(cpu->IsExecuting()) {
                    // Get out of the callback first, since host may call other guest functions
                    cpu->HaltExecution(LC32HaltReasonSVC);
                    return;
                }
                u64 result = InvokeNativeGuestHostCall([&] {
                    return LC32GetHostObject(
                        cpu->Regs()[0], cpu->Regs()[1], cpu->Regs()[2]);
                });
                cpu->Regs()[0] = (u32)result;
                cpu->Regs()[1] = (u32)(result >> 32);
                break;
            }
            case 1008: { // LC32HostToGuestCopyString
                u64 host_object = (u64)cpu->Regs()[2] | ((u64)cpu->Regs()[3] << 32);
                cpu->Regs()[0] = LC32HostToGuestCopyClassName(cpu->Regs()[0], cpu->Regs()[1], host_object);
                break;
            }
            case 1009:
                assert(cpu->IsExecuting());
                // We're returning from guest call
                cpu->HaltExecution(LC32HaltReasonRetFromGuest);
                break;
            case 1010: { // LC32InvokeHostNSStringFormat
                if(cpu->IsExecuting()) {
                    // Formatting %@ may call a guest object's description, so
                    // leave the callback before entering the host runtime.
                    cpu->HaltExecution(LC32HaltReasonSVC);
                    return;
                }
                u64 host_self = (u64)cpu->Regs()[0] |
                    ((u64)cpu->Regs()[1] << 32);
                u64 host_selector = (u64)cpu->Regs()[2] |
                    ((u64)cpu->Regs()[3] << 32);
                u32 stack = cpu->Regs()[Reg::SP];
                u64 host_format =
                    Dynarmic_current_user_callbacks()->MemoryRead64(stack);
                u64 host_locale =
                    Dynarmic_current_user_callbacks()->MemoryRead64(stack + 8);
                u32 guest_arguments =
                    Dynarmic_current_user_callbacks()->MemoryRead32(stack + 16);
                u32 options =
                    Dynarmic_current_user_callbacks()->MemoryRead32(stack + 20);
                u64 result = InvokeNativeGuestHostCall([&] {
                    return LC32InvokeHostNSStringFormat(
                        host_self, host_selector, host_format, host_locale,
                        guest_arguments, options);
                });
                cpu->Regs()[0] = (u32)result;
                cpu->Regs()[1] = (u32)(result >> 32);
                break;
            }
            case 1011: { // LC32CopyHostStringUTF8
                if(cpu->IsExecuting()) {
                    cpu->HaltExecution(LC32HaltReasonSVC);
                    return;
                }
                const u64 host_object = (u64)cpu->Regs()[0] |
                    ((u64)cpu->Regs()[1] << 32);
                const u32 result = InvokeNativeGuestHostCall([&] {
                    return LC32CopyHostStringUTF8(
                        host_object, cpu->Regs()[2], cpu->Regs()[3]);
                });
                cpu->Regs()[0] = result;
                break;
            }
            case 1012: { // LC32CopyHostDataBytes
                if(cpu->IsExecuting()) {
                    cpu->HaltExecution(LC32HaltReasonSVC);
                    return;
                }
                const u64 host_object = (u64)cpu->Regs()[0] |
                    ((u64)cpu->Regs()[1] << 32);
                const u32 offset =
                    Dynarmic_current_user_callbacks()->MemoryRead32(
                        cpu->Regs()[Reg::SP]);
                const u32 result = InvokeNativeGuestHostCall([&] {
                    return LC32CopyHostDataBytes(
                        host_object, cpu->Regs()[2], cpu->Regs()[3],
                        offset);
                });
                cpu->Regs()[0] = result;
                break;
            }
            case 1013: { // LC32CopyHostStringBytes
                if(cpu->IsExecuting()) {
                    cpu->HaltExecution(LC32HaltReasonSVC);
                    return;
                }
                const u64 host_object = (u64)cpu->Regs()[0] |
                    ((u64)cpu->Regs()[1] << 32);
                const u32 guest_output = cpu->Regs()[3];
                const u32 capacity =
                    Dynarmic_current_user_callbacks()->MemoryRead32(
                        cpu->Regs()[Reg::SP]);
                const u32 result = InvokeNativeGuestHostCall([&] {
                    return LC32CopyHostStringBytes(
                        host_object, cpu->Regs()[2], guest_output,
                        capacity);
                });
                cpu->Regs()[0] = result;
                break;
            }
            case 1014: { // LC32HostStringRangeOfString
                if(cpu->IsExecuting()) {
                    cpu->HaltExecution(LC32HaltReasonSVC);
                    return;
                }
                LC32FoundationStringRangeRequest request = {};
                const u32 guestRequest = cpu->Regs()[0];
                u64 result = (u64)INT32_MAX;
                if(guestRequest && Dynarmic_mem_1read(
                        guestRequest, sizeof(request),
                        reinterpret_cast<char *>(&request)) == 0 &&
                        request.version ==
                            LC32FoundationStringRangeABIVersion &&
                        request.byteSize == sizeof(request) &&
                        request.variant <=
                            LC32FoundationStringRangeWithLocale) {
                    result = InvokeNativeGuestHostCall([&] {
                        return LC32HostStringRangeOfString(&request);
                    });
                } else {
                    fprintf(stderr,
                            "LC32: invalid NSString range bridge request\n");
                }
                cpu->Regs()[0] = (u32)result;
                cpu->Regs()[1] = (u32)(result >> 32);
                break;
            }
            case 1020: { // LC32CopyHostCString
                if(cpu->IsExecuting()) {
                    cpu->HaltExecution(LC32HaltReasonSVC);
                    return;
                }
                const u64 host_cstring = (u64)cpu->Regs()[0] |
                    ((u64)cpu->Regs()[1] << 32);
                const u32 result = InvokeNativeGuestHostCall([&] {
                    return LC32CopyHostCString(
                        host_cstring, cpu->Regs()[2], cpu->Regs()[3]);
                });
                cpu->Regs()[0] = result;
                break;
            }
            case 1015: { // LC32CreateHostBlock
                if(cpu->IsExecuting()) {
                    // Copying a stack block and creating a native block both
                    // call back into guest/host runtimes. Leave the SVC before
                    // performing that nested work.
                    cpu->HaltExecution(LC32HaltReasonSVC);
                    return;
                }
                const u64 result = InvokeNativeGuestHostCall([&] {
                    return LC32CreateHostBlock(cpu->Regs()[0]);
                });
                cpu->Regs()[0] = (u32)result;
                cpu->Regs()[1] = (u32)(result >> 32);
                break;
            }
            case 1016: { // LC32GuestObjectForOwnedHostObjectAddress
                if(cpu->IsExecuting()) {
                    // Proxy conversion invokes guest Objective-C helpers.
                    cpu->HaltExecution(LC32HaltReasonSVC);
                    return;
                }
                const u64 hostObject = (u64)cpu->Regs()[0] |
                    ((u64)cpu->Regs()[1] << 32);
                const u32 result = InvokeNativeGuestHostCall([&] {
                    return LC32GuestObjectForOwnedHostObjectAddress(
                        hostObject);
                });
                cpu->Regs()[0] = result;
                break;
            }
            case 1017: { // LC32GuestCallbackExecutorWait
                if(cpu->IsExecuting()) {
                    // The host wait and the later callback must happen only
                    // after this JIT callback has unwound.
                    cpu->HaltExecution(LC32HaltReasonSVC);
                    return;
                }
                const u32 result = InvokeNativeGuestHostCall([&] {
                    return ServiceGuestCallbackExecutorWait(
                        cpu->Regs()[0]);
                });
                cpu->Regs()[0] = result;
                break;
            }
            case 1018: { // LC32GuestCallbackExecutorComplete
                cpu->Regs()[0] = ServiceGuestCallbackExecutorComplete(
                    cpu->Regs()[0]);
                break;
            }
            case 1019: { // LC32TryRetainHostWeakReference
                if(cpu->IsExecuting()) {
                    // Native objc_loadWeakRetained may initialize/custom-dispatch.
                    cpu->HaltExecution(LC32HaltReasonSVC);
                    return;
                }
                const u32 result = InvokeNativeGuestHostCall([&] {
                    return LC32TryRetainHostWeakReference(
                        cpu->Regs()[0]);
                });
                cpu->Regs()[0] = result;
                break;
            }
            case 1021: { // LC32FinishHostWeakRetain
                if(cpu->IsExecuting()) {
                    cpu->HaltExecution(LC32HaltReasonSVC);
                    return;
                }
                const u32 result = InvokeNativeGuestHostCall([&] {
                    return LC32FinishHostWeakRetain(
                        cpu->Regs()[0], cpu->Regs()[1], cpu->Regs()[2]);
                });
                cpu->Regs()[0] = result;
                break;
            }
            case 1022: { // LC32LookupHostMapping
                const u64 result = LC32LookupHostMapping(cpu->Regs()[0]);
                cpu->Regs()[0] = static_cast<u32>(result);
                cpu->Regs()[1] = static_cast<u32>(result >> 32);
                break;
            }
            case 1023: { // LC32UpdateHostMapping
                if(cpu->IsExecuting()) {
                    /* Publishing may initialize native Objective-C weak
                     * storage, so unwind the JIT before entering libobjc. */
                    cpu->HaltExecution(LC32HaltReasonSVC);
                    return;
                }
                const u32 guestObject = cpu->Regs()[0];
                const auto operation =
                    static_cast<LC32HostMappingOperation>(cpu->Regs()[1]);
                const u64 hostObject = static_cast<u64>(cpu->Regs()[2]) |
                    (static_cast<u64>(cpu->Regs()[3]) << 32);
                const u32 result = InvokeNativeGuestHostCall([&] {
                    return LC32UpdateHostMapping(
                        guestObject, operation, hostObject);
                });
                cpu->Regs()[0] = result;
                break;
            }
            default:
                if (NR > 0 && NR < 1000) {
                    /* Keep ordinary guest feature probes recoverable. The
                     * explicit list above uses EPERM for operations that an
                     * app process must not apply to its native host; other
                     * known-but-unimplemented BSD calls report ENOSYS. */
                    static std::array<std::atomic_bool, 1000> warned{};
                    if (!warned[static_cast<size_t>(NR)].exchange(
                            true, std::memory_order_relaxed)) {
                        fprintf(stderr,
                            "LC32: unimplemented Darwin syscall %d; "
                            "returning ENOSYS\n", NR);
                    }
                    cpu->Regs()[0] =
                        return_with_carry_direct(ENOSYS, true);
                    break;
                }
                printf("Unhandled svc number: %d\n", NR);
                SetPendingGuestCrashMessage(
                    "Unhandled Darwin syscall number %d", NR);
                DumpCrashReport(SIGSYS);
                return;
        }
#if TRACE_SVC
        printf("CallSVC returned 0x%08x, carry %d\n", cpu->Regs()[0], cpsr->hasCarry());
#endif
        /*
         * There is no host timer preempting the one shared JIT.  Rotate
         * explicit guest pthreads at completed Darwin syscall boundaries.
         * Fatal stops and LC32's private callback syscalls must retain their
         * current context.
         */
        if (NR < 1000 && NR != SYS_exit &&
                pendingGuestFatalSignal.load(
                    std::memory_order_relaxed) == 0) {
            GuestThreadRequestRotation();
        }
        /*
         * Ordinary SVC callbacks execute inline inside Dynarmic::Run().
         * Context replacement is only legal after Run() has unwound, so use
         * a private halt reason to transfer control to the outer loop without
         * replaying this already-completed syscall.
         */
        if (cpu->IsExecuting() &&
                GuestContextTransitionPending()) {
            cpu->HaltExecution(LC32HaltReasonWorkqueue);
        }
    }

    bool handleMachineDependentSyscall(int NR) {
        LC32_DEBUG_PRINTF("handleMachineDependentSyscall(%d)\n", NR);
        switch (NR) {
            case 0:
                InvalidateAllGuestJits(
                    cpu->Regs()[0], cpu->Regs()[1]);
                cpu->Regs()[0] = 0;
                return true;
            case 1:
                //backend.reg_write(ArmConst.UC_ARM_REG_R0, sys_dcache_flush(emulator));
                return true;
            case 2:
                LC32_DEBUG_PRINTF("TSB set to 0x%08x\n", cpu->Regs()[0]);
                cp15.get()->uro = cpu->Regs()[0];
                cpu->Regs()[0] = 0;
                return true;
            case 3:
                cpu->Regs()[0] = cp15.get()->uro;
                return true;
        }
        return false;
    }

    void AddTicks(u64 ticks) override {
    }

    u64 GetTicksRemaining() override {
        return NativeGuestThreadsEnabled()
            ? LC32NativeGuestRunSliceTicks
            : 0x10000000000ULL;
    }

    khash_t(memory) *memory = NULL;
    size_t num_page_table_entries;
    void **page_table = NULL;
    void **write_page_table = NULL;
    Dynarmic::A32::Jit *cpu;
    DynarmicCpsr *cpsr;
    std::shared_ptr<DynarmicCP15> cp15;
};

DynarmicCallbacks32 *CreateDynarmicCallbacks32(
        khash_t(memory) *memory) {
    return new DynarmicCallbacks32(memory);
}

void DestroyDynarmicCallbacks32(
        DynarmicCallbacks32 *callbacks) {
    if (callbacks != nullptr) {
        callbacks->destroy();
    }
}

Dynarmic::A32::UserCallbacks *DynarmicCallbacks32UserCallbacks(
        DynarmicCallbacks32 *callbacks) {
    return callbacks;
}

const std::shared_ptr<DynarmicCP15> &DynarmicCallbacks32CP15(
        DynarmicCallbacks32 *callbacks) {
    static const std::shared_ptr<DynarmicCP15> empty;
    return callbacks != nullptr ? callbacks->cp15 : empty;
}

void DynarmicCallbacks32SetPageTable(
        DynarmicCallbacks32 *callbacks, size_t entryCount,
        void **pageTable, void **writePageTable) {
    if (callbacks == nullptr) {
        return;
    }
    callbacks->num_page_table_entries = entryCount;
    callbacks->page_table = pageTable;
    callbacks->write_page_table = writePageTable;
}

void DynarmicCallbacks32BindJit(
        DynarmicCallbacks32 *callbacks,
        Dynarmic::A32::Jit *jit, DynarmicCpsr *cpsr) {
    if (callbacks == nullptr) {
        return;
    }
    callbacks->cpu = jit;
    callbacks->cpsr = cpsr;
}

Dynarmic::A32::Jit *DynarmicCallbacks32Jit(
        DynarmicCallbacks32 *callbacks) {
    return callbacks != nullptr ? callbacks->cpu : nullptr;
}

bool DynarmicCallbacks32ConsumePendingMemoryFault(
        DynarmicCallbacks32 *callbacks, GuestPendingMemoryFault *fault) {
    return callbacks != nullptr &&
        callbacks->ConsumePendingMemoryFault(fault);
}

void DynarmicCallbacks32ReportUnhandledMemoryFault(
        DynarmicCallbacks32 *callbacks, const GuestPendingMemoryFault &fault) {
    if (callbacks != nullptr) {
        callbacks->ReportUnhandledMemoryFault(fault);
    }
}

static Dynarmic::A32::UserCallbacks *CurrentUserCallbacks() {
    return threadHandle.cb != nullptr
        ? static_cast<Dynarmic::A32::UserCallbacks *>(
            threadHandle.cb)
        : sharedHandle.ucb;
}

Dynarmic::A32::UserCallbacks *Dynarmic_current_user_callbacks() {
    return CurrentUserCallbacks();
}
