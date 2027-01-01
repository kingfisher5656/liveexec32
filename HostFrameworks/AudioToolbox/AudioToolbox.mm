@import AudioToolbox;
@import Foundation;

#include "bridge.h"
#include "../LC32/lc32_profile.h"
#include "../../GuestFrameworks/AudioToolbox/LC32AudioToolboxBridge.h"

#include <objc/message.h>
#include <pthread/qos.h>
#include <strings.h>
#include <array>
#include <atomic>
#include <chrono>
#include <condition_variable>
#include <memory>
#include <mutex>
#include <new>
#include <unordered_map>
#include <vector>

bool NativeGuestThreadsEnabled();

namespace {

constexpr size_t kMaximumPropertyBytes = 16u * 1024u * 1024u;
constexpr size_t kMaximumAudioBytes = 256u * 1024u * 1024u;
constexpr u32 kMaximumAudioBuffers = 64;
/* The RemoteIO sink defaults to a fixed three guest quanta (32 ms for 512
 * frames at 48 kHz) so existing games keep their low latency and A/V sync.
 * Games that request a sub-10 ms hardware IO buffer duration (e.g. Final
 * Fantasy IV's 5 ms / 220 frames at 44.1 kHz) otherwise get a 3-buffer ring
 * (15 ms) smaller than a single iOS hardware AudioQueue slice (~21.3 ms at
 * 48 kHz / 1024 frames), starving on every pull and going silent on device;
 * whenever three quanta fall below 29 ms, size the minimum ring to ~40 ms
 * (~2 hardware slices, capped at kRemoteIOOutputMaximumBufferCount) while
 * leaving all >= ~10 ms games untouched at three buffers.
 * LC32_REMOTEIO_LATENCY_MS=auto (or adaptive) opts a game in to adaptive
 * growth (starting at the minimum ring, +2 per dry event up to ~80 ms) for
 * games like N.O.V.A. 3 that starve at three buffers on device. A numeric
 * value (10-1000) fixes the target queue depth in milliseconds instead. */
constexpr u32 kRemoteIOOutputMinimumBufferCount = 3;
constexpr u32 kRemoteIOOutputMaximumBufferCount = 16;
constexpr double kRemoteIOOutputMinimumDefaultMilliseconds = 29.0;
constexpr double kRemoteIOOutputSubSliceTargetMilliseconds = 40.0;
constexpr u32 kRemoteIOOutputDefaultLatencyMilliseconds = 80;
constexpr u32 kRemoteIOOutputGrowthBuffers = 2;
/* Starvation that follows a longer stall (a movie pausing the game's audio,
 * a load, a dropped quantum) is not helped by a deeper queue, and the native
 * queue's catch-up afterwards reads as many dry submits. Do not grow for
 * those. */
constexpr auto kRemoteIOOutputLongStall = std::chrono::milliseconds(250);
constexpr auto kRemoteIOOutputLongStallQuiet = std::chrono::seconds(3);
/* One starvation episode can leave several consecutive submits dry. */
constexpr auto kRemoteIOOutputGrowthSpacing = std::chrono::milliseconds(500);
constexpr u32 kRemoteIOOutputPrimeBufferCount = 2;
static_assert(kRemoteIOOutputPrimeBufferCount <=
    kRemoteIOOutputMinimumBufferCount);
/* Space consecutive guest RemoteIO render callbacks when AudioQueue returns
 * multiple buffers at once (e.g. two 256-frame @ 24 kHz buffers per 21.3 ms
 * iPhone speaker slice). Back-to-back callbacks advance FMOD's read cursor by
 * two blocks and post two Mach semaphore tokens before the mixer finishes,
 * letting FMOD::OutputCoreAudio::updateMixer wake again with read == write
 * and overwrite its whole 4-block ring (audible skips/ticks with repeats=0).
 * Waiting only while at least two native buffers remain queued keeps
 * AudioQueue fed without adding latency. */
constexpr double kRemoteIOOutputRenderPaceFraction = 0.75;
constexpr double kRemoteIOOutputMaximumRenderPaceMilliseconds = 20.0;
constexpr u32 kRemoteIOOutputMaximumFrames = 4096;
constexpr u32 kRemoteIOOutputMaximumChannels = 32;
/* Quanta remembered to spot a guest replaying an old one, see
 * RemoteIOOutputEntry::recentQuanta, and how many 10-second windows per
 * output may be logged only because of such repeats. */
constexpr u32 kRemoteIOOutputRepeatHistory = 32;
constexpr u32 kRemoteIOOutputRepeatReports = 30;
constexpr size_t kRemoteIOOutputMaximumBufferBytes =
    16u * 1024u * 1024u;

class AudioToolboxGuestHostCallQuiescence {
public:
    AudioToolboxGuestHostCallQuiescence()
        : active_(Dynarmic_guest_host_call_quiescence_begin()) {}

    ~AudioToolboxGuestHostCallQuiescence() {
        if(active_) Dynarmic_guest_host_call_quiescence_end();
    }

    AudioToolboxGuestHostCallQuiescence(
        const AudioToolboxGuestHostCallQuiescence &) = delete;
    AudioToolboxGuestHostCallQuiescence &operator=(
        const AudioToolboxGuestHostCallQuiescence &) = delete;

private:
    bool active_;
};

struct ExtAudioFileEntry {
    ExtAudioFileRef file = nullptr;
    std::mutex mutex;
};

struct AudioFileCallbackContext {
    u32 guestClientData = 0;
    u32 guestReadFunction = 0;
    u32 guestWriteFunction = 0;
    u32 guestGetSizeFunction = 0;
    u32 guestSetSizeFunction = 0;
};

struct AudioFileEntry {
    AudioFileID file = nullptr;
    std::unique_ptr<AudioFileCallbackContext> callbackContext;
    std::mutex mutex;
};

struct AudioConverterEntry {
    AudioConverterRef converter = nullptr;
    u32 token = 0;
    /* AudioConverter may retain input supplied by its callback until it asks
     * for input again. Keep the copied guest storage alive across Fill calls,
     * rather than tying it to one AudioConverterFillComplexBuffer frame. */
    std::vector<std::vector<uint8_t>> callbackAudioStorage;
    std::vector<AudioStreamPacketDescription>
        callbackPacketDescriptions;
    std::mutex mutex;
    bool pendingReset = false;
    /* The source format has variable-size packets (AAC, MP3), so its input
     * callback must describe each packet it returns. */
    bool sourceNeedsPacketDescriptions = false;
};

struct GuestAudioBuffer {
    u32 channels;
    u32 byteSize;
    u32 data;
};

struct GuestAudioStreamPacketDescription {
    int64_t startOffset;
    u32 variableFramesInPacket;
    u32 dataByteSize;
};

struct GuestAudioQueueBuffer {
    u32 audioDataBytesCapacity;
    u32 audioData;
    u32 audioDataByteSize;
    u32 userData;
    u32 packetDescriptionCapacity;
    u32 packetDescriptions;
    u32 packetDescriptionCount;
};

struct GuestAudioQueueInputCallbackStorage {
    AudioTimeStamp timeStamp;
    u32 packetCount;
    u32 packetDescriptions;
};

struct AudioQueueBufferEntry {
    AudioQueueBufferRef nativeBuffer = nullptr;
    u32 guestBuffer = 0;
    u32 guestAudioData = 0;
    u32 audioDataCapacity = 0;
    u32 guestPacketDescriptions = 0;
    u32 packetDescriptionCapacity = 0;
    u32 guestCallbackStorage = 0;
    std::mutex stateMutex;
    bool outputEnqueued = false;
};

enum class AudioQueueDirection : uint8_t {
    Input,
    Output,
};

struct AudioQueueEntry;

bool AudioQueueSkipActualStartTimeEnabled() {
    static const bool enabled = [] {
        const char *env = getenv("LC32_AUDIOQUEUE_SKIP_ACTUAL_START_TIME");
        if(!env || !env[0]) return false;
        const bool on = strcmp(env, "0") != 0 &&
            strcasecmp(env, "false") != 0 &&
            strcasecmp(env, "no") != 0 &&
            strcasecmp(env, "off") != 0;
        if(on) {
            fprintf(stderr,
                "LC32: AudioQueue skipping outActualStartTime on plain PCM "
                "output enqueues (LC32_AUDIOQUEUE_SKIP_ACTUAL_START_TIME=1)\n");
        }
        return on;
    }();
    return enabled;
}

double AudioQueueTicksToMs(uint64_t ticks) {
    static const mach_timebase_info_data_t tb = [] {
        mach_timebase_info_data_t info = {1, 1};
        mach_timebase_info(&info);
        return info;
    }();
    return static_cast<double>(ticks) * tb.numer / tb.denom / 1e6;
}

struct AudioQueueSpikeSample {
    double elapsedSec = 0;
    double totalMs = 0;
    double setupMs = 0;
    double lockMs = 0;
    double copyMs = 0;
    double nativeMs = 0;
    double wbMs = 0;
    int32_t inFlightBefore = 0;
    OSStatus status = noErr;
    AudioTimeStampFlags actualFlags = 0;
    double leadMs = 0;
};

struct AudioQueueProfileState {
    std::mutex mutex;
    uint64_t firstEventTicks = 0;
    uint64_t enqCalls = 0;
    uint64_t enqWithParamsCalls = 0;
    uint64_t enqErrors = 0;
    uint64_t enqTotalTicks = 0, enqMaxTotalTicks = 0;
    uint64_t enqSetupTicks = 0, enqMaxSetupTicks = 0;
    uint64_t enqLockTicks = 0, enqMaxLockTicks = 0;
    uint64_t enqCopyTicks = 0, enqMaxCopyTicks = 0;
    uint64_t enqNativeTicks = 0, enqMaxNativeTicks = 0;
    uint64_t enqWbTicks = 0, enqMaxWbTicks = 0;
    uint64_t ge5 = 0, ge16 = 0, ge33 = 0, ge50 = 0, ge100 = 0;
    uint64_t tsValid = 0, tsInvalid = 0;
    bool hasLead = false;
    double minLeadMs = 0, maxLeadMs = 0;
    uint64_t cbCount = 0;
    uint64_t cbDryCount = 0;
    uint64_t cbBridgeTicks = 0, cbMaxBridgeTicks = 0;
    uint64_t cbPickupTicks = 0, cbMaxPickupTicks = 0;
    uint64_t cbGapMaxTicks = 0;
    uint64_t cbScopeTicks = 0;
    static constexpr size_t kMaxSpikes = 4;
    size_t spikeCount = 0;
    AudioQueueSpikeSample spikes[kMaxSpikes] = {};
};

AudioQueueProfileState audioQueueProfile;

void RecordAudioQueueEnqueueProfile(
        uint64_t nowTicks, bool withParameters,
        uint64_t totalTicks, uint64_t setupTicks, uint64_t lockTicks,
        uint64_t copyTicks, uint64_t nativeTicks, uint64_t wbTicks,
        int32_t inFlightBefore, OSStatus status, bool hadActualStartSlot,
        const AudioTimeStamp &actualStart) {
    if(!LC32ProfileActive) return;
    const double totalMs = AudioQueueTicksToMs(totalTicks);
    double leadMs = 0;
    bool leadValid = false;
    if(hadActualStartSlot && status == noErr &&
       (actualStart.mFlags & kAudioTimeStampHostTimeValid)) {
        leadValid = true;
        if(actualStart.mHostTime >= nowTicks) {
            leadMs = AudioQueueTicksToMs(actualStart.mHostTime - nowTicks);
        } else {
            leadMs = -AudioQueueTicksToMs(nowTicks - actualStart.mHostTime);
        }
    }
    std::lock_guard<std::mutex> lock(audioQueueProfile.mutex);
    if(!audioQueueProfile.firstEventTicks)
        audioQueueProfile.firstEventTicks = nowTicks;
    ++audioQueueProfile.enqCalls;
    if(withParameters) ++audioQueueProfile.enqWithParamsCalls;
    if(status != noErr) ++audioQueueProfile.enqErrors;
    audioQueueProfile.enqTotalTicks += totalTicks;
    if(totalTicks > audioQueueProfile.enqMaxTotalTicks)
        audioQueueProfile.enqMaxTotalTicks = totalTicks;
    audioQueueProfile.enqSetupTicks += setupTicks;
    if(setupTicks > audioQueueProfile.enqMaxSetupTicks)
        audioQueueProfile.enqMaxSetupTicks = setupTicks;
    audioQueueProfile.enqLockTicks += lockTicks;
    if(lockTicks > audioQueueProfile.enqMaxLockTicks)
        audioQueueProfile.enqMaxLockTicks = lockTicks;
    audioQueueProfile.enqCopyTicks += copyTicks;
    if(copyTicks > audioQueueProfile.enqMaxCopyTicks)
        audioQueueProfile.enqMaxCopyTicks = copyTicks;
    audioQueueProfile.enqNativeTicks += nativeTicks;
    if(nativeTicks > audioQueueProfile.enqMaxNativeTicks)
        audioQueueProfile.enqMaxNativeTicks = nativeTicks;
    audioQueueProfile.enqWbTicks += wbTicks;
    if(wbTicks > audioQueueProfile.enqMaxWbTicks)
        audioQueueProfile.enqMaxWbTicks = wbTicks;
    if(totalMs >= 5.0) ++audioQueueProfile.ge5;
    if(totalMs >= 16.0) ++audioQueueProfile.ge16;
    if(totalMs >= 33.0) ++audioQueueProfile.ge33;
    if(totalMs >= 50.0) ++audioQueueProfile.ge50;
    if(totalMs >= 100.0) ++audioQueueProfile.ge100;
    if(hadActualStartSlot && status == noErr) {
        if(leadValid) {
            ++audioQueueProfile.tsValid;
            if(!audioQueueProfile.hasLead) {
                audioQueueProfile.hasLead = true;
                audioQueueProfile.minLeadMs = leadMs;
                audioQueueProfile.maxLeadMs = leadMs;
            } else {
                if(leadMs < audioQueueProfile.minLeadMs)
                    audioQueueProfile.minLeadMs = leadMs;
                if(leadMs > audioQueueProfile.maxLeadMs)
                    audioQueueProfile.maxLeadMs = leadMs;
            }
        } else {
            ++audioQueueProfile.tsInvalid;
        }
    }
    if(totalMs >= 10.0) {
        AudioQueueSpikeSample sample;
        sample.elapsedSec = AudioQueueTicksToMs(
            nowTicks - audioQueueProfile.firstEventTicks) / 1000.0;
        sample.totalMs = totalMs;
        sample.setupMs = AudioQueueTicksToMs(setupTicks);
        sample.lockMs = AudioQueueTicksToMs(lockTicks);
        sample.copyMs = AudioQueueTicksToMs(copyTicks);
        sample.nativeMs = AudioQueueTicksToMs(nativeTicks);
        sample.wbMs = AudioQueueTicksToMs(wbTicks);
        sample.inFlightBefore = inFlightBefore;
        sample.status = status;
        sample.actualFlags = actualStart.mFlags;
        sample.leadMs = leadMs;
        if(audioQueueProfile.spikeCount < AudioQueueProfileState::kMaxSpikes) {
            audioQueueProfile.spikes[audioQueueProfile.spikeCount++] = sample;
        } else {
            size_t minIdx = 0;
            for(size_t i = 1; i < AudioQueueProfileState::kMaxSpikes; ++i) {
                if(audioQueueProfile.spikes[i].totalMs <
                   audioQueueProfile.spikes[minIdx].totalMs) {
                    minIdx = i;
                }
            }
            if(sample.totalMs > audioQueueProfile.spikes[minIdx].totalMs) {
                audioQueueProfile.spikes[minIdx] = sample;
            }
        }
    }
}

void RecordAudioQueueCallbackBridgeProfile(
        bool dry, uint64_t gapTicks, uint64_t bridgeTicks) {
    if(!LC32ProfileActive) return;
    std::lock_guard<std::mutex> lock(audioQueueProfile.mutex);
    ++audioQueueProfile.cbCount;
    if(dry) ++audioQueueProfile.cbDryCount;
    audioQueueProfile.cbBridgeTicks += bridgeTicks;
    if(bridgeTicks > audioQueueProfile.cbMaxBridgeTicks)
        audioQueueProfile.cbMaxBridgeTicks = bridgeTicks;
    if(gapTicks > audioQueueProfile.cbGapMaxTicks)
        audioQueueProfile.cbGapMaxTicks = gapTicks;
}

void RecordAudioQueueCallbackPickupProfile(uint64_t pickupTicks) {
    if(!LC32ProfileActive) return;
    std::lock_guard<std::mutex> lock(audioQueueProfile.mutex);
    audioQueueProfile.cbPickupTicks += pickupTicks;
    if(pickupTicks > audioQueueProfile.cbMaxPickupTicks)
        audioQueueProfile.cbMaxPickupTicks = pickupTicks;
}

void RecordAudioQueueCallbackScopeProfile(uint64_t scopeTicks) {
    if(!LC32ProfileActive) return;
    std::lock_guard<std::mutex> lock(audioQueueProfile.mutex);
    audioQueueProfile.cbScopeTicks += scopeTicks;
}

struct AudioQueuePropertyListenerEntry {
    std::weak_ptr<AudioQueueEntry> queueEntry;
    uintptr_t nativeCookie = 0;
    AudioQueuePropertyID property = 0;
    u32 guestCallback = 0;
    u32 guestCallbackThunk = 0;
    u32 guestUserData = 0;
    std::atomic<bool> enabled{true};
    std::atomic<bool> removing{false};
};

struct AudioQueueEntry {
    AudioQueueRef queue = nullptr;
    u32 token = 0;
    AudioQueueDirection direction = AudioQueueDirection::Input;
    u32 guestCallback = 0;
    u32 guestCallbackThunk = 0;
    u32 guestUserData = 0;
    std::atomic<bool> disposed{false};
    std::mutex stateMutex;
    std::condition_variable stateCondition;
    u32 activeUsers = 0;
    u32 activeCallbacks = 0;
    bool disposing = false;
    bool offlineRender = false;
    bool isLinearPCM = false;
    bool startPending = false;
    u64 startGeneration = 0;
    std::chrono::steady_clock::time_point startPendingUntil{};
    std::mutex buffersMutex;
    std::unordered_map<u32, std::shared_ptr<AudioQueueBufferEntry>>
        buffersByGuest;
    std::unordered_map<AudioQueueBufferRef,
        std::shared_ptr<AudioQueueBufferEntry>> buffersByNative;
    std::mutex listenersMutex;
    std::vector<std::shared_ptr<AudioQueuePropertyListenerEntry>> listeners;
    std::mutex timelinesMutex;
    std::unordered_map<u32, AudioQueueTimelineRef> timelines;
    u32 nextTimelineToken = 1;
    std::atomic<int32_t> enqueuedOutputCount{0};
    std::atomic<uint64_t> lastCallbackSubmitTicks{0};
    std::atomic<uint64_t> lastCallbackEntryTicks{0};
};

enum class RemoteIOOutputBufferState : uint8_t {
    Free,
    Filling,
    Enqueued,
};

struct RemoteIOOutputBufferEntry {
    AudioQueueBufferRef buffer = nullptr;
    RemoteIOOutputBufferState state = RemoteIOOutputBufferState::Free;
};

struct RemoteIOOutputEntry {
    AudioQueueRef queue = nullptr;
    u32 token = 0;
    AudioStreamBasicDescription guestFormat = {};
    AudioStreamBasicDescription nativeFormat = {};
    u32 framesPerQuantum = 0;
    u32 guestBytesPerFrame = 0;
    u32 nativeBytesPerFrame = 0;
    u32 nativeBufferBytes = 0;
    u32 submitTimeoutMilliseconds = 100;
    std::chrono::microseconds renderPaceInterval{0};
    bool nonInterleaved = false;
    /* Allocated native buffers, and how many of them may be queued at once
     * (fixed at 3 by default; grows on underruns only with
     * LC32_REMOTEIO_LATENCY_MS=auto/adaptive). */
    u32 bufferCount = kRemoteIOOutputMinimumBufferCount;
    u32 queueLimit = kRemoteIOOutputMinimumBufferCount;
    RemoteIOOutputBufferEntry buffers[kRemoteIOOutputMaximumBufferCount];
    /* Underrun diagnostics, guarded by mutex. A submit that finds no buffer
     * still queued means the native queue ran out of guest PCM. */
    std::chrono::steady_clock::time_point started;
    std::chrono::steady_clock::time_point windowStart;
    std::chrono::steady_clock::time_point lastSubmitDone;
    std::chrono::steady_clock::time_point lastCallback;
    std::chrono::steady_clock::time_point lastLongStall;
    std::chrono::steady_clock::time_point lastGrowth;
    u32 windowSubmits = 0;
    u32 windowDry = 0;
    u32 windowDropped = 0;
    double windowRenderMaxMs = 0;
    double windowEnqueueMaxMs = 0;
    double windowCallbackGapMaxMs = 0;
    uint64_t totalDry = 0;
    /* Hashes of the last quanta submitted (0 for flat ones: silence, or
     * every frame alike). A guest whose render callback copies from a ring
     * that its own mixer thread fills (FMOD) replays an old quantum bit for
     * bit when that thread falls a whole ring behind (FMOD: 4 quanta back);
     * real audio does not repeat exactly, so `repeats` counts quanta equal
     * to one 2-32 submissions earlier. The previous quantum is not
     * compared: a steady tone whose period divides the quantum repeats
     * there legitimately. */
    uint64_t recentQuanta[kRemoteIOOutputRepeatHistory] = {};
    u32 recentQuantaNext = 0;
    u32 windowRepeats = 0;
    uint64_t totalRepeats = 0;
    u32 repeatReports = 0;
    bool cadenceLogged = false;
    std::mutex mutex;
    std::condition_variable condition;
    u32 activeUsers = 0;
    u32 activeCallbacks = 0;
    bool disposing = false;
};

static_assert(sizeof(GuestAudioBuffer) == 12);
static_assert(offsetof(GuestAudioBuffer, channels) == 0);
static_assert(offsetof(GuestAudioBuffer, byteSize) == 4);
static_assert(offsetof(GuestAudioBuffer, data) == 8);
static_assert(sizeof(AudioStreamBasicDescription) == 40);
static_assert(sizeof(GuestAudioStreamPacketDescription) == 16);
static_assert(sizeof(AudioStreamPacketDescription) == 16);
static_assert(offsetof(GuestAudioStreamPacketDescription, startOffset) == 0);
static_assert(offsetof(GuestAudioStreamPacketDescription,
    variableFramesInPacket) == 8);
static_assert(offsetof(GuestAudioStreamPacketDescription, dataByteSize) == 12);
static_assert(offsetof(AudioStreamPacketDescription, mStartOffset) == 0);
static_assert(offsetof(AudioStreamPacketDescription,
    mVariableFramesInPacket) == 8);
static_assert(offsetof(AudioStreamPacketDescription, mDataByteSize) == 12);
static_assert(sizeof(GuestAudioQueueBuffer) == 28);
static_assert(offsetof(GuestAudioQueueBuffer, audioDataBytesCapacity) == 0);
static_assert(offsetof(GuestAudioQueueBuffer, audioData) == 4);
static_assert(offsetof(GuestAudioQueueBuffer, audioDataByteSize) == 8);
static_assert(offsetof(GuestAudioQueueBuffer, userData) == 12);
static_assert(offsetof(GuestAudioQueueBuffer,
    packetDescriptionCapacity) == 16);
static_assert(offsetof(GuestAudioQueueBuffer, packetDescriptions) == 20);
static_assert(offsetof(GuestAudioQueueBuffer, packetDescriptionCount) == 24);
static_assert(sizeof(AudioTimeStamp) == 64);
static_assert(offsetof(GuestAudioQueueInputCallbackStorage,
    packetCount) == 64);
static_assert(offsetof(GuestAudioQueueInputCallbackStorage,
    packetDescriptions) == 68);
static_assert(sizeof(GuestAudioQueueInputCallbackStorage) == 72);

std::mutex extAudioFilesMutex;
std::unordered_map<u32, std::shared_ptr<ExtAudioFileEntry>> extAudioFiles;
std::atomic<u32> nextExtAudioFileToken{1};

std::mutex audioFilesMutex;
std::unordered_map<u32, std::shared_ptr<AudioFileEntry>> audioFiles;
std::atomic<u32> nextAudioFileToken{1};

std::mutex audioConvertersMutex;
std::unordered_map<u32, std::shared_ptr<AudioConverterEntry>>
    audioConverters;
std::atomic<u32> nextAudioConverterToken{1};

std::mutex audioQueuesMutex;
std::unordered_map<u32, std::shared_ptr<AudioQueueEntry>> audioQueues;
std::vector<std::shared_ptr<AudioQueueEntry>> quarantinedAudioQueues;
std::atomic<u32> nextAudioQueueToken{1};
std::mutex audioQueuePropertyListenersMutex;
std::unordered_map<uintptr_t,
    std::shared_ptr<AudioQueuePropertyListenerEntry>>
    audioQueuePropertyListeners;
uintptr_t nextAudioQueuePropertyListenerCookie = 1;
thread_local std::unordered_map<u32, u32>
    audioQueueGuestCallbacksOnCurrentThread;

std::mutex remoteIOOutputsMutex;
std::unordered_map<u32, std::shared_ptr<RemoteIOOutputEntry>>
    remoteIOOutputs;
std::vector<std::shared_ptr<RemoteIOOutputEntry>>
    quarantinedRemoteIOOutputs;
std::atomic<u32> nextRemoteIOOutputToken{1};

bool ReadAudioToolboxCall(u32 guestAddress, LC32AudioToolboxCall &call) {
    struct {
        u32 version;
        u32 slotCount;
    } header = {};
    if(!guestAddress ||
       Dynarmic_mem_1read(guestAddress, sizeof(header),
           reinterpret_cast<char *>(&header)) != 0 ||
       header.version != LC32AudioToolboxABIVersion ||
       header.slotCount > LC32AudioToolboxMaxSlots) {
        return false;
    }
    call = {};
    call.version = header.version;
    call.slotCount = header.slotCount;
    const size_t byteCount = header.slotCount * sizeof(call.slots[0]);
    const uint64_t slotsAddress = static_cast<uint64_t>(guestAddress) +
        offsetof(LC32AudioToolboxCall, slots);
    if(slotsAddress > UINT32_MAX ||
       slotsAddress + byteCount > static_cast<uint64_t>(UINT32_MAX) + 1)
        return false;
    return !byteCount || Dynarmic_mem_1read(
        static_cast<u32>(slotsAddress), byteCount,
        reinterpret_cast<char *>(call.slots)) == 0;
}

bool RequireSlots(const LC32AudioToolboxCall &call, u32 count) {
    return call.slotCount == count;
}

u32 SlotU32(const LC32AudioToolboxCall &call, size_t index) {
    return static_cast<u32>(call.slots[index]);
}

template<typename T>
T SlotHostObject(const LC32AudioToolboxCall &call, size_t index) {
    return reinterpret_cast<T>(
        static_cast<uintptr_t>(call.slots[index]));
}

bool ReadGuestU32(u32 address, u32 &value) {
    return address && address <= UINT32_MAX - sizeof(value) + 1 &&
        Dynarmic_mem_1read(address, sizeof(value),
        reinterpret_cast<char *>(&value)) == 0;
}

bool WriteGuestU32(u32 address, u32 value) {
    return address && address <= UINT32_MAX - sizeof(value) + 1 &&
        Dynarmic_mem_1write(address, sizeof(value),
        reinterpret_cast<char *>(&value)) == 0;
}

bool ReadGuestBytes(u32 address, size_t byteCount, void *bytes) {
    if(!byteCount) return true;
    return address && bytes &&
        static_cast<uint64_t>(address) + byteCount <=
            static_cast<uint64_t>(UINT32_MAX) + 1 &&
        Dynarmic_mem_1read(address, byteCount,
            reinterpret_cast<char *>(bytes)) == 0;
}

bool WriteGuestBytes(u32 address, size_t byteCount, const void *bytes) {
    if(!byteCount) return true;
    return address && bytes &&
        static_cast<uint64_t>(address) + byteCount <=
            static_cast<uint64_t>(UINT32_MAX) + 1 &&
        Dynarmic_mem_1write(address, byteCount,
            const_cast<char *>(reinterpret_cast<const char *>(bytes))) == 0;
}

u32 AllocateGuestCallbackBytes(u32 byteCount) {
    if(!byteCount || !Dynarmic_guest_thread_is_registered()) return 0;
    static std::atomic<u32> guestMallocFunction{0};
    u32 function = guestMallocFunction.load(std::memory_order_acquire);
    if(!function) {
        const u32 resolved = guest_dlsym("malloc");
        if(!resolved) return 0;
        if(guestMallocFunction.compare_exchange_strong(function, resolved,
                std::memory_order_release, std::memory_order_acquire)) {
            function = resolved;
        }
    }
    u32 arguments[] = {byteCount};
    return static_cast<u32>(LC32InvokeGuestC(
        function, false, 1, arguments));
}

class GuestAudioFileCallbackStorage {
public:
    explicit GuestAudioFileCallbackStorage(u32 payloadBytes) {
        const uint64_t alignedPayload =
            (static_cast<uint64_t>(payloadBytes) + 7u) & ~uint64_t{7};
        const uint64_t totalBytes = alignedPayload + sizeof(uint64_t);
        if(totalBytes > UINT32_MAX) return;

        allocation_ = AllocateGuestCallbackBytes(
            static_cast<u32>(totalBytes));
        if(!allocation_ ||
           static_cast<uint64_t>(allocation_) + totalBytes >
               static_cast<uint64_t>(UINT32_MAX) + 1) {
            if(allocation_) guest_free(allocation_);
            allocation_ = 0;
            return;
        }
        payload_ = allocation_;
        actualCount_ = static_cast<u32>(
            static_cast<uint64_t>(allocation_) + alignedPayload);
        if(!WriteGuestU32(actualCount_, 0)) {
            guest_free(allocation_);
            allocation_ = 0;
            payload_ = 0;
            actualCount_ = 0;
        }
    }

    ~GuestAudioFileCallbackStorage() {
        if(allocation_ && Dynarmic_guest_thread_is_registered())
            guest_free(allocation_);
    }

    explicit operator bool() const { return allocation_ != 0; }
    u32 payload() const { return payload_; }
    u32 actualCount() const { return actualCount_; }

private:
    u32 allocation_ = 0;
    u32 payload_ = 0;
    u32 actualCount_ = 0;
};

class GuestAudioConverterCallbackStorage {
public:
    static constexpr u32 kPacketCountOffset = 0;
    static constexpr u32 kPacketDescriptionsOffset = sizeof(u32);
    static constexpr u32 kAudioBufferListOffset = 2 * sizeof(u32);
    static constexpr u32 kAudioBufferListBytes = sizeof(u32) +
        kMaximumAudioBuffers * sizeof(GuestAudioBuffer);
    static constexpr u32 kTotalBytes =
        kAudioBufferListOffset + kAudioBufferListBytes;

    GuestAudioConverterCallbackStorage() {
        allocation_ = AllocateGuestCallbackBytes(kTotalBytes);
        if(!allocation_ ||
           static_cast<uint64_t>(allocation_) + kTotalBytes >
               static_cast<uint64_t>(UINT32_MAX) + 1) {
            if(allocation_) guest_free(allocation_);
            allocation_ = 0;
            return;
        }

        std::array<uint8_t, kTotalBytes> zero = {};
        if(!WriteGuestBytes(allocation_, zero.size(), zero.data())) {
            guest_free(allocation_);
            allocation_ = 0;
        }
    }

    ~GuestAudioConverterCallbackStorage() {
        if(allocation_ && Dynarmic_guest_thread_is_registered())
            guest_free(allocation_);
    }

    explicit operator bool() const { return allocation_ != 0; }
    u32 packetCount() const {
        return allocation_ + kPacketCountOffset;
    }
    u32 packetDescriptions() const {
        return allocation_ + kPacketDescriptionsOffset;
    }
    u32 audioBufferList() const {
        return allocation_ + kAudioBufferListOffset;
    }

    bool Prepare(u32 packetCountValue,
                 const AudioBufferList *nativeBufferList) const {
        if(!nativeBufferList ||
           nativeBufferList->mNumberBuffers == 0 ||
           nativeBufferList->mNumberBuffers > kMaximumAudioBuffers) {
            return false;
        }

        std::array<GuestAudioBuffer, kMaximumAudioBuffers> buffers = {};
        for(u32 index = 0;
                index < nativeBufferList->mNumberBuffers; ++index) {
            buffers[index].channels =
                nativeBufferList->mBuffers[index].mNumberChannels;
        }
        return WriteGuestU32(packetCount(), packetCountValue) &&
            WriteGuestU32(packetDescriptions(), 0) &&
            WriteGuestU32(audioBufferList(),
                nativeBufferList->mNumberBuffers) &&
            WriteGuestBytes(audioBufferList() + sizeof(u32),
                nativeBufferList->mNumberBuffers * sizeof(GuestAudioBuffer),
                buffers.data());
    }

private:
    u32 allocation_ = 0;
};

struct AudioConverterInputContext {
    u32 guestConverter = 0;
    u32 guestCallback = 0;
    u32 guestUserData = 0;
    GuestAudioConverterCallbackStorage *storage = nullptr;
    std::vector<std::vector<uint8_t>> *audioStorage = nullptr;
    std::vector<AudioStreamPacketDescription> *packetDescriptions = nullptr;
    bool sourceNeedsPacketDescriptions = false;
};

OSStatus AudioConverterInputCallbackBridge(
        AudioConverterRef, UInt32 *ioNumberDataPackets,
        AudioBufferList *ioData,
        AudioStreamPacketDescription **outDataPacketDescription,
        void *rawContext) noexcept {
    if(outDataPacketDescription) *outDataPacketDescription = nullptr;
    AudioConverterInputContext *context =
        static_cast<AudioConverterInputContext *>(rawContext);
    if(!context || !context->guestCallback || !context->storage ||
       !*context->storage || !ioNumberDataPackets || !ioData ||
       !context->audioStorage || !context->packetDescriptions ||
       !Dynarmic_guest_thread_is_registered()) {
        if(ioNumberDataPackets) *ioNumberDataPackets = 0;
        return kAudio_ParamError;
    }

    try {
        const u32 requestedPackets = *ioNumberDataPackets;
        const u32 nativeBufferCapacity = ioData->mNumberBuffers;
        *ioNumberDataPackets = 0;
        context->audioStorage->clear();
        context->packetDescriptions->clear();
        if(nativeBufferCapacity == 0 ||
           nativeBufferCapacity > kMaximumAudioBuffers ||
           !context->storage->Prepare(requestedPackets, ioData))
            return kAudio_ParamError;

        u32 arguments[] = {
            context->guestConverter,
            context->storage->packetCount(),
            context->storage->audioBufferList(),
            outDataPacketDescription
                ? context->storage->packetDescriptions() : 0,
            context->guestUserData,
        };
        const OSStatus status = static_cast<OSStatus>(LC32InvokeGuestC(
            context->guestCallback, false,
            sizeof(arguments) / sizeof(arguments[0]), arguments));

        u32 returnedPackets = 0;
        if(!ReadGuestU32(context->storage->packetCount(),
                returnedPackets) ||
           returnedPackets > kMaximumAudioBytes) {
            return kAudio_ParamError;
        }
        if(status != noErr) return status;

        u32 bufferCount = 0;
        if(!ReadGuestU32(context->storage->audioBufferList(),
                bufferCount) ||
           bufferCount > nativeBufferCapacity ||
           bufferCount > kMaximumAudioBuffers ||
           (returnedPackets && bufferCount == 0)) {
            return kAudio_ParamError;
        }
        ioData->mNumberBuffers = bufferCount;
        if(bufferCount) {
            std::vector<GuestAudioBuffer> guestBuffers(bufferCount);
            const u32 guestBuffersAddress =
                context->storage->audioBufferList() + sizeof(u32);
            if(!ReadGuestBytes(guestBuffersAddress,
                    guestBuffers.size() * sizeof(GuestAudioBuffer),
                    guestBuffers.data())) {
                return kAudio_ParamError;
            }

            size_t totalBytes = 0;
            context->audioStorage->resize(bufferCount);
            for(u32 index = 0; index < bufferCount; ++index) {
                const GuestAudioBuffer &guest = guestBuffers[index];
                if(guest.byteSize > kMaximumAudioBytes - totalBytes ||
                   (guest.byteSize && (!guest.data ||
                    static_cast<uint64_t>(guest.data) + guest.byteSize >
                        static_cast<uint64_t>(UINT32_MAX) + 1))) {
                    return kAudio_ParamError;
                }
                totalBytes += guest.byteSize;
                (*context->audioStorage)[index].resize(guest.byteSize);
                if(guest.byteSize && !ReadGuestBytes(
                        guest.data, guest.byteSize,
                        (*context->audioStorage)[index].data())) {
                    return kAudio_ParamError;
                }
                ioData->mBuffers[index].mNumberChannels = guest.channels;
                ioData->mBuffers[index].mDataByteSize = guest.byteSize;
                ioData->mBuffers[index].mData = guest.byteSize
                    ? (*context->audioStorage)[index].data() : nullptr;
            }
        }

        u32 guestPacketDescriptions = 0;
        if(!ReadGuestU32(context->storage->packetDescriptions(),
                guestPacketDescriptions)) {
            return kAudio_ParamError;
        }
        /* A converter may offer a description slot even for a constant
         * packet-size input such as IMA4 (the iOS device decoder does; the
         * Simulator's does not). A callback that returns none for such data
         * is valid (Zuma's Revenge sound effects); only variable-size
         * packets must be described. */
        if(outDataPacketDescription && returnedPackets &&
           !guestPacketDescriptions &&
           context->sourceNeedsPacketDescriptions) {
            return kAudio_ParamError;
        }
        if(guestPacketDescriptions && returnedPackets) {
            if(returnedPackets >
                    kMaximumAudioBytes /
                        sizeof(AudioStreamPacketDescription)) {
                return kAudio_ParamError;
            }
            context->packetDescriptions->resize(returnedPackets);
            if(!ReadGuestBytes(guestPacketDescriptions,
                    context->packetDescriptions->size() *
                        sizeof(AudioStreamPacketDescription),
                    context->packetDescriptions->data())) {
                return kAudio_ParamError;
            }
            if(outDataPacketDescription) {
                *outDataPacketDescription =
                    context->packetDescriptions->data();
            }
        }
        *ioNumberDataPackets = returnedPackets;
        return noErr;
    } catch(const std::bad_alloc &) {
        return kAudio_MemFullError;
    } catch(...) {
        return kAudio_ParamError;
    }
}

OSStatus AudioFileReadCallbackBridge(
        void *rawContext, SInt64 position, UInt32 requestCount,
        void *buffer, UInt32 *actualCount) {
    if(actualCount) *actualCount = 0;
    AudioFileCallbackContext *context =
        static_cast<AudioFileCallbackContext *>(rawContext);
    if(!context || !context->guestReadFunction || !actualCount ||
       (requestCount && !buffer) || requestCount > kMaximumAudioBytes ||
       !Dynarmic_guest_thread_is_registered()) {
        return kAudio_ParamError;
    }

    GuestAudioFileCallbackStorage storage(requestCount);
    if(!storage) return kAudio_MemFullError;
    const uint64_t positionBits = static_cast<uint64_t>(position);
    /* Darwin's ARM32 ABI packs the SInt64 second argument into r1:r2.
     * requestCount then occupies r3 and the pointer arguments start on the
     * stack. This differs from the 8-byte core-register alignment used by
     * generic AAPCS32 implementations. */
    u32 arguments[] = {
        context->guestClientData,
        static_cast<u32>(positionBits),
        static_cast<u32>(positionBits >> 32),
        requestCount,
        storage.payload(),
        storage.actualCount(),
    };
    const OSStatus status = static_cast<OSStatus>(LC32InvokeGuestC(
        context->guestReadFunction, false,
        sizeof(arguments) / sizeof(arguments[0]), arguments));

    u32 returnedBytes = 0;
    if(!ReadGuestU32(storage.actualCount(), returnedBytes) ||
       returnedBytes > requestCount ||
       (returnedBytes &&
        !ReadGuestBytes(storage.payload(), returnedBytes, buffer))) {
        return kAudio_ParamError;
    }
    *actualCount = returnedBytes;
    return status;
}

OSStatus AudioFileWriteCallbackBridge(
        void *rawContext, SInt64 position, UInt32 requestCount,
        const void *buffer, UInt32 *actualCount) {
    if(actualCount) *actualCount = 0;
    AudioFileCallbackContext *context =
        static_cast<AudioFileCallbackContext *>(rawContext);
    if(!context || !context->guestWriteFunction || !actualCount ||
       (requestCount && !buffer) || requestCount > kMaximumAudioBytes ||
       !Dynarmic_guest_thread_is_registered()) {
        return kAudio_ParamError;
    }

    GuestAudioFileCallbackStorage storage(requestCount);
    if(!storage || (requestCount &&
            !WriteGuestBytes(storage.payload(), requestCount, buffer))) {
        return kAudio_MemFullError;
    }
    const uint64_t positionBits = static_cast<uint64_t>(position);
    u32 arguments[] = {
        context->guestClientData,
        static_cast<u32>(positionBits),
        static_cast<u32>(positionBits >> 32),
        requestCount,
        storage.payload(),
        storage.actualCount(),
    };
    const OSStatus status = static_cast<OSStatus>(LC32InvokeGuestC(
        context->guestWriteFunction, false,
        sizeof(arguments) / sizeof(arguments[0]), arguments));

    u32 returnedBytes = 0;
    if(!ReadGuestU32(storage.actualCount(), returnedBytes) ||
       returnedBytes > requestCount) {
        return kAudio_ParamError;
    }
    *actualCount = returnedBytes;
    return status;
}

SInt64 AudioFileGetSizeCallbackBridge(void *rawContext) {
    AudioFileCallbackContext *context =
        static_cast<AudioFileCallbackContext *>(rawContext);
    if(!context || !context->guestGetSizeFunction ||
       !Dynarmic_guest_thread_is_registered()) {
        return -1;
    }
    u32 arguments[] = {context->guestClientData};
    return static_cast<SInt64>(LC32InvokeGuestC(
        context->guestGetSizeFunction, true, 1, arguments));
}

OSStatus AudioFileSetSizeCallbackBridge(void *rawContext, SInt64 size) {
    AudioFileCallbackContext *context =
        static_cast<AudioFileCallbackContext *>(rawContext);
    if(!context || !context->guestSetSizeFunction ||
       !Dynarmic_guest_thread_is_registered()) {
        return kAudio_ParamError;
    }
    const uint64_t sizeBits = static_cast<uint64_t>(size);
    u32 arguments[] = {
        context->guestClientData,
        static_cast<u32>(sizeBits),
        static_cast<u32>(sizeBits >> 32),
    };
    return static_cast<OSStatus>(LC32InvokeGuestC(
        context->guestSetSizeFunction, false,
        sizeof(arguments) / sizeof(arguments[0]), arguments));
}

bool InvokeGuestAudioQueueFunction(u32 function, const u32 *arguments,
                                   size_t argumentCount,
                                   bool useAudioPriority = true) {
    if(!function || !arguments || argumentCount == 0 ||
       argumentCount > LC32_GUEST_BLOCK_CALLBACK_MAX_ARGUMENTS) {
        return false;
    }
    if(Dynarmic_guest_thread_is_registered()) {
        (void)LC32InvokeGuestC(function, false,
            static_cast<int>(argumentCount),
            const_cast<u32 *>(arguments));
        return true;
    }

    LC32GuestBlockCallbackDescriptor descriptor = {};
    descriptor.kind = LC32GuestBlockCallbackKindFunction;
    descriptor.guestInvoke = function;
    descriptor.argumentCount = static_cast<u32>(argumentCount);
    descriptor.resultKind = LC32GuestBlockValueVoid;
    for(size_t index = 0; index < argumentCount; ++index) {
        descriptor.arguments[index].kind =
            LC32GuestBlockValueUnsigned32;
        descriptor.arguments[index].value = arguments[index];
    }
    return useAudioPriority
        ? Dynarmic_submit_guest_audio_callback(&descriptor)
        : Dynarmic_submit_guest_function_callback(&descriptor);
}

std::shared_ptr<AudioQueueEntry> FindAudioQueue(u32 token) {
    std::lock_guard<std::mutex> lock(audioQueuesMutex);
    const auto iterator = audioQueues.find(token);
    return iterator == audioQueues.end() ? nullptr : iterator->second;
}

std::shared_ptr<AudioQueueEntry> TakeAudioQueue(u32 token) {
    std::lock_guard<std::mutex> lock(audioQueuesMutex);
    const auto iterator = audioQueues.find(token);
    if(iterator == audioQueues.end()) return nullptr;
    auto entry = iterator->second;
    audioQueues.erase(iterator);
    return entry;
}

u32 AllocateAudioQueueToken() {
    for(size_t attempt = 0; attempt < UINT32_MAX; ++attempt) {
        const u32 token = nextAudioQueueToken.fetch_add(
            1, std::memory_order_relaxed);
        if(!token) continue;
        std::lock_guard<std::mutex> lock(audioQueuesMutex);
        if(audioQueues.find(token) == audioQueues.end()) return token;
    }
    return 0;
}

bool PublishAudioQueue(const std::shared_ptr<AudioQueueEntry> &entry) {
    if(!entry || !entry->token || !entry->queue) return false;
    std::lock_guard<std::mutex> lock(audioQueuesMutex);
    return audioQueues.emplace(entry->token, entry).second;
}

void QuarantineAudioQueue(const std::shared_ptr<AudioQueueEntry> &entry) {
    if(!entry) return;
    std::lock_guard<std::mutex> lock(audioQueuesMutex);
    /* A failed native disposal can retain the callback context. Preserve only
     * those exceptional entries for process life; successful, quiescent
     * disposals are released normally. */
    quarantinedAudioQueues.push_back(entry);
}

std::shared_ptr<RemoteIOOutputEntry> FindRemoteIOOutput(u32 token) {
    std::lock_guard<std::mutex> lock(remoteIOOutputsMutex);
    const auto iterator = remoteIOOutputs.find(token);
    return iterator == remoteIOOutputs.end() ? nullptr : iterator->second;
}

std::shared_ptr<RemoteIOOutputEntry> TakeRemoteIOOutput(u32 token) {
    std::lock_guard<std::mutex> lock(remoteIOOutputsMutex);
    const auto iterator = remoteIOOutputs.find(token);
    if(iterator == remoteIOOutputs.end()) return nullptr;
    auto entry = iterator->second;
    remoteIOOutputs.erase(iterator);
    return entry;
}

u32 AllocateRemoteIOOutputToken() {
    for(size_t attempt = 0; attempt < UINT32_MAX; ++attempt) {
        const u32 token = nextRemoteIOOutputToken.fetch_add(
            1, std::memory_order_relaxed);
        if(!token) continue;
        std::lock_guard<std::mutex> lock(remoteIOOutputsMutex);
        if(remoteIOOutputs.find(token) == remoteIOOutputs.end())
            return token;
    }
    return 0;
}

bool PublishRemoteIOOutput(
        const std::shared_ptr<RemoteIOOutputEntry> &entry) {
    if(!entry || !entry->token || !entry->queue) return false;
    std::lock_guard<std::mutex> lock(remoteIOOutputsMutex);
    return remoteIOOutputs.emplace(entry->token, entry).second;
}

void QuarantineRemoteIOOutput(
        const std::shared_ptr<RemoteIOOutputEntry> &entry) {
    if(!entry) return;
    std::lock_guard<std::mutex> lock(remoteIOOutputsMutex);
    quarantinedRemoteIOOutputs.push_back(entry);
}

bool PublishAudioQueuePropertyListener(
        const std::shared_ptr<AudioQueuePropertyListenerEntry> &listener) {
    if(!listener) return false;
    std::lock_guard<std::mutex> lock(audioQueuePropertyListenersMutex);
    /* Never reuse a cookie. A callback delayed past removal can therefore
     * only miss this registry, never resolve to a newer listener (ABA). */
    if(!nextAudioQueuePropertyListenerCookie) return false;
    const uintptr_t cookie = nextAudioQueuePropertyListenerCookie++;
    listener->nativeCookie = cookie;
    if(audioQueuePropertyListeners.emplace(cookie, listener).second)
        return true;
    listener->nativeCookie = 0;
    return false;
}

std::shared_ptr<AudioQueuePropertyListenerEntry>
FindAudioQueuePropertyListener(uintptr_t cookie) {
    if(!cookie) return nullptr;
    std::lock_guard<std::mutex> lock(audioQueuePropertyListenersMutex);
    const auto iterator = audioQueuePropertyListeners.find(cookie);
    return iterator == audioQueuePropertyListeners.end()
        ? nullptr : iterator->second;
}

void UnpublishAudioQueuePropertyListener(
        const std::shared_ptr<AudioQueuePropertyListenerEntry> &listener) {
    if(!listener || !listener->nativeCookie) return;
    std::lock_guard<std::mutex> lock(audioQueuePropertyListenersMutex);
    const auto iterator = audioQueuePropertyListeners.find(
        listener->nativeCookie);
    if(iterator != audioQueuePropertyListeners.end() &&
       iterator->second == listener) {
        audioQueuePropertyListeners.erase(iterator);
    }
}

void ClearAudioQueuePropertyListeners(
        const std::shared_ptr<AudioQueueEntry> &entry) {
    if(!entry) return;
    std::vector<std::shared_ptr<AudioQueuePropertyListenerEntry>> listeners;
    {
        std::lock_guard<std::mutex> lock(entry->listenersMutex);
        listeners.swap(entry->listeners);
    }
    for(const auto &listener : listeners) {
        if(!listener) continue;
        listener->enabled.store(false, std::memory_order_release);
        UnpublishAudioQueuePropertyListener(listener);
    }
}

class AudioQueueUse {
public:
    explicit AudioQueueUse(const std::shared_ptr<AudioQueueEntry> &entry)
        : entry_(entry) {
        Begin();
    }

    ~AudioQueueUse() {
        AudioQueueEntry *entry = entry_.get();
        if(!active_ || !entry) return;
        std::lock_guard<std::mutex> lock(entry->stateMutex);
        if(entry->activeUsers) --entry->activeUsers;
        if(entry->disposing || entry->activeUsers == 0)
            entry->stateCondition.notify_all();
    }

    explicit operator bool() const { return active_; }
    AudioQueueRef queue() const { return queue_; }

private:
    void Begin() {
        AudioQueueEntry *entry = entry_.get();
        if(!entry) return;
        std::lock_guard<std::mutex> lock(entry->stateMutex);
        if(entry->disposed.load(std::memory_order_relaxed) ||
           entry->disposing || !entry->queue) return;
        ++entry->activeUsers;
        queue_ = entry->queue;
        active_ = true;
    }

    std::shared_ptr<AudioQueueEntry> entry_;
    AudioQueueRef queue_ = nullptr;
    bool active_ = false;
};

class AudioQueueCallbackUse {
public:
    explicit AudioQueueCallbackUse(AudioQueueEntry *entry) : entry_(entry) {
        if(!entry_) return;
        std::lock_guard<std::mutex> lock(entry_->stateMutex);
        if(entry_->disposed.load(std::memory_order_relaxed) ||
           entry_->disposing || !entry_->queue) return;
        ++entry_->activeCallbacks;
        active_ = true;
    }

    ~AudioQueueCallbackUse() {
        if(!active_ || !entry_) return;
        std::lock_guard<std::mutex> lock(entry_->stateMutex);
        if(entry_->activeCallbacks) --entry_->activeCallbacks;
        entry_->stateCondition.notify_all();
    }

    explicit operator bool() const { return active_; }

private:
    AudioQueueEntry *entry_ = nullptr;
    bool active_ = false;
};

bool AudioQueueGuestCallbackIsOnCurrentThread(u32 token) {
    if(!token) return false;
    const auto iterator =
        audioQueueGuestCallbacksOnCurrentThread.find(token);
    return iterator != audioQueueGuestCallbacksOnCurrentThread.end() &&
        iterator->second != 0;
}

void ClearAudioQueueBuffers(const std::shared_ptr<AudioQueueEntry> &entry) {
    if(!entry) return;
    std::lock_guard<std::mutex> lock(entry->buffersMutex);
    entry->buffersByGuest.clear();
    entry->buffersByNative.clear();
}

void ClearAudioQueueTimelines(
        const std::shared_ptr<AudioQueueEntry> &entry) {
    if(!entry) return;
    std::lock_guard<std::mutex> lock(entry->timelinesMutex);
    /* AudioQueueDispose owns and disposes every remaining native timeline. */
    entry->timelines.clear();
}

void MarkOutputAudioQueueBuffersAvailable(
        const std::shared_ptr<AudioQueueEntry> &entry) {
    if(!entry || entry->direction != AudioQueueDirection::Output) return;
    std::vector<std::shared_ptr<AudioQueueBufferEntry>> buffers;
    {
        std::lock_guard<std::mutex> lock(entry->buffersMutex);
        buffers.reserve(entry->buffersByGuest.size());
        for(const auto &item : entry->buffersByGuest)
            buffers.push_back(item.second);
    }
    for(const auto &buffer : buffers) {
        if(!buffer) continue;
        std::lock_guard<std::mutex> lock(buffer->stateMutex);
        if(buffer->outputEnqueued) {
            buffer->outputEnqueued = false;
            entry->enqueuedOutputCount.fetch_sub(
                1, std::memory_order_relaxed);
        }
    }
}

void ScheduleDeferredAudioQueueControl(
        std::shared_ptr<AudioQueueEntry> entry,
        Boolean immediate, bool reset = false) {
    dispatch_async(dispatch_get_global_queue(
            DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        {
            std::unique_lock<std::mutex> lock(entry->stateMutex);
            entry->stateCondition.wait(lock, [&] {
                return entry->activeCallbacks == 0 ||
                    entry->disposed.load(std::memory_order_relaxed) ||
                    entry->disposing;
            });
            if(entry->disposed.load(std::memory_order_relaxed) ||
               entry->disposing) return;
        }

        AudioQueueUse queueUse(entry);
        if(!queueUse) return;
        const OSStatus status = reset ? AudioQueueReset(queueUse.queue())
            : AudioQueueStop(queueUse.queue(), immediate);
        if(status == noErr && immediate && !reset)
            MarkOutputAudioQueueBuffersAvailable(entry);
        if(status != noErr) {
            fprintf(stderr,
                "LC32: deferred AudioQueue%s failed with status %d\n",
                reset ? "Reset" : "Stop", static_cast<int>(status));
        }
    });
}

void ScheduleDeferredAudioQueueDispose(
        std::shared_ptr<AudioQueueEntry> entry,
        Boolean immediate, u32 guestCleanupThunk) {
    dispatch_async(dispatch_get_global_queue(
            DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        AudioQueueRef queue = nullptr;
        {
            std::unique_lock<std::mutex> lock(entry->stateMutex);
            entry->stateCondition.wait(lock, [&] {
                return entry->activeCallbacks == 0 &&
                    entry->activeUsers == 0;
            });
            queue = entry->queue;
        }

        ClearAudioQueuePropertyListeners(entry);
        const OSStatus status = queue
            ? AudioQueueDispose(queue, immediate)
            : kAudio_ParamError;
        ClearAudioQueueTimelines(entry);
        {
            std::lock_guard<std::mutex> lock(entry->stateMutex);
            entry->queue = nullptr;
        }
        ClearAudioQueueBuffers(entry);
        const u32 cleanupArguments[] = { entry->token };
        if(!InvokeGuestAudioQueueFunction(guestCleanupThunk,
                cleanupArguments,
                sizeof(cleanupArguments) / sizeof(cleanupArguments[0]),
                /*useAudioPriority=*/false)) {
            fprintf(stderr,
                "LC32: could not release deferred guest AudioQueue "
                "allocations for queue 0x%x\n", entry->token);
        }
        if(status != noErr) {
            fprintf(stderr,
                "LC32: deferred AudioQueueDispose failed with status %d\n",
                static_cast<int>(status));
            QuarantineAudioQueue(entry);
        }
    });
}

std::shared_ptr<AudioQueueBufferEntry> FindAudioQueueBuffer(
        const std::shared_ptr<AudioQueueEntry> &entry, u32 guestBuffer) {
    if(!entry) return nullptr;
    std::lock_guard<std::mutex> lock(entry->buffersMutex);
    const auto iterator = entry->buffersByGuest.find(guestBuffer);
    return iterator == entry->buffersByGuest.end()
        ? nullptr : iterator->second;
}

void AudioQueueInputCallbackBridge(
        void *rawEntry, AudioQueueRef, AudioQueueBufferRef nativeBuffer,
        const AudioTimeStamp *startTime, UInt32 packetCount,
        const AudioStreamPacketDescription *packetDescriptions) {
    AudioQueueEntry *entry = static_cast<AudioQueueEntry *>(rawEntry);
    if(!entry || !nativeBuffer) return;
    AudioQueueCallbackUse callbackUse(entry);
    if(!callbackUse) return;

    std::shared_ptr<AudioQueueBufferEntry> buffer;
    {
        std::lock_guard<std::mutex> lock(entry->buffersMutex);
        const auto iterator = entry->buffersByNative.find(nativeBuffer);
        if(iterator == entry->buffersByNative.end()) return;
        buffer = iterator->second;
    }
    if(!buffer || nativeBuffer->mAudioDataByteSize >
            buffer->audioDataCapacity) {
        fprintf(stderr,
            "LC32: AudioQueue input callback exceeded guest buffer "
            "capacity (bytes=%u/%u)\n",
            nativeBuffer->mAudioDataByteSize, buffer->audioDataCapacity);
        return;
    }

    if(nativeBuffer->mAudioDataByteSize &&
       !WriteGuestBytes(buffer->guestAudioData,
            nativeBuffer->mAudioDataByteSize, nativeBuffer->mAudioData)) {
        fprintf(stderr,
            "LC32: could not copy AudioQueue input data to guest buffer "
            "0x%x\n", buffer->guestBuffer);
        return;
    }
    const AudioStreamPacketDescription *descriptions = packetDescriptions
        ? packetDescriptions : nativeBuffer->mPacketDescriptions;
    if(descriptions && packetCount > buffer->packetDescriptionCapacity) {
        fprintf(stderr,
            "LC32: AudioQueue input callback exceeded guest packet "
            "capacity (packets=%u/%u)\n", packetCount,
            buffer->packetDescriptionCapacity);
        return;
    }
    if(descriptions && packetCount &&
       !WriteGuestBytes(buffer->guestPacketDescriptions,
            static_cast<size_t>(packetCount) *
                sizeof(AudioStreamPacketDescription), descriptions)) {
        fprintf(stderr,
            "LC32: could not copy AudioQueue packet descriptions to "
            "guest buffer 0x%x\n", buffer->guestBuffer);
        return;
    }
    if(!WriteGuestU32(buffer->guestBuffer +
            offsetof(GuestAudioQueueBuffer, audioDataByteSize),
            nativeBuffer->mAudioDataByteSize) ||
       !WriteGuestU32(buffer->guestBuffer +
            offsetof(GuestAudioQueueBuffer, packetDescriptionCount),
            descriptions ? packetCount : 0)) {
        return;
    }

    GuestAudioQueueInputCallbackStorage storage = {};
    if(startTime) storage.timeStamp = *startTime;
    storage.packetCount = packetCount;
    storage.packetDescriptions = descriptions && packetCount
        ? buffer->guestPacketDescriptions : 0;
    if(!WriteGuestBytes(buffer->guestCallbackStorage,
            sizeof(storage), &storage)) {
        return;
    }

    const u32 arguments[] = {
        entry->guestCallback,
        entry->guestUserData,
        entry->token,
        buffer->guestBuffer,
        buffer->guestCallbackStorage,
    };
    if(!InvokeGuestAudioQueueFunction(
            entry->guestCallbackThunk, arguments,
            sizeof(arguments) / sizeof(arguments[0]))) {
        fprintf(stderr,
            "LC32: could not deliver AudioQueue input callback 0x%x\n",
            entry->guestCallback);
    }
}

void AudioQueueOutputCallbackBridge(
        void *rawEntry, AudioQueueRef, AudioQueueBufferRef nativeBuffer) {
    AudioQueueEntry *entry = static_cast<AudioQueueEntry *>(rawEntry);
    if(!entry || !nativeBuffer) return;
    AudioQueueCallbackUse callbackUse(entry);
    if(!callbackUse) return;

    const uint64_t entryTicks = LC32ProfileNow();
    uint64_t gapTicks = 0;
    if(LC32ProfileActive) {
        const uint64_t prevTicks = entry->lastCallbackEntryTicks.exchange(
            entryTicks, std::memory_order_relaxed);
        if(prevTicks && entryTicks > prevTicks)
            gapTicks = entryTicks - prevTicks;
    }

    std::shared_ptr<AudioQueueBufferEntry> buffer;
    {
        std::lock_guard<std::mutex> lock(entry->buffersMutex);
        const auto iterator = entry->buffersByNative.find(nativeBuffer);
        if(iterator == entry->buffersByNative.end()) return;
        buffer = iterator->second;
    }
    if(!buffer) return;
    bool dry = false;
    {
        std::lock_guard<std::mutex> lock(buffer->stateMutex);
        if(buffer->outputEnqueued) {
            buffer->outputEnqueued = false;
            const int32_t remaining = entry->enqueuedOutputCount.fetch_sub(
                1, std::memory_order_relaxed) - 1;
            dry = remaining <= 0;
        }
    }

    const u32 arguments[] = {
        entry->guestCallback,
        entry->guestUserData,
        entry->token,
        buffer->guestBuffer,
    };
    const uint64_t submitTicks = LC32ProfileNow();
    if(LC32ProfileActive) {
        entry->lastCallbackSubmitTicks.store(
            submitTicks, std::memory_order_relaxed);
    }
    const bool delivered = InvokeGuestAudioQueueFunction(
        entry->guestCallbackThunk, arguments,
        sizeof(arguments) / sizeof(arguments[0]));
    if(LC32ProfileActive) {
        const uint64_t endTicks = mach_absolute_time();
        RecordAudioQueueCallbackBridgeProfile(
            dry, gapTicks, endTicks > submitTicks ? endTicks - submitTicks : 0);
    }
    if(!delivered) {
        fprintf(stderr,
            "LC32: could not deliver AudioQueue output callback 0x%x\n",
            entry->guestCallback);
    }
}

void AudioQueuePropertyListenerBridge(
        void *rawListener, AudioQueueRef,
        AudioQueuePropertyID property) {
    auto listener = FindAudioQueuePropertyListener(
        reinterpret_cast<uintptr_t>(rawListener));
    if(!listener || !listener->enabled.load(std::memory_order_acquire) ||
       property != listener->property) {
        return;
    }

    auto entry = listener->queueEntry.lock();
    AudioQueueCallbackUse callbackUse(entry.get());
    if(!callbackUse ||
       !listener->enabled.load(std::memory_order_acquire)) {
        return;
    }

    if(property == kAudioQueueProperty_IsRunning) {
        std::lock_guard<std::mutex> lock(entry->stateMutex);
        entry->startPending = false;
    }

    const u32 arguments[] = {
        listener->guestCallback,
        listener->guestUserData,
        entry->token,
        property,
    };
    if(!InvokeGuestAudioQueueFunction(
            listener->guestCallbackThunk, arguments,
            sizeof(arguments) / sizeof(arguments[0]))) {
        fprintf(stderr,
            "LC32: could not deliver AudioQueue property callback 0x%x\n",
            listener->guestCallback);
    }
}

bool IsRawExtAudioFileProperty(ExtAudioFilePropertyID property) {
    switch(property) {
        case kExtAudioFileProperty_FileDataFormat:
        case kExtAudioFileProperty_FileChannelLayout:
        case kExtAudioFileProperty_ClientDataFormat:
        case kExtAudioFileProperty_ClientChannelLayout:
        case kExtAudioFileProperty_CodecManufacturer:
        case kExtAudioFileProperty_FileMaxPacketSize:
        case kExtAudioFileProperty_ClientMaxPacketSize:
        case kExtAudioFileProperty_FileLengthFrames:
        case kExtAudioFileProperty_IOBufferSizeBytes:
        case kExtAudioFileProperty_PacketTable:
            return true;
        default:
            return false;
    }
}

bool IsAudioSessionObjectProperty(AudioSessionPropertyID property) {
    switch(property) {
        case kAudioSessionProperty_AudioRoute:
        case kAudioSessionProperty_InputSources:
        case kAudioSessionProperty_OutputDestinations:
        case kAudioSessionProperty_InputSource:
        case kAudioSessionProperty_OutputDestination:
        case kAudioSessionProperty_AudioRouteDescription:
            return true;
        default:
            return false;
    }
}

std::once_flag nativeAudioSessionInitializationOnce;
OSStatus nativeAudioSessionInitializationStatus =
    kAudioSessionInitializationError;

OSStatus EnsureNativeAudioSessionInitialized() {
    std::call_once(nativeAudioSessionInitializationOnce, [] {
        OSStatus status = AudioSessionInitialize(
            nullptr, nullptr, nullptr, nullptr);
        /*
         * LiveContainer or an Objective-C AVAudioSession user may have already
         * initialized the process-wide legacy session. It is still usable by
         * the forwarded C API in that case.
         */
        if(status == kAudioSessionAlreadyInitialized) status = noErr;
        nativeAudioSessionInitializationStatus = status;
    });
    return nativeAudioSessionInitializationStatus;
}

extern "C" void LC32StopPlayingGuestAVAudioPlayersBeforeDeactivation(void);
extern "C" bool LC32SuspendOpenALBeforeAudioSessionDeactivation(void);
extern "C" void LC32ResumeOpenALAfterAudioSessionActivation(void);
extern "C" bool LC32HasActiveLegacyMoviePlayback(void);

id SharedAVAudioSession();

OSStatus SetNativeAudioSessionActive(BOOL active, u32 flags = 0) {
    /* NotifyOthersOnDeactivation is the only legacy flag; it maps to
     * AVAudioSessionSetActiveOptionNotifyOthersOnDeactivation (1). */
    const NSUInteger options =
        !active && (flags &
            kAudioSessionSetActiveFlag_NotifyOthersOnDeactivation) ?
        1 : 0;
    if(!active && !options && LC32HasActiveLegacyMoviePlayback()) {
        fprintf(stderr,
            "LC32 audio: skipping audio session deactivation while movie "
            "playback is active\n");
        return noErr;
    }
    bool suspendedOpenAL = false;
    if(!active) {
        LC32StopPlayingGuestAVAudioPlayersBeforeDeactivation();
        suspendedOpenAL = LC32SuspendOpenALBeforeAudioSessionDeactivation();
    }
    id session = SharedAVAudioSession();
    SEL optionsSelector = sel_registerName("setActive:withOptions:error:");
    SEL selector = sel_registerName("setActive:error:");
    OSStatus status;
    if(session && options &&
       [session respondsToSelector:optionsSelector]) {
        NSError *error = nil;
        const BOOL succeeded =
            reinterpret_cast<BOOL (*)(id, SEL, BOOL, NSUInteger,
                NSError **)>(objc_msgSend)(session, optionsSelector,
                    active, options, &error);
        status = succeeded ? noErr
            : (error ? static_cast<OSStatus>(error.code)
                     : kAudioSessionUnspecifiedError);
    } else if(session && [session respondsToSelector:selector]) {
        NSError *error = nil;
        const BOOL succeeded =
            reinterpret_cast<BOOL (*)(id, SEL, BOOL, NSError **)>(
                objc_msgSend)(session, selector, active, &error);
        status = succeeded ? noErr
            : (error ? static_cast<OSStatus>(error.code)
                     : kAudioSessionUnspecifiedError);
    } else {
        status = flags ? AudioSessionSetActiveWithFlags(active, flags)
                       : AudioSessionSetActive(active);
    }
    if(status != noErr) {
        fprintf(stderr,
            "LC32 audio: AudioSessionSetActive(%d) returned %d (0x%08x)\n",
            active ? 1 : 0, static_cast<int>(status),
            static_cast<unsigned>(status));
    }
    /* On iOS 8-25, AVAudioSessionErrorCodeIsBusy ('!act') means the session
     * WAS deactivated despite returning NO; keep OpenAL suspended until the
     * subsequent activation. */
    constexpr OSStatus kAudioSessionErrorIsBusy = 0x21616374; /* '!act' */
    if(active && status == noErr) {
        LC32ResumeOpenALAfterAudioSessionActivation();
    } else if(!active && status != noErr &&
              status != kAudioSessionErrorIsBusy && suspendedOpenAL) {
        LC32ResumeOpenALAfterAudioSessionActivation();
    }
    return status;
}

OSStatus DispatchAudioServicesPlaySound(const LC32AudioToolboxCall &call,
                                        bool alert) {
    if(!RequireSlots(call, 1)) return kAudio_ParamError;
    const SystemSoundID soundID = SlotU32(call, 0);
    /* AudioServicesCreateSystemSoundID is still a guest stub, so only
     * forward the well-known vibrate ID; arbitrary IDs could trigger
     * unrelated system tones if a caller passed an uninitialized handle. */
    constexpr SystemSoundID kGuestSystemSoundIDVibrate = 0x00000FFFu;
    if(soundID != kGuestSystemSoundIDVibrate) return noErr;
#if TARGET_OS_IOS && !TARGET_OS_MACCATALYST
    AudioToolboxGuestHostCallQuiescence quiescence;
    if(alert) {
        AudioServicesPlayAlertSoundWithCompletion(kSystemSoundID_Vibrate, NULL);
    } else {
        AudioServicesPlaySystemSoundWithCompletion(kSystemSoundID_Vibrate, NULL);
    }
#else
    (void)alert;
#endif
    return noErr;
}

OSStatus DispatchAudioSessionSetActive(
        const LC32AudioToolboxCall &call) {
    if(!RequireSlots(call, 1)) return kAudio_ParamError;
    const OSStatus initializationStatus =
        EnsureNativeAudioSessionInitialized();
    if(initializationStatus != noErr) return initializationStatus;

    return SetNativeAudioSessionActive(SlotU32(call, 0) != 0);
}

OSStatus DispatchAudioSessionSetActiveWithFlags(
        const LC32AudioToolboxCall &call) {
    if(!RequireSlots(call, 2)) return kAudio_ParamError;
    const OSStatus initializationStatus =
        EnsureNativeAudioSessionInitialized();
    if(initializationStatus != noErr) return initializationStatus;

    return SetNativeAudioSessionActive(SlotU32(call, 0) != 0,
        SlotU32(call, 1));
}

OSStatus DispatchAudioSessionSetProperty(
        const LC32AudioToolboxCall &call) {
    if(!RequireSlots(call, 3)) return kAudio_ParamError;

    const AudioSessionPropertyID property = SlotU32(call, 0);
    const u32 dataSize = SlotU32(call, 1);
    const u32 guestData = SlotU32(call, 2);
    if(dataSize > kMaximumPropertyBytes || (dataSize && !guestData))
        return kAudio_ParamError;

    /*
     * ARM32 object-valued properties contain a four-byte guest proxy, not a
     * native CFTypeRef. The YouTube properties handled here are scalar; reject
     * object properties explicitly until they receive typed conversion.
     */
    if(IsAudioSessionObjectProperty(property) ||
       property == kAudioSessionProperty_AudioRouteChange) {
        return kAudioSessionUnsupportedPropertyError;
    }

    std::vector<uint8_t> bytes(dataSize ? dataSize : 1);
    if(dataSize && !ReadGuestBytes(guestData, dataSize, bytes.data()))
        return kAudio_ParamError;

    /* Modern hosts may reject this deprecated iOS property with 'what'.
     * The RemoteIO compatibility unit consumes it locally to choose its
     * render quantum, so preserve the iOS 10 success contract for valid
     * durations rather than making host AudioSession support a prerequisite. */
    if(property ==
            kAudioSessionProperty_PreferredHardwareIOBufferDuration) {
        if(dataSize != sizeof(Float32))
            return kAudioSessionBadPropertySizeError;
        Float32 duration = 0;
        memcpy(&duration, bytes.data(), sizeof(duration));
        return duration > 0.0f && duration <= 1.0f
            ? noErr : kAudio_ParamError;
    }

    const OSStatus initializationStatus =
        EnsureNativeAudioSessionInitialized();
    if(initializationStatus != noErr) return initializationStatus;
    return AudioSessionSetProperty(property, dataSize,
        dataSize ? bytes.data() : nullptr);
}

OSStatus WriteAudioSessionValue(const LC32AudioToolboxCall &call,
                                const void *value, u32 valueSize) {
    u32 requestedSize = 0;
    if(!ReadGuestU32(SlotU32(call, 1), requestedSize) ||
       !WriteGuestU32(SlotU32(call, 1), valueSize)) {
        return kAudio_ParamError;
    }
    if(requestedSize < valueSize || (valueSize && !SlotU32(call, 2)))
        return kAudioSessionBadPropertySizeError;
    if(valueSize && Dynarmic_mem_1write(SlotU32(call, 2), valueSize,
            const_cast<char *>(reinterpret_cast<const char *>(value))) != 0) {
        return kAudio_ParamError;
    }
    return noErr;
}

id SharedAVAudioSession() {
    Class cls = NSClassFromString(@"AVAudioSession");
    SEL selector = sel_registerName("sharedInstance");
    if(!cls || ![cls respondsToSelector:selector]) return nil;
    return reinterpret_cast<id (*)(id, SEL)>(objc_msgSend)(cls, selector);
}

NSString *LegacyAudioRouteFromAVAudioSession(id session) {
    SEL currentRouteSelector = sel_registerName("currentRoute");
    if(!session || ![session respondsToSelector:currentRouteSelector])
        return nil;
    id route = reinterpret_cast<id (*)(id, SEL)>(objc_msgSend)(
        session, currentRouteSelector);
    SEL outputsSelector = sel_registerName("outputs");
    if(!route || ![route respondsToSelector:outputsSelector]) return nil;
    NSArray *outputs = reinterpret_cast<id (*)(id, SEL)>(objc_msgSend)(
        route, outputsSelector);
    id output = outputs.firstObject;
    SEL portTypeSelector = sel_registerName("portType");
    if(!output || ![output respondsToSelector:portTypeSelector]) return nil;
    NSString *portType = reinterpret_cast<id (*)(id, SEL)>(objc_msgSend)(
        output, portTypeSelector);
    if([portType isEqualToString:@"Headphones"]) return @"Headphone";
    if([portType isEqualToString:@"HeadsetMic"]) return @"Headset";
    return portType;
}

OSStatus DispatchObservedAudioSessionProperty(
        const LC32AudioToolboxCall &call, bool &handled) {
    handled = true;
    id session = SharedAVAudioSession();
    if(!session) {
        handled = false;
        return kAudioSessionNotInitialized;
    }

    switch(SlotU32(call, 0)) {
        case kAudioSessionProperty_OtherAudioIsPlaying: {
            SEL selector = sel_registerName("isOtherAudioPlaying");
            if(![session respondsToSelector:selector]) break;
            const bool otherAudio = reinterpret_cast<BOOL (*)(id, SEL)>(
                objc_msgSend)(session, selector);
            /* Legacy games ask this to defer to the user's iPod music.
             * Today the flag is also raised by apps that keep themselves
             * alive with silent background audio (JIT/sideload helpers),
             * which left Top Gear Stunt School's soundtrack off for good.
             * Answer yes only while the system Music player is playing. */
            bool musicPlaying = false;
            if(otherAudio) {
                Class musicClass = NSClassFromString(
                    @"MPMusicPlayerController");
                SEL systemSel = sel_registerName("systemMusicPlayer");
                if([musicClass respondsToSelector:systemSel]) {
                    id music = reinterpret_cast<id (*)(id, SEL)>(
                        objc_msgSend)(musicClass, systemSel);
                    musicPlaying = music &&
                        reinterpret_cast<NSInteger (*)(id, SEL)>(
                            objc_msgSend)(music,
                            sel_registerName("playbackState")) ==
                        1 /* MPMusicPlaybackStatePlaying */;
                }
            }
            const u32 value = otherAudio && musicPlaying ? 1 : 0;
            static std::atomic<int> logged{0};
            if(logged.fetch_add(1) < 8) {
                fprintf(stderr, "LC32 audio: guest OtherAudioIsPlaying=%u "
                    "(host other=%d music=%d)\n", value, (int)otherAudio,
                    (int)musicPlaying);
            }
            return WriteAudioSessionValue(call, &value, sizeof(value));
        }
        case kAudioSessionProperty_CurrentHardwareOutputVolume: {
            SEL selector = sel_registerName("outputVolume");
            if(![session respondsToSelector:selector]) break;
            const float value = reinterpret_cast<float (*)(id, SEL)>(
                objc_msgSend)(session, selector);
            return WriteAudioSessionValue(call, &value, sizeof(value));
        }
        case kAudioSessionProperty_AudioRoute: {
            NSString *route = LegacyAudioRouteFromAVAudioSession(session);
            if(!route) break;
            const u32 guestRoute = route.guest_self;
            return WriteAudioSessionValue(
                call, &guestRoute, sizeof(guestRoute));
        }
        default:
            handled = false;
            return kAudioSessionUnsupportedPropertyError;
    }

    handled = false;
    return kAudioSessionUnsupportedPropertyError;
}

OSStatus DispatchObservedAudioSessionPropertySize(
        const LC32AudioToolboxCall &call, bool &handled) {
    handled = true;
    id session = SharedAVAudioSession();
    if(!session) {
        handled = false;
        return kAudioSessionNotInitialized;
    }

    switch(SlotU32(call, 0)) {
        case kAudioSessionProperty_OtherAudioIsPlaying: {
            if(![session respondsToSelector:
                    sel_registerName("isOtherAudioPlaying")]) {
                break;
            }
            return WriteGuestU32(SlotU32(call, 1), sizeof(u32))
                ? noErr : kAudio_ParamError;
        }
        case kAudioSessionProperty_CurrentHardwareOutputVolume: {
            if(![session respondsToSelector:
                    sel_registerName("outputVolume")]) {
                break;
            }
            return WriteGuestU32(SlotU32(call, 1), sizeof(float))
                ? noErr : kAudio_ParamError;
        }
        case kAudioSessionProperty_AudioRoute: {
            if(!LegacyAudioRouteFromAVAudioSession(session)) break;
            return WriteGuestU32(SlotU32(call, 1), sizeof(u32))
                ? noErr : kAudio_ParamError;
        }
        default:
            break;
    }

    handled = false;
    return kAudioSessionUnsupportedPropertyError;
}

OSStatus DispatchAudioSessionGetPropertySize(
        const LC32AudioToolboxCall &call) {
    if(!RequireSlots(call, 2) || !SlotU32(call, 1))
        return kAudio_ParamError;

    bool handled = false;
    const OSStatus observedStatus =
        DispatchObservedAudioSessionPropertySize(call, handled);
    if(handled) return observedStatus;

    const OSStatus initializationStatus =
        EnsureNativeAudioSessionInitialized();
    if(initializationStatus != noErr) return initializationStatus;

    const AudioSessionPropertyID property = SlotU32(call, 0);
    UInt32 hostSize = 0;
    const OSStatus status = AudioSessionGetPropertySize(property, &hostSize);
    if(status != noErr) return status;

    const u32 guestSize = IsAudioSessionObjectProperty(property)
        ? static_cast<u32>(sizeof(u32)) : static_cast<u32>(hostSize);
    if(!WriteGuestU32(SlotU32(call, 1), guestSize))
        return kAudio_ParamError;
    return noErr;
}

OSStatus DispatchAudioSessionGetProperty(
        const LC32AudioToolboxCall &call) {
    if(!RequireSlots(call, 3) || !SlotU32(call, 1))
        return kAudio_ParamError;

    bool handled = false;
    const OSStatus observedStatus =
        DispatchObservedAudioSessionProperty(call, handled);
    if(handled) return observedStatus;

    const OSStatus initializationStatus =
        EnsureNativeAudioSessionInitialized();
    if(initializationStatus != noErr) return initializationStatus;

    const AudioSessionPropertyID property = SlotU32(call, 0);
    u32 requestedSize = 0;
    if(!ReadGuestU32(SlotU32(call, 1), requestedSize) ||
       requestedSize > kMaximumPropertyBytes)
        return kAudio_ParamError;

    if(IsAudioSessionObjectProperty(property)) {
        CFTypeRef object = nullptr;
        UInt32 hostSize = sizeof(object);
        const OSStatus status =
            AudioSessionGetProperty(property, &hostSize, &object);
        if(status != noErr) return status;
        const u32 guestObject = object ? [(id)object guest_self] : 0;
        return WriteAudioSessionValue(
            call, &guestObject, sizeof(guestObject));
    }

    std::vector<uint8_t> bytes(requestedSize ? requestedSize : 1);
    UInt32 returnedSize = requestedSize;
    const OSStatus status = AudioSessionGetProperty(property,
        &returnedSize, requestedSize ? bytes.data() : nullptr);
    if(!WriteGuestU32(SlotU32(call, 1), returnedSize))
        return kAudio_ParamError;
    if(status == noErr && returnedSize) {
        if(returnedSize > requestedSize || !SlotU32(call, 2) ||
           Dynarmic_mem_1write(SlotU32(call, 2), returnedSize,
               reinterpret_cast<char *>(bytes.data())) != 0) {
            return kAudio_ParamError;
        }
    }
    return status;
}

void RemoteIOOutputCallback(void *rawEntry, AudioQueueRef queue,
                            AudioQueueBufferRef nativeBuffer) {
    const uintptr_t rawToken = reinterpret_cast<uintptr_t>(rawEntry);
    if(rawToken == 0 || rawToken > UINT32_MAX || !nativeBuffer) return;
    auto entry = FindRemoteIOOutput(static_cast<u32>(rawToken));
    if(!entry) return;
    {
        std::lock_guard<std::mutex> lock(entry->mutex);
        ++entry->activeCallbacks;
        if(!entry->disposing && queue == entry->queue) {
            const auto now = std::chrono::steady_clock::now();
            if(entry->lastCallback.time_since_epoch().count()) {
                const double gap = std::chrono::duration<double,
                    std::milli>(now - entry->lastCallback).count();
                if(gap > entry->windowCallbackGapMaxMs)
                    entry->windowCallbackGapMaxMs = gap;
                if(now - entry->lastCallback > kRemoteIOOutputLongStall)
                    entry->lastLongStall = now;
            }
            entry->lastCallback = now;
            for(u32 index = 0; index < entry->bufferCount; ++index) {
                auto &candidate = entry->buffers[index];
                if(candidate.buffer != nativeBuffer) continue;
                if(candidate.state ==
                        RemoteIOOutputBufferState::Enqueued) {
                    candidate.state = RemoteIOOutputBufferState::Free;
                }
                break;
            }
        }
        --entry->activeCallbacks;
    }
    entry->condition.notify_all();
}

class RemoteIOOutputUse {
public:
    explicit RemoteIOOutputUse(
            const std::shared_ptr<RemoteIOOutputEntry> &entry)
        : entry_(entry) {
        if(!entry_) return;
        std::lock_guard<std::mutex> lock(entry_->mutex);
        if(entry_->disposing || !entry_->queue) return;
        ++entry_->activeUsers;
        active_ = true;
    }

    ~RemoteIOOutputUse() {
        if(!active_ || !entry_) return;
        {
            std::lock_guard<std::mutex> lock(entry_->mutex);
            if(entry_->activeUsers) --entry_->activeUsers;
        }
        entry_->condition.notify_all();
    }

    explicit operator bool() const { return active_; }

private:
    std::shared_ptr<RemoteIOOutputEntry> entry_;
    bool active_ = false;
};

enum class RemoteIOOutputLatencyMode : uint8_t {
    DefaultFixed,
    FixedMilliseconds,
    Adaptive,
};

struct RemoteIOOutputLatency {
    u32 milliseconds;
    RemoteIOOutputLatencyMode mode;
};

RemoteIOOutputLatency RemoteIOOutputLatencySetting() {
    static const RemoteIOOutputLatency latency = [] {
        const char *value = getenv("LC32_REMOTEIO_LATENCY_MS");
        if(value && *value) {
            if(strcasecmp(value, "auto") == 0 ||
               strcasecmp(value, "adaptive") == 0) {
                fprintf(stderr, "LC32 audio: RemoteIO output adaptive "
                    "queue up to %u ms (LC32_REMOTEIO_LATENCY_MS)\n",
                    kRemoteIOOutputDefaultLatencyMilliseconds);
                return RemoteIOOutputLatency{
                    kRemoteIOOutputDefaultLatencyMilliseconds,
                    RemoteIOOutputLatencyMode::Adaptive};
            }
            char *end = nullptr;
            const long parsed = strtol(value, &end, 10);
            if(end != value && *end == '\0' && parsed >= 10 &&
               parsed <= 1000) {
                fprintf(stderr, "LC32 audio: RemoteIO output latency "
                    "fixed at %ld ms (LC32_REMOTEIO_LATENCY_MS)\n", parsed);
                return RemoteIOOutputLatency{static_cast<u32>(parsed),
                    RemoteIOOutputLatencyMode::FixedMilliseconds};
            }
        }
        return RemoteIOOutputLatency{0,
            RemoteIOOutputLatencyMode::DefaultFixed};
    }();
    return latency;
}

u32 ClampRemoteIOOutputBufferCount(double wantedBuffers) {
    if(!(wantedBuffers > kRemoteIOOutputMinimumBufferCount))
        return kRemoteIOOutputMinimumBufferCount;
    if(wantedBuffers >= kRemoteIOOutputMaximumBufferCount)
        return kRemoteIOOutputMaximumBufferCount;
    return static_cast<u32>(ceil(wantedBuffers));
}

OSStatus ConfigureRemoteIOOutputEntry(
        RemoteIOOutputEntry &entry,
        const AudioStreamBasicDescription &inputFormat,
        u32 framesPerQuantum) {
    if(inputFormat.mFormatID != kAudioFormatLinearPCM ||
       !(inputFormat.mSampleRate >= 1.0 &&
         inputFormat.mSampleRate <= 384000.0) ||
       inputFormat.mChannelsPerFrame == 0 ||
       inputFormat.mChannelsPerFrame > kRemoteIOOutputMaximumChannels ||
       inputFormat.mBytesPerFrame == 0 ||
       framesPerQuantum == 0 ||
       framesPerQuantum > kRemoteIOOutputMaximumFrames) {
        return kAudioUnitErr_FormatNotSupported;
    }

    AudioStreamBasicDescription guestFormat = inputFormat;
    guestFormat.mReserved = 0;
    if(guestFormat.mFramesPerPacket == 0)
        guestFormat.mFramesPerPacket = 1;
    if(guestFormat.mFramesPerPacket != 1)
        return kAudioUnitErr_FormatNotSupported;
    const uint64_t expectedGuestPacketBytes =
        static_cast<uint64_t>(guestFormat.mBytesPerFrame) *
        guestFormat.mFramesPerPacket;
    if(expectedGuestPacketBytes > UINT32_MAX ||
       (guestFormat.mBytesPerPacket != 0 &&
        guestFormat.mBytesPerPacket != expectedGuestPacketBytes)) {
        return kAudioUnitErr_FormatNotSupported;
    }
    guestFormat.mBytesPerPacket =
        static_cast<u32>(expectedGuestPacketBytes);

    const bool nonInterleaved =
        (guestFormat.mFormatFlags &
            kAudioFormatFlagIsNonInterleaved) != 0;
    const uint64_t nativeBytesPerFrame =
        static_cast<uint64_t>(guestFormat.mBytesPerFrame) *
        (nonInterleaved ? guestFormat.mChannelsPerFrame : 1u);
    const uint64_t nativeBufferBytes =
        nativeBytesPerFrame * framesPerQuantum;
    if(nativeBytesPerFrame == 0 || nativeBytesPerFrame > UINT32_MAX ||
       nativeBufferBytes == 0 ||
       nativeBufferBytes > kRemoteIOOutputMaximumBufferBytes) {
        return kAudioUnitErr_FormatNotSupported;
    }

    AudioStreamBasicDescription nativeFormat = guestFormat;
    nativeFormat.mFormatFlags &= ~kAudioFormatFlagIsNonInterleaved;
    nativeFormat.mBytesPerFrame = static_cast<u32>(nativeBytesPerFrame);
    nativeFormat.mBytesPerPacket = nativeFormat.mBytesPerFrame;

    entry.guestFormat = guestFormat;
    entry.nativeFormat = nativeFormat;
    entry.framesPerQuantum = framesPerQuantum;
    entry.guestBytesPerFrame = guestFormat.mBytesPerFrame;
    entry.nativeBytesPerFrame = nativeFormat.mBytesPerFrame;
    entry.nativeBufferBytes = static_cast<u32>(nativeBufferBytes);
    entry.nonInterleaved = nonInterleaved;
    const double minimumRingMilliseconds =
        1000.0 * kRemoteIOOutputMinimumBufferCount * framesPerQuantum /
        guestFormat.mSampleRate;
    const u32 defaultBuffers =
        minimumRingMilliseconds < kRemoteIOOutputMinimumDefaultMilliseconds
            ? ClampRemoteIOOutputBufferCount(
                  kRemoteIOOutputSubSliceTargetMilliseconds *
                  guestFormat.mSampleRate / (1000.0 * framesPerQuantum))
            : kRemoteIOOutputMinimumBufferCount;
    const RemoteIOOutputLatency latency = RemoteIOOutputLatencySetting();
    if(latency.mode == RemoteIOOutputLatencyMode::DefaultFixed) {
        entry.bufferCount = defaultBuffers;
        entry.queueLimit = defaultBuffers;
    } else {
        const u32 targetBuffers = ClampRemoteIOOutputBufferCount(
            latency.milliseconds * guestFormat.mSampleRate /
            (1000.0 * framesPerQuantum));
        if(latency.mode == RemoteIOOutputLatencyMode::FixedMilliseconds) {
            entry.bufferCount = targetBuffers;
            entry.queueLimit = targetBuffers;
        } else {
            entry.bufferCount = targetBuffers < defaultBuffers
                ? defaultBuffers : targetBuffers;
            entry.queueLimit = defaultBuffers;
        }
    }
    const double timeoutMilliseconds =
        3000.0 * framesPerQuantum / guestFormat.mSampleRate;
    entry.submitTimeoutMilliseconds = static_cast<u32>(
        timeoutMilliseconds < 100.0 ? 100.0 :
        timeoutMilliseconds > 500.0 ? 500.0 :
        timeoutMilliseconds + 0.5);
    const double paceMilliseconds =
        1000.0 * framesPerQuantum / guestFormat.mSampleRate *
        kRemoteIOOutputRenderPaceFraction;
    const double clampedPaceMilliseconds =
        paceMilliseconds > kRemoteIOOutputMaximumRenderPaceMilliseconds
            ? kRemoteIOOutputMaximumRenderPaceMilliseconds
            : paceMilliseconds;
    entry.renderPaceInterval = std::chrono::microseconds(
        clampedPaceMilliseconds > 0.0
            ? static_cast<int64_t>(clampedPaceMilliseconds * 1000.0)
            : 0);
    return noErr;
}

OSStatus DestroyRemoteIOOutput(
        const std::shared_ptr<RemoteIOOutputEntry> &entry) {
    if(!entry) return kAudioUnitErr_Uninitialized;
    AudioToolboxGuestHostCallQuiescence quiescence;
    AudioQueueRef queue = nullptr;
    {
        std::unique_lock<std::mutex> lock(entry->mutex);
        entry->disposing = true;
        entry->condition.notify_all();
        entry->condition.wait(lock, [&] {
            return entry->activeUsers == 0;
        });
        queue = entry->queue;
    }
    if(!queue) return kAudioUnitErr_Uninitialized;

    const OSStatus stopStatus = AudioQueueStop(queue, true);
    {
        std::unique_lock<std::mutex> lock(entry->mutex);
        entry->condition.wait(lock, [&] {
            return entry->activeCallbacks == 0;
        });
    }
    const OSStatus disposeStatus = AudioQueueDispose(queue, true);
    {
        std::unique_lock<std::mutex> lock(entry->mutex);
        entry->condition.wait(lock, [&] {
            return entry->activeCallbacks == 0;
        });
        if(disposeStatus == noErr) {
            entry->queue = nullptr;
        }
    }
    if(disposeStatus != noErr) {
        QuarantineRemoteIOOutput(entry);
        return disposeStatus;
    }
    return stopStatus == kAudioQueueErr_InvalidRunState
        ? noErr : stopStatus;
}

OSStatus DispatchRemoteIOOutputStart(
        const LC32AudioToolboxCall &call) {
    if(!RequireSlots(call, 3) || !SlotU32(call, 0) ||
       !SlotU32(call, 2) || !WriteGuestU32(SlotU32(call, 2), 0)) {
        return kAudio_ParamError;
    }

    AudioStreamBasicDescription format = {};
    if(!ReadGuestBytes(SlotU32(call, 0), sizeof(format), &format))
        return kAudio_ParamError;
    std::shared_ptr<RemoteIOOutputEntry> entry;
    try {
        entry = std::make_shared<RemoteIOOutputEntry>();
    } catch(const std::bad_alloc &) {
        return kAudio_MemFullError;
    }
    OSStatus status = ConfigureRemoteIOOutputEntry(
        *entry, format, SlotU32(call, 1));
    if(status != noErr) return status;

    entry->token = AllocateRemoteIOOutputToken();
    if(!entry->token) return kAudio_MemFullError;

    AudioQueueRef queue = nullptr;
    {
        AudioToolboxGuestHostCallQuiescence quiescence;
        status = AudioQueueNewOutput(&entry->nativeFormat,
            RemoteIOOutputCallback,
            reinterpret_cast<void *>(
                static_cast<uintptr_t>(entry->token)),
            nullptr, nullptr, 0, &queue);
    }
    if(status != noErr) return status;
    entry->queue = queue;
    for(u32 index = 0; index < entry->bufferCount; ++index) {
        auto &buffer = entry->buffers[index];
        {
            AudioToolboxGuestHostCallQuiescence quiescence;
            status = AudioQueueAllocateBuffer(
                queue, entry->nativeBufferBytes, &buffer.buffer);
        }
        if(status != noErr) {
            OSStatus disposeStatus;
            {
                AudioToolboxGuestHostCallQuiescence quiescence;
                disposeStatus = AudioQueueDispose(queue, true);
            }
            if(disposeStatus != noErr) QuarantineRemoteIOOutput(entry);
            return status;
        }
    }

    for(u32 index = 0; index < kRemoteIOOutputPrimeBufferCount; ++index) {
        AudioQueueBufferRef buffer = entry->buffers[index].buffer;
        if(!buffer || buffer->mAudioDataBytesCapacity <
                entry->nativeBufferBytes || !buffer->mAudioData) {
            status = kAudio_ParamError;
            break;
        }
        memset(buffer->mAudioData, 0, entry->nativeBufferBytes);
        buffer->mAudioDataByteSize = entry->nativeBufferBytes;
        entry->buffers[index].state =
            RemoteIOOutputBufferState::Enqueued;
        {
            AudioToolboxGuestHostCallQuiescence quiescence;
            status = AudioQueueEnqueueBuffer(queue, buffer, 0, nullptr);
        }
        if(status != noErr) {
            entry->buffers[index].state =
                RemoteIOOutputBufferState::Free;
            break;
        }
    }
    if(status != noErr) {
        OSStatus disposeStatus;
        {
            AudioToolboxGuestHostCallQuiescence quiescence;
            disposeStatus = AudioQueueDispose(queue, true);
        }
        if(disposeStatus != noErr) QuarantineRemoteIOOutput(entry);
        return status;
    }

    entry->started = entry->windowStart = std::chrono::steady_clock::now();
    if(!PublishRemoteIOOutput(entry)) {
        OSStatus disposeStatus;
        {
            AudioToolboxGuestHostCallQuiescence quiescence;
            disposeStatus = AudioQueueDispose(queue, true);
        }
        if(disposeStatus != noErr) QuarantineRemoteIOOutput(entry);
        return kAudio_MemFullError;
    }
    {
        AudioToolboxGuestHostCallQuiescence quiescence;
        status = AudioQueueStart(queue, nullptr);
    }
    if(status != noErr ||
       !WriteGuestU32(SlotU32(call, 2), entry->token)) {
        (void)TakeRemoteIOOutput(entry->token);
        const OSStatus destroyStatus = DestroyRemoteIOOutput(entry);
        if(status != noErr) return status;
        (void)destroyStatus;
        return kAudio_ParamError;
    }
    return noErr;
}

/* Called with entry.mutex held once a submit has finished. Fills `line` and
 * returns true when a 10-second window closes that is worth a log line: the
 * first one (it shows the native queue's cadence on this device) and any in
 * which the queue ran dry, a quantum was dropped or the guest repeated an
 * earlier quantum. */
bool CloseRemoteIOOutputWindowLocked(RemoteIOOutputEntry &entry,
        std::chrono::steady_clock::time_point now, char *line,
        size_t lineSize) {
    if(now - entry.windowStart < std::chrono::seconds(10)) return false;
    bool report = !entry.cadenceLogged || entry.windowDry ||
        entry.windowDropped;
    /* Repeats alone are reported a limited number of times, so a game that
     * repeats PCM legitimately cannot use up the shared log budget. */
    if(!report && entry.windowRepeats &&
       entry.repeatReports < kRemoteIOOutputRepeatReports) {
        ++entry.repeatReports;
        report = true;
    }
    if(report) {
        snprintf(line, lineSize, "LC32 audio: RemoteIO output %u/%u x %u "
            "frames (%.0f ms), last 10 s: submits=%u dry=%u dropped=%u "
            "repeats=%u renderMax=%.1f ms enqueueMax=%.1f ms "
            "callbackGapMax=%.1f ms (total dry %llu, repeats %llu)\n",
            entry.queueLimit, entry.bufferCount,
            entry.framesPerQuantum,
            1000.0 * entry.queueLimit * entry.framesPerQuantum /
                entry.guestFormat.mSampleRate,
            entry.windowSubmits, entry.windowDry, entry.windowDropped,
            entry.windowRepeats,
            entry.windowRenderMaxMs, entry.windowEnqueueMaxMs,
            entry.windowCallbackGapMaxMs,
            static_cast<unsigned long long>(entry.totalDry),
            static_cast<unsigned long long>(entry.totalRepeats));
    }
    entry.cadenceLogged = true;
    entry.windowStart = now;
    entry.windowSubmits = 0;
    entry.windowDry = 0;
    entry.windowDropped = 0;
    entry.windowRepeats = 0;
    entry.windowRenderMaxMs = 0;
    entry.windowEnqueueMaxMs = 0;
    entry.windowCallbackGapMaxMs = 0;
    return report;
}

/* Called with entry.mutex held when the native queue ran out of guest PCM.
 * Returns true (and fills `line`) when the queue limit grew. */
bool RecordRemoteIOOutputDryLocked(RemoteIOOutputEntry &entry,
        std::chrono::steady_clock::time_point now, char *line,
        size_t lineSize) {
    if(now - entry.started <= std::chrono::seconds(1)) return false;
    ++entry.windowDry;
    ++entry.totalDry;
    if(entry.queueLimit >= entry.bufferCount ||
       (entry.lastLongStall.time_since_epoch().count() &&
        now - entry.lastLongStall < kRemoteIOOutputLongStallQuiet) ||
       (entry.lastGrowth.time_since_epoch().count() &&
        now - entry.lastGrowth < kRemoteIOOutputGrowthSpacing)) {
        return false;
    }
    entry.lastGrowth = now;
    entry.queueLimit = entry.queueLimit + kRemoteIOOutputGrowthBuffers <
            entry.bufferCount
        ? entry.queueLimit + kRemoteIOOutputGrowthBuffers
        : entry.bufferCount;
    snprintf(line, lineSize, "LC32 audio: RemoteIO output ran dry; queue "
        "now %u x %u frames (%.0f ms)\n", entry.queueLimit,
        entry.framesPerQuantum,
        1000.0 * entry.queueLimit * entry.framesPerQuantum /
            entry.guestFormat.mSampleRate);
    return true;
}

void LogRemoteIOOutputWindow(const char *line) {
    static std::atomic<u32> lines{0};
    if(lines.fetch_add(1, std::memory_order_relaxed) < 200)
        fputs(line, stderr);
}

OSStatus DispatchRemoteIOOutputSubmit(
        const LC32AudioToolboxCall &call) {
    if(!RequireSlots(call, 4)) return kAudio_ParamError;
    auto entry = FindRemoteIOOutput(SlotU32(call, 0));
    RemoteIOOutputUse outputUse(entry);
    if(!outputUse) return kAudioUnitErr_Uninitialized;
    /* iOS renders RemoteIO on a high-priority audio thread. Only the guest's
     * render thread submits here, so raise that thread once. */
    static thread_local bool renderThreadRaised = false;
    if(!renderThreadRaised) {
        renderThreadRaised = true;
        /* Without native guest threads one host thread runs every guest
         * thread, so leave its priority alone. */
        if(NativeGuestThreadsEnabled()) {
            (void)pthread_set_qos_class_self_np(
                QOS_CLASS_USER_INTERACTIVE, 0);
        }
    }
    const auto submitStart = std::chrono::steady_clock::now();
    if(SlotU32(call, 2) != entry->framesPerQuantum)
        return kAudio_ParamError;
    const bool silence = SlotU32(call, 3) != 0;
    const u32 expectedBufferCount = entry->nonInterleaved
        ? entry->guestFormat.mChannelsPerFrame : 1u;

    GuestAudioBuffer guestBuffers[kRemoteIOOutputMaximumChannels] = {};
    u32 guestBufferCount = expectedBufferCount;
    if(!silence) {
        const u32 guestList = SlotU32(call, 1);
        u32 returnedBufferCount = 0;
        if(!ReadGuestU32(guestList, returnedBufferCount) ||
           returnedBufferCount != guestBufferCount) {
            return kAudio_ParamError;
        }
        const uint64_t buffersAddress =
            static_cast<uint64_t>(guestList) + sizeof(u32);
        const size_t buffersBytes =
            guestBufferCount * sizeof(GuestAudioBuffer);
        if(buffersAddress > UINT32_MAX ||
           buffersAddress + buffersBytes >
               static_cast<uint64_t>(UINT32_MAX) + 1 ||
           !ReadGuestBytes(static_cast<u32>(buffersAddress),
               buffersBytes, guestBuffers)) {
            return kAudio_ParamError;
        }
    }

    RemoteIOOutputBufferEntry *selected = nullptr;
    char growthLine[160];
    bool growthReported = false;
    bool dryCounted = false;
    {
        AudioToolboxGuestHostCallQuiescence quiescence;
        std::unique_lock<std::mutex> lock(entry->mutex);
        const auto deadline = std::chrono::steady_clock::now() +
            std::chrono::milliseconds(entry->submitTimeoutMilliseconds);
        const bool available = entry->condition.wait_until(
            lock, deadline, [&] {
                if(entry->disposing) return true;
                u32 queued = 0;
                bool free = false;
                for(u32 index = 0; index < entry->bufferCount; ++index) {
                    if(entry->buffers[index].state ==
                            RemoteIOOutputBufferState::Free) {
                        free = true;
                    } else {
                        ++queued;
                    }
                }
                return free && queued < entry->queueLimit;
            });
        if(!available) {
            // The native queue can stop returning buffers for a while, e.g.
            // when a movie player's audio session interrupts it at launch
            // (9mm's VOX starts RemoteIO just before the intro video). Any
            // error makes the guest abandon host output for good, so drop
            // this quantum, nudge the queue to resume, and keep the route.
            // The wait above already paced the guest's render thread.
            AudioQueueRef stalledQueue = entry->queue;
            ++entry->windowDropped;
            const auto now = std::chrono::steady_clock::now();
            entry->lastSubmitDone = now;
            entry->lastLongStall = now;
            char line[320];
            const bool report = CloseRemoteIOOutputWindowLocked(*entry,
                now, line, sizeof(line));
            lock.unlock();
            if(report) LogRemoteIOOutputWindow(line);
            if(stalledQueue) (void)AudioQueueStart(stalledQueue, nullptr);
            return noErr;
        }
        if(entry->disposing || !entry->queue)
            return kAudioUnitErr_Uninitialized;
        for(u32 index = 0; index < entry->bufferCount; ++index) {
            auto &buffer = entry->buffers[index];
            if(buffer.state != RemoteIOOutputBufferState::Free) continue;
            buffer.state = RemoteIOOutputBufferState::Filling;
            selected = &buffer;
            break;
        }
    }
    const auto releaseSelected = [&] {
        if(!selected) return;
        std::lock_guard<std::mutex> lock(entry->mutex);
        if(selected->state == RemoteIOOutputBufferState::Filling ||
           selected->state == RemoteIOOutputBufferState::Enqueued) {
            selected->state = RemoteIOOutputBufferState::Free;
        }
        entry->condition.notify_all();
    };
    if(!selected || !selected->buffer || !selected->buffer->mAudioData ||
       selected->buffer->mAudioDataBytesCapacity <
            entry->nativeBufferBytes) {
        releaseSelected();
        return kAudio_ParamError;
    }

    uint8_t *nativeBytes = static_cast<uint8_t *>(
        selected->buffer->mAudioData);
    bool copied = true;
    if(silence) {
        memset(nativeBytes, 0, entry->nativeBufferBytes);
    } else if(!entry->nonInterleaved) {
        const GuestAudioBuffer &guest = guestBuffers[0];
        copied = guest.channels == entry->guestFormat.mChannelsPerFrame &&
            guest.byteSize >= entry->nativeBufferBytes && guest.data &&
            ReadGuestBytes(guest.data, entry->nativeBufferBytes,
                nativeBytes);
    } else {
        const size_t channelBytes =
            static_cast<size_t>(entry->guestBytesPerFrame) *
            entry->framesPerQuantum;
        const size_t totalGuestBytes = channelBytes * guestBufferCount;
        std::vector<uint8_t> planarBytes;
        try {
            planarBytes.resize(totalGuestBytes);
        } catch(const std::bad_alloc &) {
            releaseSelected();
            return kAudio_MemFullError;
        }
        for(size_t channel = 0;
                copied && channel < guestBufferCount; ++channel) {
            const GuestAudioBuffer &guest = guestBuffers[channel];
            copied = guest.channels == 1 &&
                guest.byteSize >= channelBytes && guest.data &&
                ReadGuestBytes(guest.data, channelBytes,
                    planarBytes.data() + channel * channelBytes);
        }
        if(copied) {
            for(u32 frame = 0; frame < entry->framesPerQuantum; ++frame) {
                for(size_t channel = 0;
                        channel < guestBufferCount; ++channel) {
                    memcpy(nativeBytes +
                            (static_cast<size_t>(frame) *
                                guestBufferCount + channel) *
                                entry->guestBytesPerFrame,
                        planarBytes.data() + channel * channelBytes +
                            static_cast<size_t>(frame) *
                                entry->guestBytesPerFrame,
                        entry->guestBytesPerFrame);
                }
            }
        }
    }

    if(!copied) {
        releaseSelected();
        return kAudio_ParamError;
    }

    /* Hash of the quantum for the repeat count; 0 for flat ones (silence,
     * or every frame alike: the buffer equals itself shifted by a frame). */
    uint64_t quantumHash = 0;
    const u32 frameBytes = entry->nativeBytesPerFrame;
    const u32 quantumBytes = entry->nativeBufferBytes;
    if(!silence && frameBytes && quantumBytes > frameBytes &&
       memcmp(nativeBytes, nativeBytes + frameBytes,
            quantumBytes - frameBytes) != 0) {
        uint64_t hash = 0xcbf29ce484222325ull;
        u32 index = 0;
        for(; index + sizeof(uint64_t) <= quantumBytes;
                index += sizeof(uint64_t)) {
            uint64_t word;
            memcpy(&word, nativeBytes + index, sizeof(word));
            hash = (hash ^ word) * 0x100000001b3ull;
            hash ^= hash >> 29;
        }
        for(; index < quantumBytes; ++index)
            hash = (hash ^ nativeBytes[index]) * 0x100000001b3ull;
        quantumHash = hash ? hash : 1;
    }

    selected->buffer->mAudioDataByteSize = entry->nativeBufferBytes;
    {
        std::lock_guard<std::mutex> lock(entry->mutex);
        if(entry->disposing || !entry->queue) {
            selected->state = RemoteIOOutputBufferState::Free;
            entry->condition.notify_all();
            return kAudioUnitErr_Uninitialized;
        }
        if(entry->lastSubmitDone.time_since_epoch().count()) {
            const double render = std::chrono::duration<double,
                std::milli>(submitStart - entry->lastSubmitDone).count();
            if(render > entry->windowRenderMaxMs)
                entry->windowRenderMaxMs = render;
            if(submitStart - entry->lastSubmitDone > kRemoteIOOutputLongStall)
                entry->lastLongStall = submitStart;
        }
        /* submitStart can be stale here (the wait, a descheduled thread),
         * so judge the native queue's silence and the dry state now. */
        const auto checkTime = std::chrono::steady_clock::now();
        if(entry->lastCallback.time_since_epoch().count() &&
           checkTime - entry->lastCallback > kRemoteIOOutputLongStall) {
            entry->lastLongStall = checkTime;
        }
        bool dry = true;
        for(u32 index = 0; index < entry->bufferCount; ++index) {
            if(entry->buffers[index].state ==
                    RemoteIOOutputBufferState::Enqueued) {
                dry = false;
                break;
            }
        }
        if(dry) {
            dryCounted = true;
            growthReported = RecordRemoteIOOutputDryLocked(*entry,
                checkTime, growthLine, sizeof(growthLine));
        }
        ++entry->windowSubmits;
        if(quantumHash) {
            const u32 previous = (entry->recentQuantaNext +
                kRemoteIOOutputRepeatHistory - 1) %
                kRemoteIOOutputRepeatHistory;
            for(u32 index = 0; index < kRemoteIOOutputRepeatHistory;
                    ++index) {
                if(index != previous &&
                   entry->recentQuanta[index] == quantumHash) {
                    ++entry->windowRepeats;
                    ++entry->totalRepeats;
                    break;
                }
            }
        }
        /* Every submission advances the history, flat ones as 0. */
        entry->recentQuanta[entry->recentQuantaNext] = quantumHash;
        entry->recentQuantaNext =
            (entry->recentQuantaNext + 1) % kRemoteIOOutputRepeatHistory;
        selected->state = RemoteIOOutputBufferState::Enqueued;
    }
    OSStatus status;
    const auto enqueueStart = std::chrono::steady_clock::now();
    {
        AudioToolboxGuestHostCallQuiescence quiescence;
        status = AudioQueueEnqueueBuffer(
            entry->queue, selected->buffer, 0, nullptr);
    }
    const auto enqueueEnd = std::chrono::steady_clock::now();
    if(status != noErr) {
        releaseSelected();
        return status;
    }
    char line[320];
    bool report;
    std::chrono::steady_clock::time_point renderStart = submitStart;
    {
        std::lock_guard<std::mutex> lock(entry->mutex);
        const auto now = std::chrono::steady_clock::now();
        if(entry->lastSubmitDone.time_since_epoch().count())
            renderStart = entry->lastSubmitDone;
        const double enqueue = std::chrono::duration<double,
            std::milli>(enqueueEnd - enqueueStart).count();
        if(enqueue > entry->windowEnqueueMaxMs)
            entry->windowEnqueueMaxMs = enqueue;
        /* The buffer counts as queued from before the native call, so a
         * native enqueue that stalls longer than one quantum while every
         * other buffer comes back means the queue drained meanwhile. */
        const double quantum = 1000.0 * entry->framesPerQuantum /
            entry->guestFormat.mSampleRate;
        if(enqueueEnd - enqueueStart > kRemoteIOOutputLongStall)
            entry->lastLongStall = enqueueEnd;
        /* If our own buffer already came back, the next submit sees the
         * empty queue and counts it once. */
        if(enqueue > quantum && !dryCounted &&
           selected->state == RemoteIOOutputBufferState::Enqueued) {
            bool othersQueued = false;
            for(u32 index = 0; index < entry->bufferCount; ++index) {
                if(&entry->buffers[index] != selected &&
                   entry->buffers[index].state ==
                       RemoteIOOutputBufferState::Enqueued) {
                    othersQueued = true;
                    break;
                }
            }
            if(!othersQueued) {
                growthReported = RecordRemoteIOOutputDryLocked(*entry,
                    enqueueEnd, growthLine, sizeof(growthLine));
            }
        }
        entry->lastSubmitDone = now;
        report = CloseRemoteIOOutputWindowLocked(*entry, now, line,
            sizeof(line));
    }
    if(growthReported) LogRemoteIOOutputWindow(growthLine);
    if(report) LogRemoteIOOutputWindow(line);
    if(entry->renderPaceInterval.count() > 0) {
        const auto paceDeadline = renderStart + entry->renderPaceInterval;
        if(std::chrono::steady_clock::now() < paceDeadline) {
            AudioToolboxGuestHostCallQuiescence quiescence;
            std::unique_lock<std::mutex> lock(entry->mutex);
            entry->condition.wait_until(lock, paceDeadline, [&] {
                if(entry->disposing) return true;
                u32 queued = 0;
                for(u32 index = 0; index < entry->bufferCount; ++index) {
                    if(entry->buffers[index].state ==
                            RemoteIOOutputBufferState::Enqueued) {
                        ++queued;
                    }
                }
                return queued < 2;
            });
            entry->lastSubmitDone = std::chrono::steady_clock::now();
        }
    }
    return status;
}

OSStatus DispatchRemoteIOOutputStop(
        const LC32AudioToolboxCall &call) {
    if(!RequireSlots(call, 1) || !SlotU32(call, 0))
        return kAudio_ParamError;
    auto entry = TakeRemoteIOOutput(SlotU32(call, 0));
    return entry ? DestroyRemoteIOOutput(entry)
                 : kAudioUnitErr_Uninitialized;
}

std::shared_ptr<ExtAudioFileEntry> FindExtAudioFile(u32 token) {
    std::lock_guard<std::mutex> lock(extAudioFilesMutex);
    const auto iterator = extAudioFiles.find(token);
    return iterator == extAudioFiles.end() ? nullptr : iterator->second;
}

u32 InsertExtAudioFile(ExtAudioFileRef file) {
    if(!file) return 0;
    auto entry = std::make_shared<ExtAudioFileEntry>();
    entry->file = file;
    std::lock_guard<std::mutex> lock(extAudioFilesMutex);
    for(size_t attempt = 0; attempt < UINT32_MAX; ++attempt) {
        u32 token = nextExtAudioFileToken.fetch_add(1,
            std::memory_order_relaxed);
        if(token == 0) continue;
        if(extAudioFiles.emplace(token, entry).second) return token;
    }
    return 0;
}

std::shared_ptr<ExtAudioFileEntry> TakeExtAudioFile(u32 token) {
    std::lock_guard<std::mutex> lock(extAudioFilesMutex);
    const auto iterator = extAudioFiles.find(token);
    if(iterator == extAudioFiles.end()) return nullptr;
    auto entry = iterator->second;
    extAudioFiles.erase(iterator);
    return entry;
}

std::shared_ptr<AudioFileEntry> FindAudioFile(u32 token) {
    std::lock_guard<std::mutex> lock(audioFilesMutex);
    const auto iterator = audioFiles.find(token);
    return iterator == audioFiles.end() ? nullptr : iterator->second;
}

u32 InsertAudioFile(
        AudioFileID file,
        std::unique_ptr<AudioFileCallbackContext> callbackContext = {}) {
    if(!file) return 0;
    auto entry = std::make_shared<AudioFileEntry>();
    entry->file = file;
    entry->callbackContext = std::move(callbackContext);
    std::lock_guard<std::mutex> lock(audioFilesMutex);
    for(size_t attempt = 0; attempt < UINT32_MAX; ++attempt) {
        u32 token = nextAudioFileToken.fetch_add(1,
            std::memory_order_relaxed);
        if(token == 0) continue;
        if(audioFiles.emplace(token, entry).second) return token;
    }
    return 0;
}

std::shared_ptr<AudioFileEntry> TakeAudioFile(u32 token) {
    std::lock_guard<std::mutex> lock(audioFilesMutex);
    const auto iterator = audioFiles.find(token);
    if(iterator == audioFiles.end()) return nullptr;
    auto entry = iterator->second;
    audioFiles.erase(iterator);
    return entry;
}

std::shared_ptr<AudioConverterEntry> FindAudioConverter(u32 token) {
    std::lock_guard<std::mutex> lock(audioConvertersMutex);
    const auto iterator = audioConverters.find(token);
    return iterator == audioConverters.end() ? nullptr : iterator->second;
}

u32 InsertAudioConverter(AudioConverterRef converter) {
    if(!converter) return 0;
    auto entry = std::make_shared<AudioConverterEntry>();
    entry->converter = converter;

    std::lock_guard<std::mutex> lock(audioConvertersMutex);
    for(size_t attempt = 0; attempt < UINT32_MAX; ++attempt) {
        const u32 token = nextAudioConverterToken.fetch_add(
            1, std::memory_order_relaxed);
        if(!token) continue;
        entry->token = token;
        if(audioConverters.emplace(token, entry).second) return token;
    }
    return 0;
}

std::shared_ptr<AudioConverterEntry> TakeAudioConverter(u32 token) {
    std::lock_guard<std::mutex> lock(audioConvertersMutex);
    const auto iterator = audioConverters.find(token);
    if(iterator == audioConverters.end()) return nullptr;
    auto entry = iterator->second;
    audioConverters.erase(iterator);
    return entry;
}

OSStatus DispatchAudioConverterNew(
        const LC32AudioToolboxCall &call) {
    if(!RequireSlots(call, 3) || !SlotU32(call, 2) ||
       !WriteGuestU32(SlotU32(call, 2), 0)) {
        return kAudio_ParamError;
    }
    if(!SlotU32(call, 0) || !SlotU32(call, 1))
        return kAudio_ParamError;

    AudioStreamBasicDescription sourceFormat = {};
    AudioStreamBasicDescription destinationFormat = {};
    if(!ReadGuestBytes(SlotU32(call, 0), sizeof(sourceFormat),
            &sourceFormat) ||
       !ReadGuestBytes(SlotU32(call, 1), sizeof(destinationFormat),
            &destinationFormat)) {
        return kAudio_ParamError;
    }
    sourceFormat.mReserved = 0;
    destinationFormat.mReserved = 0;

    AudioConverterRef converter = nullptr;
    OSStatus status;
    {
        AudioToolboxGuestHostCallQuiescence quiescence;
        status = AudioConverterNew(
            &sourceFormat, &destinationFormat, &converter);
    }
    if(status != noErr) return status;
    if(!converter) return kAudio_ParamError;

    u32 token = 0;
    try {
        token = InsertAudioConverter(converter);
    } catch(const std::bad_alloc &) {
        token = 0;
    }
    if(token) {
        if(auto inserted = FindAudioConverter(token)) {
            std::lock_guard<std::mutex> lock(inserted->mutex);
            inserted->sourceNeedsPacketDescriptions =
                sourceFormat.mBytesPerPacket == 0 ||
                sourceFormat.mFramesPerPacket == 0;
        }
    }
    if(token && WriteGuestU32(SlotU32(call, 2), token)) return noErr;

    auto entry = token ? TakeAudioConverter(token) : nullptr;
    {
        AudioToolboxGuestHostCallQuiescence quiescence;
        (void)AudioConverterDispose(converter);
    }
    if(entry) entry->converter = nullptr;
    return token ? kAudio_ParamError : kAudio_MemFullError;
}

OSStatus DispatchAudioConverterDispose(
        const LC32AudioToolboxCall &call) {
    if(!RequireSlots(call, 1)) return kAudio_ParamError;
    auto entry = TakeAudioConverter(SlotU32(call, 0));
    if(!entry) return kAudio_ParamError;

    std::lock_guard<std::mutex> lock(entry->mutex);
    if(!entry->converter) return kAudio_ParamError;
    OSStatus status;
    {
        AudioToolboxGuestHostCallQuiescence quiescence;
        status = AudioConverterDispose(entry->converter);
    }
    entry->converter = nullptr;
    return status;
}

struct ActiveAudioConverterFillScope {
    AudioConverterEntry *entry;
    ActiveAudioConverterFillScope *previous;

    explicit ActiveAudioConverterFillScope(AudioConverterEntry *target)
        : entry(target), previous(Current()) {
        Current() = this;
    }

    ~ActiveAudioConverterFillScope() {
        Current() = previous;
    }

    static ActiveAudioConverterFillScope *&Current() {
        thread_local ActiveAudioConverterFillScope *head = nullptr;
        return head;
    }

    static bool Contains(const AudioConverterEntry *target) {
        for(const auto *scope = Current(); scope; scope = scope->previous) {
            if(scope->entry == target) return true;
        }
        return false;
    }
};

OSStatus DispatchAudioConverterReset(
        const LC32AudioToolboxCall &call) {
    if(!RequireSlots(call, 1)) return kAudio_ParamError;
    auto entry = FindAudioConverter(SlotU32(call, 0));
    if(!entry) return kAudio_ParamError;

    if(ActiveAudioConverterFillScope::Contains(entry.get())) {
        /* FillComplexBuffer holds entry->mutex on this thread while the native
         * converter synchronously invokes the guest input callback. Defer the
         * reset until FillComplexBuffer unwinds so reentry cannot deadlock on
         * entry->mutex or invalidate in-flight callback buffers. */
        if(!entry->converter) return kAudio_ParamError;
        entry->pendingReset = true;
        return noErr;
    }

    std::lock_guard<std::mutex> lock(entry->mutex);
    if(!entry->converter) return kAudio_ParamError;
    OSStatus status;
    {
        AudioToolboxGuestHostCallQuiescence quiescence;
        status = AudioConverterReset(entry->converter);
    }
    if(status == noErr) {
        entry->callbackAudioStorage.clear();
        entry->callbackPacketDescriptions.clear();
    }
    return status;
}

bool IsRawAudioConverterProperty(AudioConverterPropertyID property) {
    switch(property) {
        case kAudioConverterPropertyMinimumInputBufferSize:
        case kAudioConverterPropertyMinimumOutputBufferSize:
        case kAudioConverterPropertyMaximumInputPacketSize:
        case kAudioConverterPropertyMaximumOutputPacketSize:
        case kAudioConverterPropertyCalculateInputBufferSize:
        case kAudioConverterPropertyCalculateOutputBufferSize:
        case kAudioConverterPropertyInputCodecParameters:
        case kAudioConverterPropertyOutputCodecParameters:
        case kAudioConverterSampleRateConverterComplexity:
        case kAudioConverterSampleRateConverterQuality:
        case kAudioConverterSampleRateConverterInitialPhase:
        case kAudioConverterCodecQuality:
        case kAudioConverterPrimeMethod:
        case kAudioConverterPrimeInfo:
        case kAudioConverterChannelMap:
        case kAudioConverterDecompressionMagicCookie:
        case kAudioConverterCompressionMagicCookie:
        case kAudioConverterEncodeBitRate:
        case kAudioConverterEncodeAdjustableSampleRate:
        case kAudioConverterInputChannelLayout:
        case kAudioConverterOutputChannelLayout:
        case kAudioConverterApplicableEncodeBitRates:
        case kAudioConverterAvailableEncodeBitRates:
        case kAudioConverterApplicableEncodeSampleRates:
        case kAudioConverterAvailableEncodeSampleRates:
        case kAudioConverterAvailableEncodeChannelLayoutTags:
        case kAudioConverterCurrentOutputStreamDescription:
        case kAudioConverterCurrentInputStreamDescription:
        case kAudioConverterPropertyBitDepthHint:
        case kAudioConverterPropertyPerformDownmix:
        case kAudioConverterPropertyChannelMixMap:
            return true;
        default:
            return false;
    }
}

bool IsInOutAudioConverterGetProperty(AudioConverterPropertyID property) {
    return property == kAudioConverterPropertyCalculateInputBufferSize ||
        property == kAudioConverterPropertyCalculateOutputBufferSize;
}

OSStatus DispatchAudioConverterGetProperty(
        const LC32AudioToolboxCall &call) {
    static_assert(sizeof(AudioStreamBasicDescription) == 40);
    static_assert(sizeof(AudioConverterPrimeInfo) == 8);
    static_assert(sizeof(AudioValueRange) == 16);
    static_assert(sizeof(AudioChannelDescription) == 20);
    static_assert(sizeof(AudioChannelLayout) == 32);

    if(!RequireSlots(call, 4) || !SlotU32(call, 2)) {
        return kAudio_ParamError;
    }
    const AudioConverterPropertyID property = SlotU32(call, 1);
    if(!IsRawAudioConverterProperty(property)) {
        return kAudioConverterErr_PropertyNotSupported;
    }
    auto entry = FindAudioConverter(SlotU32(call, 0));
    if(!entry) return kAudio_ParamError;
    if(ActiveAudioConverterFillScope::Contains(entry.get())) {
        return kAudio_ParamError;
    }

    const u32 guestSize = SlotU32(call, 2);
    const u32 guestData = SlotU32(call, 3);
    u32 requestedSize = 0;
    if(!ReadGuestU32(guestSize, requestedSize) ||
       requestedSize > kMaximumPropertyBytes ||
       (requestedSize && (!guestData ||
        static_cast<uint64_t>(guestData) + requestedSize >
            static_cast<uint64_t>(UINT32_MAX) + 1))) {
        return kAudio_ParamError;
    }

    try {
        std::vector<uint8_t> bytes(requestedSize);
        if(IsInOutAudioConverterGetProperty(property) && requestedSize &&
           !ReadGuestBytes(guestData, requestedSize, bytes.data())) {
            return kAudio_ParamError;
        }
        uint8_t emptyData = 0;
        void *hostData = requestedSize
            ? bytes.data() : (guestData ? &emptyData : nullptr);
        UInt32 returnedSize = requestedSize;
        OSStatus status;
        {
            std::lock_guard<std::mutex> lock(entry->mutex);
            if(!entry->converter) return kAudio_ParamError;
            AudioToolboxGuestHostCallQuiescence quiescence;
            status = AudioConverterGetProperty(
                entry->converter, property, &returnedSize, hostData);
        }
        if(status == noErr && returnedSize > requestedSize) {
            return kAudio_ParamError;
        }
        if(!WriteGuestU32(guestSize, returnedSize)) {
            return kAudio_ParamError;
        }
        if(status == noErr && returnedSize &&
           !WriteGuestBytes(guestData, returnedSize, bytes.data())) {
            return kAudio_ParamError;
        }
        return status;
    } catch(const std::bad_alloc &) {
        return kAudio_MemFullError;
    }
}

OSStatus DispatchAudioConverterSetProperty(
        const LC32AudioToolboxCall &call) {
    if(!RequireSlots(call, 4)) return kAudio_ParamError;
    const AudioConverterPropertyID property = SlotU32(call, 1);
    if(!IsRawAudioConverterProperty(property)) {
        return kAudioConverterErr_PropertyNotSupported;
    }
    auto entry = FindAudioConverter(SlotU32(call, 0));
    if(!entry) return kAudio_ParamError;
    if(ActiveAudioConverterFillScope::Contains(entry.get())) {
        return kAudio_ParamError;
    }

    const u32 byteCount = SlotU32(call, 2);
    const u32 guestData = SlotU32(call, 3);
    if(byteCount > kMaximumPropertyBytes ||
       (byteCount && (!guestData ||
        static_cast<uint64_t>(guestData) + byteCount >
            static_cast<uint64_t>(UINT32_MAX) + 1))) {
        return kAudio_ParamError;
    }

    try {
        std::vector<uint8_t> bytes(byteCount);
        if(byteCount && !ReadGuestBytes(guestData, byteCount, bytes.data())) {
            return kAudio_ParamError;
        }
        AudioStreamBasicDescription asbd = {};
        const bool isASBD =
            (property == kAudioConverterCurrentInputStreamDescription ||
             property == kAudioConverterCurrentOutputStreamDescription) &&
            byteCount == sizeof(AudioStreamBasicDescription);
        if(isASBD) {
            memcpy(&asbd, bytes.data(), sizeof(asbd));
            asbd.mReserved = 0;
            memcpy(bytes.data(), &asbd, sizeof(asbd));
        }
        uint8_t emptyData = 0;
        const void *hostData = byteCount
            ? bytes.data() : (guestData ? &emptyData : nullptr);
        OSStatus status;
        {
            std::lock_guard<std::mutex> lock(entry->mutex);
            if(!entry->converter) return kAudio_ParamError;
            AudioToolboxGuestHostCallQuiescence quiescence;
            status = AudioConverterSetProperty(
                entry->converter, property, byteCount, hostData);
            if(status == noErr &&
               property == kAudioConverterCurrentInputStreamDescription &&
               isASBD) {
                entry->sourceNeedsPacketDescriptions =
                    asbd.mBytesPerPacket == 0 || asbd.mFramesPerPacket == 0;
            }
        }
        return status;
    } catch(const std::bad_alloc &) {
        return kAudio_MemFullError;
    }
}

bool IsRawAudioFormatProperty(AudioFormatPropertyID property) {
    switch(property) {
        case kAudioFormatProperty_FormatInfo:
        case kAudioFormatProperty_EncodeFormatIDs:
        case kAudioFormatProperty_DecodeFormatIDs:
        case kAudioFormatProperty_FormatIsVBR:
        case kAudioFormatProperty_FormatIsExternallyFramed:
        case kAudioFormatProperty_FormatEmploysDependentPackets:
        case kAudioFormatProperty_FormatIsEncrypted:
        case kAudioFormatProperty_Encoders:
        case kAudioFormatProperty_Decoders:
        case kAudioFormatProperty_AvailableEncodeBitRates:
        case kAudioFormatProperty_AvailableEncodeSampleRates:
        case kAudioFormatProperty_AvailableEncodeChannelLayoutTags:
        case kAudioFormatProperty_AvailableEncodeNumberChannels:
        case kAudioFormatProperty_AvailableDecodeNumberChannels:
        case kAudioFormatProperty_ASBDFromESDS:
        case kAudioFormatProperty_ChannelLayoutFromESDS:
        case kAudioFormatProperty_ASBDFromMPEGPacket:
        case kAudioFormatProperty_BitmapForLayoutTag:
        case kAudioFormatProperty_NumberOfChannelsForLayout:
        case kAudioFormatProperty_ChannelLayoutHash:
        case kAudioFormatProperty_ValidateChannelLayout:
        case kAudioFormatProperty_ChannelLayoutForTag:
        case kAudioFormatProperty_TagForChannelLayout:
        case kAudioFormatProperty_ChannelLayoutForBitmap:
        case kAudioFormatProperty_TagsForNumberOfChannels:
        case kAudioFormatProperty_ID3TagSize:
#if TARGET_OS_IPHONE
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        case kAudioFormatProperty_HardwareCodecCapabilities:
#pragma clang diagnostic pop
#endif
            return true;
        default:
            return false;
    }
}

bool IsAudioFormatASBDSpecifierProperty(AudioFormatPropertyID property) {
    switch(property) {
        case kAudioFormatProperty_FormatIsVBR:
        case kAudioFormatProperty_FormatIsExternallyFramed:
        case kAudioFormatProperty_FormatEmploysDependentPackets:
        case kAudioFormatProperty_AvailableEncodeChannelLayoutTags:
        case kAudioFormatProperty_AvailableEncodeNumberChannels:
        case kAudioFormatProperty_AvailableDecodeNumberChannels:
            return true;
        default:
            return false;
    }
}

OSStatus DispatchAudioFormatGetPropertyInfo(
        const LC32AudioToolboxCall &call) {
    static_assert(sizeof(AudioClassDescription) == 12);
    if(!RequireSlots(call, 4) || !SlotU32(call, 3)) {
        return kAudio_ParamError;
    }
    const AudioFormatPropertyID property = SlotU32(call, 0);
    if(!IsRawAudioFormatProperty(property)) {
        return kAudioFormatUnsupportedPropertyError;
    }

    const u32 specifierSize = SlotU32(call, 1);
    const u32 guestSpecifier = SlotU32(call, 2);
    const u32 guestOutSize = SlotU32(call, 3);
    if(specifierSize > kMaximumPropertyBytes ||
       (specifierSize && (!guestSpecifier ||
        static_cast<uint64_t>(guestSpecifier) + specifierSize >
            static_cast<uint64_t>(UINT32_MAX) + 1))) {
        return kAudio_ParamError;
    }

    try {
        std::vector<uint8_t> specifierBytes(specifierSize);
        if(specifierSize &&
           !ReadGuestBytes(guestSpecifier, specifierSize,
               specifierBytes.data())) {
            return kAudio_ParamError;
        }
        if(IsAudioFormatASBDSpecifierProperty(property) &&
           specifierSize == sizeof(AudioStreamBasicDescription)) {
            AudioStreamBasicDescription asbd = {};
            memcpy(&asbd, specifierBytes.data(), sizeof(asbd));
            asbd.mReserved = 0;
            memcpy(specifierBytes.data(), &asbd, sizeof(asbd));
        }
        uint8_t emptySpecifier = 0;
        const void *hostSpecifier = specifierSize
            ? specifierBytes.data()
            : (guestSpecifier ? &emptySpecifier : nullptr);
        UInt32 dataSize = 0;
        OSStatus status;
        {
            AudioToolboxGuestHostCallQuiescence quiescence;
            status = AudioFormatGetPropertyInfo(
                property, specifierSize, hostSpecifier, &dataSize);
        }
        if(status == noErr && !WriteGuestU32(guestOutSize, dataSize)) {
            return kAudio_ParamError;
        }
        return status;
    } catch(const std::bad_alloc &) {
        return kAudio_MemFullError;
    }
}

OSStatus DispatchAudioFormatGetProperty(
        const LC32AudioToolboxCall &call) {
    if(!RequireSlots(call, 5)) return kAudio_ParamError;
    const AudioFormatPropertyID property = SlotU32(call, 0);
    if(!IsRawAudioFormatProperty(property)) {
        return kAudioFormatUnsupportedPropertyError;
    }

    const u32 specifierSize = SlotU32(call, 1);
    const u32 guestSpecifier = SlotU32(call, 2);
    const u32 guestOutSize = SlotU32(call, 3);
    const u32 guestOutData = SlotU32(call, 4);
    if(specifierSize > kMaximumPropertyBytes ||
       (specifierSize && (!guestSpecifier ||
        static_cast<uint64_t>(guestSpecifier) + specifierSize >
            static_cast<uint64_t>(UINT32_MAX) + 1))) {
        return kAudio_ParamError;
    }
    if(property != kAudioFormatProperty_ValidateChannelLayout &&
       !guestOutSize) {
        return kAudio_ParamError;
    }

    u32 requestedSize = 0;
    if(guestOutSize) {
        if(!ReadGuestU32(guestOutSize, requestedSize) ||
           requestedSize > kMaximumPropertyBytes ||
           (requestedSize && (!guestOutData ||
            static_cast<uint64_t>(guestOutData) + requestedSize >
                static_cast<uint64_t>(UINT32_MAX) + 1))) {
            return kAudio_ParamError;
        }
    }

    try {
        std::vector<uint8_t> specifierBytes(specifierSize);
        if(specifierSize &&
           !ReadGuestBytes(guestSpecifier, specifierSize,
               specifierBytes.data())) {
            return kAudio_ParamError;
        }
        if(IsAudioFormatASBDSpecifierProperty(property) &&
           specifierSize == sizeof(AudioStreamBasicDescription)) {
            AudioStreamBasicDescription asbd = {};
            memcpy(&asbd, specifierBytes.data(), sizeof(asbd));
            asbd.mReserved = 0;
            memcpy(specifierBytes.data(), &asbd, sizeof(asbd));
        }

        std::vector<uint8_t> outBytes(requestedSize);
        if(property == kAudioFormatProperty_FormatInfo && requestedSize) {
            if(!ReadGuestBytes(guestOutData, requestedSize, outBytes.data())) {
                return kAudio_ParamError;
            }
            if(requestedSize == sizeof(AudioStreamBasicDescription)) {
                AudioStreamBasicDescription asbd = {};
                memcpy(&asbd, outBytes.data(), sizeof(asbd));
                asbd.mReserved = 0;
                memcpy(outBytes.data(), &asbd, sizeof(asbd));
            }
        }

        uint8_t emptySpecifier = 0;
        uint8_t emptyOut = 0;
        const void *hostSpecifier = specifierSize
            ? specifierBytes.data()
            : (guestSpecifier ? &emptySpecifier : nullptr);
        void *hostOut = nullptr;
        if(guestOutSize) {
            hostOut = requestedSize
                ? outBytes.data() : (guestOutData ? &emptyOut : nullptr);
        }
        UInt32 returnedSize = requestedSize;
        OSStatus status;
        {
            AudioToolboxGuestHostCallQuiescence quiescence;
            status = AudioFormatGetProperty(
                property, specifierSize, hostSpecifier,
                guestOutSize ? &returnedSize : nullptr, hostOut);
        }
        if(guestOutSize) {
            if(status == noErr && returnedSize > requestedSize) {
                return kAudio_ParamError;
            }
            if(!WriteGuestU32(guestOutSize, returnedSize)) {
                return kAudio_ParamError;
            }
            if(status == noErr && returnedSize &&
               !WriteGuestBytes(guestOutData, returnedSize, outBytes.data())) {
                return kAudio_ParamError;
            }
        }
        return status;
    } catch(const std::bad_alloc &) {
        return kAudio_MemFullError;
    }
}

OSStatus DispatchAudioConverterConvertBuffer(
        const LC32AudioToolboxCall &call) {
    if(!RequireSlots(call, 5) || !SlotU32(call, 3)) {
        return kAudio_ParamError;
    }
    auto entry = FindAudioConverter(SlotU32(call, 0));
    if(!entry) return kAudio_ParamError;
    if(ActiveAudioConverterFillScope::Contains(entry.get())) {
        return kAudio_ParamError;
    }

    const u32 inputSize = SlotU32(call, 1);
    const u32 guestInput = SlotU32(call, 2);
    const u32 guestOutputSize = SlotU32(call, 3);
    const u32 guestOutput = SlotU32(call, 4);

    u32 outputCapacity = 0;
    if(!ReadGuestU32(guestOutputSize, outputCapacity) ||
       inputSize > kMaximumAudioBytes ||
       outputCapacity > kMaximumAudioBytes ||
       (inputSize && (!guestInput ||
        static_cast<uint64_t>(guestInput) + inputSize >
            static_cast<uint64_t>(UINT32_MAX) + 1)) ||
       (outputCapacity && (!guestOutput ||
        static_cast<uint64_t>(guestOutput) + outputCapacity >
            static_cast<uint64_t>(UINT32_MAX) + 1))) {
        return kAudio_ParamError;
    }

    try {
        std::vector<uint8_t> inputStorage(inputSize);
        if(inputSize && !ReadGuestBytes(guestInput, inputSize,
                inputStorage.data())) {
            return kAudio_ParamError;
        }
        std::vector<uint8_t> outputStorage(outputCapacity);
        uint8_t emptyInput = 0;
        uint8_t emptyOutput = 0;
        const void *hostInput = inputSize
            ? inputStorage.data() : (guestInput ? &emptyInput : nullptr);
        void *hostOutput = outputCapacity
            ? outputStorage.data() : (guestOutput ? &emptyOutput : nullptr);

        UInt32 outputSize = outputCapacity;
        OSStatus status;
        {
            std::lock_guard<std::mutex> lock(entry->mutex);
            if(!entry->converter) return kAudio_ParamError;
            AudioToolboxGuestHostCallQuiescence quiescence;
            status = AudioConverterConvertBuffer(
                entry->converter, inputSize, hostInput,
                &outputSize, hostOutput);
        }
        if(status == noErr && outputSize > outputCapacity) {
            return kAudio_ParamError;
        }
        if(outputSize <= outputCapacity &&
           !WriteGuestU32(guestOutputSize, outputSize)) {
            return kAudio_ParamError;
        }
        if(status == noErr && outputSize &&
           !WriteGuestBytes(guestOutput, outputSize, outputStorage.data())) {
            return kAudio_ParamError;
        }
        return status;
    } catch(const std::bad_alloc &) {
        return kAudio_MemFullError;
    }
}

OSStatus DispatchAudioConverterFillComplexBuffer(
        const LC32AudioToolboxCall &call) {
    if(!RequireSlots(call, 6) || !SlotU32(call, 1) ||
       !SlotU32(call, 3) || !SlotU32(call, 4)) {
        return kAudio_ParamError;
    }
    auto entry = FindAudioConverter(SlotU32(call, 0));
    if(!entry) return kAudio_ParamError;

    try {
        u32 requestedPackets = 0;
        u32 outputBufferCount = 0;
        if(!ReadGuestU32(SlotU32(call, 3), requestedPackets) ||
           !ReadGuestU32(SlotU32(call, 4), outputBufferCount) ||
           requestedPackets > kMaximumAudioBytes ||
           outputBufferCount == 0 ||
           outputBufferCount > kMaximumAudioBuffers ||
           (SlotU32(call, 5) && requestedPackets >
                kMaximumAudioBytes /
                    sizeof(AudioStreamPacketDescription))) {
            return kAudio_ParamError;
        }

        const uint64_t guestBuffersAddress =
            static_cast<uint64_t>(SlotU32(call, 4)) + sizeof(u32);
        const size_t guestBuffersBytes =
            static_cast<size_t>(outputBufferCount) *
                sizeof(GuestAudioBuffer);
        if(guestBuffersAddress > UINT32_MAX ||
           guestBuffersAddress + guestBuffersBytes >
                static_cast<uint64_t>(UINT32_MAX) + 1) {
            return kAudio_ParamError;
        }
        std::vector<GuestAudioBuffer> guestBuffers(outputBufferCount);
        if(!ReadGuestBytes(static_cast<u32>(guestBuffersAddress),
                guestBuffersBytes, guestBuffers.data())) {
            return kAudio_ParamError;
        }

        size_t totalAudioBytes = 0;
        std::vector<std::vector<uint8_t>> outputStorage(
            outputBufferCount);
        const size_t hostListSize = offsetof(AudioBufferList, mBuffers) +
            static_cast<size_t>(outputBufferCount) * sizeof(AudioBuffer);
        auto hostListStorage = std::make_unique<uint8_t[]>(hostListSize);
        memset(hostListStorage.get(), 0, hostListSize);
        AudioBufferList *hostList =
            reinterpret_cast<AudioBufferList *>(hostListStorage.get());
        hostList->mNumberBuffers = outputBufferCount;
        for(u32 index = 0; index < outputBufferCount; ++index) {
            const GuestAudioBuffer &guest = guestBuffers[index];
            if(guest.byteSize > kMaximumAudioBytes - totalAudioBytes ||
               (guest.byteSize && (!guest.data ||
                static_cast<uint64_t>(guest.data) + guest.byteSize >
                    static_cast<uint64_t>(UINT32_MAX) + 1))) {
                return kAudio_ParamError;
            }
            totalAudioBytes += guest.byteSize;
            outputStorage[index].resize(guest.byteSize);
            hostList->mBuffers[index].mNumberChannels = guest.channels;
            hostList->mBuffers[index].mDataByteSize = guest.byteSize;
            hostList->mBuffers[index].mData = guest.byteSize
                ? outputStorage[index].data() : nullptr;
        }

        std::vector<AudioStreamPacketDescription> packetDescriptions;
        if(SlotU32(call, 5)) packetDescriptions.resize(requestedPackets);

        GuestAudioConverterCallbackStorage callbackStorage;
        if(!callbackStorage) return kAudio_MemFullError;
        AudioConverterInputContext inputContext = {
            .guestConverter = SlotU32(call, 0),
            .guestCallback = SlotU32(call, 1),
            .guestUserData = SlotU32(call, 2),
            .storage = &callbackStorage,
            .audioStorage = &entry->callbackAudioStorage,
            .packetDescriptions =
                &entry->callbackPacketDescriptions,
            .sourceNeedsPacketDescriptions = false,
        };

        UInt32 returnedPackets = requestedPackets;
        OSStatus status;
        {
            std::lock_guard<std::mutex> lock(entry->mutex);
            if(!entry->converter) return kAudio_ParamError;
            inputContext.sourceNeedsPacketDescriptions =
                entry->sourceNeedsPacketDescriptions;
            entry->pendingReset = false;
            {
                ActiveAudioConverterFillScope activeFill(entry.get());
                AudioToolboxGuestHostCallQuiescence quiescence;
                status = AudioConverterFillComplexBuffer(
                    entry->converter, AudioConverterInputCallbackBridge,
                    &inputContext, &returnedPackets, hostList,
                    packetDescriptions.empty()
                        ? nullptr : packetDescriptions.data());
            }
            if(entry->pendingReset && entry->converter) {
                entry->pendingReset = false;
                OSStatus resetStatus;
                {
                    AudioToolboxGuestHostCallQuiescence quiescence;
                    resetStatus = AudioConverterReset(entry->converter);
                }
                if(resetStatus == noErr) {
                    entry->callbackAudioStorage.clear();
                    entry->callbackPacketDescriptions.clear();
                } else if(status == noErr) {
                    status = resetStatus;
                }
            }
        }

        const u32 returnedBufferCount = hostList->mNumberBuffers;
        if(returnedPackets > requestedPackets ||
           returnedBufferCount > outputBufferCount ||
           !WriteGuestU32(SlotU32(call, 3), returnedPackets) ||
           !WriteGuestU32(SlotU32(call, 4), returnedBufferCount)) {
            return kAudio_ParamError;
        }
        for(u32 index = 0; index < returnedBufferCount; ++index) {
            const AudioBuffer &host = hostList->mBuffers[index];
            if(host.mDataByteSize > guestBuffers[index].byteSize ||
               (host.mDataByteSize && !host.mData)) {
                return kAudio_ParamError;
            }
            const u32 guestBufferAddress = static_cast<u32>(
                guestBuffersAddress +
                    static_cast<uint64_t>(index) *
                        sizeof(GuestAudioBuffer));
            if(!WriteGuestU32(guestBufferAddress +
                    offsetof(GuestAudioBuffer, channels),
                    host.mNumberChannels) ||
               !WriteGuestU32(guestBufferAddress +
                    offsetof(GuestAudioBuffer, byteSize),
                    host.mDataByteSize) ||
               (host.mDataByteSize && !WriteGuestBytes(
                    guestBuffers[index].data, host.mDataByteSize,
                    host.mData))) {
                return kAudio_ParamError;
            }
        }
        if(!packetDescriptions.empty() && returnedPackets &&
           !WriteGuestBytes(SlotU32(call, 5),
                static_cast<size_t>(returnedPackets) *
                    sizeof(AudioStreamPacketDescription),
                packetDescriptions.data())) {
            return kAudio_ParamError;
        }
        return status;
    } catch(const std::bad_alloc &) {
        return kAudio_MemFullError;
    } catch(...) {
        return kAudio_ParamError;
    }
}

OSStatus PublishExtAudioFile(ExtAudioFileRef file, u32 guestOutFile) {
    const u32 token = InsertExtAudioFile(file);
    if(token && WriteGuestU32(guestOutFile, token)) return noErr;

    auto entry = token ? TakeExtAudioFile(token) : nullptr;
    if(entry) {
        std::lock_guard<std::mutex> lock(entry->mutex);
        if(entry->file) {
            AudioToolboxGuestHostCallQuiescence quiescence;
            ExtAudioFileDispose(entry->file);
            entry->file = nullptr;
        }
    } else if(file) {
        AudioToolboxGuestHostCallQuiescence quiescence;
        ExtAudioFileDispose(file);
    }
    return kAudio_ParamError;
}

OSStatus PublishAudioFile(
        AudioFileID file, u32 guestOutAudioFile,
        std::unique_ptr<AudioFileCallbackContext> callbackContext = {}) {
    const u32 token = InsertAudioFile(file, std::move(callbackContext));
    if(token && WriteGuestU32(guestOutAudioFile, token)) return noErr;

    auto entry = token ? TakeAudioFile(token) : nullptr;
    if(entry) {
        std::lock_guard<std::mutex> lock(entry->mutex);
        if(entry->file) {
            AudioFileClose(entry->file);
            entry->file = nullptr;
        }
    } else if(file) {
        AudioFileClose(file);
    }
    return kAudio_ParamError;
}

// armv7 packs SInt64 and double at 4-byte alignment:
// AudioFramePacketTranslation is 20 bytes there (24 natively), and
// AudioFormatListItem is 44 bytes there (48 natively).
constexpr u32 kGuestFramePacketTranslationSize = 20;
constexpr u32 kGuestFormatListItemSize = 44;
static_assert(sizeof(AudioFramePacketTranslation) == 24);
static_assert(sizeof(AudioBytePacketTranslation) == 24);
static_assert(sizeof(AudioPacketRollDistanceTranslation) == 16);
static_assert(sizeof(AudioFormatListItem) == 48);
static_assert(offsetof(AudioFormatListItem, mChannelLayoutTag) == 40);

bool IsFramePacketTranslationProperty(AudioFilePropertyID property) {
    return property == kAudioFilePropertyFrameToPacket ||
        property == kAudioFilePropertyPacketToFrame;
}

// Translation properties are in/out: the caller fills in the source field.
bool IsAudioFileTranslationProperty(AudioFilePropertyID property) {
    return IsFramePacketTranslationProperty(property) ||
        property == kAudioFilePropertyByteToPacket ||
        property == kAudioFilePropertyPacketToByte ||
        property == kAudioFilePropertyPacketToRollDistance;
}

OSStatus DispatchAudioFileFramePacketTranslation(
        const LC32AudioToolboxCall &call,
        const std::shared_ptr<AudioFileEntry> &entry) {
    u32 requestedSize = 0;
    if(!ReadGuestU32(SlotU32(call, 2), requestedSize))
        return kAudio_ParamError;
    if(requestedSize != kGuestFramePacketTranslationSize || !SlotU32(call, 3))
        return kAudioFileBadPropertySizeError;
    u32 guest[5] = {};
    if(!ReadGuestBytes(SlotU32(call, 3), sizeof(guest), guest))
        return kAudio_ParamError;
    AudioFramePacketTranslation translation = {};
    memcpy(&translation.mFrame, &guest[0], sizeof(translation.mFrame));
    memcpy(&translation.mPacket, &guest[2], sizeof(translation.mPacket));
    translation.mFrameOffsetInPacket = guest[4];
    UInt32 size = sizeof(translation);
    OSStatus status;
    {
        std::lock_guard<std::mutex> lock(entry->mutex);
        if(!entry->file) return kAudio_ParamError;
        status = AudioFileGetProperty(entry->file, SlotU32(call, 1),
            &size, &translation);
    }
    if(status != noErr) return status;
    memcpy(&guest[0], &translation.mFrame, sizeof(translation.mFrame));
    memcpy(&guest[2], &translation.mPacket, sizeof(translation.mPacket));
    guest[4] = translation.mFrameOffsetInPacket;
    if(!WriteGuestBytes(SlotU32(call, 3), sizeof(guest), guest))
        return kAudio_ParamError;
    return noErr;
}

OSStatus DispatchAudioFileFormatList(
        const LC32AudioToolboxCall &call,
        const std::shared_ptr<AudioFileEntry> &entry) {
    u32 requestedSize = 0;
    if(!ReadGuestU32(SlotU32(call, 2), requestedSize) ||
       requestedSize > kMaximumPropertyBytes ||
       !SlotU32(call, 3) ||
       uint64_t{SlotU32(call, 3)} + requestedSize > uint64_t{UINT32_MAX} + 1) {
        return kAudio_ParamError;
    }
    const u32 requestedCount = requestedSize / kGuestFormatListItemSize;

    UInt32 infoSize = 0;
    u32 maxNativeSize = 0;
    UInt32 returnedSize = 0;
    std::vector<uint8_t> bytes;
    OSStatus status;
    {
        std::lock_guard<std::mutex> lock(entry->mutex);
        if(!entry->file) return kAudio_ParamError;
        status = AudioFileGetPropertyInfo(entry->file,
            kAudioFilePropertyFormatList, &infoSize, nullptr);
        if(status != noErr) return status;
        if(infoSize % sizeof(AudioFormatListItem))
            return kAudioFileBadPropertySizeError;
        if(infoSize > kMaximumPropertyBytes) return kAudio_ParamError;
        if(infoSize && requestedCount == 0)
            return kAudioFileBadPropertySizeError;
        maxNativeSize = static_cast<u32>(std::min<uint64_t>(
            uint64_t{requestedCount} * sizeof(AudioFormatListItem), infoSize));
        bytes.resize(maxNativeSize ? maxNativeSize : 1);
        returnedSize = maxNativeSize;
        status = AudioFileGetProperty(entry->file,
            kAudioFilePropertyFormatList, &returnedSize, bytes.data());
    }
    if(status != noErr) return status;
    if(returnedSize > maxNativeSize ||
       returnedSize % sizeof(AudioFormatListItem)) {
        return kAudioFileBadPropertySizeError;
    }
    const u32 guestSize = (returnedSize /
        static_cast<u32>(sizeof(AudioFormatListItem))) *
        kGuestFormatListItemSize;
    if(!WriteGuestU32(SlotU32(call, 2), guestSize)) return kAudio_ParamError;
    for(u32 source = 0, dest = 0; source < returnedSize;
        source += sizeof(AudioFormatListItem),
        dest += kGuestFormatListItemSize) {
        if(!WriteGuestBytes(SlotU32(call, 3) + dest,
                kGuestFormatListItemSize, bytes.data() + source)) {
            return kAudio_ParamError;
        }
    }
    return noErr;
}

OSStatus DispatchAudioFileGetPropertyInfo(
        const LC32AudioToolboxCall &call) {
    if(!RequireSlots(call, 4)) return kAudio_ParamError;
    auto entry = FindAudioFile(SlotU32(call, 0));
    if(!entry) return kAudio_ParamError;

    const AudioFilePropertyID property = SlotU32(call, 1);
    UInt32 dataSize = 0;
    UInt32 isWritable = 0;
    OSStatus status;
    {
        std::lock_guard<std::mutex> lock(entry->mutex);
        if(!entry->file) return kAudio_ParamError;
        status = AudioFileGetPropertyInfo(entry->file, property,
            &dataSize, &isWritable);
    }
    // Modern AudioFileObject::GetPropertyInfo converts a 0-byte channel layout
    // (MP4/M4A without a 'chan' box) into kAudioFileBadPropertySizeError
    // ('!siz') because size < sizeof(AudioChannelLayout header). Legacy iOS
    // returned noErr with size 0, and Wwise's CAkSrcAAC aborts AAC decoding
    // whenever this query returns an error, silencing all music.
    if(property == kAudioFilePropertyChannelLayout &&
       status == kAudioFileBadPropertySizeError && dataSize == 0) {
        status = noErr;
    }
    if(status != noErr) return status;
    if(IsFramePacketTranslationProperty(property)) {
        dataSize = kGuestFramePacketTranslationSize;
    } else if(property == kAudioFilePropertyFormatList) {
        if(dataSize % sizeof(AudioFormatListItem))
            return kAudioFileBadPropertySizeError;
        dataSize = (dataSize / static_cast<u32>(sizeof(AudioFormatListItem))) *
            kGuestFormatListItemSize;
    }
    if((SlotU32(call, 2) &&
            !WriteGuestU32(SlotU32(call, 2), dataSize)) ||
       (SlotU32(call, 3) &&
            !WriteGuestU32(SlotU32(call, 3), isWritable))) {
        return kAudio_ParamError;
    }
    return noErr;
}

OSStatus DispatchAudioFileGetProperty(
        const LC32AudioToolboxCall &call) {
    if(!RequireSlots(call, 4)) return kAudio_ParamError;
    auto entry = FindAudioFile(SlotU32(call, 0));
    if(!entry) return kAudio_ParamError;
    if(IsFramePacketTranslationProperty(SlotU32(call, 1)))
        return DispatchAudioFileFramePacketTranslation(call, entry);
    if(SlotU32(call, 1) == kAudioFilePropertyFormatList)
        return DispatchAudioFileFormatList(call, entry);

    u32 requestedSize = 0;
    if(!ReadGuestU32(SlotU32(call, 2), requestedSize) ||
       requestedSize > kMaximumPropertyBytes ||
       (requestedSize && !SlotU32(call, 3))) {
        return kAudio_ParamError;
    }

    std::vector<uint8_t> bytes(requestedSize ? requestedSize : 1);
    if(IsAudioFileTranslationProperty(SlotU32(call, 1)) && requestedSize &&
       !ReadGuestBytes(SlotU32(call, 3), requestedSize, bytes.data()))
        return kAudio_ParamError;
    UInt32 returnedSize = requestedSize;
    OSStatus status;
    {
        std::lock_guard<std::mutex> lock(entry->mutex);
        if(!entry->file) return kAudio_ParamError;
        status = AudioFileGetProperty(entry->file, SlotU32(call, 1),
            &returnedSize, requestedSize ? bytes.data() : nullptr);
    }

    if(!WriteGuestU32(SlotU32(call, 2), returnedSize))
        return kAudio_ParamError;
    if(status == noErr && returnedSize) {
        if(returnedSize > requestedSize ||
           Dynarmic_mem_1write(SlotU32(call, 3), returnedSize,
               reinterpret_cast<char *>(bytes.data())) != 0) {
            return kAudio_ParamError;
        }
    }
    return status;
}

/* Chunks and atoms outside the audio data ('smpl' loop points in a WAV).
 * The payload is raw file bytes, so it needs no 32-bit translation. */
OSStatus DispatchAudioFileCountUserData(
        const LC32AudioToolboxCall &call) {
    if(!RequireSlots(call, 3)) return kAudio_ParamError;
    auto entry = FindAudioFile(SlotU32(call, 0));
    if(!entry) return kAudio_ParamError;
    UInt32 count = 0;
    OSStatus status;
    {
        std::lock_guard<std::mutex> lock(entry->mutex);
        if(!entry->file) return kAudio_ParamError;
        status = AudioFileCountUserData(entry->file, SlotU32(call, 1), &count);
    }
    if(status != noErr) return status;
    return WriteGuestU32(SlotU32(call, 2), count) ? noErr : kAudio_ParamError;
}

OSStatus DispatchAudioFileGetUserDataSize(
        const LC32AudioToolboxCall &call) {
    if(!RequireSlots(call, 4)) return kAudio_ParamError;
    auto entry = FindAudioFile(SlotU32(call, 0));
    if(!entry) return kAudio_ParamError;
    UInt32 size = 0;
    OSStatus status;
    {
        std::lock_guard<std::mutex> lock(entry->mutex);
        if(!entry->file) return kAudio_ParamError;
        status = AudioFileGetUserDataSize(entry->file, SlotU32(call, 1),
            SlotU32(call, 2), &size);
    }
    if(status != noErr) return status;
    return WriteGuestU32(SlotU32(call, 3), size) ? noErr : kAudio_ParamError;
}

OSStatus DispatchAudioFileGetUserData(
        const LC32AudioToolboxCall &call) {
    if(!RequireSlots(call, 5)) return kAudio_ParamError;
    auto entry = FindAudioFile(SlotU32(call, 0));
    if(!entry) return kAudio_ParamError;

    u32 requestedSize = 0;
    if(!ReadGuestU32(SlotU32(call, 3), requestedSize) ||
       (requestedSize && !SlotU32(call, 4))) {
        return kAudio_ParamError;
    }
    std::vector<uint8_t> bytes;
    UInt32 capacity = 0;
    UInt32 returnedSize = 0;
    OSStatus status;
    {
        std::lock_guard<std::mutex> lock(entry->mutex);
        if(!entry->file) return kAudio_ParamError;
        // The guest's size is only its buffer's capacity; stage no more than
        // the chunk holds.
        UInt32 chunkSize = 0;
        status = AudioFileGetUserDataSize(entry->file, SlotU32(call, 1),
            SlotU32(call, 2), &chunkSize);
        if(status != noErr) return status;
        capacity = std::min<UInt32>(requestedSize, chunkSize);
        if(capacity > kMaximumAudioBytes) return kAudio_ParamError;
        bytes.resize(capacity ? capacity : 1);
        returnedSize = capacity;
        status = AudioFileGetUserData(entry->file, SlotU32(call, 1),
            SlotU32(call, 2), &returnedSize, bytes.data());
    }
    if(status != noErr) return status;
    if(returnedSize > capacity ||
       !WriteGuestU32(SlotU32(call, 3), returnedSize) ||
       (returnedSize && !WriteGuestBytes(SlotU32(call, 4), returnedSize,
           bytes.data()))) {
        return kAudio_ParamError;
    }
    return noErr;
}

OSStatus DispatchAudioFileReadBytes(
        const LC32AudioToolboxCall &call) {
    if(!RequireSlots(call, 5)) return kAudio_ParamError;
    auto entry = FindAudioFile(SlotU32(call, 0));
    if(!entry) return kAudio_ParamError;

    u32 requestedBytes = 0;
    if(!ReadGuestU32(SlotU32(call, 3), requestedBytes) ||
       requestedBytes > kMaximumAudioBytes ||
       (requestedBytes && !SlotU32(call, 4))) {
        return kAudio_ParamError;
    }

    std::vector<uint8_t> bytes(requestedBytes ? requestedBytes : 1);
    UInt32 returnedBytes = requestedBytes;
    OSStatus status;
    {
        std::lock_guard<std::mutex> lock(entry->mutex);
        if(!entry->file) return kAudio_ParamError;
        status = AudioFileReadBytes(entry->file,
            static_cast<Boolean>(SlotU32(call, 1)),
            static_cast<SInt64>(call.slots[2]), &returnedBytes,
            requestedBytes ? bytes.data() : nullptr);
    }

    if(!WriteGuestU32(SlotU32(call, 3), returnedBytes))
        return kAudio_ParamError;
    if(status == noErr && returnedBytes) {
        if(returnedBytes > requestedBytes ||
           Dynarmic_mem_1write(SlotU32(call, 4), returnedBytes,
               reinterpret_cast<char *>(bytes.data())) != 0) {
            return kAudio_ParamError;
        }
    }
    return status;
}

OSStatus AudioFilePacketSizeUpperBound(
        const std::shared_ptr<AudioFileEntry> &entry,
        UInt32 &packetSize) {
    UInt32 propertySize = sizeof(packetSize);
    OSStatus status = AudioFileGetProperty(entry->file,
        kAudioFilePropertyPacketSizeUpperBound, &propertySize, &packetSize);
    if(status == noErr && propertySize == sizeof(packetSize)) return noErr;

    packetSize = 0;
    propertySize = sizeof(packetSize);
    status = AudioFileGetProperty(entry->file,
        kAudioFilePropertyMaximumPacketSize, &propertySize, &packetSize);
    if(status == noErr && propertySize != sizeof(packetSize))
        return kAudio_ParamError;
    return status;
}

OSStatus DispatchAudioFileReadPackets(
        const LC32AudioToolboxCall &call) {
    if(!RequireSlots(call, 7) || !SlotU32(call, 2) ||
       !SlotU32(call, 5)) return kAudio_ParamError;
    auto entry = FindAudioFile(SlotU32(call, 0));
    if(!entry) return kAudio_ParamError;

    u32 requestedPackets = 0;
    if(!ReadGuestU32(SlotU32(call, 5), requestedPackets))
        return kAudio_ParamError;

    UInt32 packetSize = 0;
    bool returnsPacketDescriptions = false;
    OSStatus status;
    {
        std::lock_guard<std::mutex> lock(entry->mutex);
        if(!entry->file) return kAudio_ParamError;
        status = AudioFilePacketSizeUpperBound(entry, packetSize);
        if(status == noErr && SlotU32(call, 3)) {
            AudioStreamBasicDescription format = {};
            UInt32 formatSize = sizeof(format);
            status = AudioFileGetProperty(entry->file,
                kAudioFilePropertyDataFormat, &formatSize, &format);
            if(status == noErr && formatSize != sizeof(format))
                status = kAudio_ParamError;
            returnsPacketDescriptions = status == noErr &&
                format.mBytesPerPacket == 0;
        }
    }
    if(status != noErr) return status;
    if(requestedPackets && packetSize == 0) return kAudio_ParamError;
    if(packetSize && requestedPackets > kMaximumAudioBytes / packetSize)
        return kAudio_ParamError;
    const size_t bufferCapacity =
        static_cast<size_t>(packetSize) * requestedPackets;
    if(bufferCapacity && !SlotU32(call, 6)) return kAudio_ParamError;

    std::vector<uint8_t> bytes(bufferCapacity ? bufferCapacity : 1);
    std::vector<AudioStreamPacketDescription> packetDescriptions;
    if(returnsPacketDescriptions) {
        if(requestedPackets >
            kMaximumAudioBytes / sizeof(AudioStreamPacketDescription)) {
            return kAudio_ParamError;
        }
        packetDescriptions.resize(requestedPackets);
    }

    UInt32 returnedBytes = 0;
    UInt32 returnedPackets = requestedPackets;
    {
        std::lock_guard<std::mutex> lock(entry->mutex);
        if(!entry->file) return kAudio_ParamError;
        status = AudioFileReadPackets(entry->file,
            static_cast<Boolean>(SlotU32(call, 1)), &returnedBytes,
            packetDescriptions.empty() ? nullptr : packetDescriptions.data(),
            static_cast<SInt64>(call.slots[4]), &returnedPackets,
            bufferCapacity ? bytes.data() : nullptr);
    }

    if(returnedBytes > bufferCapacity || returnedPackets > requestedPackets ||
       !WriteGuestU32(SlotU32(call, 2), returnedBytes) ||
       !WriteGuestU32(SlotU32(call, 5), returnedPackets)) {
        return kAudio_ParamError;
    }
    if(returnedBytes && Dynarmic_mem_1write(SlotU32(call, 6), returnedBytes,
            reinterpret_cast<char *>(bytes.data())) != 0) {
        return kAudio_ParamError;
    }
    if(!packetDescriptions.empty() && returnedPackets) {
        const size_t descriptorBytes = static_cast<size_t>(returnedPackets) *
            sizeof(GuestAudioStreamPacketDescription);
        if(Dynarmic_mem_1write(SlotU32(call, 3), descriptorBytes,
                reinterpret_cast<char *>(packetDescriptions.data())) != 0) {
            return kAudio_ParamError;
        }
    }
    return status;
}

OSStatus DispatchAudioFileReadPacketData(
        const LC32AudioToolboxCall &call) {
    if(!RequireSlots(call, 7) || !SlotU32(call, 2) ||
       !SlotU32(call, 5)) {
        return kAudio_ParamError;
    }
    auto entry = FindAudioFile(SlotU32(call, 0));
    if(!entry) return kAudio_ParamError;

    u32 requestedBytes = 0;
    u32 requestedPackets = 0;
    if(!ReadGuestU32(SlotU32(call, 2), requestedBytes) ||
       !ReadGuestU32(SlotU32(call, 5), requestedPackets) ||
       requestedBytes > kMaximumAudioBytes ||
       (requestedBytes && !SlotU32(call, 6)) ||
       (SlotU32(call, 3) && requestedPackets >
            kMaximumAudioBytes /
                sizeof(AudioStreamPacketDescription))) {
        return kAudio_ParamError;
    }

    std::vector<uint8_t> bytes(requestedBytes ? requestedBytes : 1);
    std::vector<AudioStreamPacketDescription> packetDescriptions;
    if(SlotU32(call, 3)) packetDescriptions.resize(requestedPackets);

    UInt32 returnedBytes = requestedBytes;
    UInt32 returnedPackets = requestedPackets;
    OSStatus status;
    {
        std::lock_guard<std::mutex> lock(entry->mutex);
        if(!entry->file) return kAudio_ParamError;
        status = AudioFileReadPacketData(entry->file,
            static_cast<Boolean>(SlotU32(call, 1)), &returnedBytes,
            packetDescriptions.empty() ? nullptr : packetDescriptions.data(),
            static_cast<SInt64>(call.slots[4]), &returnedPackets,
            requestedBytes ? bytes.data() : nullptr);
    }

    if(returnedBytes > requestedBytes ||
       returnedPackets > requestedPackets ||
       !WriteGuestU32(SlotU32(call, 2), returnedBytes) ||
       !WriteGuestU32(SlotU32(call, 5), returnedPackets) ||
       (returnedBytes && !WriteGuestBytes(
            SlotU32(call, 6), returnedBytes, bytes.data()))) {
        return kAudio_ParamError;
    }
    if(!packetDescriptions.empty() && returnedPackets) {
        const size_t descriptorBytes =
            static_cast<size_t>(returnedPackets) *
                sizeof(GuestAudioStreamPacketDescription);
        if(!WriteGuestBytes(SlotU32(call, 3), descriptorBytes,
                packetDescriptions.data())) {
            return kAudio_ParamError;
        }
    }
    return status;
}

OSStatus DispatchAudioFileWriteBytes(
        const LC32AudioToolboxCall &call) {
    if(!RequireSlots(call, 5) || !SlotU32(call, 3))
        return kAudio_ParamError;
    auto entry = FindAudioFile(SlotU32(call, 0));
    if(!entry) return kAudio_ParamError;

    u32 requestedBytes = 0;
    if(!ReadGuestU32(SlotU32(call, 3), requestedBytes) ||
       requestedBytes > kMaximumAudioBytes ||
       (requestedBytes && !SlotU32(call, 4))) {
        return kAudio_ParamError;
    }
    std::vector<uint8_t> bytes(requestedBytes);
    if(requestedBytes && Dynarmic_mem_1read(SlotU32(call, 4),
            requestedBytes, reinterpret_cast<char *>(bytes.data())) != 0) {
        return kAudio_ParamError;
    }

    UInt32 writtenBytes = requestedBytes;
    OSStatus status;
    {
        std::lock_guard<std::mutex> lock(entry->mutex);
        if(!entry->file) return kAudio_ParamError;
        status = AudioFileWriteBytes(entry->file,
            static_cast<Boolean>(SlotU32(call, 1)),
            static_cast<SInt64>(call.slots[2]), &writtenBytes,
            requestedBytes ? bytes.data() : nullptr);
    }
    if(writtenBytes > requestedBytes ||
       !WriteGuestU32(SlotU32(call, 3), writtenBytes)) {
        return kAudio_ParamError;
    }
    return status;
}

OSStatus DispatchAudioFileWritePackets(
        const LC32AudioToolboxCall &call) {
    if(!RequireSlots(call, 7) || !SlotU32(call, 5))
        return kAudio_ParamError;
    auto entry = FindAudioFile(SlotU32(call, 0));
    if(!entry) return kAudio_ParamError;

    const u32 byteCount = SlotU32(call, 2);
    const u32 descriptionAddress = SlotU32(call, 3);
    u32 requestedPackets = 0;
    if(!ReadGuestU32(SlotU32(call, 5), requestedPackets) ||
       byteCount > kMaximumAudioBytes ||
       (byteCount && !SlotU32(call, 6)) ||
       (descriptionAddress && requestedPackets >
            kMaximumAudioBytes /
                sizeof(GuestAudioStreamPacketDescription))) {
        return kAudio_ParamError;
    }

    /* Native AudioFile distinguishes a null pointer from an empty non-null
     * one, so keep a placeholder element when the guest passed a pointer. */
    std::vector<uint8_t> bytes(byteCount ? byteCount : 1);
    if(byteCount && !ReadGuestBytes(SlotU32(call, 6), byteCount,
            bytes.data())) {
        return kAudio_ParamError;
    }
    std::vector<AudioStreamPacketDescription> packetDescriptions;
    if(descriptionAddress) {
        packetDescriptions.resize(requestedPackets ? requestedPackets : 1);
        if(!ReadGuestBytes(descriptionAddress,
                static_cast<size_t>(requestedPackets) *
                    sizeof(GuestAudioStreamPacketDescription),
                packetDescriptions.data())) {
            return kAudio_ParamError;
        }
        /* Offsets index the copied buffer; keep every packet inside it. */
        for(u32 index = 0; index < requestedPackets; ++index) {
            const AudioStreamPacketDescription &description =
                packetDescriptions[index];
            if(description.mStartOffset < 0 ||
               static_cast<uint64_t>(description.mStartOffset) > byteCount ||
               description.mDataByteSize >
                   byteCount - static_cast<u32>(description.mStartOffset)) {
                return kAudio_ParamError;
            }
        }
    }

    UInt32 writtenPackets = requestedPackets;
    OSStatus status;
    {
        std::lock_guard<std::mutex> lock(entry->mutex);
        if(!entry->file) return kAudio_ParamError;
        status = AudioFileWritePackets(entry->file,
            static_cast<Boolean>(SlotU32(call, 1)), byteCount,
            descriptionAddress ? packetDescriptions.data() : nullptr,
            static_cast<SInt64>(call.slots[4]), &writtenPackets,
            SlotU32(call, 6) ? bytes.data() : nullptr);
    }
    if(writtenPackets > requestedPackets ||
       !WriteGuestU32(SlotU32(call, 5), writtenPackets)) {
        return kAudio_ParamError;
    }
    return status;
}

OSStatus DispatchExtAudioFileGetProperty(
        const LC32AudioToolboxCall &call) {
    if(!RequireSlots(call, 4)) return kAudio_ParamError;
    if(!IsRawExtAudioFileProperty(SlotU32(call, 1)))
        return kExtAudioFileError_InvalidProperty;
    auto entry = FindExtAudioFile(SlotU32(call, 0));
    if(!entry) return kAudio_ParamError;

    u32 requestedSize = 0;
    if(!ReadGuestU32(SlotU32(call, 2), requestedSize) ||
       requestedSize > kMaximumPropertyBytes ||
       (requestedSize && !SlotU32(call, 3))) {
        return kAudio_ParamError;
    }
    std::vector<uint8_t> bytes(requestedSize ? requestedSize : 1);
    UInt32 returnedSize = requestedSize;
    OSStatus status;
    {
        std::lock_guard<std::mutex> lock(entry->mutex);
        if(!entry->file) return kAudio_ParamError;
        status = ExtAudioFileGetProperty(entry->file, SlotU32(call, 1),
            &returnedSize, requestedSize ? bytes.data() : nullptr);
    }
    if(!WriteGuestU32(SlotU32(call, 2), returnedSize))
        return kAudio_ParamError;
    if(status == noErr && returnedSize) {
        if(returnedSize > requestedSize ||
           Dynarmic_mem_1write(SlotU32(call, 3), returnedSize,
               reinterpret_cast<char *>(bytes.data())) != 0) {
            return kAudio_ParamError;
        }
    }
    return status;
}

OSStatus DispatchExtAudioFileSetProperty(
        const LC32AudioToolboxCall &call) {
    if(!RequireSlots(call, 4)) return kAudio_ParamError;
    if(!IsRawExtAudioFileProperty(SlotU32(call, 1)))
        return kExtAudioFileError_InvalidProperty;
    auto entry = FindExtAudioFile(SlotU32(call, 0));
    if(!entry) return kAudio_ParamError;
    const u32 byteCount = SlotU32(call, 2);
    if(byteCount > kMaximumPropertyBytes ||
       (byteCount && !SlotU32(call, 3))) return kAudio_ParamError;
    std::vector<uint8_t> bytes(byteCount);
    if(byteCount && Dynarmic_mem_1read(SlotU32(call, 3), byteCount,
            reinterpret_cast<char *>(bytes.data())) != 0)
        return kAudio_ParamError;

    std::lock_guard<std::mutex> lock(entry->mutex);
    if(!entry->file) return kAudio_ParamError;
    return ExtAudioFileSetProperty(entry->file, SlotU32(call, 1),
        byteCount, byteCount ? bytes.data() : nullptr);
}

OSStatus DispatchExtAudioFileRead(const LC32AudioToolboxCall &call) {
    if(!RequireSlots(call, 3)) return kAudio_ParamError;
    auto entry = FindExtAudioFile(SlotU32(call, 0));
    if(!entry) return kAudio_ParamError;

    u32 frameCount = 0;
    u32 bufferCount = 0;
    if(!ReadGuestU32(SlotU32(call, 1), frameCount) ||
       !ReadGuestU32(SlotU32(call, 2), bufferCount) ||
       bufferCount == 0 || bufferCount > kMaximumAudioBuffers) {
        return kAudio_ParamError;
    }

    std::vector<GuestAudioBuffer> guestBuffers(bufferCount);
    const size_t guestBytes = guestBuffers.size() * sizeof(GuestAudioBuffer);
    const uint64_t guestBuffersAddress =
        static_cast<uint64_t>(SlotU32(call, 2)) + sizeof(u32);
    if(guestBuffersAddress > UINT32_MAX ||
       guestBuffersAddress + guestBytes >
           static_cast<uint64_t>(UINT32_MAX) + 1 ||
       Dynarmic_mem_1read(static_cast<u32>(guestBuffersAddress), guestBytes,
            reinterpret_cast<char *>(guestBuffers.data())) != 0) {
        return kAudio_ParamError;
    }

    size_t totalAudioBytes = 0;
    std::vector<std::vector<uint8_t>> storage(bufferCount);
    const size_t hostListSize = offsetof(AudioBufferList, mBuffers) +
        static_cast<size_t>(bufferCount) * sizeof(AudioBuffer);
    auto hostListStorage = std::make_unique<uint8_t[]>(hostListSize);
    memset(hostListStorage.get(), 0, hostListSize);
    AudioBufferList *hostList =
        reinterpret_cast<AudioBufferList *>(hostListStorage.get());
    hostList->mNumberBuffers = bufferCount;
    for(u32 index = 0; index < bufferCount; ++index) {
        const GuestAudioBuffer &guest = guestBuffers[index];
        if(guest.byteSize > kMaximumAudioBytes - totalAudioBytes ||
           (guest.byteSize && (!guest.data ||
            static_cast<uint64_t>(guest.data) + guest.byteSize >
                static_cast<uint64_t>(UINT32_MAX) + 1)))
            return kAudio_ParamError;
        totalAudioBytes += guest.byteSize;
        storage[index].resize(guest.byteSize);
    }

    /*
     * Modern CoreAudio ExtAudioFileRead can return a short read at an internal
     * chunk boundary (e.g. a multiple of 2048 frames) before EOF. Classic iOS
     * games using Apple's MyGetOpenALAudioData sample (Snoopy's Street Fair,
     * etc.) call ExtAudioFileRead once for the full FileLengthFrames and upload
     * the whole buffer to OpenAL, leaving unread tail bytes as silence or
     * uninitialized heap. Loop until the requested frame count is filled, EOF
     * (0 frames), an error, or any output buffer runs out of space.
     */
    u32 totalFrames = 0;
    std::vector<u32> writtenBytes(bufferCount, 0);
    OSStatus status = noErr;
    {
        std::lock_guard<std::mutex> lock(entry->mutex);
        if(!entry->file) return kAudio_ParamError;
        for(;;) {
            UInt32 chunkFrames = frameCount - totalFrames;
            for(u32 index = 0; index < bufferCount; ++index) {
                const u32 remaining =
                    guestBuffers[index].byteSize - writtenBytes[index];
                hostList->mBuffers[index].mNumberChannels =
                    guestBuffers[index].channels;
                hostList->mBuffers[index].mDataByteSize = remaining;
                hostList->mBuffers[index].mData = remaining
                    ? (storage[index].data() + writtenBytes[index]) : nullptr;
            }
            status = ExtAudioFileRead(entry->file, &chunkFrames, hostList);
            if(status != noErr) {
                if(totalFrames == 0) {
                    totalFrames = chunkFrames;
                    for(u32 index = 0; index < bufferCount; ++index) {
                        writtenBytes[index] =
                            hostList->mBuffers[index].mDataByteSize;
                    }
                } else {
                    status = noErr;
                }
                break;
            }
            if(chunkFrames > frameCount - totalFrames) return kAudio_ParamError;
            bool anyBufferFull = false;
            for(u32 index = 0; index < bufferCount; ++index) {
                const u32 chunkBytes = hostList->mBuffers[index].mDataByteSize;
                if(chunkBytes > guestBuffers[index].byteSize - writtenBytes[index])
                    return kAudio_ParamError;
                writtenBytes[index] += chunkBytes;
                if(writtenBytes[index] == guestBuffers[index].byteSize)
                    anyBufferFull = true;
            }
            totalFrames += chunkFrames;
            if(chunkFrames == 0 || totalFrames >= frameCount || anyBufferFull)
                break;
        }
    }
    if(!WriteGuestU32(SlotU32(call, 1), totalFrames))
        return kAudio_ParamError;
    for(u32 index = 0; index < bufferCount; ++index) {
        const u32 returnedBytes = writtenBytes[index];
        if(returnedBytes > guestBuffers[index].byteSize)
            return kAudio_ParamError;
        const u32 guestBufferAddress = static_cast<u32>(
            guestBuffersAddress + index * sizeof(GuestAudioBuffer));
        if(!WriteGuestU32(guestBufferAddress + offsetof(GuestAudioBuffer, byteSize),
                          returnedBytes)) return kAudio_ParamError;
        if(status == noErr && returnedBytes &&
           Dynarmic_mem_1write(guestBuffers[index].data, returnedBytes,
               reinterpret_cast<char *>(storage[index].data())) != 0) {
            return kAudio_ParamError;
        }
    }
    return status;
}

bool IsRawAudioQueueProperty(AudioQueuePropertyID property) {
    switch(property) {
        case kAudioQueueProperty_IsRunning:
        case kAudioQueueProperty_MagicCookie:
        case kAudioQueueProperty_MaximumOutputPacketSize:
        case kAudioQueueProperty_StreamDescription:
        case kAudioQueueProperty_ChannelLayout:
        case kAudioQueueProperty_EnableLevelMetering:
        case kAudioQueueProperty_CurrentLevelMeter:
        case kAudioQueueProperty_CurrentLevelMeterDB:
        // Plain UInt32 values. FMOD (Unity 3.x) sets the codec policy before
        // using an offline-render queue as its MP3/AAC decoder and gives up
        // on the stream when that fails.
        case kAudioQueueProperty_DecodeBufferSizeFrames:
        case kAudioQueueProperty_ConverterError:
        case kAudioQueueProperty_EnableTimePitch:
        case kAudioQueueProperty_TimePitchAlgorithm:
        case kAudioQueueProperty_TimePitchBypass:
        case kAudioQueueProperty_HardwareCodecPolicy:
            return true;
        default:
            return false;
    }
}

OSStatus DispatchAudioQueueNew(
        const LC32AudioToolboxCall &call,
        AudioQueueDirection direction) {
    if(!RequireSlots(call, 8) || !SlotU32(call, 0) ||
       !SlotU32(call, 1) || !SlotU32(call, 2) ||
       !SlotU32(call, 7) || !WriteGuestU32(SlotU32(call, 7), 0)) {
        return kAudio_ParamError;
    }

    AudioStreamBasicDescription format = {};
    if(!ReadGuestBytes(SlotU32(call, 0), sizeof(format), &format))
        return kAudio_ParamError;

    /*
     * Older iOS AudioQueue implementations ignored mReserved, and some old
     * clients (including this YouTube build) did not initialize it.  Modern
     * simulator AudioToolbox preserves the garbage value until RemoteIO is
     * started, where it fails with the private status -66628.  Reserved ASBD
     * fields are required to be zero at an API boundary.
     */
    format.mReserved = 0;

    auto entry = std::make_shared<AudioQueueEntry>();
    entry->token = AllocateAudioQueueToken();
    entry->direction = direction;
    entry->isLinearPCM = format.mFormatID == kAudioFormatLinearPCM;
    entry->guestCallback = SlotU32(call, 1);
    entry->guestCallbackThunk = SlotU32(call, 2);
    entry->guestUserData = SlotU32(call, 3);
    if(!entry->token) return kAudio_MemFullError;

    AudioQueueRef queue = nullptr;
    OSStatus status = noErr;
    if(direction == AudioQueueDirection::Input) {
        status = AudioQueueNewInput(&format,
            AudioQueueInputCallbackBridge, entry.get(),
            SlotHostObject<CFRunLoopRef>(call, 4),
            SlotHostObject<CFStringRef>(call, 5), SlotU32(call, 6),
            &queue);
    } else {
        status = AudioQueueNewOutput(&format,
            AudioQueueOutputCallbackBridge, entry.get(),
            SlotHostObject<CFRunLoopRef>(call, 4),
            SlotHostObject<CFStringRef>(call, 5), SlotU32(call, 6),
            &queue);
    }
    if(status != noErr) return status;
    entry->queue = queue;

    const bool published = PublishAudioQueue(entry);
    if(!published || !WriteGuestU32(SlotU32(call, 7), entry->token)) {
        if(published) (void)TakeAudioQueue(entry->token);
        {
            std::lock_guard<std::mutex> lock(entry->stateMutex);
            entry->disposing = true;
            entry->disposed.store(true, std::memory_order_release);
        }
        const OSStatus disposeStatus = AudioQueueDispose(queue, true);
        {
            std::lock_guard<std::mutex> lock(entry->stateMutex);
            entry->queue = nullptr;
        }
        if(disposeStatus != noErr) QuarantineAudioQueue(entry);
        return kAudio_ParamError;
    }
    return noErr;
}

OSStatus DispatchAudioQueueNewInput(
        const LC32AudioToolboxCall &call) {
    return DispatchAudioQueueNew(call, AudioQueueDirection::Input);
}

OSStatus DispatchAudioQueueNewOutput(
        const LC32AudioToolboxCall &call) {
    return DispatchAudioQueueNew(call, AudioQueueDirection::Output);
}

OSStatus DispatchAudioQueueAllocateBuffer(
        const LC32AudioToolboxCall &call) {
    if(!RequireSlots(call, 7)) return kAudio_ParamError;
    auto entry = FindAudioQueue(SlotU32(call, 0));
    AudioQueueUse queueUse(entry);
    if(!queueUse) return kAudio_ParamError;
    AudioQueueRef queue = queueUse.queue();

    const u32 byteCapacity = SlotU32(call, 1);
    const u32 packetCapacity = SlotU32(call, 2);
    const u32 guestBuffer = SlotU32(call, 3);
    const u32 guestAudioData = SlotU32(call, 4);
    const u32 guestPacketDescriptions = SlotU32(call, 5);
    const u32 guestCallbackStorage = SlotU32(call, 6);
    if(byteCapacity > kMaximumAudioBytes ||
       packetCapacity > kMaximumAudioBytes /
            sizeof(AudioStreamPacketDescription) ||
       !guestBuffer || (byteCapacity && !guestAudioData) ||
       (packetCapacity && !guestPacketDescriptions) ||
       !guestCallbackStorage) {
        return kAudio_ParamError;
    }

    GuestAudioQueueBuffer mirror = {};
    if(!ReadGuestBytes(guestBuffer, sizeof(mirror), &mirror) ||
       mirror.audioDataBytesCapacity != byteCapacity ||
       mirror.audioData != guestAudioData ||
       mirror.audioDataByteSize != 0 ||
       mirror.packetDescriptionCapacity != packetCapacity ||
       mirror.packetDescriptions != guestPacketDescriptions ||
       mirror.packetDescriptionCount != 0) {
        return kAudioQueueErr_InvalidBuffer;
    }

    AudioQueueBufferRef nativeBuffer = nullptr;
    const OSStatus status = packetCapacity
        ? AudioQueueAllocateBufferWithPacketDescriptions(queue,
            byteCapacity, packetCapacity, &nativeBuffer)
        : AudioQueueAllocateBuffer(queue, byteCapacity, &nativeBuffer);
    if(status != noErr) return status;

    auto buffer = std::make_shared<AudioQueueBufferEntry>();
    buffer->nativeBuffer = nativeBuffer;
    buffer->guestBuffer = guestBuffer;
    buffer->guestAudioData = guestAudioData;
    buffer->audioDataCapacity = byteCapacity;
    buffer->guestPacketDescriptions = guestPacketDescriptions;
    buffer->packetDescriptionCapacity = packetCapacity;
    buffer->guestCallbackStorage = guestCallbackStorage;
    bool inserted = false;
    {
        std::lock_guard<std::mutex> lock(entry->buffersMutex);
        if(!entry->disposed.load(std::memory_order_acquire)) {
            const auto guestResult =
                entry->buffersByGuest.emplace(guestBuffer, buffer);
            if(guestResult.second) {
                const auto nativeResult =
                    entry->buffersByNative.emplace(nativeBuffer, buffer);
                if(nativeResult.second) {
                    inserted = true;
                } else {
                    entry->buffersByGuest.erase(guestResult.first);
                }
            }
        }
    }
    if(!inserted) {
        (void)AudioQueueFreeBuffer(queue, nativeBuffer);
        return kAudioQueueErr_InvalidBuffer;
    }
    return noErr;
}

OSStatus DispatchAudioQueueEnqueueBuffer(
        const LC32AudioToolboxCall &call, bool withParameters = false) {
    const uint64_t tStart = LC32ProfileNow();
    if(!RequireSlots(call, withParameters ? 5 : 4)) return kAudio_ParamError;
    auto entry = FindAudioQueue(SlotU32(call, 0));
    AudioQueueUse queueUse(entry);
    auto buffer = FindAudioQueueBuffer(entry, SlotU32(call, 1));
    if(!queueUse || !buffer) {
        fprintf(stderr,
            "LC32: AudioQueueEnqueueBuffer rejected unknown queue/buffer "
            "(queue=0x%x buffer=0x%x queue-found=%d buffer-found=%d)\n",
            SlotU32(call, 0), SlotU32(call, 1), entry != nullptr,
            buffer != nullptr);
        return kAudioQueueErr_InvalidBuffer;
    }
    AudioQueueRef queue = queueUse.queue();

    LC32AudioQueueEnqueueParameters options = {};
    AudioTimeStamp start = {}, actualStart = {};
    std::vector<AudioQueueParameterEvent> parameters;
    if(withParameters) {
        static_assert(sizeof(LC32AudioQueueEnqueueParameters) == 24);
        static_assert(sizeof(AudioQueueParameterEvent) == 8);
        if(entry->direction != AudioQueueDirection::Output ||
           !ReadGuestBytes(SlotU32(call, 4), sizeof(options), &options) ||
           options.parameterCount > kMaximumPropertyBytes /
                sizeof(AudioQueueParameterEvent)) return kAudio_ParamError;
        parameters.resize(options.parameterCount);
        if(!ReadGuestBytes(options.parameters,
                parameters.size() * sizeof(AudioQueueParameterEvent),
                parameters.data()) ||
           (options.startTime && !ReadGuestBytes(options.startTime,
                sizeof(start), &start))) return kAudio_ParamError;
    }

    GuestAudioQueueBuffer mirror = {};
    if(!ReadGuestBytes(buffer->guestBuffer, sizeof(mirror), &mirror) ||
       mirror.audioDataBytesCapacity != buffer->audioDataCapacity ||
       mirror.audioData != buffer->guestAudioData ||
       mirror.audioDataByteSize > buffer->audioDataCapacity ||
       mirror.packetDescriptionCapacity !=
            buffer->packetDescriptionCapacity ||
       mirror.packetDescriptions != buffer->guestPacketDescriptions) {
        fprintf(stderr,
            "LC32: AudioQueueEnqueueBuffer rejected guest mirror "
            "0x%x (bytes-capacity=%u/%u data=0x%x/0x%x bytes=%u "
            "packet-capacity=%u/%u descriptions=0x%x/0x%x "
            "packet-count=%u)\n",
            buffer->guestBuffer,
            mirror.audioDataBytesCapacity, buffer->audioDataCapacity,
            mirror.audioData, buffer->guestAudioData,
            mirror.audioDataByteSize,
            mirror.packetDescriptionCapacity,
            buffer->packetDescriptionCapacity,
            mirror.packetDescriptions,
            buffer->guestPacketDescriptions,
            mirror.packetDescriptionCount);
        return kAudioQueueErr_InvalidBuffer;
    }

    if(entry->direction == AudioQueueDirection::Input) {
        if(SlotU32(call, 2) || SlotU32(call, 3))
            return kAudio_ParamError;
        /* Input queues treat enqueued buffers as empty writable capacity. The
         * guest mirror retains the previous capture until the next callback.
         */
        buffer->nativeBuffer->mAudioDataByteSize = 0;
        buffer->nativeBuffer->mPacketDescriptionCount = 0;
        return AudioQueueEnqueueBuffer(
            queue, buffer->nativeBuffer, 0, nullptr);
    }

    const uint64_t tBeforeLock = LC32ProfileNow();
    std::unique_lock<std::mutex> bufferLock(buffer->stateMutex);
    const uint64_t tAfterLock = LC32ProfileNow();
    if(buffer->outputEnqueued) {
        return kAudioQueueErr_BufferInQueue;
    }
    buffer->outputEnqueued = true;
    const int32_t inFlightBefore = entry->enqueuedOutputCount.fetch_add(
        1, std::memory_order_relaxed);
    auto releaseOutputEnqueued = [&] {
        buffer->outputEnqueued = false;
        entry->enqueuedOutputCount.fetch_sub(1, std::memory_order_relaxed);
    };

    const u32 packetCount = SlotU32(call, 2);
    const u32 guestPacketDescriptions = SlotU32(call, 3);
    const bool hasEmbeddedStorage =
        buffer->packetDescriptionCapacity != 0 &&
        buffer->guestPacketDescriptions != 0 &&
        buffer->nativeBuffer->mPacketDescriptions != nullptr;
    const bool externalReferencesEmbedded = hasEmbeddedStorage &&
        packetCount != 0 &&
        guestPacketDescriptions == buffer->guestPacketDescriptions;
    const bool useEmbeddedDescriptions = hasEmbeddedStorage &&
        (packetCount == 0 || externalReferencesEmbedded);
    const u32 embeddedPacketCount = useEmbeddedDescriptions
        ? (externalReferencesEmbedded
            ? packetCount : mirror.packetDescriptionCount)
        : 0;
    const u32 externalPacketCount = useEmbeddedDescriptions
        ? 0 : packetCount;
    if((packetCount && !guestPacketDescriptions) ||
       packetCount > kMaximumPropertyBytes /
            sizeof(AudioStreamPacketDescription) ||
       embeddedPacketCount > buffer->packetDescriptionCapacity) {
        releaseOutputEnqueued();
        return kAudio_ParamError;
    }

    std::unique_ptr<AudioStreamPacketDescription[]> packetDescriptions;
    if(externalPacketCount) {
        packetDescriptions.reset(new(std::nothrow)
            AudioStreamPacketDescription[externalPacketCount]);
        if(!packetDescriptions) {
            releaseOutputEnqueued();
            return kAudio_MemFullError;
        }
    }
    if((mirror.audioDataByteSize &&
        !ReadGuestBytes(buffer->guestAudioData,
            mirror.audioDataByteSize, buffer->nativeBuffer->mAudioData)) ||
       (externalPacketCount &&
        !ReadGuestBytes(guestPacketDescriptions,
            static_cast<size_t>(externalPacketCount) *
                sizeof(AudioStreamPacketDescription),
            packetDescriptions.get())) ||
       (embeddedPacketCount &&
        (!buffer->nativeBuffer->mPacketDescriptions ||
         !ReadGuestBytes(buffer->guestPacketDescriptions,
            static_cast<size_t>(embeddedPacketCount) *
                sizeof(AudioStreamPacketDescription),
            buffer->nativeBuffer->mPacketDescriptions)))) {
        releaseOutputEnqueued();
        return kAudio_ParamError;
    }

    const uint64_t tBeforeNative = LC32ProfileNow();
    buffer->nativeBuffer->mAudioDataByteSize = mirror.audioDataByteSize;
    buffer->nativeBuffer->mPacketDescriptionCount = embeddedPacketCount;
    const bool skipActualStart = withParameters &&
        AudioQueueSkipActualStartTimeEnabled() &&
        entry->isLinearPCM &&
        externalPacketCount == 0 && embeddedPacketCount == 0 &&
        options.trimStart == 0 && options.trimEnd == 0 &&
        options.parameterCount == 0 && options.startTime == 0 &&
        options.actualStartTime != 0;
    const OSStatus status = withParameters
        ? AudioQueueEnqueueBufferWithParameters(queue, buffer->nativeBuffer,
            externalPacketCount, packetDescriptions.get(),
            options.trimStart, options.trimEnd, options.parameterCount,
            parameters.empty() ? nullptr : parameters.data(),
            options.startTime ? &start : nullptr,
            (options.actualStartTime && !skipActualStart)
                ? &actualStart : nullptr)
        : AudioQueueEnqueueBuffer(queue, buffer->nativeBuffer,
            externalPacketCount, packetDescriptions.get());
    const uint64_t tAfterNative = LC32ProfileNow();
    if(status != noErr) releaseOutputEnqueued();
    OSStatus finalStatus = status;
    if(status == noErr && options.actualStartTime &&
       !WriteGuestBytes(options.actualStartTime, sizeof(actualStart), &actualStart)) {
        finalStatus = kAudio_ParamError;
    }
    if(LC32ProfileActive) {
        const uint64_t tEnd = mach_absolute_time();
        RecordAudioQueueEnqueueProfile(
            tEnd, withParameters,
            tEnd - tStart, tBeforeLock - tStart, tAfterLock - tBeforeLock,
            tBeforeNative - tAfterLock, tAfterNative - tBeforeNative,
            tEnd - tAfterNative, inFlightBefore, finalStatus,
            withParameters && options.actualStartTime != 0, actualStart);
    }
    return finalStatus;
}

OSStatus DispatchAudioQueueSetOfflineRenderFormat(
        const LC32AudioToolboxCall &call) {
    if(!RequireSlots(call, 3)) return kAudio_ParamError;
    auto entry = FindAudioQueue(SlotU32(call, 0));
    AudioQueueUse queueUse(entry);
    if(!queueUse) return kAudio_ParamError;
    AudioStreamBasicDescription format = {};
    if(SlotU32(call, 1)) {
        if(!ReadGuestBytes(SlotU32(call, 1), sizeof(format), &format))
            return kAudio_ParamError;
        format.mReserved = 0;
    }
    // AudioChannelLayout has fixed-width fields on both ABIs, followed by
    // a variable number of 20-byte AudioChannelDescriptions.
    std::vector<uint8_t> layout;
    if(SlotU32(call, 2)) {
        constexpr size_t headerSize = offsetof(AudioChannelLayout, mChannelDescriptions);
        static_assert(headerSize == 12 && sizeof(AudioChannelDescription) == 20);
        u32 header[3] = {};
        if(!ReadGuestBytes(SlotU32(call, 2), headerSize, header) ||
           header[2] > (kMaximumPropertyBytes - headerSize) /
                sizeof(AudioChannelDescription)) return kAudio_ParamError;
        layout.resize(headerSize + header[2] * sizeof(AudioChannelDescription));
        if(!ReadGuestBytes(SlotU32(call, 2), layout.size(), layout.data()))
            return kAudio_ParamError;
    }
    AudioToolboxGuestHostCallQuiescence quiescence;
    const OSStatus status = AudioQueueSetOfflineRenderFormat(queueUse.queue(),
        SlotU32(call, 1) ? &format : nullptr, layout.empty() ? nullptr :
            reinterpret_cast<const AudioChannelLayout *>(layout.data()));
    if(status == noErr) {
        std::lock_guard<std::mutex> lock(entry->stateMutex);
        entry->offlineRender = SlotU32(call, 1) != 0;
        if(entry->offlineRender) {
            ++entry->startGeneration;
            entry->startPending = false;
        }
    }
    return status;
}

OSStatus DispatchAudioQueueOfflineRender(const LC32AudioToolboxCall &call) {
    if(!RequireSlots(call, 4)) return kAudio_ParamError;
    auto entry = FindAudioQueue(SlotU32(call, 0));
    AudioQueueUse queueUse(entry);
    auto buffer = FindAudioQueueBuffer(entry, SlotU32(call, 2));
    if(!queueUse || !buffer) return kAudioQueueErr_InvalidBuffer;
    AudioTimeStamp time = {};
    GuestAudioQueueBuffer mirror = {};
    if(!ReadGuestBytes(SlotU32(call, 1), sizeof(time), &time) ||
       !ReadGuestBytes(buffer->guestBuffer, sizeof(mirror), &mirror) ||
       mirror.audioData != buffer->guestAudioData ||
       mirror.audioDataBytesCapacity != buffer->audioDataCapacity ||
       mirror.packetDescriptions != buffer->guestPacketDescriptions ||
       mirror.packetDescriptionCapacity != buffer->packetDescriptionCapacity)
        return kAudioQueueErr_InvalidBuffer;
    std::unique_lock<std::mutex> lock(buffer->stateMutex);
    if(buffer->outputEnqueued) return kAudioQueueErr_BufferInQueue;
    OSStatus status;
    {
        AudioToolboxGuestHostCallQuiescence quiescence;
        status = AudioQueueOfflineRender(queueUse.queue(), &time,
            buffer->nativeBuffer, SlotU32(call, 3));
    }
    if(status != noErr) return status;
    const auto native = buffer->nativeBuffer;
    if(native->mAudioDataByteSize > buffer->audioDataCapacity ||
       native->mPacketDescriptionCount > buffer->packetDescriptionCapacity ||
       !WriteGuestBytes(buffer->guestAudioData, native->mAudioDataByteSize,
            native->mAudioData) ||
       !WriteGuestBytes(buffer->guestPacketDescriptions,
            native->mPacketDescriptionCount * sizeof(AudioStreamPacketDescription),
            native->mPacketDescriptions) ||
       !WriteGuestU32(buffer->guestBuffer +
            offsetof(GuestAudioQueueBuffer, audioDataByteSize), native->mAudioDataByteSize) ||
       !WriteGuestU32(buffer->guestBuffer +
            offsetof(GuestAudioQueueBuffer, packetDescriptionCount), native->mPacketDescriptionCount))
        return kAudio_ParamError;
    return noErr;
}

OSStatus DispatchAudioQueueFreeBuffer(
        const LC32AudioToolboxCall &call) {
    if(!RequireSlots(call, 2)) return kAudio_ParamError;
    auto entry = FindAudioQueue(SlotU32(call, 0));
    AudioQueueUse queueUse(entry);
    auto buffer = FindAudioQueueBuffer(entry, SlotU32(call, 1));
    if(!queueUse || !buffer) return kAudioQueueErr_InvalidBuffer;
    AudioQueueRef queue = queueUse.queue();
    std::unique_lock<std::mutex> bufferLock(buffer->stateMutex);
    if(entry->direction == AudioQueueDirection::Output &&
       buffer->outputEnqueued) {
        return kAudioQueueErr_BufferInQueue;
    }

    const OSStatus status = AudioQueueFreeBuffer(
        queue, buffer->nativeBuffer);
    if(status != noErr) return status;
    std::lock_guard<std::mutex> lock(entry->buffersMutex);
    const auto guestIterator =
        entry->buffersByGuest.find(buffer->guestBuffer);
    if(guestIterator != entry->buffersByGuest.end() &&
       guestIterator->second == buffer) {
        entry->buffersByGuest.erase(guestIterator);
    }
    const auto nativeIterator =
        entry->buffersByNative.find(buffer->nativeBuffer);
    if(nativeIterator != entry->buffersByNative.end() &&
       nativeIterator->second == buffer) {
        entry->buffersByNative.erase(nativeIterator);
    }
    return noErr;
}

OSStatus DispatchAudioQueueGetProperty(
        const LC32AudioToolboxCall &call) {
    if(!RequireSlots(call, 4) || !SlotU32(call, 3))
        return kAudio_ParamError;
    const AudioQueuePropertyID property = SlotU32(call, 1);
    if(!IsRawAudioQueueProperty(property))
        return kAudioQueueErr_InvalidProperty;
    auto entry = FindAudioQueue(SlotU32(call, 0));
    AudioQueueUse queueUse(entry);
    if(!queueUse) return kAudio_ParamError;
    AudioQueueRef queue = queueUse.queue();

    u32 requestedSize = 0;
    if(!ReadGuestU32(SlotU32(call, 3), requestedSize) ||
       requestedSize > kMaximumPropertyBytes ||
       (requestedSize && !SlotU32(call, 2))) {
        return kAudio_ParamError;
    }
    std::vector<uint8_t> bytes(requestedSize ? requestedSize : 1);
    UInt32 returnedSize = requestedSize;
    const OSStatus status = AudioQueueGetProperty(queue, property,
        requestedSize ? bytes.data() : nullptr, &returnedSize);
    if(property == kAudioQueueProperty_IsRunning && status == noErr &&
       returnedSize == sizeof(UInt32) && requestedSize >= sizeof(UInt32)) {
        UInt32 isRunning = 0;
        memcpy(&isRunning, bytes.data(), sizeof(isRunning));
        std::lock_guard<std::mutex> lock(entry->stateMutex);
        if(isRunning != 0) {
            entry->startPending = false;
        } else if(entry->startPending) {
            if(std::chrono::steady_clock::now() < entry->startPendingUntil) {
                isRunning = 1;
                memcpy(bytes.data(), &isRunning, sizeof(isRunning));
            } else {
                entry->startPending = false;
            }
        }
    }
    if(!WriteGuestU32(SlotU32(call, 3), returnedSize))
        return kAudio_ParamError;
    if(status == noErr && returnedSize &&
       (returnedSize > requestedSize ||
        !WriteGuestBytes(SlotU32(call, 2), returnedSize, bytes.data()))) {
        return kAudio_ParamError;
    }
    return status;
}

OSStatus DispatchAudioQueueSetProperty(
        const LC32AudioToolboxCall &call) {
    if(!RequireSlots(call, 4)) return kAudio_ParamError;
    const AudioQueuePropertyID property = SlotU32(call, 1);
    if(!IsRawAudioQueueProperty(property))
        return kAudioQueueErr_InvalidProperty;
    auto entry = FindAudioQueue(SlotU32(call, 0));
    AudioQueueUse queueUse(entry);
    if(!queueUse) return kAudio_ParamError;
    AudioQueueRef queue = queueUse.queue();

    const u32 byteCount = SlotU32(call, 3);
    if(byteCount > kMaximumPropertyBytes ||
       (byteCount && !SlotU32(call, 2))) return kAudio_ParamError;
    std::vector<uint8_t> bytes(byteCount);
    if(byteCount && !ReadGuestBytes(
            SlotU32(call, 2), byteCount, bytes.data())) {
        return kAudio_ParamError;
    }
    return AudioQueueSetProperty(queue, property, byteCount
        ? bytes.data() : nullptr, byteCount);
}

OSStatus DispatchAudioQueueGetPropertySize(
        const LC32AudioToolboxCall &call) {
    if(!RequireSlots(call, 3) || !SlotU32(call, 2))
        return kAudio_ParamError;
    if(!IsRawAudioQueueProperty(SlotU32(call, 1)))
        return kAudioQueueErr_InvalidProperty;
    AudioQueueUse queueUse(FindAudioQueue(SlotU32(call, 0)));
    if(!queueUse) return kAudio_ParamError;
    UInt32 size = 0;
    const OSStatus status = AudioQueueGetPropertySize(
        queueUse.queue(), SlotU32(call, 1), &size);
    if(status == noErr && !WriteGuestU32(SlotU32(call, 2), size))
        return kAudio_ParamError;
    return status;
}

OSStatus DispatchAudioQueueGetParameter(const LC32AudioToolboxCall &call) {
    if(!RequireSlots(call, 3) || !SlotU32(call, 2))
        return kAudio_ParamError;
    AudioQueueUse queueUse(FindAudioQueue(SlotU32(call, 0)));
    if(!queueUse) return kAudio_ParamError;
    AudioQueueParameterValue value = 0;
    const OSStatus status = AudioQueueGetParameter(
        queueUse.queue(), SlotU32(call, 1), &value);
    if(status == noErr &&
       !WriteGuestBytes(SlotU32(call, 2), sizeof(value), &value))
        return kAudio_ParamError;
    return status;
}

OSStatus DispatchAudioQueueSetParameter(
        const LC32AudioToolboxCall &call) {
    if(!RequireSlots(call, 3)) return kAudio_ParamError;
    auto entry = FindAudioQueue(SlotU32(call, 0));
    AudioQueueUse queueUse(entry);
    if(!queueUse) return kAudio_ParamError;

    static_assert(sizeof(AudioQueueParameterValue) == sizeof(u32));
    const u32 valueBits = SlotU32(call, 2);
    AudioQueueParameterValue value = 0;
    memcpy(&value, &valueBits, sizeof(value));
    return AudioQueueSetParameter(
        queueUse.queue(), SlotU32(call, 1), value);
}

OSStatus DispatchAudioQueueCallbackScope(
        const LC32AudioToolboxCall &call, bool entering) {
    const uint64_t tStart = LC32ProfileNow();
    if(!RequireSlots(call, 1) || !SlotU32(call, 0))
        return kAudio_ParamError;
    const u32 token = SlotU32(call, 0);
    if(entering) {
        ++audioQueueGuestCallbacksOnCurrentThread[token];
        if(LC32ProfileActive) {
            if(auto entry = FindAudioQueue(token)) {
                const uint64_t submitTicks =
                    entry->lastCallbackSubmitTicks.exchange(
                        0, std::memory_order_relaxed);
                if(submitTicks && tStart > submitTicks) {
                    RecordAudioQueueCallbackPickupProfile(
                        tStart - submitTicks);
                }
            }
            RecordAudioQueueCallbackScopeProfile(mach_absolute_time() - tStart);
        }
        return noErr;
    }

    const auto iterator =
        audioQueueGuestCallbacksOnCurrentThread.find(token);
    if(iterator == audioQueueGuestCallbacksOnCurrentThread.end() ||
       iterator->second == 0) {
        return kAudio_ParamError;
    }
    if(iterator->second > 1) {
        --iterator->second;
    } else {
        audioQueueGuestCallbacksOnCurrentThread.erase(iterator);
    }
    if(LC32ProfileActive) {
        RecordAudioQueueCallbackScopeProfile(mach_absolute_time() - tStart);
    }
    return noErr;
}

OSStatus DispatchAudioQueueAddPropertyListener(
        const LC32AudioToolboxCall &call) {
    if(!RequireSlots(call, 5) || !SlotU32(call, 2) ||
       !SlotU32(call, 3)) {
        return kAudio_ParamError;
    }
    auto entry = FindAudioQueue(SlotU32(call, 0));
    AudioQueueUse queueUse(entry);
    if(!queueUse) return kAudio_ParamError;

    auto listener = std::make_shared<AudioQueuePropertyListenerEntry>();
    listener->queueEntry = entry;
    listener->property = SlotU32(call, 1);
    listener->guestCallback = SlotU32(call, 2);
    listener->guestCallbackThunk = SlotU32(call, 3);
    listener->guestUserData = SlotU32(call, 4);
    if(!PublishAudioQueuePropertyListener(listener))
        return kAudio_MemFullError;

    const OSStatus status = AudioQueueAddPropertyListener(
        queueUse.queue(), listener->property,
        AudioQueuePropertyListenerBridge,
        reinterpret_cast<void *>(listener->nativeCookie));
    if(status == noErr) {
        std::lock_guard<std::mutex> lock(entry->listenersMutex);
        entry->listeners.push_back(listener);
    } else {
        listener->enabled.store(false, std::memory_order_release);
        UnpublishAudioQueuePropertyListener(listener);
    }
    return status;
}

OSStatus DispatchAudioQueueRemovePropertyListener(
        const LC32AudioToolboxCall &call) {
    if(!RequireSlots(call, 4) || !SlotU32(call, 2))
        return kAudio_ParamError;
    auto entry = FindAudioQueue(SlotU32(call, 0));
    AudioQueueUse queueUse(entry);
    if(!queueUse) return kAudio_ParamError;

    std::shared_ptr<AudioQueuePropertyListenerEntry> listener;
    {
        std::lock_guard<std::mutex> lock(entry->listenersMutex);
        for(const auto &candidate : entry->listeners) {
            if(!candidate ||
               !candidate->enabled.load(std::memory_order_acquire) ||
               candidate->property != SlotU32(call, 1) ||
               candidate->guestCallback != SlotU32(call, 2) ||
               candidate->guestUserData != SlotU32(call, 3)) {
                continue;
            }
            bool expected = false;
            if(!candidate->removing.compare_exchange_strong(expected, true,
                    std::memory_order_acq_rel,
                    std::memory_order_acquire)) {
                return kAudio_ParamError;
            }
            listener = candidate;
            break;
        }
    }
    if(!listener) return kAudio_ParamError;

    const OSStatus status = AudioQueueRemovePropertyListener(
        queueUse.queue(), listener->property,
        AudioQueuePropertyListenerBridge,
        reinterpret_cast<void *>(listener->nativeCookie));
    if(status != noErr) {
        listener->removing.store(false, std::memory_order_release);
        return status;
    }

    listener->enabled.store(false, std::memory_order_release);
    UnpublishAudioQueuePropertyListener(listener);
    {
        std::lock_guard<std::mutex> lock(entry->listenersMutex);
        for(auto iterator = entry->listeners.begin();
                iterator != entry->listeners.end(); ++iterator) {
            if(*iterator == listener) {
                entry->listeners.erase(iterator);
                break;
            }
        }
    }
    return noErr;
}

OSStatus DispatchAudioQueuePrime(const LC32AudioToolboxCall &call) {
    if(!RequireSlots(call, 3)) return kAudio_ParamError;
    auto entry = FindAudioQueue(SlotU32(call, 0));
    AudioQueueUse queueUse(entry);
    if(!queueUse) return kAudio_ParamError;

    UInt32 preparedFrames = 0;
    const u32 guestPreparedFrames = SlotU32(call, 2);
    if(guestPreparedFrames &&
       !WriteGuestU32(guestPreparedFrames, preparedFrames)) {
        return kAudio_ParamError;
    }
    const OSStatus status = AudioQueuePrime(queueUse.queue(),
        SlotU32(call, 1), guestPreparedFrames ? &preparedFrames : nullptr);
    if(guestPreparedFrames &&
       !WriteGuestU32(guestPreparedFrames, preparedFrames)) {
        return kAudio_ParamError;
    }
    return status;
}

OSStatus DispatchAudioQueueDeviceGetCurrentTime(
        const LC32AudioToolboxCall &call) {
    if(!RequireSlots(call, 2) || !SlotU32(call, 1))
        return kAudio_ParamError;
    auto entry = FindAudioQueue(SlotU32(call, 0));
    AudioQueueUse queueUse(entry);
    if(!queueUse) return kAudio_ParamError;
    AudioQueueRef queue = queueUse.queue();
    AudioTimeStamp timeStamp = {};
    const OSStatus status =
        AudioQueueDeviceGetCurrentTime(queue, &timeStamp);
    if(status == noErr && !WriteGuestBytes(
            SlotU32(call, 1), sizeof(timeStamp), &timeStamp)) {
        return kAudio_ParamError;
    }
    return status;
}

OSStatus DispatchAudioQueueCreateTimeline(
        const LC32AudioToolboxCall &call) {
    if(!RequireSlots(call, 2) || !SlotU32(call, 1) ||
       !WriteGuestU32(SlotU32(call, 1), 0)) {
        return kAudio_ParamError;
    }
    auto entry = FindAudioQueue(SlotU32(call, 0));
    AudioQueueUse queueUse(entry);
    if(!queueUse) return kAudio_ParamError;

    AudioQueueTimelineRef timeline = nullptr;
    const OSStatus status =
        AudioQueueCreateTimeline(queueUse.queue(), &timeline);
    if(status != noErr) return status;
    if(!timeline) return kAudio_ParamError;

    u32 token = 0;
    {
        std::lock_guard<std::mutex> lock(entry->timelinesMutex);
        for(size_t attempt = 0; attempt < UINT32_MAX; ++attempt) {
            const u32 candidate = entry->nextTimelineToken++;
            if(!candidate) continue;
            if(entry->timelines.emplace(candidate, timeline).second) {
                token = candidate;
                break;
            }
        }
    }
    if(!token || !WriteGuestU32(SlotU32(call, 1), token)) {
        if(token) {
            std::lock_guard<std::mutex> lock(entry->timelinesMutex);
            entry->timelines.erase(token);
        }
        (void)AudioQueueDisposeTimeline(queueUse.queue(), timeline);
        return token ? kAudio_ParamError : kAudio_MemFullError;
    }
    return noErr;
}

OSStatus DispatchAudioQueueDisposeTimeline(
        const LC32AudioToolboxCall &call) {
    if(!RequireSlots(call, 2) || !SlotU32(call, 1))
        return kAudio_ParamError;
    auto entry = FindAudioQueue(SlotU32(call, 0));
    AudioQueueUse queueUse(entry);
    if(!queueUse) return kAudio_ParamError;

    std::lock_guard<std::mutex> lock(entry->timelinesMutex);
    const auto iterator = entry->timelines.find(SlotU32(call, 1));
    if(iterator == entry->timelines.end()) return kAudio_ParamError;
    const OSStatus status = AudioQueueDisposeTimeline(
        queueUse.queue(), iterator->second);
    if(status == noErr) entry->timelines.erase(iterator);
    return status;
}

OSStatus DispatchAudioQueueGetCurrentTime(
        const LC32AudioToolboxCall &call) {
    if(!RequireSlots(call, 4) ||
       (!SlotU32(call, 2) && !SlotU32(call, 3)) ||
       (!SlotU32(call, 1) && SlotU32(call, 3))) {
        return kAudio_ParamError;
    }
    auto entry = FindAudioQueue(SlotU32(call, 0));
    AudioQueueUse queueUse(entry);
    if(!queueUse) return kAudio_ParamError;

    AudioTimeStamp timeStamp = {};
    Boolean discontinuity = false;
    OSStatus status = noErr;
    if(SlotU32(call, 1)) {
        std::lock_guard<std::mutex> lock(entry->timelinesMutex);
        const auto iterator = entry->timelines.find(SlotU32(call, 1));
        if(iterator == entry->timelines.end()) return kAudio_ParamError;
        status = AudioQueueGetCurrentTime(queueUse.queue(),
            iterator->second,
            SlotU32(call, 2) ? &timeStamp : nullptr,
            SlotU32(call, 3) ? &discontinuity : nullptr);
    } else {
        status = AudioQueueGetCurrentTime(queueUse.queue(), nullptr,
            SlotU32(call, 2) ? &timeStamp : nullptr, nullptr);
    }
    if(status != noErr) return status;
    if((SlotU32(call, 2) && !WriteGuestBytes(
            SlotU32(call, 2), sizeof(timeStamp), &timeStamp)) ||
       (SlotU32(call, 3) && !WriteGuestBytes(
            SlotU32(call, 3), sizeof(discontinuity), &discontinuity))) {
        return kAudio_ParamError;
    }
    return noErr;
}

OSStatus DispatchAudioQueueDeviceTranslateTime(
        const LC32AudioToolboxCall &call) {
    if(!RequireSlots(call, 3) || !SlotU32(call, 2))
        return kAudio_ParamError;
    AudioQueueUse queueUse(FindAudioQueue(SlotU32(call, 0)));
    if(!queueUse) return kAudio_ParamError;
    AudioTimeStamp input = {}, output = {};
    // Native translation uses the output flags to select the representation.
    // Copy both timestamps before writing so in-place translation also works.
    if(!ReadGuestBytes(SlotU32(call, 1), sizeof(input), &input) ||
       !ReadGuestBytes(SlotU32(call, 2), sizeof(output), &output))
        return kAudio_ParamError;
    const OSStatus status = AudioQueueDeviceTranslateTime(
        queueUse.queue(), &input, &output);
    if(status == noErr &&
       !WriteGuestBytes(SlotU32(call, 2), sizeof(output), &output))
        return kAudio_ParamError;
    return status;
}

OSStatus DispatchAudioQueueDeviceGetNearestStartTime(
        const LC32AudioToolboxCall &call) {
    if(!RequireSlots(call, 3)) return kAudio_ParamError;
    AudioQueueUse queueUse(FindAudioQueue(SlotU32(call, 0)));
    if(!queueUse) return kAudio_ParamError;
    AudioTimeStamp time = {};
    if(!ReadGuestBytes(SlotU32(call, 1), sizeof(time), &time))
        return kAudio_ParamError;
    const OSStatus status = AudioQueueDeviceGetNearestStartTime(
        queueUse.queue(), &time, SlotU32(call, 2));
    if(status == noErr &&
       !WriteGuestBytes(SlotU32(call, 1), sizeof(time), &time))
        return kAudio_ParamError;
    return status;
}

OSStatus DispatchAudioQueueStart(const LC32AudioToolboxCall &call) {
    if(!RequireSlots(call, 2)) return kAudio_ParamError;
    auto entry = FindAudioQueue(SlotU32(call, 0));
    AudioQueueUse queueUse(entry);
    if(!queueUse) return kAudio_ParamError;
    AudioQueueRef queue = queueUse.queue();
    AudioTimeStamp timeStamp = {};
    const AudioTimeStamp *startTime = nullptr;
    if(SlotU32(call, 1)) {
        if(!ReadGuestBytes(SlotU32(call, 1), sizeof(timeStamp), &timeStamp))
            return kAudio_ParamError;
        startTime = &timeStamp;
    }
    /*
     * Some pre-AVAudioSession clients relied on the old input AudioQueue path
     * to reactivate a session after configuring its legacy category.  Current
     * simulator AudioToolbox instead returns the private status -66628 while
     * the session remains inactive.  Starting an input queue is itself an
     * explicit request to record, so restore the legacy behavior immediately
     * before asking the native queue to start.
     */
    if(entry->direction == AudioQueueDirection::Input) {
        const OSStatus initializationStatus =
            EnsureNativeAudioSessionInitialized();
        if(initializationStatus != noErr) return initializationStatus;
        const OSStatus activationStatus = SetNativeAudioSessionActive(YES);
        if(activationStatus != noErr) {
            fprintf(stderr,
                "LC32: could not activate audio session before input "
                "AudioQueueStart: status=%d\n",
                static_cast<int>(activationStatus));
            return activationStatus;
        }
    }

    const bool immediateOutputStart =
        entry->direction == AudioQueueDirection::Output &&
        startTime == nullptr;
    u64 startGeneration = 0;
    if(immediateOutputStart) {
        std::lock_guard<std::mutex> lock(entry->stateMutex);
        startGeneration = ++entry->startGeneration;
    }

    const OSStatus status = AudioQueueStart(queue, startTime);
    if(status == noErr && immediateOutputStart) {
        /* Modern CoreAudio starts output AudioQueues asynchronously over XPC,
         * so kAudioQueueProperty_IsRunning can stay 0 for ~15-40 ms after
         * AudioQueueStart(q, NULL) succeeds. Legacy engines that poll
         * IsRunning on the next 60 Hz frame (e.g. Brothers in Arms) otherwise
         * assume playback stopped and tear down and recreate the queue forever.
         * Treat an immediate output start as running for a short grace window
         * until native reports 1 or any stop/pause/reset/dispose runs. */
        std::lock_guard<std::mutex> lock(entry->stateMutex);
        if(entry->startGeneration == startGeneration &&
           !entry->offlineRender && !entry->disposing) {
            entry->startPending = true;
            entry->startPendingUntil =
                std::chrono::steady_clock::now() +
                std::chrono::milliseconds(250);
        }
    }
    if(status != noErr) {
        OSStatus converterError = noErr;
        UInt32 converterErrorSize = sizeof(converterError);
        const OSStatus converterPropertyStatus = AudioQueueGetProperty(
            queue, kAudioQueueProperty_ConverterError,
            &converterError, &converterErrorSize);
        fprintf(stderr,
            "LC32: AudioQueueStart failed: status=%d "
            "converter-property=%d converter-error=%d\n",
            static_cast<int>(status),
            static_cast<int>(converterPropertyStatus),
            static_cast<int>(converterError));
    }
    return status;
}

OSStatus DispatchAudioQueueStop(const LC32AudioToolboxCall &call) {
    if(!RequireSlots(call, 2)) return kAudio_ParamError;
    auto entry = FindAudioQueue(SlotU32(call, 0));
    if(!entry) return kAudio_ParamError;
    const Boolean immediate = static_cast<Boolean>(SlotU32(call, 1));
    {
        std::lock_guard<std::mutex> lock(entry->stateMutex);
        if(entry->disposed.load(std::memory_order_relaxed) ||
           entry->disposing || !entry->queue) return kAudio_ParamError;
        ++entry->startGeneration;
        entry->startPending = false;
        if(entry->activeCallbacks &&
           AudioQueueGuestCallbackIsOnCurrentThread(SlotU32(call, 0))) {
            ScheduleDeferredAudioQueueControl(entry, immediate);
            return noErr;
        }
    }
    AudioQueueUse queueUse(entry);
    if(!queueUse) return kAudio_ParamError;
    const OSStatus status = AudioQueueStop(queueUse.queue(), immediate);
    if(status == noErr && immediate)
        MarkOutputAudioQueueBuffersAvailable(entry);
    return status;
}

OSStatus DispatchAudioQueuePause(const LC32AudioToolboxCall &call) {
    if(!RequireSlots(call, 1)) return kAudio_ParamError;
    auto entry = FindAudioQueue(SlotU32(call, 0));
    AudioQueueUse queueUse(entry);
    if(!queueUse) return kAudio_ParamError;
    {
        std::lock_guard<std::mutex> lock(entry->stateMutex);
        ++entry->startGeneration;
        entry->startPending = false;
    }
    return AudioQueuePause(queueUse.queue());
}

OSStatus DispatchAudioQueueReset(const LC32AudioToolboxCall &call) {
    if(!RequireSlots(call, 1)) return kAudio_ParamError;
    auto entry = FindAudioQueue(SlotU32(call, 0));
    AudioQueueUse queueUse(entry);
    if(!queueUse) return kAudio_ParamError;
    {
        std::lock_guard<std::mutex> lock(entry->stateMutex);
        ++entry->startGeneration;
        entry->startPending = false;
    }
    if(AudioQueueGuestCallbackIsOnCurrentThread(entry->token)) {
        // The logical guest callback may be on the callback executor rather
        // than CoreAudio's thread. Waiting for that native callback here
        // would wait for ourselves, just as with Stop/Dispose.
        ScheduleDeferredAudioQueueControl(entry, true, true);
        return noErr;
    }
    // Reset returns queued buffers through the normal callback bridge, which
    // releases their ownership before invoking the guest. Native Reset also
    // supplies EnqueueDuringReset if a callback tries to enqueue prematurely.
    AudioToolboxGuestHostCallQuiescence quiescence;
    return AudioQueueReset(queueUse.queue());
}

OSStatus DispatchAudioQueueFlush(const LC32AudioToolboxCall &call) {
    if(!RequireSlots(call, 1)) return kAudio_ParamError;
    AudioQueueUse queueUse(FindAudioQueue(SlotU32(call, 0)));
    if(!queueUse) return kAudio_ParamError;
    AudioToolboxGuestHostCallQuiescence quiescence;
    return AudioQueueFlush(queueUse.queue());
}

OSStatus DispatchAudioQueueDispose(const LC32AudioToolboxCall &call) {
    if(!RequireSlots(call, 4) || !SlotU32(call, 2) ||
       !SlotU32(call, 3) ||
       !WriteGuestU32(SlotU32(call, 2),
            LC32AudioQueueDisposeTerminalNone)) {
        return kAudio_ParamError;
    }
    auto entry = TakeAudioQueue(SlotU32(call, 0));
    if(!entry) return kAudio_ParamError;

    const Boolean immediate = static_cast<Boolean>(SlotU32(call, 1));
    AudioQueueRef queue = nullptr;
    bool deferred = false;
    {
        std::unique_lock<std::mutex> lock(entry->stateMutex);
        if(entry->disposing ||
           entry->disposed.load(std::memory_order_relaxed) ||
           !entry->queue) {
            (void)WriteGuestU32(SlotU32(call, 2),
                LC32AudioQueueDisposeTerminalQuarantineMirrors);
            lock.unlock();
            QuarantineAudioQueue(entry);
            return kAudio_ParamError;
        }
        deferred = entry->activeCallbacks != 0 &&
            AudioQueueGuestCallbackIsOnCurrentThread(SlotU32(call, 0));
        const u32 terminal = deferred
            ? LC32AudioQueueDisposeTerminalDeferredCleanup
            : LC32AudioQueueDisposeTerminalReleaseMirrors;
        if(!WriteGuestU32(SlotU32(call, 2), terminal)) {
            lock.unlock();
            if(!PublishAudioQueue(entry)) QuarantineAudioQueue(entry);
            return kAudio_ParamError;
        }
        entry->disposing = true;
        entry->disposed.store(true, std::memory_order_release);
        ++entry->startGeneration;
        entry->startPending = false;
        queue = entry->queue;
    }

    if(deferred) {
        ClearAudioQueueBuffers(entry);
        ScheduleDeferredAudioQueueDispose(
            entry, immediate, SlotU32(call, 3));
        return noErr;
    }

    AudioToolboxGuestHostCallQuiescence quiescence;
    {
        std::unique_lock<std::mutex> lock(entry->stateMutex);
        entry->stateCondition.wait(lock, [&] {
            return entry->activeUsers == 0 &&
                entry->activeCallbacks == 0;
        });
        queue = entry->queue;
    }

    ClearAudioQueuePropertyListeners(entry);
    const OSStatus status = queue
        ? AudioQueueDispose(queue, immediate)
        : kAudio_ParamError;
    ClearAudioQueueTimelines(entry);
    {
        std::lock_guard<std::mutex> lock(entry->stateMutex);
        entry->queue = nullptr;
    }
    ClearAudioQueueBuffers(entry);
    if(status != noErr) QuarantineAudioQueue(entry);
    return status;
}

// File-stream callbacks are synchronous with ParseBytes. They may query the
// same parser, so keep them on the calling guest thread and allow property
// re-entry. Never expose native stream handles or callback buffers to ARM32.
struct AudioFileStreamEntry {
    AudioFileStreamID stream = nullptr;
    u32 token = 0;
    u32 clientData = 0;
    u32 propertyListener = 0;
    u32 packetsProc = 0;
    bool parsing = false;
    bool closed = false;
    OSStatus callbackError = noErr;
    std::recursive_mutex mutex;

    ~AudioFileStreamEntry() {
        if(stream) AudioFileStreamClose(stream);
    }
};

std::mutex audioFileStreamsMutex;
std::unordered_map<u32, std::shared_ptr<AudioFileStreamEntry>> audioFileStreams;
u32 nextAudioFileStreamToken = 1;

std::shared_ptr<AudioFileStreamEntry> FindAudioFileStream(u32 token) {
    std::lock_guard<std::mutex> lock(audioFileStreamsMutex);
    auto it = audioFileStreams.find(token);
    return it == audioFileStreams.end() ? nullptr : it->second;
}

void AudioFileStreamPropertyBridge(void *context, AudioFileStreamID,
        AudioFileStreamPropertyID property, AudioFileStreamPropertyFlags *flags) {
    auto *entry = static_cast<AudioFileStreamEntry *>(context);
    if(entry->closed || entry->callbackError) return;
    GuestAudioFileCallbackStorage storage(0);
    if(!storage || !WriteGuestU32(storage.actualCount(), *flags)) {
        entry->callbackError = kAudio_MemFullError;
        return;
    }
    u32 args[] = {entry->clientData, entry->token, property,
                  storage.actualCount()};
    LC32InvokeGuestC(entry->propertyListener, false, 4, args);
    u32 updatedFlags = 0;
    if(!ReadGuestU32(storage.actualCount(), updatedFlags)) {
        entry->callbackError = kAudio_ParamError;
        return;
    }
    *flags = static_cast<AudioFileStreamPropertyFlags>(updatedFlags);
}

void AudioFileStreamPacketsBridge(void *context, UInt32 byteCount,
        UInt32 packetCount, const void *data,
        AudioStreamPacketDescription *descriptions) {
    auto *entry = static_cast<AudioFileStreamEntry *>(context);
    if(entry->closed || entry->callbackError) return;
    const uint64_t alignedBytes = (uint64_t{byteCount} + 7) & ~uint64_t{7};
    const uint64_t descriptionBytes = descriptions
        ? uint64_t{packetCount} * sizeof(GuestAudioStreamPacketDescription) : 0;
    if(alignedBytes + descriptionBytes > kMaximumAudioBytes) {
        entry->callbackError = kAudio_ParamError;
        return;
    }
    GuestAudioFileCallbackStorage storage(
        static_cast<u32>(alignedBytes + descriptionBytes));
    if(!storage) {
        entry->callbackError = kAudio_MemFullError;
        return;
    }
    const u32 guestDescriptions = descriptions
        ? storage.payload() + static_cast<u32>(alignedBytes) : 0;
    // Packet-description fields and stride are identical on the two ABIs
    // (asserted above); the pointers and their ownership are not.
    if(!WriteGuestBytes(storage.payload(), byteCount, data) ||
       !WriteGuestBytes(guestDescriptions, descriptionBytes, descriptions)) {
        entry->callbackError = kAudio_ParamError;
        return;
    }
    u32 args[] = {entry->clientData, byteCount, packetCount,
                  storage.payload(), guestDescriptions};
    LC32InvokeGuestC(entry->packetsProc, false, 5, args);
}

OSStatus DispatchAudioFileStreamOpen(const LC32AudioToolboxCall &call) {
    if(!RequireSlots(call, 5) || !SlotU32(call, 1) || !SlotU32(call, 2) ||
       !WriteGuestU32(SlotU32(call, 4), 0)) return kAudio_ParamError;
    auto entry = std::make_shared<AudioFileStreamEntry>();
    entry->clientData = SlotU32(call, 0);
    entry->propertyListener = SlotU32(call, 1);
    entry->packetsProc = SlotU32(call, 2);
    const OSStatus status = AudioFileStreamOpen(entry.get(),
        AudioFileStreamPropertyBridge, AudioFileStreamPacketsBridge,
        SlotU32(call, 3), &entry->stream);
    if(status != noErr) return status;
    {
        std::lock_guard<std::mutex> lock(audioFileStreamsMutex);
        do {
            entry->token = nextAudioFileStreamToken++;
        } while(!entry->token || audioFileStreams.count(entry->token));
        audioFileStreams.emplace(entry->token, entry);
    }
    if(WriteGuestU32(SlotU32(call, 4), entry->token)) return noErr;
    std::lock_guard<std::mutex> lock(audioFileStreamsMutex);
    audioFileStreams.erase(entry->token);
    return kAudio_ParamError;
}

struct AudioFileStreamParseScope {
    AudioFileStreamEntry &entry;
    explicit AudioFileStreamParseScope(AudioFileStreamEntry &value) : entry(value) {
        entry.parsing = true;
        entry.callbackError = noErr;
    }
    ~AudioFileStreamParseScope() {
        entry.parsing = false;
        // Closing from a callback invalidates the guest token immediately,
        // but the native parser must survive until ParseBytes has unwound.
        if(entry.closed && entry.stream) {
            AudioFileStreamClose(entry.stream);
            entry.stream = nullptr;
        }
    }
};

OSStatus DispatchAudioFileStreamParseBytes(const LC32AudioToolboxCall &call) {
    if(!RequireSlots(call, 4) || !Dynarmic_guest_thread_is_registered())
        return kAudio_ParamError;
    auto entry = FindAudioFileStream(SlotU32(call, 0));
    const u32 size = SlotU32(call, 1);
    if(!entry || size > kMaximumAudioBytes) return kAudio_ParamError;
    std::vector<uint8_t> bytes(size ? size : 1);
    if(!ReadGuestBytes(SlotU32(call, 2), size, bytes.data()))
        return kAudio_ParamError;
    std::lock_guard<std::recursive_mutex> lock(entry->mutex);
    if(entry->closed) return kAudio_ParamError;
    if(entry->parsing) return kAudioFileStreamError_IllegalOperation;
    AudioFileStreamParseScope scope(*entry);
    const OSStatus status = AudioFileStreamParseBytes(entry->stream, size,
        bytes.data(), static_cast<AudioFileStreamParseFlags>(SlotU32(call, 3)));
    return status == noErr ? entry->callbackError : status;
}

// Only these two POD properties have different element strides. All other
// supported properties contain fixed-width scalars/bytes, never host pointers.
bool AudioFileStreamPropertyLayout(u32 property, u32 &guestStride,
                                  u32 &hostStride) {
    guestStride = hostStride = 1;
    switch(property) {
        case kAudioFileStreamProperty_FormatList:
            guestStride = 44;
            hostStride = sizeof(AudioFormatListItem);
            return true;
        case kAudioFileStreamProperty_PacketToFrame:
        case kAudioFileStreamProperty_FrameToPacket:
            guestStride = 20;
            hostStride = sizeof(AudioFramePacketTranslation);
            return true;
        case kAudioFileStreamProperty_ReadyToProducePackets:
        case kAudioFileStreamProperty_FileFormat:
        case kAudioFileStreamProperty_DataFormat:
        case kAudioFileStreamProperty_MagicCookieData:
        case kAudioFileStreamProperty_AudioDataByteCount:
        case kAudioFileStreamProperty_AudioDataPacketCount:
        case kAudioFileStreamProperty_MaximumPacketSize:
        case kAudioFileStreamProperty_DataOffset:
        case kAudioFileStreamProperty_ChannelLayout:
        case kAudioFileStreamProperty_PacketToByte:
        case kAudioFileStreamProperty_ByteToPacket:
        case kAudioFileStreamProperty_PacketTableInfo:
        case kAudioFileStreamProperty_PacketSizeUpperBound:
        case kAudioFileStreamProperty_AverageBytesPerPacket:
        case kAudioFileStreamProperty_BitRate:
            return true;
        default:
            // InfoDictionary requires CF object ownership, not a byte copy.
            return false;
    }
}

static_assert(offsetof(AudioFormatListItem, mChannelLayoutTag) == 40);
static_assert(offsetof(AudioFramePacketTranslation, mFrameOffsetInPacket) == 16);
static_assert(sizeof(AudioBytePacketTranslation) == 24);
static_assert(sizeof(AudioFilePacketTableInfo) == 16);

OSStatus DispatchAudioFileStreamProperty(const LC32AudioToolboxCall &call,
                                        LC32AudioToolboxOpcode opcode) {
    if(!RequireSlots(call, 4)) return kAudio_ParamError;
    auto entry = FindAudioFileStream(SlotU32(call, 0));
    if(!entry) return kAudio_ParamError;
    const u32 property = SlotU32(call, 1);
    u32 guestStride = 0, hostStride = 0;
    if(!AudioFileStreamPropertyLayout(property, guestStride, hostStride))
        return kAudioFileStreamError_UnsupportedProperty;
    std::lock_guard<std::recursive_mutex> lock(entry->mutex);
    if(entry->closed) return kAudio_ParamError;
    if(opcode == LC32AudioToolboxOpAudioFileStreamGetPropertyInfo) {
        UInt32 size = 0;
        Boolean writable = false;
        OSStatus status = AudioFileStreamGetPropertyInfo(entry->stream,
            property, &size, &writable);
        if(status != noErr) return status;
        if(size % hostStride) return kAudioFileStreamError_BadPropertySize;
        size = size / hostStride * guestStride;
        if((SlotU32(call, 2) && !WriteGuestU32(SlotU32(call, 2), size)) ||
           (SlotU32(call, 3) &&
            !WriteGuestBytes(SlotU32(call, 3), sizeof(writable), &writable)))
            return kAudio_ParamError;
        return noErr;
    }
    const bool setting = opcode == LC32AudioToolboxOpAudioFileStreamSetProperty;
    u32 size = SlotU32(call, 2);
    if(!setting && !ReadGuestU32(SlotU32(call, 2), size)) return kAudio_ParamError;
    if(size > kMaximumPropertyBytes || (size && !SlotU32(call, 3)) ||
       uint64_t{SlotU32(call, 3)} + size > uint64_t{UINT32_MAX} + 1)
        return kAudio_ParamError;
    if(size % guestStride) return kAudioFileStreamError_BadPropertySize;
    const u32 nativeSize = size / guestStride * hostStride;
    std::vector<uint8_t> bytes(nativeSize ? nativeSize : 1);
    const bool translation = property == kAudioFileStreamProperty_PacketToFrame ||
        property == kAudioFileStreamProperty_FrameToPacket ||
        property == kAudioFileStreamProperty_PacketToByte ||
        property == kAudioFileStreamProperty_ByteToPacket;
    if(setting || translation) {
        if(guestStride == hostStride) {
            if(!ReadGuestBytes(SlotU32(call, 3), size, bytes.data()))
                return kAudio_ParamError;
        } else {
            for(u32 source = 0, dest = 0; source < size;
                source += guestStride, dest += hostStride) {
                if(!ReadGuestBytes(SlotU32(call, 3) + source, guestStride,
                        bytes.data() + dest)) return kAudio_ParamError;
            }
        }
    }
    if(setting) return AudioFileStreamSetProperty(entry->stream, property,
        nativeSize, bytes.data());
    UInt32 returnedSize = nativeSize;
    OSStatus status = AudioFileStreamGetProperty(entry->stream, property,
        &returnedSize, bytes.data());
    if(returnedSize % hostStride) return kAudioFileStreamError_BadPropertySize;
    const u32 guestSize = returnedSize / hostStride * guestStride;
    if(!WriteGuestU32(SlotU32(call, 2), guestSize)) return kAudio_ParamError;
    if(status == noErr) {
        if(returnedSize > nativeSize) return kAudio_ParamError;
        if(guestStride == hostStride) {
            if(!WriteGuestBytes(SlotU32(call, 3), guestSize, bytes.data()))
                return kAudio_ParamError;
        } else {
            for(u32 source = 0, dest = 0; source < returnedSize;
                source += hostStride, dest += guestStride) {
                if(!WriteGuestBytes(SlotU32(call, 3) + dest, guestStride,
                        bytes.data() + source)) return kAudio_ParamError;
            }
        }
    }
    return status;
}

OSStatus DispatchAudioFileStreamSeek(const LC32AudioToolboxCall &call) {
    if(!RequireSlots(call, 4)) return kAudio_ParamError;
    auto entry = FindAudioFileStream(SlotU32(call, 0));
    u32 flags = 0;
    if(!entry || !ReadGuestU32(SlotU32(call, 3), flags) || !SlotU32(call, 2))
        return kAudio_ParamError;
    std::lock_guard<std::recursive_mutex> lock(entry->mutex);
    if(entry->closed) return kAudio_ParamError;
    SInt64 offset = 0;
    auto nativeFlags = static_cast<AudioFileStreamSeekFlags>(flags);
    const OSStatus status = AudioFileStreamSeek(entry->stream,
        static_cast<SInt64>(call.slots[1]), &offset, &nativeFlags);
    if(status == noErr &&
       (!WriteGuestBytes(SlotU32(call, 2), sizeof(offset), &offset) ||
        !WriteGuestU32(SlotU32(call, 3), nativeFlags))) return kAudio_ParamError;
    return status;
}

OSStatus DispatchAudioFileStreamClose(const LC32AudioToolboxCall &call) {
    if(!RequireSlots(call, 1)) return kAudio_ParamError;
    auto entry = FindAudioFileStream(SlotU32(call, 0));
    if(!entry) return kAudio_ParamError;
    std::lock_guard<std::recursive_mutex> lock(entry->mutex);
    if(entry->closed) return kAudio_ParamError;
    entry->closed = true;
    {
        std::lock_guard<std::mutex> mapLock(audioFileStreamsMutex);
        audioFileStreams.erase(entry->token);
    }
    if(entry->parsing) return noErr;
    const OSStatus status = AudioFileStreamClose(entry->stream);
    entry->stream = nullptr;
    return status;
}

} // namespace

extern "C" u32 LC32_AudioToolbox_Dispatch(u32 opcode, u32 guestCall, u32) {
    LC32AudioToolboxCall call;
    if(!ReadAudioToolboxCall(guestCall, call))
        return static_cast<u32>(kAudio_ParamError);

    switch(static_cast<LC32AudioToolboxOpcode>(opcode)) {
        case LC32AudioToolboxOpExtAudioFileOpenURL: {
            if(!RequireSlots(call, 2) || !SlotU32(call, 1))
                return static_cast<u32>(kAudio_ParamError);
            ExtAudioFileRef file = nullptr;
            const OSStatus status = ExtAudioFileOpenURL(
                SlotHostObject<CFURLRef>(call, 0), &file);
            if(status != noErr) return static_cast<u32>(status);
            return static_cast<u32>(PublishExtAudioFile(file, SlotU32(call, 1)));
        }
        case LC32AudioToolboxOpExtAudioFileWrapAudioFileID: {
            if(!RequireSlots(call, 3) || !SlotU32(call, 2) ||
               !WriteGuestU32(SlotU32(call, 2), 0)) {
                return static_cast<u32>(kAudio_ParamError);
            }
            auto input = FindAudioFile(SlotU32(call, 0));
            if(!input) return static_cast<u32>(kAudio_ParamError);
            std::lock_guard<std::mutex> lock(input->mutex);
            if(!input->file) return static_cast<u32>(kAudio_ParamError);
            ExtAudioFileRef file = nullptr;
            OSStatus status;
            {
                AudioToolboxGuestHostCallQuiescence quiescence;
                status = ExtAudioFileWrapAudioFileID(
                    input->file, SlotU32(call, 1) != 0, &file);
            }
            if(status != noErr) return static_cast<u32>(status);
            // Native Wrap borrows the AudioFileID. Disposing this wrapper
            // (including on publication failure) must not close the input.
            return static_cast<u32>(PublishExtAudioFile(file, SlotU32(call, 2)));
        }
        case LC32AudioToolboxOpExtAudioFileDispose: {
            if(!RequireSlots(call, 1))
                return static_cast<u32>(kAudio_ParamError);
            auto entry = TakeExtAudioFile(SlotU32(call, 0));
            if(!entry) return static_cast<u32>(kAudio_ParamError);
            std::lock_guard<std::mutex> lock(entry->mutex);
            if(!entry->file) return static_cast<u32>(kAudio_ParamError);
            const OSStatus status = ExtAudioFileDispose(entry->file);
            entry->file = nullptr;
            return static_cast<u32>(status);
        }
        case LC32AudioToolboxOpExtAudioFileGetProperty:
            return static_cast<u32>(DispatchExtAudioFileGetProperty(call));
        case LC32AudioToolboxOpExtAudioFileSetProperty:
            return static_cast<u32>(DispatchExtAudioFileSetProperty(call));
        case LC32AudioToolboxOpExtAudioFileRead:
            return static_cast<u32>(DispatchExtAudioFileRead(call));
        case LC32AudioToolboxOpExtAudioFileSeek: {
            if(!RequireSlots(call, 2))
                return static_cast<u32>(kAudio_ParamError);
            auto entry = FindExtAudioFile(SlotU32(call, 0));
            if(!entry) return static_cast<u32>(kAudio_ParamError);
            std::lock_guard<std::mutex> lock(entry->mutex);
            if(!entry->file)
                return static_cast<u32>(kAudio_ParamError);
            return static_cast<u32>(ExtAudioFileSeek(entry->file,
                static_cast<SInt64>(call.slots[1])));
        }
        case LC32AudioToolboxOpExtAudioFileTell: {
            if(!RequireSlots(call, 2) || !SlotU32(call, 1))
                return static_cast<u32>(kAudio_ParamError);
            auto entry = FindExtAudioFile(SlotU32(call, 0));
            if(!entry) return static_cast<u32>(kAudio_ParamError);
            SInt64 frameOffset = 0;
            OSStatus status;
            {
                std::lock_guard<std::mutex> lock(entry->mutex);
                if(!entry->file)
                    return static_cast<u32>(kAudio_ParamError);
                status = ExtAudioFileTell(entry->file, &frameOffset);
            }
            if(status != noErr) return static_cast<u32>(status);
            if(!WriteGuestBytes(SlotU32(call, 1), sizeof(frameOffset),
                    &frameOffset)) {
                return static_cast<u32>(kAudio_ParamError);
            }
            return static_cast<u32>(noErr);
        }
        case LC32AudioToolboxOpAudioSessionGetProperty:
            return static_cast<u32>(
                DispatchAudioSessionGetProperty(call));
        case LC32AudioToolboxOpAudioSessionGetPropertySize:
            return static_cast<u32>(
                DispatchAudioSessionGetPropertySize(call));
        case LC32AudioToolboxOpAudioSessionSetActive:
            return static_cast<u32>(
                DispatchAudioSessionSetActive(call));
        case LC32AudioToolboxOpAudioSessionSetActiveWithFlags:
            return static_cast<u32>(
                DispatchAudioSessionSetActiveWithFlags(call));
        case LC32AudioToolboxOpAudioSessionSetProperty:
            return static_cast<u32>(
                DispatchAudioSessionSetProperty(call));
        case LC32AudioToolboxOpAudioFileOpenURL: {
            if(!RequireSlots(call, 4) || !SlotU32(call, 3))
                return static_cast<u32>(kAudio_ParamError);
            AudioFileID file = nullptr;
            const OSStatus status = AudioFileOpenURL(
                SlotHostObject<CFURLRef>(call, 0),
                static_cast<AudioFilePermissions>(SlotU32(call, 1)),
                SlotU32(call, 2), &file);
            if(status != noErr) return static_cast<u32>(status);
            return static_cast<u32>(
                PublishAudioFile(file, SlotU32(call, 3)));
        }
        case LC32AudioToolboxOpAudioFileOpenWithCallbacks: {
            if(!RequireSlots(call, 7) || !SlotU32(call, 1) ||
               !SlotU32(call, 3) || !SlotU32(call, 6) ||
               !WriteGuestU32(SlotU32(call, 6), 0)) {
                return static_cast<u32>(kAudio_ParamError);
            }
            auto context = std::make_unique<AudioFileCallbackContext>();
            context->guestClientData = SlotU32(call, 0);
            context->guestReadFunction = SlotU32(call, 1);
            context->guestWriteFunction = SlotU32(call, 2);
            context->guestGetSizeFunction = SlotU32(call, 3);
            context->guestSetSizeFunction = SlotU32(call, 4);

            AudioFileID file = nullptr;
            const OSStatus status = AudioFileOpenWithCallbacks(
                context.get(), AudioFileReadCallbackBridge,
                context->guestWriteFunction
                    ? AudioFileWriteCallbackBridge : nullptr,
                AudioFileGetSizeCallbackBridge,
                context->guestSetSizeFunction
                    ? AudioFileSetSizeCallbackBridge : nullptr,
                SlotU32(call, 5), &file);
            if(status != noErr) return static_cast<u32>(status);
            return static_cast<u32>(PublishAudioFile(
                file, SlotU32(call, 6), std::move(context)));
        }
        case LC32AudioToolboxOpAudioFileStreamOpen:
            return static_cast<u32>(DispatchAudioFileStreamOpen(call));
        case LC32AudioToolboxOpAudioFileStreamParseBytes:
            return static_cast<u32>(DispatchAudioFileStreamParseBytes(call));
        case LC32AudioToolboxOpAudioFileStreamGetPropertyInfo:
        case LC32AudioToolboxOpAudioFileStreamGetProperty:
        case LC32AudioToolboxOpAudioFileStreamSetProperty:
            return static_cast<u32>(DispatchAudioFileStreamProperty(call,
                static_cast<LC32AudioToolboxOpcode>(opcode)));
        case LC32AudioToolboxOpAudioFileStreamSeek:
            return static_cast<u32>(DispatchAudioFileStreamSeek(call));
        case LC32AudioToolboxOpAudioFileStreamClose:
            return static_cast<u32>(DispatchAudioFileStreamClose(call));
        case LC32AudioToolboxOpAudioFileGetProperty:
            return static_cast<u32>(DispatchAudioFileGetProperty(call));
        case LC32AudioToolboxOpAudioFileReadBytes:
            return static_cast<u32>(DispatchAudioFileReadBytes(call));
        case LC32AudioToolboxOpAudioFileClose: {
            if(!RequireSlots(call, 1))
                return static_cast<u32>(kAudio_ParamError);
            auto entry = TakeAudioFile(SlotU32(call, 0));
            if(!entry) return static_cast<u32>(kAudio_ParamError);
            std::lock_guard<std::mutex> lock(entry->mutex);
            if(!entry->file) return static_cast<u32>(kAudio_ParamError);
            const OSStatus status = AudioFileClose(entry->file);
            entry->file = nullptr;
            return static_cast<u32>(status);
        }
        case LC32AudioToolboxOpAudioFileCreateWithURL: {
            if(!RequireSlots(call, 5) || !SlotHostObject<CFURLRef>(call, 0) ||
               !SlotU32(call, 2) ||
               !SlotU32(call, 4)) {
                return static_cast<u32>(kAudio_ParamError);
            }
            AudioStreamBasicDescription format = {};
            if(Dynarmic_mem_1read(SlotU32(call, 2), sizeof(format),
                    reinterpret_cast<char *>(&format)) != 0) {
                return static_cast<u32>(kAudio_ParamError);
            }
            AudioFileID file = nullptr;
            const OSStatus status = AudioFileCreateWithURL(
                SlotHostObject<CFURLRef>(call, 0), SlotU32(call, 1),
                &format, SlotU32(call, 3), &file);
            if(status != noErr) return static_cast<u32>(status);
            return static_cast<u32>(
                PublishAudioFile(file, SlotU32(call, 4)));
        }
        case LC32AudioToolboxOpAudioFileGetPropertyInfo:
            return static_cast<u32>(
                DispatchAudioFileGetPropertyInfo(call));
        case LC32AudioToolboxOpAudioFileCountUserData:
            return static_cast<u32>(
                DispatchAudioFileCountUserData(call));
        case LC32AudioToolboxOpAudioFileGetUserDataSize:
            return static_cast<u32>(
                DispatchAudioFileGetUserDataSize(call));
        case LC32AudioToolboxOpAudioFileGetUserData:
            return static_cast<u32>(
                DispatchAudioFileGetUserData(call));
        case LC32AudioToolboxOpAudioFileReadPackets:
            return static_cast<u32>(
                DispatchAudioFileReadPackets(call));
        case LC32AudioToolboxOpAudioFileReadPacketData:
            return static_cast<u32>(
                DispatchAudioFileReadPacketData(call));
        case LC32AudioToolboxOpAudioFileWriteBytes:
            return static_cast<u32>(
                DispatchAudioFileWriteBytes(call));
        case LC32AudioToolboxOpAudioFileWritePackets:
            return static_cast<u32>(
                DispatchAudioFileWritePackets(call));
        case LC32AudioToolboxOpAudioConverterNew:
            return static_cast<u32>(
                DispatchAudioConverterNew(call));
        case LC32AudioToolboxOpAudioConverterDispose:
            return static_cast<u32>(
                DispatchAudioConverterDispose(call));
        case LC32AudioToolboxOpAudioConverterReset:
            return static_cast<u32>(
                DispatchAudioConverterReset(call));
        case LC32AudioToolboxOpAudioConverterGetProperty:
            return static_cast<u32>(
                DispatchAudioConverterGetProperty(call));
        case LC32AudioToolboxOpAudioConverterSetProperty:
            return static_cast<u32>(
                DispatchAudioConverterSetProperty(call));
        case LC32AudioToolboxOpAudioFormatGetPropertyInfo:
            return static_cast<u32>(
                DispatchAudioFormatGetPropertyInfo(call));
        case LC32AudioToolboxOpAudioFormatGetProperty:
            return static_cast<u32>(
                DispatchAudioFormatGetProperty(call));
        case LC32AudioToolboxOpAudioConverterConvertBuffer:
            return static_cast<u32>(
                DispatchAudioConverterConvertBuffer(call));
        case LC32AudioToolboxOpAudioConverterFillComplexBuffer:
            return static_cast<u32>(
                DispatchAudioConverterFillComplexBuffer(call));
        case LC32AudioToolboxOpAudioQueueNewInput:
            return static_cast<u32>(DispatchAudioQueueNewInput(call));
        case LC32AudioToolboxOpAudioQueueNewOutput:
            return static_cast<u32>(DispatchAudioQueueNewOutput(call));
        case LC32AudioToolboxOpAudioQueueAllocateBuffer:
            return static_cast<u32>(
                DispatchAudioQueueAllocateBuffer(call));
        case LC32AudioToolboxOpAudioQueueEnqueueBuffer:
            return static_cast<u32>(
                DispatchAudioQueueEnqueueBuffer(call));
        case LC32AudioToolboxOpAudioQueueEnqueueBufferWithParameters:
            return static_cast<u32>(DispatchAudioQueueEnqueueBuffer(call, true));
        case LC32AudioToolboxOpAudioQueueSetOfflineRenderFormat:
            return static_cast<u32>(DispatchAudioQueueSetOfflineRenderFormat(call));
        case LC32AudioToolboxOpAudioQueueOfflineRender:
            return static_cast<u32>(DispatchAudioQueueOfflineRender(call));
        case LC32AudioToolboxOpAudioQueueFreeBuffer:
            return static_cast<u32>(DispatchAudioQueueFreeBuffer(call));
        case LC32AudioToolboxOpAudioQueueGetProperty:
            return static_cast<u32>(DispatchAudioQueueGetProperty(call));
        case LC32AudioToolboxOpAudioQueueSetProperty:
            return static_cast<u32>(DispatchAudioQueueSetProperty(call));
        case LC32AudioToolboxOpAudioQueueSetParameter:
            return static_cast<u32>(
                DispatchAudioQueueSetParameter(call));
        case LC32AudioToolboxOpAudioQueueGetParameter:
            return static_cast<u32>(DispatchAudioQueueGetParameter(call));
        case LC32AudioToolboxOpAudioQueueGetPropertySize:
            return static_cast<u32>(DispatchAudioQueueGetPropertySize(call));
        case LC32AudioToolboxOpAudioQueueDeviceTranslateTime:
            return static_cast<u32>(DispatchAudioQueueDeviceTranslateTime(call));
        case LC32AudioToolboxOpAudioQueueDeviceGetNearestStartTime:
            return static_cast<u32>(
                DispatchAudioQueueDeviceGetNearestStartTime(call));
        case LC32AudioToolboxOpAudioQueueAddPropertyListener:
            return static_cast<u32>(
                DispatchAudioQueueAddPropertyListener(call));
        case LC32AudioToolboxOpAudioQueueRemovePropertyListener:
            return static_cast<u32>(
                DispatchAudioQueueRemovePropertyListener(call));
        case LC32AudioToolboxOpAudioQueuePrime:
            return static_cast<u32>(DispatchAudioQueuePrime(call));
        case LC32AudioToolboxOpAudioQueueCallbackEnter:
            return static_cast<u32>(
                DispatchAudioQueueCallbackScope(call, true));
        case LC32AudioToolboxOpAudioQueueCallbackLeave:
            return static_cast<u32>(
                DispatchAudioQueueCallbackScope(call, false));
        case LC32AudioToolboxOpAudioQueueDeviceGetCurrentTime:
            return static_cast<u32>(
                DispatchAudioQueueDeviceGetCurrentTime(call));
        case LC32AudioToolboxOpAudioQueueCreateTimeline:
            return static_cast<u32>(
                DispatchAudioQueueCreateTimeline(call));
        case LC32AudioToolboxOpAudioQueueDisposeTimeline:
            return static_cast<u32>(
                DispatchAudioQueueDisposeTimeline(call));
        case LC32AudioToolboxOpAudioQueueGetCurrentTime:
            return static_cast<u32>(
                DispatchAudioQueueGetCurrentTime(call));
        case LC32AudioToolboxOpAudioQueueStart:
            return static_cast<u32>(DispatchAudioQueueStart(call));
        case LC32AudioToolboxOpAudioQueueStop:
            return static_cast<u32>(DispatchAudioQueueStop(call));
        case LC32AudioToolboxOpAudioQueuePause:
            return static_cast<u32>(DispatchAudioQueuePause(call));
        case LC32AudioToolboxOpAudioQueueReset:
            return static_cast<u32>(DispatchAudioQueueReset(call));
        case LC32AudioToolboxOpAudioQueueFlush:
            return static_cast<u32>(DispatchAudioQueueFlush(call));
        case LC32AudioToolboxOpAudioQueueDispose:
            return static_cast<u32>(DispatchAudioQueueDispose(call));
        case LC32AudioToolboxOpRemoteIOOutputStart:
            return static_cast<u32>(DispatchRemoteIOOutputStart(call));
        case LC32AudioToolboxOpRemoteIOOutputSubmit:
            return static_cast<u32>(DispatchRemoteIOOutputSubmit(call));
        case LC32AudioToolboxOpRemoteIOOutputStop:
            return static_cast<u32>(DispatchRemoteIOOutputStop(call));
        case LC32AudioToolboxOpAudioServicesPlaySystemSound:
            return static_cast<u32>(DispatchAudioServicesPlaySound(call, false));
        case LC32AudioToolboxOpAudioServicesPlayAlertSound:
            return static_cast<u32>(DispatchAudioServicesPlaySound(call, true));
    }
    return static_cast<u32>(kAudio_ParamError);
}

extern "C" void LC32_AudioToolbox_ProfileReport(double seconds) {
    if(seconds <= 0) return;
    AudioQueueProfileState snapshot;
    {
        std::lock_guard<std::mutex> lock(audioQueueProfile.mutex);
        if(!audioQueueProfile.enqCalls && !audioQueueProfile.cbCount) return;
        snapshot.enqCalls = audioQueueProfile.enqCalls;
        snapshot.enqWithParamsCalls = audioQueueProfile.enqWithParamsCalls;
        snapshot.enqErrors = audioQueueProfile.enqErrors;
        snapshot.enqTotalTicks = audioQueueProfile.enqTotalTicks;
        snapshot.enqMaxTotalTicks = audioQueueProfile.enqMaxTotalTicks;
        snapshot.enqSetupTicks = audioQueueProfile.enqSetupTicks;
        snapshot.enqMaxSetupTicks = audioQueueProfile.enqMaxSetupTicks;
        snapshot.enqLockTicks = audioQueueProfile.enqLockTicks;
        snapshot.enqMaxLockTicks = audioQueueProfile.enqMaxLockTicks;
        snapshot.enqCopyTicks = audioQueueProfile.enqCopyTicks;
        snapshot.enqMaxCopyTicks = audioQueueProfile.enqMaxCopyTicks;
        snapshot.enqNativeTicks = audioQueueProfile.enqNativeTicks;
        snapshot.enqMaxNativeTicks = audioQueueProfile.enqMaxNativeTicks;
        snapshot.enqWbTicks = audioQueueProfile.enqWbTicks;
        snapshot.enqMaxWbTicks = audioQueueProfile.enqMaxWbTicks;
        snapshot.ge5 = audioQueueProfile.ge5;
        snapshot.ge16 = audioQueueProfile.ge16;
        snapshot.ge33 = audioQueueProfile.ge33;
        snapshot.ge50 = audioQueueProfile.ge50;
        snapshot.ge100 = audioQueueProfile.ge100;
        snapshot.tsValid = audioQueueProfile.tsValid;
        snapshot.tsInvalid = audioQueueProfile.tsInvalid;
        snapshot.hasLead = audioQueueProfile.hasLead;
        snapshot.minLeadMs = audioQueueProfile.minLeadMs;
        snapshot.maxLeadMs = audioQueueProfile.maxLeadMs;
        snapshot.cbCount = audioQueueProfile.cbCount;
        snapshot.cbDryCount = audioQueueProfile.cbDryCount;
        snapshot.cbBridgeTicks = audioQueueProfile.cbBridgeTicks;
        snapshot.cbMaxBridgeTicks = audioQueueProfile.cbMaxBridgeTicks;
        snapshot.cbPickupTicks = audioQueueProfile.cbPickupTicks;
        snapshot.cbMaxPickupTicks = audioQueueProfile.cbMaxPickupTicks;
        snapshot.cbGapMaxTicks = audioQueueProfile.cbGapMaxTicks;
        snapshot.cbScopeTicks = audioQueueProfile.cbScopeTicks;
        snapshot.spikeCount = audioQueueProfile.spikeCount;
        for(size_t i = 0; i < snapshot.spikeCount; ++i)
            snapshot.spikes[i] = audioQueueProfile.spikes[i];

        audioQueueProfile.enqCalls = 0;
        audioQueueProfile.enqWithParamsCalls = 0;
        audioQueueProfile.enqErrors = 0;
        audioQueueProfile.enqTotalTicks = 0;
        audioQueueProfile.enqMaxTotalTicks = 0;
        audioQueueProfile.enqSetupTicks = 0;
        audioQueueProfile.enqMaxSetupTicks = 0;
        audioQueueProfile.enqLockTicks = 0;
        audioQueueProfile.enqMaxLockTicks = 0;
        audioQueueProfile.enqCopyTicks = 0;
        audioQueueProfile.enqMaxCopyTicks = 0;
        audioQueueProfile.enqNativeTicks = 0;
        audioQueueProfile.enqMaxNativeTicks = 0;
        audioQueueProfile.enqWbTicks = 0;
        audioQueueProfile.enqMaxWbTicks = 0;
        audioQueueProfile.ge5 = 0;
        audioQueueProfile.ge16 = 0;
        audioQueueProfile.ge33 = 0;
        audioQueueProfile.ge50 = 0;
        audioQueueProfile.ge100 = 0;
        audioQueueProfile.tsValid = 0;
        audioQueueProfile.tsInvalid = 0;
        audioQueueProfile.hasLead = false;
        audioQueueProfile.minLeadMs = 0;
        audioQueueProfile.maxLeadMs = 0;
        audioQueueProfile.cbCount = 0;
        audioQueueProfile.cbDryCount = 0;
        audioQueueProfile.cbBridgeTicks = 0;
        audioQueueProfile.cbMaxBridgeTicks = 0;
        audioQueueProfile.cbPickupTicks = 0;
        audioQueueProfile.cbMaxPickupTicks = 0;
        audioQueueProfile.cbGapMaxTicks = 0;
        audioQueueProfile.cbScopeTicks = 0;
        audioQueueProfile.spikeCount = 0;
    }

    auto rateMs = [&](uint64_t ticks) {
        return AudioQueueTicksToMs(ticks) / seconds;
    };
    fprintf(stderr,
        "LC32PROF   audioqueue%s: enq %.1f/s (params %.1f/s, err %llu) | "
        "total %.1fms/s (max %.1fms) = setup %.1f(max %.1f) + "
        "lock %.1f(max %.1f) + copy %.1f(max %.1f) + native %.1f(max %.1f) + "
        "wb %.1f(max %.1f) | >=5:%llu >=16:%llu >=33:%llu >=50:%llu >=100:%llu\n",
        AudioQueueSkipActualStartTimeEnabled() ? " [notime]" : "",
        snapshot.enqCalls / seconds,
        snapshot.enqWithParamsCalls / seconds,
        (unsigned long long)snapshot.enqErrors,
        rateMs(snapshot.enqTotalTicks),
        AudioQueueTicksToMs(snapshot.enqMaxTotalTicks),
        rateMs(snapshot.enqSetupTicks),
        AudioQueueTicksToMs(snapshot.enqMaxSetupTicks),
        rateMs(snapshot.enqLockTicks),
        AudioQueueTicksToMs(snapshot.enqMaxLockTicks),
        rateMs(snapshot.enqCopyTicks),
        AudioQueueTicksToMs(snapshot.enqMaxCopyTicks),
        rateMs(snapshot.enqNativeTicks),
        AudioQueueTicksToMs(snapshot.enqMaxNativeTicks),
        rateMs(snapshot.enqWbTicks),
        AudioQueueTicksToMs(snapshot.enqMaxWbTicks),
        (unsigned long long)snapshot.ge5,
        (unsigned long long)snapshot.ge16,
        (unsigned long long)snapshot.ge33,
        (unsigned long long)snapshot.ge50,
        (unsigned long long)snapshot.ge100);
    if(snapshot.hasLead) {
        fprintf(stderr,
            "LC32PROF   audioqueue cb: %.1f/s (dry %llu, gapMax %.1fms) | "
            "bridge %.1fms/s (max %.1fms), pickup %.1fms/s (max %.1fms), "
            "scope %.1fms/s | ts valid=%llu invalid=%llu lead=[%.1f, %.1f]ms\n",
            snapshot.cbCount / seconds,
            (unsigned long long)snapshot.cbDryCount,
            AudioQueueTicksToMs(snapshot.cbGapMaxTicks),
            rateMs(snapshot.cbBridgeTicks),
            AudioQueueTicksToMs(snapshot.cbMaxBridgeTicks),
            rateMs(snapshot.cbPickupTicks),
            AudioQueueTicksToMs(snapshot.cbMaxPickupTicks),
            rateMs(snapshot.cbScopeTicks),
            (unsigned long long)snapshot.tsValid,
            (unsigned long long)snapshot.tsInvalid,
            snapshot.minLeadMs, snapshot.maxLeadMs);
    } else {
        fprintf(stderr,
            "LC32PROF   audioqueue cb: %.1f/s (dry %llu, gapMax %.1fms) | "
            "bridge %.1fms/s (max %.1fms), pickup %.1fms/s (max %.1fms), "
            "scope %.1fms/s | ts valid=%llu invalid=%llu\n",
            snapshot.cbCount / seconds,
            (unsigned long long)snapshot.cbDryCount,
            AudioQueueTicksToMs(snapshot.cbGapMaxTicks),
            rateMs(snapshot.cbBridgeTicks),
            AudioQueueTicksToMs(snapshot.cbMaxBridgeTicks),
            rateMs(snapshot.cbPickupTicks),
            AudioQueueTicksToMs(snapshot.cbMaxPickupTicks),
            rateMs(snapshot.cbScopeTicks),
            (unsigned long long)snapshot.tsValid,
            (unsigned long long)snapshot.tsInvalid);
    }
    if(snapshot.spikeCount > 0) {
        std::sort(snapshot.spikes, snapshot.spikes + snapshot.spikeCount,
            [](const AudioQueueSpikeSample &a, const AudioQueueSpikeSample &b) {
                return a.totalMs > b.totalMs;
            });
        std::string line = "LC32PROF   audioqueue spikes (>=10ms):";
        for(size_t i = 0; i < snapshot.spikeCount; ++i) {
            const auto &s = snapshot.spikes[i];
            char item[192];
            snprintf(item, sizeof(item),
                " t=%.1fs tot=%.1f(s=%.1f l=%.1f c=%.1f n=%.1f w=%.1f) "
                "inF=%d st=%d fl=%u lead=%.1f;",
                s.elapsedSec, s.totalMs, s.setupMs, s.lockMs, s.copyMs,
                s.nativeMs, s.wbMs, s.inFlightBefore, static_cast<int>(s.status),
                static_cast<unsigned>(s.actualFlags), s.leadMs);
            line += item;
        }
        fprintf(stderr, "%s\n", line.c_str());
    }
}
