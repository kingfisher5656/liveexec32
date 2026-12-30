#import <AudioToolbox/AudioToolbox.h>
#import <LC32/LC32.h>
#import <objc/runtime.h>

#include <errno.h>
#include <math.h>
#include <pthread.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#import "LC32AudioToolboxBridge.h"

#ifndef LC32_TRACE_AUDIO_OUTPUT
#define LC32_TRACE_AUDIO_OUTPUT 0
#endif

#if LC32_TRACE_AUDIO_OUTPUT
#include <stdio.h>
#endif

static pthread_once_t LC32AudioToolboxDispatcherOnce = PTHREAD_ONCE_INIT;
static uint64_t LC32AudioToolboxDispatcherAddress;

static void LC32AudioToolboxResolveDispatcher(void) {
    LC32AudioToolboxDispatcherAddress =
        LC32Dlsym("LC32_AudioToolbox_Dispatch", YES);
}

static uint32_t LC32AudioToolboxDispatch(LC32AudioToolboxOpcode opcode,
                                         const uint64_t *slots,
                                         uint32_t slotCount) {
    if(slotCount > LC32AudioToolboxMaxSlots) return (uint32_t)kAudio_ParamError;
    pthread_once(&LC32AudioToolboxDispatcherOnce,
        LC32AudioToolboxResolveDispatcher);
    if(!LC32AudioToolboxDispatcherAddress) return (uint32_t)kAudio_ParamError;

    LC32AudioToolboxCall call = {
        .version = LC32AudioToolboxABIVersion,
        .slotCount = slotCount,
    };
    if(slotCount) memcpy(call.slots, slots, slotCount * sizeof(*slots));
    return LC32InvokeHostCRet32(LC32AudioToolboxDispatcherAddress,
        (uint32_t)opcode, (uint32_t)(uintptr_t)&call);
}

#define LC32_AUDIO_CALL(opcode, ...) \
    LC32AudioToolboxDispatch((opcode), (const uint64_t[]){__VA_ARGS__}, \
        (uint32_t)(sizeof((const uint64_t[]){__VA_ARGS__}) / sizeof(uint64_t)))
#define LC32_AUDIO_U32(value) ((uint64_t)(uint32_t)(value))

typedef struct LC32GuestAudioQueueBuffer {
    uint32_t audioDataBytesCapacity;
    uint32_t audioData;
    uint32_t audioDataByteSize;
    uint32_t userData;
    uint32_t packetDescriptionCapacity;
    uint32_t packetDescriptions;
    uint32_t packetDescriptionCount;
} LC32GuestAudioQueueBuffer;

typedef struct LC32GuestAudioQueueInputCallbackStorage {
    AudioTimeStamp timeStamp;
    uint32_t packetCount;
    uint32_t packetDescriptions;
} LC32GuestAudioQueueInputCallbackStorage;

typedef struct LC32GuestAudioQueueAllocation {
    struct LC32GuestAudioQueueAllocation *next;
    AudioQueueRef queue;
    LC32GuestAudioQueueInputCallbackStorage callbackStorage;
    LC32GuestAudioQueueBuffer buffer;
} LC32GuestAudioQueueAllocation;

typedef struct LC32GuestAudioQueueLifecycle {
    struct LC32GuestAudioQueueLifecycle *next;
    AudioQueueRef queue;
    pthread_mutex_t mutex;
    uint32_t users;
    BOOL disposing;
    BOOL removed;
} LC32GuestAudioQueueLifecycle;

_Static_assert(sizeof(LC32GuestAudioQueueBuffer) == 28,
    "ARM32 AudioQueueBuffer layout changed");
_Static_assert(sizeof(AudioTimeStamp) == 64,
    "ARM32 AudioTimeStamp layout changed");
_Static_assert(offsetof(LC32GuestAudioQueueInputCallbackStorage,
    packetCount) == 64, "AudioQueue callback scratch layout changed");

static pthread_mutex_t LC32AudioQueueAllocationsMutex =
    PTHREAD_MUTEX_INITIALIZER;
static LC32GuestAudioQueueAllocation *LC32AudioQueueAllocations;
static pthread_mutex_t LC32AudioQueueLifecyclesMutex =
    PTHREAD_MUTEX_INITIALIZER;
static LC32GuestAudioQueueLifecycle *LC32AudioQueueLifecycles;
enum {
    LC32AudioQueueMaximumAllocationBytes = 256u * 1024u * 1024u,
};

static size_t LC32AudioQueueAlign8(size_t value) {
    return (value + 7u) & ~(size_t)7u;
}

static LC32GuestAudioQueueLifecycle *LC32AudioQueueCreateLifecycle(
        AudioQueueRef queue) {
    LC32GuestAudioQueueLifecycle *lifecycle =
        calloc(1, sizeof(*lifecycle));
    if(!lifecycle) return NULL;
    lifecycle->queue = queue;
    if(pthread_mutex_init(&lifecycle->mutex, NULL)) {
        free(lifecycle);
        return NULL;
    }

    pthread_mutex_lock(&LC32AudioQueueLifecyclesMutex);
    for(LC32GuestAudioQueueLifecycle *candidate =
            LC32AudioQueueLifecycles; candidate;
            candidate = candidate->next) {
        if(candidate->queue == queue && !candidate->removed) {
            pthread_mutex_unlock(&LC32AudioQueueLifecyclesMutex);
            pthread_mutex_destroy(&lifecycle->mutex);
            free(lifecycle);
            return NULL;
        }
    }
    lifecycle->next = LC32AudioQueueLifecycles;
    LC32AudioQueueLifecycles = lifecycle;
    pthread_mutex_unlock(&LC32AudioQueueLifecyclesMutex);
    return lifecycle;
}

static void LC32AudioQueueReleaseLifecycleReference(
        LC32GuestAudioQueueLifecycle *lifecycle) {
    BOOL destroy = NO;
    pthread_mutex_lock(&LC32AudioQueueLifecyclesMutex);
    if(lifecycle->users) --lifecycle->users;
    destroy = lifecycle->removed && lifecycle->users == 0;
    pthread_mutex_unlock(&LC32AudioQueueLifecyclesMutex);
    if(destroy) {
        pthread_mutex_destroy(&lifecycle->mutex);
        free(lifecycle);
    }
}

static LC32GuestAudioQueueLifecycle *LC32AudioQueueAcquireLifecycle(
        AudioQueueRef queue) {
    LC32GuestAudioQueueLifecycle *lifecycle = NULL;
    pthread_mutex_lock(&LC32AudioQueueLifecyclesMutex);
    for(LC32GuestAudioQueueLifecycle *candidate =
            LC32AudioQueueLifecycles; candidate;
            candidate = candidate->next) {
        if(candidate->queue == queue && !candidate->removed) {
            lifecycle = candidate;
            ++lifecycle->users;
            break;
        }
    }
    pthread_mutex_unlock(&LC32AudioQueueLifecyclesMutex);
    if(!lifecycle) return NULL;

    pthread_mutex_lock(&lifecycle->mutex);
    if(lifecycle->removed || lifecycle->disposing) {
        pthread_mutex_unlock(&lifecycle->mutex);
        LC32AudioQueueReleaseLifecycleReference(lifecycle);
        return NULL;
    }
    return lifecycle;
}

static void LC32AudioQueueReleaseLifecycle(
        LC32GuestAudioQueueLifecycle *lifecycle) {
    pthread_mutex_unlock(&lifecycle->mutex);
    LC32AudioQueueReleaseLifecycleReference(lifecycle);
}

static void LC32AudioQueueRemoveLifecycleLocked(
        LC32GuestAudioQueueLifecycle *lifecycle) {
    pthread_mutex_lock(&LC32AudioQueueLifecyclesMutex);
    LC32GuestAudioQueueLifecycle **cursor = &LC32AudioQueueLifecycles;
    while(*cursor && *cursor != lifecycle) cursor = &(*cursor)->next;
    if(*cursor == lifecycle) *cursor = lifecycle->next;
    lifecycle->removed = YES;
    pthread_mutex_unlock(&LC32AudioQueueLifecyclesMutex);
}

static void LC32AudioQueueTrackAllocation(
        LC32GuestAudioQueueAllocation *allocation) {
    pthread_mutex_lock(&LC32AudioQueueAllocationsMutex);
    allocation->next = LC32AudioQueueAllocations;
    LC32AudioQueueAllocations = allocation;
    pthread_mutex_unlock(&LC32AudioQueueAllocationsMutex);
}

static void LC32AudioQueueReleaseAllocations(AudioQueueRef queue) {
    LC32GuestAudioQueueAllocation *released = NULL;
    pthread_mutex_lock(&LC32AudioQueueAllocationsMutex);
    LC32GuestAudioQueueAllocation **cursor = &LC32AudioQueueAllocations;
    while(*cursor) {
        LC32GuestAudioQueueAllocation *allocation = *cursor;
        if(allocation->queue != queue) {
            cursor = &allocation->next;
            continue;
        }
        *cursor = allocation->next;
        allocation->next = released;
        released = allocation;
    }
    pthread_mutex_unlock(&LC32AudioQueueAllocationsMutex);
    while(released) {
        LC32GuestAudioQueueAllocation *next = released->next;
        free(released);
        released = next;
    }
}

/* Invoked by the host only after a dispose requested from inside a queue
 * callback has drained all callbacks/users and detached the native mirrors.
 * Keeping this in the guest preserves malloc ownership without leaking every
 * buffer allocated by a queue which disposes itself from its callback. */
static void LC32AudioQueueReleaseDeferredAllocations(AudioQueueRef queue) {
    LC32AudioQueueReleaseAllocations(queue);
}

static void LC32AudioQueueCallbackScope(AudioQueueRef queue, BOOL entering) {
    if(!queue) return;
    (void)LC32_AUDIO_CALL(entering
        ? LC32AudioToolboxOpAudioQueueCallbackEnter
        : LC32AudioToolboxOpAudioQueueCallbackLeave,
        LC32_AUDIO_U32((uintptr_t)queue));
}

static void LC32AudioQueueInvokeInputCallback(
        uint32_t callbackAddress, void *userData, AudioQueueRef queue,
        AudioQueueBufferRef buffer,
        LC32GuestAudioQueueInputCallbackStorage *storage) {
    if(!callbackAddress || !storage) return;
    AudioQueueInputCallback callback =
        (AudioQueueInputCallback)(uintptr_t)callbackAddress;
    LC32AudioQueueCallbackScope(queue, YES);
    @try {
        callback(userData, queue, buffer, &storage->timeStamp,
            storage->packetCount,
            (const AudioStreamPacketDescription *)(uintptr_t)
                storage->packetDescriptions);
    } @finally {
        LC32AudioQueueCallbackScope(queue, NO);
    }
}

static void LC32AudioQueueInvokeOutputCallback(
        uint32_t callbackAddress, void *userData, AudioQueueRef queue,
        AudioQueueBufferRef buffer) {
    if(!callbackAddress) return;
    AudioQueueOutputCallback callback =
        (AudioQueueOutputCallback)(uintptr_t)callbackAddress;
    LC32AudioQueueCallbackScope(queue, YES);
    @try {
        callback(userData, queue, buffer);
    } @finally {
        LC32AudioQueueCallbackScope(queue, NO);
    }
}

static void LC32AudioQueueInvokePropertyListener(
        uint32_t callbackAddress, void *userData, AudioQueueRef queue,
        AudioQueuePropertyID property) {
    if(!callbackAddress) return;
    AudioQueuePropertyListenerProc callback =
        (AudioQueuePropertyListenerProc)(uintptr_t)callbackAddress;
    LC32AudioQueueCallbackScope(queue, YES);
    @try {
        callback(userData, queue, property);
    } @finally {
        LC32AudioQueueCallbackScope(queue, NO);
    }
}

/*
 * The old FMOD output bundled by several 32-bit games configures a RemoteIO
 * AudioUnit directly. A host AudioUnit cannot be exposed as a raw pointer to
 * the guest, and its realtime callback cannot consume guest AudioBufferList
 * pointers. Keep a small guest-owned unit which invokes the guest callback.
 * A private host AudioQueue sink consumes the rendered PCM without ever
 * calling emulated code from its realtime thread; if the host route is not
 * available, the same pump falls back to its original silent timing mode.
 * Besides producing audio, the callback is how old FMOD wakes its mixer thread
 * after consuming its ring buffer.
 */
typedef struct {
    AURenderCallback proc;
    void *userData;
} LC32SilentAudioRenderNotify;

typedef struct {
    AudioUnitPropertyID property;
    AudioUnitPropertyListenerProc proc;
    void *userData;
} LC32AudioPropertyListener;

typedef enum {
    LC32SilentAudioUnitKindRemoteIO = 1,
    LC32SilentAudioUnitKindSpatialMixer = 2,
    LC32SilentAudioUnitKindConverter = 3,
    LC32SilentAudioUnitKindMultiChannelMixer = 4,
} LC32SilentAudioUnitKind;

enum {
    /* Unreal Engine 3 (Infinity Blade III) asks for two mono buses per voice,
     * 64 in all; keep headroom above that. */
    LC32SilentAudioMaximumMixerBuses = 128,
    LC32SilentAudioDefaultMixerBuses = 32,
    LC32SilentAudioDefaultMultiChannelMixerBuses = 8,
    /* Per-bus 3D mixer parameters 0..11: Azimuth, Elevation, Distance, Gain,
     * PlaybackRate, Enable, MinGain, MaxGain, ReverbBlend, GlobalReverbGain,
     * OcclusionAttenuation, ObstructionAttenuation. */
    LC32SilentAudioMixerParameterCount = 12,
    LC32SilentAudioMixerMaximumInputChannels = 2,
};

/* kLinearPCMFormatFlagsSampleFraction{Shift,Mask}, spelled out for old SDKs. */
enum {
    LC32LinearPCMSampleFractionShift = 7,
    LC32LinearPCMSampleFractionMask = 0x3F << 7,
};

typedef struct LC32SilentAudioUnit {
    uint32_t magic;
    uint32_t referenceCount;
    LC32SilentAudioUnitKind kind;
    AudioStreamBasicDescription format;
    AudioStreamBasicDescription mixerInputFormats[
        LC32SilentAudioMaximumMixerBuses];
    AURenderCallbackStruct mixerRenderCallbacks[
        LC32SilentAudioMaximumMixerBuses];
    AudioUnitParameterValue mixerParameters[
        LC32SilentAudioMaximumMixerBuses]
        [LC32SilentAudioMixerParameterCount];
    AudioUnitParameterValue mixerLinearGains[
        LC32SilentAudioMaximumMixerBuses];
    AudioUnitParameterValue mixerBusPan[
        LC32SilentAudioMaximumMixerBuses];
    AudioUnitParameterValue mixerOutputVolume;
    AudioUnitParameterValue mixerOutputPan;
    /* Bumped whenever a bus gets a new input format or render callback, so
     * the render thread restarts that bus's resampler. */
    uint32_t mixerInputGenerations[LC32SilentAudioMaximumMixerBuses];
    UInt32 mixerInputBusCount;
    UInt32 maxFramesPerSlice;
    struct LC32SilentAudioUnit *connectedMixer;
    AudioUnitParameterValue outputVolume;
    /* RemoteIO kAudioOutputUnitProperty_EnableIO: [0] input bus (microphone,
     * never captured here), [1] output bus. */
    UInt32 enableIO[2];
    /* RemoteIO input side. Nothing is captured, so the input callback is
     * stored but never run: the client format of microphone samples
     * (Output scope, bus 1) and kAudioOutputUnitProperty_SetInputCallback. */
    AudioStreamBasicDescription microphoneFormat;
    AURenderCallbackStruct inputCallback;
    AURenderCallbackStruct renderCallback;
    LC32SilentAudioRenderNotify *renderNotifies;
    size_t renderNotifyCount;
    LC32AudioPropertyListener *propertyListeners;
    size_t propertyListenerCount;
    pthread_mutex_t mutex;
    pthread_t renderThread;
    uint32_t stopRequested;
    uint32_t started;
    uint32_t hostOutputToken;
    uint32_t hostOutputHealthy;
    uint32_t renderFrames;
    BOOL initialized;
    BOOL renderThreadJoinable;
    BOOL joiningRenderThread;
    BOOL disposed;
} LC32SilentAudioUnit;

/* One enabled mixer input, copied under the mixer lock for a render cycle. */
typedef struct {
    UInt32 bus;
    AURenderCallbackStruct callback;
    AudioStreamBasicDescription format;
    uint32_t generation;
    AudioUnitParameterValue linearGain;
    AudioUnitParameterValue playbackRate;
    AudioUnitParameterValue azimuth;
    AudioUnitParameterValue pan;
} LC32SilentAudioMixerBusSnapshot;

/* Render-thread-only resampler state of one mixer input bus. position is
 * 32.32 fixed point in input frames, relative to the first frame of the next
 * pull; history holds the last two pulled frames (positions -2 and -1). */
typedef struct {
    int64_t position;
    Float64 sampleTime;
    Float32 history[LC32SilentAudioMixerMaximumInputChannels][2];
    uint32_t generation;
    uint32_t lastCycle;
} LC32SilentAudioMixerBusState;

typedef struct {
    UInt32 mNumberBuffers;
    AudioBuffer mBuffers[LC32SilentAudioMixerMaximumInputChannels];
} LC32SilentAudioMixerInputBufferList;

typedef struct {
    LC32SilentAudioUnit *unit;
    AudioStreamBasicDescription format;
    AudioBufferList *bufferList;
    uint8_t *audioData;
    size_t audioBufferStride;
    UInt32 numberBuffers;
    UInt32 numberFrames;
    LC32SilentAudioRenderNotify *renderNotifySnapshot;
    size_t renderNotifySnapshotCapacity;
    LC32SilentAudioMixerBusSnapshot mixerBusSnapshot[
        LC32SilentAudioMaximumMixerBuses];
    LC32SilentAudioMixerBusState mixerBusState[
        LC32SilentAudioMaximumMixerBuses];
    uint32_t mixerCycle;
    LC32SilentAudioMixerInputBufferList mixerInputBufferList;
    /* Raw frames of one input pull (at most LC32SilentAudioMaximumFrames
     * frames of up to two 32-bit channels, one 16-byte-aligned plane per
     * channel) and the Float32 conversion of a whole render cycle's input,
     * one plane of mixerInputCapacityFrames + 2 per channel with the two
     * history frames in front. */
    uint8_t *mixerInputData;
    size_t mixerInputDataBytes;
    Float32 *mixerWork;
    UInt32 mixerInputCapacityFrames;
    int64_t mixerMaximumStep;
    struct timespec interval;
} LC32SilentAudioPump;

enum {
    LC32SilentAudioUnitMagic = 0x4c415531, /* "LAU1" */
    LC32SilentAudioDefaultFrames = 512,
    LC32SilentAudioMaximumFrames = 4096,
    LC32SilentAudioMaximumChannels = 32,
    LC32SilentAudioMaximumBufferBytes = 16u * 1024u * 1024u,
};

static uint8_t LC32SilentRemoteIOComponent;
static uint8_t LC32SilentSpatialMixerComponent;
static uint8_t LC32SilentMultiChannelMixerComponent;
static uint8_t LC32SilentConverterComponent;
static uint32_t LC32PreferredIOBufferDurationBits;

_Static_assert(sizeof(AudioStreamBasicDescription) == 40,
    "ARM32 AudioStreamBasicDescription layout changed");
_Static_assert(sizeof(AURenderCallbackStruct) == 8,
    "ARM32 AURenderCallbackStruct layout changed");
_Static_assert(sizeof(LC32SilentAudioRenderNotify) == 8,
    "ARM32 render-notify tuple layout changed");
_Static_assert(sizeof(AudioUnitConnection) == 12,
    "ARM32 AudioUnitConnection layout changed");
_Static_assert(sizeof(AudioBuffer) == 12,
    "ARM32 AudioBuffer layout changed");
_Static_assert(offsetof(AudioBufferList, mBuffers) == 4 &&
               sizeof(AudioBufferList) == 16,
    "ARM32 AudioBufferList layout changed");

static LC32SilentAudioUnit *LC32SilentAudioUnitForHandle(AudioUnit unit) {
    LC32SilentAudioUnit *silent = (LC32SilentAudioUnit *)(uintptr_t)unit;
    return silent && silent->magic == LC32SilentAudioUnitMagic
        ? silent : NULL;
}

static void LC32SilentAudioRetain(LC32SilentAudioUnit *unit) {
    if(unit) {
        __atomic_add_fetch(&unit->referenceCount, 1, __ATOMIC_RELAXED);
    }
}

static void LC32SilentAudioRelease(LC32SilentAudioUnit *unit) {
    if(!unit || __atomic_sub_fetch(
            &unit->referenceCount, 1, __ATOMIC_ACQ_REL) != 0) {
        return;
    }
    unit->magic = 0;
    free(unit->renderNotifies);
    free(unit->propertyListeners);
    pthread_mutex_destroy(&unit->mutex);
    free(unit);
}

/* The output unit owns its graph source until it is disconnected or disposed.
 * This intentionally outlives AudioComponentInstanceDispose(mixer): PvZ
 * disposes its mixer before the still-connected RemoteIO instance. */
static LC32SilentAudioUnit *LC32SilentAudioDisconnectMixerLocked(
        LC32SilentAudioUnit *unit) {
    LC32SilentAudioUnit *mixer = unit->connectedMixer;
    unit->connectedMixer = NULL;
    return mixer;
}

static AudioStreamBasicDescription LC32SilentAudioCanonicalFormat(
        UInt32 channels) {
    return (AudioStreamBasicDescription){
        .mSampleRate = 44100.0,
        .mFormatID = kAudioFormatLinearPCM,
        .mFormatFlags = kAudioFormatFlagIsFloat |
            kAudioFormatFlagIsPacked |
            kAudioFormatFlagIsNonInterleaved,
        .mBytesPerPacket = sizeof(Float32),
        .mFramesPerPacket = 1,
        .mBytesPerFrame = sizeof(Float32),
        .mChannelsPerFrame = channels,
        .mBitsPerChannel = 8 * sizeof(Float32),
    };
}

static BOOL LC32SilentAudioUnitIsMixerUnit(const LC32SilentAudioUnit *unit) {
    return unit && (unit->kind == LC32SilentAudioUnitKindSpatialMixer ||
                    unit->kind == LC32SilentAudioUnitKindMultiChannelMixer);
}

static BOOL LC32SilentAudioUnitIsSourceUnit(const LC32SilentAudioUnit *unit) {
    return LC32SilentAudioUnitIsMixerUnit(unit) ||
        (unit && unit->kind == LC32SilentAudioUnitKindConverter);
}

static LC32SilentAudioUnit *LC32SilentAudioMixerForConnection(
        const AudioUnitConnection *connection) {
    if(!connection || connection->sourceOutputNumber != 0 ||
       connection->destInputNumber != 0) {
        return NULL;
    }
    LC32SilentAudioUnit *source = LC32SilentAudioUnitForHandle(
        connection->sourceAudioUnit);
    return LC32SilentAudioUnitIsSourceUnit(source) ? source : NULL;
}

static BOOL LC32SilentAudioSourceOutputFormatIsSupported(
        const AudioStreamBasicDescription *format) {
    if(!format || format->mFormatID != kAudioFormatLinearPCM ||
       !(format->mSampleRate >= 1.0 && format->mSampleRate <= 384000.0) ||
       format->mFramesPerPacket != 1 ||
       format->mChannelsPerFrame != 2 ||
       format->mBitsPerChannel != 8 * sizeof(Float32) ||
       format->mBytesPerFrame != sizeof(Float32) ||
       format->mBytesPerPacket != sizeof(Float32)) {
        return NO;
    }
    const UInt32 flags = format->mFormatFlags;
    return (flags & kAudioFormatFlagIsFloat) != 0 &&
        (flags & kAudioFormatFlagIsNonInterleaved) != 0 &&
        (flags & kAudioFormatFlagIsBigEndian) == 0 &&
        (flags & LC32LinearPCMSampleFractionMask) == 0;
}

static BOOL LC32SilentAudioFormatIsValid(
        const AudioStreamBasicDescription *format) {
    if(!format || format->mFormatID != kAudioFormatLinearPCM ||
       !(format->mSampleRate >= 1.0 && format->mSampleRate <= 384000.0) ||
       !format->mBytesPerFrame ||
       format->mBytesPerFrame > LC32SilentAudioMaximumBufferBytes ||
       !format->mChannelsPerFrame ||
       format->mChannelsPerFrame > LC32SilentAudioMaximumChannels) {
        return NO;
    }
    return YES;
}

static UInt32 LC32SilentAudioRenderFrames(
        const AudioStreamBasicDescription *format) {
    UInt32 durationBits = __atomic_load_n(
        &LC32PreferredIOBufferDurationBits, __ATOMIC_ACQUIRE);
    Float32 duration = 0;
    memcpy(&duration, &durationBits, sizeof(duration));
    const double requestedFrames = format->mSampleRate * (double)duration;
    if(requestedFrames >= 1.0 &&
       requestedFrames <= LC32SilentAudioMaximumFrames) {
        UInt32 frames = (UInt32)(requestedFrames + 0.5);
        return frames ? frames : 1;
    }
    return LC32SilentAudioDefaultFrames;
}

static void LC32SilentAudioResetBufferList(LC32SilentAudioPump *pump) {
    const BOOL nonInterleaved =
        (pump->format.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0;
    const UInt32 channels = pump->format.mChannelsPerFrame;
    const UInt32 bytes = pump->numberFrames * pump->format.mBytesPerFrame;
    pump->bufferList->mNumberBuffers = pump->numberBuffers;
    for(UInt32 index = 0; index < pump->numberBuffers; ++index) {
        AudioBuffer *buffer = &pump->bufferList->mBuffers[index];
        buffer->mNumberChannels = nonInterleaved ? 1 : channels;
        buffer->mDataByteSize = bytes;
        buffer->mData = pump->audioData + pump->audioBufferStride * index;
        memset(buffer->mData, 0, bytes);
    }
}

static void LC32SilentAudioDestroyPump(LC32SilentAudioPump *pump) {
    if(!pump) return;
    free(pump->renderNotifySnapshot);
    free(pump->mixerInputData);
    free(pump->mixerWork);
    free(pump->audioData);
    free(pump->bufferList);
    free(pump);
}

/* Take one callback/source/notify snapshot for the entire render cycle.
 * Callbacks may add or remove notifications or update the render callback
 * reentrantly; retaining this snapshot through both phases gives every
 * pre-render notification its matching post-render notification and keeps any
 * connected mixer alive without invoking guest code while holding the mutex. */
static size_t LC32SilentAudioSnapshotRenderState(
        LC32SilentAudioPump *pump,
        AURenderCallbackStruct *outCallback,
        LC32SilentAudioUnit **outSourceMixer) {
    if(outCallback) memset(outCallback, 0, sizeof(*outCallback));
    if(outSourceMixer) *outSourceMixer = NULL;
    if(!pump || !pump->unit) return 0;

    pthread_mutex_lock(&pump->unit->mutex);
    if(outCallback) *outCallback = pump->unit->renderCallback;
    if(outSourceMixer && pump->unit->connectedMixer) {
        LC32SilentAudioRetain(pump->unit->connectedMixer);
        *outSourceMixer = pump->unit->connectedMixer;
    }
    const size_t count = pump->unit->renderNotifyCount;
    if(count > pump->renderNotifySnapshotCapacity) {
        if(count > SIZE_MAX / sizeof(*pump->renderNotifySnapshot)) {
            pthread_mutex_unlock(&pump->unit->mutex);
            return 0;
        }
        LC32SilentAudioRenderNotify *snapshot = realloc(
            pump->renderNotifySnapshot,
            count * sizeof(*pump->renderNotifySnapshot));
        if(!snapshot) {
            pthread_mutex_unlock(&pump->unit->mutex);
            return 0;
        }
        pump->renderNotifySnapshot = snapshot;
        pump->renderNotifySnapshotCapacity = count;
    }
    if(count) {
        memcpy(pump->renderNotifySnapshot, pump->unit->renderNotifies,
            count * sizeof(*pump->renderNotifySnapshot));
    }
    pthread_mutex_unlock(&pump->unit->mutex);
    return count;
}

static void LC32SilentAudioInvokeRenderNotifies(
        const LC32SilentAudioRenderNotify *notifies, size_t notifyCount,
        AudioUnitRenderActionFlags *actionFlags,
        AudioUnitRenderActionFlags phaseFlags,
        const AudioTimeStamp *timeStamp, UInt32 bus, UInt32 numberFrames,
        AudioBufferList *bufferList) {
    const AudioUnitRenderActionFlags phaseMask =
        kAudioUnitRenderAction_PreRender |
        kAudioUnitRenderAction_PostRender |
        kAudioUnitRenderAction_PostRenderError;
    for(size_t index = 0; index < notifyCount; ++index) {
        const LC32SilentAudioRenderNotify *notify = &notifies[index];
        if(!notify->proc) continue;
        *actionFlags = (*actionFlags & ~phaseMask) | phaseFlags;
        (void)notify->proc(notify->userData, actionFlags, timeStamp, bus,
            numberFrames, bufferList);
    }
}

/* Mixer input formats the render loop converts: linear PCM, native endian,
 * one or two channels, interleaved or not, Float32, SInt16, or SInt32 with
 * optional fixed-point fraction bits (the 8.24 AudioUnit canonical format).
 * Unreal Engine 3 feeds packed SInt16 mono at each sound's own sample rate. */
static BOOL LC32SilentAudioMixerInputFormatIsSupported(
        const AudioStreamBasicDescription *format) {
    if(!format || format->mFormatID != kAudioFormatLinearPCM ||
       !(format->mSampleRate >= 1.0 && format->mSampleRate <= 384000.0) ||
       format->mFramesPerPacket != 1 ||
       format->mChannelsPerFrame < 1 ||
       format->mChannelsPerFrame >
           LC32SilentAudioMixerMaximumInputChannels ||
       (format->mFormatFlags & kAudioFormatFlagIsBigEndian) != 0) {
        return NO;
    }
    const UInt32 flags = format->mFormatFlags;
    const UInt32 bits = format->mBitsPerChannel;
    const UInt32 fractionBits = (flags & LC32LinearPCMSampleFractionMask) >>
        LC32LinearPCMSampleFractionShift;
    if(flags & kAudioFormatFlagIsFloat) {
        if(bits != 32 || fractionBits) return NO;
    } else if(flags & kAudioFormatFlagIsSignedInteger) {
        if(bits == 16) {
            if(fractionBits) return NO;
        } else if(bits != 32 || fractionBits > 31) {
            return NO;
        }
    } else {
        return NO;
    }
    const UInt32 sampleBytes = bits / 8;
    const UInt32 frameBytes = (flags & kAudioFormatFlagIsNonInterleaved)
        ? sampleBytes : sampleBytes * format->mChannelsPerFrame;
    return format->mBytesPerFrame == frameBytes &&
        format->mBytesPerPacket == frameBytes;
}

/* Floor/ceil of a 32.32 fixed-point value, without relying on the
 * implementation-defined right shift of negative numbers. */
static int64_t LC32SilentAudioFixedFloor(int64_t value) {
    if(value >= 0) return value >> 32;
    return -(int64_t)(((uint64_t)(-value) + 0xffffffffull) >> 32);
}

static int64_t LC32SilentAudioFixedCeil(int64_t value) {
    return -LC32SilentAudioFixedFloor(-value);
}

static void LC32SilentAudioMixerConvert(
        Float32 *destination, const uint8_t *source, UInt32 frames,
        UInt32 strideSamples, const AudioStreamBasicDescription *format) {
    const UInt32 flags = format->mFormatFlags;
    if(flags & kAudioFormatFlagIsFloat) {
        const Float32 *samples = (const Float32 *)(const void *)source;
        for(UInt32 frame = 0; frame < frames; ++frame) {
            const Float32 value = samples[(size_t)frame * strideSamples];
            destination[frame] = isfinite(value) ? value : 0.0f;
        }
    } else if(format->mBitsPerChannel == 16) {
        const SInt16 *samples = (const SInt16 *)(const void *)source;
        for(UInt32 frame = 0; frame < frames; ++frame) {
            destination[frame] =
                (Float32)samples[(size_t)frame * strideSamples] *
                    (1.0f / 32768.0f);
        }
    } else {
        const UInt32 fractionBits =
            (flags & LC32LinearPCMSampleFractionMask) >>
                LC32LinearPCMSampleFractionShift;
        const Float32 scale = ldexpf(1.0f,
            -(int)(fractionBits ? fractionBits : 31));
        const SInt32 *samples = (const SInt32 *)(const void *)source;
        for(UInt32 frame = 0; frame < frames; ++frame) {
            destination[frame] =
                (Float32)samples[(size_t)frame * strideSamples] * scale;
        }
    }
}

/* Equal-power panning, the embedded 3D mixer's rendering: azimuth -90 is
 * hard left, 0 centre (-3 dB each side), +90 hard right; rear azimuths fold
 * onto the front arc. Distance and elevation are not modelled. */
static void LC32SilentAudioMixerPan(AudioUnitParameterValue azimuth,
        Float32 *outLeft, Float32 *outRight) {
    if(!isfinite(azimuth)) azimuth = 0.0f;
    if(azimuth > 90.0f) azimuth = 180.0f - azimuth;
    else if(azimuth < -90.0f) azimuth = -180.0f - azimuth;
    const Float32 angle = (azimuth + 90.0f) * (Float32)(M_PI / 360.0);
    *outLeft = cosf(angle);
    *outRight = sinf(angle);
}

/* Pull one enabled input bus for this render cycle and add it to the output.
 * The bus is pulled in its own format and sample rate, as many frames as the
 * output quantum needs at (input rate x playback rate / output rate), then
 * linearly resampled. A failed or silent pull only silences this bus: UE3
 * returns -1 from the callback of a voice that has just finished. Returns
 * whether the bus may have contributed sound. */
static BOOL LC32SilentAudioMixerRenderBus(
        LC32SilentAudioPump *pump,
        LC32SilentAudioUnit *mixer,
        const LC32SilentAudioMixerBusSnapshot *bus,
        LC32SilentAudioMixerBusState *state,
        const AudioTimeStamp *timeStamp,
        UInt32 maxSliceFrames,
        Float32 *left, Float32 *right) {
    const AudioStreamBasicDescription *format = &bus->format;
    const UInt32 channels = format->mChannelsPerFrame;
    const BOOL nonInterleaved =
        (format->mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0;
    const UInt32 frames = pump->numberFrames;
    const UInt32 capacity = pump->mixerInputCapacityFrames;

    const double step = format->mSampleRate *
        (double)bus->playbackRate / pump->format.mSampleRate;
    int64_t stepFixed = isfinite(step) && step > 0.0
        ? (int64_t)llround(step * 4294967296.0) : (int64_t)1 << 32;
    if(stepFixed < 1) stepFixed = 1;
    if(stepFixed > pump->mixerMaximumStep)
        stepFixed = pump->mixerMaximumStep;

    const int64_t first = state->position;
    const int64_t last = first + (int64_t)(frames - 1) * stepFixed;
    int64_t needed = LC32SilentAudioFixedCeil(last) + 1;
    if(needed < 0) needed = 0;
    if(needed > (int64_t)capacity) needed = capacity;
    const UInt32 pulled = (UInt32)needed;

    Float32 *work[LC32SilentAudioMixerMaximumInputChannels];
    for(UInt32 channel = 0; channel < channels; ++channel) {
        work[channel] = pump->mixerWork + (size_t)channel * (capacity + 2);
        work[channel][0] = state->history[channel][0];
        work[channel][1] = state->history[channel][1];
    }

    /* Frames pulled earlier and not yet played sit in the history; they
     * are output even if this cycle's pull fails. */
    BOOL audible = NO;
    for(UInt32 channel = 0; channel < channels; ++channel) {
        if(state->history[channel][0] != 0.0f ||
           state->history[channel][1] != 0.0f) {
            audible = YES;
        }
    }

    /* Pull in slices of at most MaximumFramesPerSlice frames, each starting
     * on 16-byte-aligned planes like real AudioUnit render buffers, with an
     * input-rate sample time that runs on from the previous pull. */
    const UInt32 sampleBytes = format->mBitsPerChannel / 8;
    const UInt32 unitBytes = nonInterleaved
        ? sampleBytes : format->mBytesPerFrame;
    const UInt32 bufferCount = nonInterleaved ? channels : 1;
    const size_t planeStride =
        (size_t)LC32SilentAudioMaximumFrames * sizeof(Float32);
    LC32SilentAudioMixerInputBufferList *list = &pump->mixerInputBufferList;
    const UInt32 sliceLimit =
        (maxSliceFrames && maxSliceFrames <= LC32SilentAudioMaximumFrames)
            ? maxSliceFrames : LC32SilentAudioMaximumFrames;
    for(UInt32 done = 0; done < pulled;) {
        const UInt32 chunk = pulled - done < sliceLimit
            ? pulled - done : sliceLimit;
        /* Before a further slice, make sure the bus still has the callback
         * of the snapshot and is enabled: the previous slice's callback may
         * have removed itself and released its refCon. */
        if(done) {
            pthread_mutex_lock(&mixer->mutex);
            const BOOL current = !mixer->disposed &&
                bus->bus < mixer->mixerInputBusCount &&
                mixer->mixerInputGenerations[bus->bus] == bus->generation &&
                mixer->mixerParameters[bus->bus][k3DMixerParam_Enable] !=
                    0.0f;
            pthread_mutex_unlock(&mixer->mutex);
            if(!current) {
                for(UInt32 channel = 0; channel < channels; ++channel) {
                    memset(work[channel] + 2 + done, 0,
                        (size_t)(pulled - done) * sizeof(Float32));
                }
                break;
            }
        }
        const UInt32 bufferBytes = chunk * unitBytes;
        list->mNumberBuffers = bufferCount;
        for(UInt32 index = 0; index < bufferCount; ++index) {
            uint8_t *data = pump->mixerInputData + index * planeStride;
            memset(data, 0, bufferBytes);
            list->mBuffers[index] = (AudioBuffer){
                .mNumberChannels = nonInterleaved ? 1 : channels,
                .mDataByteSize = bufferBytes,
                .mData = data,
            };
        }
        AudioTimeStamp busTime = *timeStamp;
        busTime.mSampleTime = state->sampleTime + done;
        busTime.mFlags |= kAudioTimeStampSampleTimeValid;
        AudioUnitRenderActionFlags busFlags = 0;
        const OSStatus status = bus->callback.inputProc(
            bus->callback.inputProcRefCon, &busFlags, &busTime, bus->bus,
            chunk, (AudioBufferList *)list);

        BOOL valid = status == noErr &&
            (busFlags & kAudioUnitRenderAction_OutputIsSilence) == 0 &&
            list->mNumberBuffers == bufferCount;
        UInt32 available = chunk;
        for(UInt32 index = 0; valid && index < bufferCount; ++index) {
            const AudioBuffer *buffer = &list->mBuffers[index];
            if(!buffer->mData || buffer->mNumberChannels !=
                    (nonInterleaved ? 1 : channels)) {
                valid = NO;
                break;
            }
            const UInt32 bufferFrames = buffer->mDataByteSize / unitBytes;
            if(bufferFrames < available) available = bufferFrames;
        }
        if(!valid) available = 0;
        for(UInt32 channel = 0; channel < channels; ++channel) {
            Float32 *destination = work[channel] + 2 + done;
            if(available) {
                const uint8_t *source = nonInterleaved
                    ? (const uint8_t *)list->mBuffers[channel].mData
                    : (const uint8_t *)list->mBuffers[0].mData +
                        (size_t)channel * sampleBytes;
                LC32SilentAudioMixerConvert(destination, source, available,
                    nonInterleaved ? 1 : channels, format);
            }
            if(available < chunk) {
                memset(destination + available, 0,
                    (size_t)(chunk - available) * sizeof(Float32));
            }
        }
        if(available) audible = YES;
        done += chunk;
    }
    state->sampleTime += pulled;

    Float32 leftGain = bus->linearGain;
    Float32 rightGain = bus->linearGain;
    if(channels == 1 && mixer->kind == LC32SilentAudioUnitKindSpatialMixer) {
        Float32 leftPan = 0, rightPan = 0;
        LC32SilentAudioMixerPan(bus->azimuth, &leftPan, &rightPan);
        leftGain *= leftPan;
        rightGain *= rightPan;
    } else if(mixer->kind == LC32SilentAudioUnitKindMultiChannelMixer &&
              bus->pan != 0.0f) {
        const Float32 pan = bus->pan < -1.0f ? -1.0f
            : (bus->pan > 1.0f ? 1.0f : bus->pan);
        if(pan < 0.0f) rightGain *= (1.0f + pan);
        else leftGain *= (1.0f - pan);
    }
    const int64_t lastIndex = (int64_t)pulled + 1;
    int64_t position = first;
    for(UInt32 frame = 0; frame < frames;
            ++frame, position += stepFixed) {
        const int64_t whole = LC32SilentAudioFixedFloor(position);
        /* Low 32 bits = position - floor(position), two's complement. */
        const uint32_t fraction = (uint32_t)(uint64_t)position;
        int64_t index = whole + 2;
        if(index < 0) index = 0;
        if(index > lastIndex) index = lastIndex;
        const int64_t nextIndex = index < lastIndex ? index + 1 : index;
        const Float32 t = (Float32)fraction * (1.0f / 4294967296.0f);
        Float32 sample[LC32SilentAudioMixerMaximumInputChannels];
        for(UInt32 channel = 0; channel < channels; ++channel) {
            const Float32 a = work[channel][index];
            sample[channel] = fraction
                ? a + (work[channel][nextIndex] - a) * t : a;
        }
        if(channels == 1) {
            left[frame] += sample[0] * leftGain;
            right[frame] += sample[0] * rightGain;
        } else {
            left[frame] += sample[0] * leftGain;
            right[frame] += sample[1] * rightGain;
        }
    }

    for(UInt32 channel = 0; channel < channels; ++channel) {
        state->history[channel][0] = work[channel][pulled];
        state->history[channel][1] = work[channel][pulled + 1];
    }
    state->position = first + (int64_t)frames * stepFixed -
        ((int64_t)pulled << 32);
    return audible;
}

/* Pull each active input bus of the lightweight spatial mixer. Inputs keep
 * their own format and sample rate (see LC32SilentAudioMixerRenderBus); the
 * output is planar Float32 stereo. Every guest render callback is driven with
 * the native bus number and buffer layout. */
static OSStatus LC32SilentAudioRenderMixer(
        LC32SilentAudioPump *pump,
        LC32SilentAudioUnit *mixer,
        AudioUnitRenderActionFlags *actionFlags,
        const AudioTimeStamp *timeStamp) {
    if(!pump || !mixer || !actionFlags || !timeStamp)
        return kAudio_ParamError;
    if(!pump->mixerInputData || !pump->mixerInputDataBytes ||
       !pump->mixerWork)
        return kAudioUnitErr_Uninitialized;

    pthread_mutex_lock(&mixer->mutex);
    if(mixer->magic != LC32SilentAudioUnitMagic ||
       !LC32SilentAudioUnitIsSourceUnit(mixer) ||
       !mixer->initialized ||
       mixer->mixerInputBusCount > LC32SilentAudioMaximumMixerBuses) {
        pthread_mutex_unlock(&mixer->mutex);
        return kAudioUnitErr_Uninitialized;
    }
    UInt32 activeCount = 0;
    for(UInt32 bus = 0; bus < mixer->mixerInputBusCount; ++bus) {
        const AURenderCallbackStruct callback =
            mixer->mixerRenderCallbacks[bus];
        if(!callback.inputProc ||
           mixer->mixerParameters[bus][k3DMixerParam_Enable] == 0.0f ||
           !LC32SilentAudioMixerInputFormatIsSupported(
               &mixer->mixerInputFormats[bus])) {
            continue;
        }
        LC32SilentAudioMixerBusSnapshot *snapshot =
            &pump->mixerBusSnapshot[activeCount++];
        snapshot->bus = bus;
        snapshot->callback = callback;
        snapshot->format = mixer->mixerInputFormats[bus];
        snapshot->generation = mixer->mixerInputGenerations[bus];
        snapshot->linearGain = mixer->mixerLinearGains[bus];
        snapshot->playbackRate =
            mixer->mixerParameters[bus][k3DMixerParam_PlaybackRate];
        snapshot->azimuth =
            mixer->mixerParameters[bus][k3DMixerParam_Azimuth];
        snapshot->pan = mixer->mixerBusPan[bus];
    }
    const UInt32 maxSliceFrames = mixer->maxFramesPerSlice;
    const Float32 outputVolume =
        mixer->kind == LC32SilentAudioUnitKindMultiChannelMixer
            ? mixer->mixerOutputVolume : 1.0f;
    const Float32 outputPan =
        mixer->kind == LC32SilentAudioUnitKindMultiChannelMixer
            ? mixer->mixerOutputPan : 0.0f;
    pthread_mutex_unlock(&mixer->mutex);

    if(pump->numberBuffers != 2 ||
       !(pump->format.mFormatFlags & kAudioFormatFlagIsFloat) ||
       !(pump->format.mFormatFlags & kAudioFormatFlagIsNonInterleaved) ||
       pump->format.mBytesPerFrame != sizeof(Float32) ||
       pump->format.mChannelsPerFrame != 2) {
        return kAudioUnitErr_FormatNotSupported;
    }

    Float32 *left = pump->bufferList->mBuffers[0].mData;
    Float32 *right = pump->bufferList->mBuffers[1].mData;
    if(!left || !right) return kAudio_ParamError;

    /* A bus that was not rendered in the previous cycle, or whose format or
     * callback changed, restarts from a clean resampler state. */
    if(++pump->mixerCycle == 0) pump->mixerCycle = 1;
    const uint32_t cycle = pump->mixerCycle;
    BOOL producedAudio = NO;
    for(UInt32 index = 0; index < activeCount; ++index) {
        const LC32SilentAudioMixerBusSnapshot *snapshot =
            &pump->mixerBusSnapshot[index];
        LC32SilentAudioMixerBusState *state =
            &pump->mixerBusState[snapshot->bus];
        if(state->generation != snapshot->generation ||
           state->lastCycle + 1 != cycle) {
            memset(state, 0, sizeof(*state));
            state->generation = snapshot->generation;
        }
        state->lastCycle = cycle;
        if(LC32SilentAudioMixerRenderBus(pump, mixer, snapshot, state,
                timeStamp, maxSliceFrames, left, right)) {
            producedAudio = YES;
        }
    }

    if(!producedAudio || outputVolume == 0.0f) {
        if(producedAudio && outputVolume == 0.0f) {
            memset(left, 0, (size_t)pump->numberFrames * sizeof(Float32));
            memset(right, 0, (size_t)pump->numberFrames * sizeof(Float32));
        }
        *actionFlags |= kAudioUnitRenderAction_OutputIsSilence;
    } else {
        Float32 leftScale = outputVolume;
        Float32 rightScale = outputVolume;
        if(outputPan < 0.0f) rightScale *= (1.0f + outputPan);
        else if(outputPan > 0.0f) leftScale *= (1.0f - outputPan);
        for(UInt32 frame = 0; frame < pump->numberFrames; ++frame) {
            Float32 l = left[frame] * leftScale;
            Float32 r = right[frame] * rightScale;
            if(l > 1.0f) l = 1.0f;
            else if(l < -1.0f) l = -1.0f;
            if(r > 1.0f) r = 1.0f;
            else if(r < -1.0f) r = -1.0f;
            left[frame] = l;
            right[frame] = r;
        }
    }
    return noErr;
}

static void LC32SilentAudioApplyOutputVolume(
        LC32SilentAudioPump *pump,
        AudioUnitRenderActionFlags *actionFlags) {
    pthread_mutex_lock(&pump->unit->mutex);
    const Float32 volume = pump->unit->outputVolume;
    pthread_mutex_unlock(&pump->unit->mutex);
    if(volume == 1.0f) return;

    if(volume == 0.0f) {
        *actionFlags |= kAudioUnitRenderAction_OutputIsSilence;
    }
    if(!(pump->format.mFormatFlags & kAudioFormatFlagIsFloat) ||
       pump->format.mBitsPerChannel != 8 * sizeof(Float32)) {
        return;
    }
    for(UInt32 index = 0; index < pump->bufferList->mNumberBuffers;
            ++index) {
        AudioBuffer *buffer = &pump->bufferList->mBuffers[index];
        Float32 *samples = buffer->mData;
        const UInt32 sampleCount = buffer->mDataByteSize / sizeof(Float32);
        for(UInt32 sample = 0; samples && sample < sampleCount; ++sample) {
            Float32 value = samples[sample] * volume;
            if(value > 1.0f) value = 1.0f;
            else if(value < -1.0f) value = -1.0f;
            samples[sample] = value;
        }
    }
}

static LC32SilentAudioPump *LC32SilentAudioCreatePump(
        LC32SilentAudioUnit *unit, UInt32 sourceMaxFrames) {
    if(!unit || unit->kind != LC32SilentAudioUnitKindRemoteIO ||
       !LC32SilentAudioFormatIsValid(&unit->format)) {
        return NULL;
    }

    LC32SilentAudioUnit *sourceMixer = unit->connectedMixer;

    LC32SilentAudioPump *pump = calloc(1, sizeof(*pump));
    if(!pump) return NULL;
    pump->unit = unit;
    pump->format = unit->format;
    pump->numberFrames = LC32SilentAudioRenderFrames(&pump->format);
    if(unit->maxFramesPerSlice && pump->numberFrames > unit->maxFramesPerSlice)
        pump->numberFrames = unit->maxFramesPerSlice;
    if(sourceMixer && sourceMaxFrames && pump->numberFrames > sourceMaxFrames)
        pump->numberFrames = sourceMaxFrames;
    pump->numberBuffers =
        (pump->format.mFormatFlags & kAudioFormatFlagIsNonInterleaved)
        ? pump->format.mChannelsPerFrame : 1;

    if(pump->format.mBytesPerFrame >
       LC32SilentAudioMaximumBufferBytes / pump->numberFrames) {
        LC32SilentAudioDestroyPump(pump);
        return NULL;
    }
    const size_t bytes = (size_t)pump->numberFrames *
        pump->format.mBytesPerFrame;
    if(bytes > SIZE_MAX - 15u) {
        LC32SilentAudioDestroyPump(pump);
        return NULL;
    }
    pump->audioBufferStride = (bytes + 15u) & ~(size_t)15u;
    if(pump->numberBuffers >
       LC32SilentAudioMaximumBufferBytes / pump->audioBufferStride) {
        LC32SilentAudioDestroyPump(pump);
        return NULL;
    }

    const size_t listBytes = offsetof(AudioBufferList, mBuffers) +
        (size_t)pump->numberBuffers * sizeof(AudioBuffer);
    pump->bufferList = calloc(1, listBytes);
    pump->audioData = calloc(pump->numberBuffers,
        pump->audioBufferStride);
    if(!pump->bufferList || !pump->audioData) {
        LC32SilentAudioDestroyPump(pump);
        return NULL;
    }

    if(sourceMixer) {
        /* Resample at up to 4 input frames per output frame (48 kHz sources
         * at twice their pitch into 44.1 kHz); a render cycle then needs at
         * most 4 x numberFrames + 1 input frames besides the two history
         * frames. Pulls are sliced to MaximumFramesPerSlice frames. */
        const UInt32 capacity = 4u * pump->numberFrames + 4u;
        pump->mixerInputCapacityFrames = capacity;
        pump->mixerMaximumStep = (int64_t)4 << 32;
        pump->mixerInputDataBytes = (size_t)LC32SilentAudioMaximumFrames *
            LC32SilentAudioMixerMaximumInputChannels * sizeof(Float32);
        pump->mixerInputData = calloc(1, pump->mixerInputDataBytes);
        pump->mixerWork = calloc(
            (size_t)LC32SilentAudioMixerMaximumInputChannels *
                (capacity + 2), sizeof(Float32));
        if(!pump->mixerInputData || !pump->mixerWork) {
            LC32SilentAudioDestroyPump(pump);
            return NULL;
        }
    }

    const double seconds =
        (double)pump->numberFrames / pump->format.mSampleRate;
    pump->interval.tv_sec = (time_t)seconds;
    pump->interval.tv_nsec = (long)((seconds - pump->interval.tv_sec) *
        1000000000.0);
    if(pump->interval.tv_sec == 0 && pump->interval.tv_nsec < 1000000L)
        pump->interval.tv_nsec = 1000000L;
    LC32SilentAudioResetBufferList(pump);
    return pump;
}

static void *LC32SilentAudioPumpMain(void *context) {
    LC32SilentAudioPump *pump = context;
    Float64 sampleTime = 0;
    while(!__atomic_load_n(&pump->unit->stopRequested,
                           __ATOMIC_ACQUIRE)) {
        if(!__atomic_load_n(&pump->unit->started, __ATOMIC_ACQUIRE)) {
            const struct timespec idleInterval = {
                .tv_sec = 0,
                .tv_nsec = 1000000L,
            };
            (void)nanosleep(&idleInterval, NULL);
            continue;
        }
        LC32SilentAudioResetBufferList(pump);
        AudioUnitRenderActionFlags actionFlags = 0;
        AudioTimeStamp timeStamp = {0};
        timeStamp.mSampleTime = sampleTime;
        timeStamp.mFlags = kAudioTimeStampSampleTimeValid;
        AURenderCallbackStruct callback = {0};
        LC32SilentAudioUnit *sourceMixer = NULL;
        const size_t notifyCount = LC32SilentAudioSnapshotRenderState(
            pump, &callback, &sourceMixer);
        LC32SilentAudioInvokeRenderNotifies(
            pump->renderNotifySnapshot, notifyCount, &actionFlags,
            kAudioUnitRenderAction_PreRender, &timeStamp, 0,
            pump->numberFrames, pump->bufferList);
        actionFlags &= ~(kAudioUnitRenderAction_PreRender |
            kAudioUnitRenderAction_PostRender |
            kAudioUnitRenderAction_PostRenderError);
        OSStatus renderStatus = noErr;
        if(sourceMixer) {
            renderStatus = LC32SilentAudioRenderMixer(
                pump, sourceMixer, &actionFlags, &timeStamp);
            LC32SilentAudioRelease(sourceMixer);
        } else if(callback.inputProc) {
            renderStatus = callback.inputProc(
                callback.inputProcRefCon,
                &actionFlags, &timeStamp, 0, pump->numberFrames,
                pump->bufferList);
        } else {
            actionFlags |= kAudioUnitRenderAction_OutputIsSilence;
        }
        if(renderStatus == noErr) {
            LC32SilentAudioApplyOutputVolume(pump, &actionFlags);
        }
        AudioUnitRenderActionFlags postFlags =
            kAudioUnitRenderAction_PostRender;
        if(renderStatus != noErr)
            postFlags |= kAudioUnitRenderAction_PostRenderError;
        LC32SilentAudioInvokeRenderNotifies(
            pump->renderNotifySnapshot, notifyCount, &actionFlags,
            postFlags, &timeStamp, 0, pump->numberFrames,
            pump->bufferList);
        sampleTime += pump->numberFrames;

        BOOL hostPaced = NO;
        const uint32_t hostOutputToken = __atomic_load_n(
            &pump->unit->hostOutputToken, __ATOMIC_ACQUIRE);
        if(hostOutputToken && __atomic_load_n(
                &pump->unit->hostOutputHealthy, __ATOMIC_ACQUIRE)) {
            const BOOL silence = renderStatus != noErr ||
                (actionFlags & kAudioUnitRenderAction_OutputIsSilence) != 0;
            const OSStatus submitStatus = (OSStatus)LC32_AUDIO_CALL(
                LC32AudioToolboxOpRemoteIOOutputSubmit,
                LC32_AUDIO_U32(hostOutputToken),
                LC32_AUDIO_U32((uintptr_t)pump->bufferList),
                LC32_AUDIO_U32(pump->numberFrames),
                LC32_AUDIO_U32(silence));
            if(submitStatus == noErr) {
                /* Waiting for a returned native AudioQueue buffer supplies
                 * the pacing for the next render quantum. */
                hostPaced = YES;
            } else {
                __atomic_store_n(&pump->unit->hostOutputHealthy, 0,
                    __ATOMIC_RELEASE);
#if LC32_TRACE_AUDIO_OUTPUT
                fprintf(stderr,
                    "LC32: RemoteIO output submit failed: status=%d\n",
                    (int)submitStatus);
#endif
            }
        }
        if(hostPaced) continue;

        struct timespec remaining = pump->interval;
        while(!__atomic_load_n(&pump->unit->stopRequested,
                               __ATOMIC_ACQUIRE) &&
              nanosleep(&remaining, &remaining) != 0 && errno == EINTR) {}
    }
    LC32SilentAudioDestroyPump(pump);
    return NULL;
}

/* Allocate and create the first pump while initializing the AudioUnit. Tiny's
 * FMOD backend allocates its ring and starts its mixer only after Initialize
 * succeeds, so a resource failure here follows FMOD's safe early-unwind path.
 * The new thread remains idle until AudioOutputUnitStart publishes started. */
static OSStatus LC32SilentAudioPrepareThreadLocked(
        LC32SilentAudioUnit *unit) {
    /* A connected mixer's output format (its sample rate may have been set
     * after the connection was made) is what the pump renders. Lock order
     * output unit -> mixer, as in kAudioUnitProperty_MakeConnection. */
    LC32SilentAudioUnit *mixer = unit->connectedMixer;
    UInt32 sourceMaxFrames = 0;
    if(mixer) {
        pthread_mutex_lock(&mixer->mutex);
        if(!mixer->disposed) {
            unit->format = mixer->format;
            sourceMaxFrames = mixer->maxFramesPerSlice;
        }
        pthread_mutex_unlock(&mixer->mutex);
    }
    LC32SilentAudioPump *pump =
        LC32SilentAudioCreatePump(unit, sourceMaxFrames);
    if(!pump) return kAudio_MemFullError;
    __atomic_store_n(&unit->stopRequested, 0, __ATOMIC_RELEASE);
    __atomic_store_n(&unit->started, 0, __ATOMIC_RELEASE);
    const int result = pthread_create(&unit->renderThread, NULL,
        LC32SilentAudioPumpMain, pump);
    if(result != 0) {
        __atomic_store_n(&unit->stopRequested, 1, __ATOMIC_RELEASE);
        LC32SilentAudioDestroyPump(pump);
        return kAudio_MemFullError;
    }
    unit->renderThreadJoinable = YES;
    unit->renderFrames = pump->numberFrames;
    return noErr;
}

/* Called and returned with unit->mutex held. Drop the mutex around join so a
 * callback already in flight may safely query/reenter the unit while Stop is
 * waiting for it. A competing lifecycle operation fails while this join owns
 * the thread; successful Stop/Uninitialize/Dispose calls still guarantee that
 * no callback can be executing after they return. */
static OSStatus LC32SilentAudioStopLocked(LC32SilentAudioUnit *unit) {
    if(unit->joiningRenderThread ||
       (unit->renderThreadJoinable &&
        pthread_equal(pthread_self(), unit->renderThread))) {
        return kAudioUnitErr_CannotDoInCurrentContext;
    }
    __atomic_store_n(&unit->started, 0, __ATOMIC_RELEASE);
    __atomic_store_n(&unit->stopRequested, 1, __ATOMIC_RELEASE);
    __atomic_store_n(&unit->hostOutputHealthy, 0, __ATOMIC_RELEASE);

    /* Retire the host token first. This marks the sink disposing and wakes a
     * render thread which may be blocked waiting for a returned native
     * AudioQueue buffer. The host keeps the in-flight submission alive until
     * it unwinds, so it is safe to join only after this cancellation. */
    const uint32_t hostOutputToken = __atomic_load_n(
        &unit->hostOutputToken, __ATOMIC_ACQUIRE);
    __atomic_store_n(&unit->hostOutputToken, 0, __ATOMIC_RELEASE);
    if(hostOutputToken) {
        const OSStatus outputStatus = (OSStatus)LC32_AUDIO_CALL(
            LC32AudioToolboxOpRemoteIOOutputStop,
            LC32_AUDIO_U32(hostOutputToken));
#if LC32_TRACE_AUDIO_OUTPUT
        if(outputStatus != noErr) {
            fprintf(stderr,
                "LC32: RemoteIO output stop failed: status=%d\n",
                (int)outputStatus);
        }
#else
        (void)outputStatus;
#endif
    }

    if(unit->renderThreadJoinable) {
        unit->joiningRenderThread = YES;
        const pthread_t renderThread = unit->renderThread;
        pthread_mutex_unlock(&unit->mutex);
        const int result = pthread_join(renderThread, NULL);
        pthread_mutex_lock(&unit->mutex);
        unit->joiningRenderThread = NO;
        if(result != 0) return kAudioUnitErr_CannotDoInCurrentContext;
        unit->renderThreadJoinable = NO;
    }
    return noErr;
}

AudioComponent AudioComponentFindNext(
        AudioComponent inComponent,
        const AudioComponentDescription *inDesc) {
    if(!inDesc) return NULL;
    const struct {
        AudioComponent component;
        OSType type;
        OSType subtype;
    } candidates[] = {
        {(AudioComponent)&LC32SilentRemoteIOComponent,
            kAudioUnitType_Output, kAudioUnitSubType_RemoteIO},
        {(AudioComponent)&LC32SilentSpatialMixerComponent,
            kAudioUnitType_Mixer, kAudioUnitSubType_SpatialMixer},
        {(AudioComponent)&LC32SilentMultiChannelMixerComponent,
            kAudioUnitType_Mixer, kAudioUnitSubType_MultiChannelMixer},
        {(AudioComponent)&LC32SilentConverterComponent,
            kAudioUnitType_FormatConverter, kAudioUnitSubType_AUConverter},
    };

    const size_t candidateCount = sizeof(candidates) / sizeof(candidates[0]);
    size_t first = 0;
    if(inComponent) {
        for(size_t index = 0; index < candidateCount; ++index) {
            if(inComponent == candidates[index].component) {
                first = index + 1;
                break;
            }
        }
        if(!first) return NULL;
    }

    for(size_t index = first; index < candidateCount; ++index) {
        const BOOL typeMatches = !inDesc->componentType ||
            inDesc->componentType == candidates[index].type;
        const BOOL subtypeMatches = !inDesc->componentSubType ||
            inDesc->componentSubType == candidates[index].subtype;
        const BOOL manufacturerMatches =
            !inDesc->componentManufacturer ||
            inDesc->componentManufacturer == kAudioUnitManufacturer_Apple;
        const BOOL flagsMatch =
            (inDesc->componentFlags & inDesc->componentFlagsMask) == 0;
        if(typeMatches && subtypeMatches && manufacturerMatches &&
                flagsMatch) {
            return candidates[index].component;
        }
    }
    return NULL;
}

OSStatus AudioComponentInstanceNew(AudioComponent inComponent,
                                   AudioComponentInstance *outInstance) {
    if(outInstance) *outInstance = NULL;
    if(!outInstance ||
       (inComponent != (AudioComponent)&LC32SilentRemoteIOComponent &&
        inComponent != (AudioComponent)&LC32SilentSpatialMixerComponent &&
        inComponent != (AudioComponent)&LC32SilentMultiChannelMixerComponent &&
        inComponent != (AudioComponent)&LC32SilentConverterComponent)) {
        return kAudio_ParamError;
    }
    LC32SilentAudioUnit *silent = calloc(1, sizeof(*silent));
    if(!silent) return kAudio_MemFullError;
    if(pthread_mutex_init(&silent->mutex, NULL) != 0) {
        free(silent);
        return kAudio_MemFullError;
    }
    silent->magic = LC32SilentAudioUnitMagic;
    silent->referenceCount = 1;
    silent->maxFramesPerSlice = LC32SilentAudioMaximumFrames;
    silent->mixerOutputVolume = 1.0f;
    if(inComponent == (AudioComponent)&LC32SilentSpatialMixerComponent) {
        silent->kind = LC32SilentAudioUnitKindSpatialMixer;
    } else if(inComponent ==
            (AudioComponent)&LC32SilentMultiChannelMixerComponent) {
        silent->kind = LC32SilentAudioUnitKindMultiChannelMixer;
    } else if(inComponent == (AudioComponent)&LC32SilentConverterComponent) {
        silent->kind = LC32SilentAudioUnitKindConverter;
    } else {
        silent->kind = LC32SilentAudioUnitKindRemoteIO;
    }
    silent->outputVolume = 1.0f;
    if(LC32SilentAudioUnitIsMixerUnit(silent)) {
        const BOOL isMultiChannel =
            silent->kind == LC32SilentAudioUnitKindMultiChannelMixer;
        silent->format = LC32SilentAudioCanonicalFormat(2);
        silent->mixerInputBusCount = isMultiChannel
            ? LC32SilentAudioDefaultMultiChannelMixerBuses
            : LC32SilentAudioDefaultMixerBuses;
        for(UInt32 bus = 0;
                bus < LC32SilentAudioMaximumMixerBuses; ++bus) {
            silent->mixerInputFormats[bus] =
                LC32SilentAudioCanonicalFormat(isMultiChannel ? 2 : 1);
            silent->mixerLinearGains[bus] = 1.0f;
            silent->mixerInputGenerations[bus] = 1;
            silent->mixerParameters[bus][k3DMixerParam_PlaybackRate] =
                1.0f;
            silent->mixerParameters[bus][k3DMixerParam_Enable] = 1.0f;
        }
    } else if(silent->kind == LC32SilentAudioUnitKindConverter) {
        silent->format = LC32SilentAudioCanonicalFormat(2);
        silent->mixerInputBusCount = 1;
        silent->mixerInputFormats[0] = LC32SilentAudioCanonicalFormat(2);
        silent->mixerLinearGains[0] = 1.0f;
        silent->mixerInputGenerations[0] = 1;
        silent->mixerParameters[0][k3DMixerParam_PlaybackRate] = 1.0f;
        silent->mixerParameters[0][k3DMixerParam_Enable] = 1.0f;
    } else {
        /* Real iOS RemoteIO exposes a valid default stream format immediately
         * after instantiation; CRI Atom (e.g. Miku Flick/02) calls
         * AudioUnitInitialize before setting StreamFormat and RenderCallback. */
        silent->format = LC32SilentAudioCanonicalFormat(2);
        silent->microphoneFormat = LC32SilentAudioCanonicalFormat(1);
        silent->enableIO[1] = 1;
    }
    *outInstance = (AudioComponentInstance)silent;
    return noErr;
}

OSStatus AudioComponentInstanceDispose(AudioComponentInstance inInstance) {
    LC32SilentAudioUnit *silent =
        LC32SilentAudioUnitForHandle((AudioUnit)inInstance);
    if(!silent) return kAudio_ParamError;
    pthread_mutex_lock(&silent->mutex);
    if(silent->disposed) {
        pthread_mutex_unlock(&silent->mutex);
        return kAudio_ParamError;
    }
    const OSStatus status = LC32SilentAudioStopLocked(silent);
    if(status != noErr) {
        pthread_mutex_unlock(&silent->mutex);
        return status;
    }
    silent->disposed = YES;
    LC32SilentAudioUnit *connectedMixer = NULL;
    if(silent->kind == LC32SilentAudioUnitKindRemoteIO) {
        connectedMixer = LC32SilentAudioDisconnectMixerLocked(silent);
    } else {
        silent->initialized = NO;
        memset(silent->mixerRenderCallbacks, 0,
            sizeof(silent->mixerRenderCallbacks));
    }
    pthread_mutex_unlock(&silent->mutex);
    LC32SilentAudioRelease(connectedMixer);
    LC32SilentAudioRelease(silent);
    return noErr;
}

static OSStatus LC32AudioUnitSetProperty(AudioUnit inUnit, AudioUnitPropertyID inID,
                              AudioUnitScope inScope,
                              AudioUnitElement inElement,
                              const void *inData, UInt32 inDataSize) {
    LC32SilentAudioUnit *silent = LC32SilentAudioUnitForHandle(inUnit);
    if(!silent || (inDataSize && !inData)) return kAudio_ParamError;
    pthread_mutex_lock(&silent->mutex);

    if(inID == kAudioUnitProperty_MaximumFramesPerSlice &&
       inScope == kAudioUnitScope_Global && inElement == 0 &&
       inDataSize == sizeof(UInt32)) {
        if(silent->initialized) {
            pthread_mutex_unlock(&silent->mutex);
            return kAudioUnitErr_Initialized;
        }
        const UInt32 frames = *(const UInt32 *)inData;
        if(!frames || frames > LC32SilentAudioMaximumFrames) {
            pthread_mutex_unlock(&silent->mutex);
            return kAudioUnitErr_InvalidPropertyValue;
        }
        silent->maxFramesPerSlice = frames;
        pthread_mutex_unlock(&silent->mutex);
        return noErr;
    }

    if(silent->kind == LC32SilentAudioUnitKindRemoteIO) {
        /* Gameloft's VOX enables the output bus before anything else and
         * abandons audio if this fails. Bus 1 is the input (microphone) bus,
         * reached through its output scope; bus 0 is the output bus. */
        if(inID == kAudioOutputUnitProperty_EnableIO &&
           inDataSize == sizeof(UInt32) &&
           ((inScope == kAudioUnitScope_Output && inElement == 0) ||
            (inScope == kAudioUnitScope_Input && inElement == 1))) {
            if(silent->initialized || silent->renderThreadJoinable) {
                pthread_mutex_unlock(&silent->mutex);
                return kAudioUnitErr_Initialized;
            }
            silent->enableIO[inElement == 0] = *(const UInt32 *)inData != 0;
            pthread_mutex_unlock(&silent->mutex);
            return noErr;
        }
        /* N.O.V.A. 3's VOX also enables the microphone bus, then sets the
         * format it wants microphone samples in (Output scope of bus 1) and
         * an input callback. A failure of either abandons all game audio
         * (-10879 from _InitializeAudioUnit). Accept and store both. */
        if(inID == kAudioUnitProperty_StreamFormat &&
           inScope == kAudioUnitScope_Output && inElement == 1 &&
           inDataSize == sizeof(silent->microphoneFormat)) {
            if(__atomic_load_n(&silent->started, __ATOMIC_ACQUIRE)) {
                pthread_mutex_unlock(&silent->mutex);
                return kAudioUnitErr_Initialized;
            }
            if(!LC32SilentAudioFormatIsValid(inData)) {
                pthread_mutex_unlock(&silent->mutex);
                return kAudioUnitErr_InvalidPropertyValue;
            }
            memcpy(&silent->microphoneFormat, inData,
                sizeof(silent->microphoneFormat));
            pthread_mutex_unlock(&silent->mutex);
            return noErr;
        }
        if(inID == kAudioOutputUnitProperty_SetInputCallback &&
           inScope == kAudioUnitScope_Global && inElement <= 1 &&
           inDataSize == sizeof(silent->inputCallback)) {
            memcpy(&silent->inputCallback, inData,
                sizeof(silent->inputCallback));
            pthread_mutex_unlock(&silent->mutex);
            return noErr;
        }
        /* RemoteIO accepts StreamFormat on Input bus 0 after
         * AudioUnitInitialize while stopped (CRI Atom initializes RemoteIO
         * before configuring StreamFormat). Drop any idle pump prepared for
         * the previous format so AudioOutputUnitStart rebuilds it cleanly. */
        if(inID == kAudioUnitProperty_StreamFormat &&
           inScope == kAudioUnitScope_Input && inElement == 0 &&
           inDataSize == sizeof(silent->format)) {
            if(silent->initialized || silent->renderThreadJoinable) {
                if(__atomic_load_n(&silent->started, __ATOMIC_ACQUIRE) ||
                   silent->connectedMixer) {
                    pthread_mutex_unlock(&silent->mutex);
                    return kAudioUnitErr_Initialized;
                }
                if(!LC32SilentAudioFormatIsValid(inData)) {
                    pthread_mutex_unlock(&silent->mutex);
                    return kAudioUnitErr_InvalidPropertyValue;
                }
                const OSStatus stopStatus = LC32SilentAudioStopLocked(silent);
                if(stopStatus != noErr) {
                    pthread_mutex_unlock(&silent->mutex);
                    return stopStatus;
                }
                if(silent->disposed) {
                    pthread_mutex_unlock(&silent->mutex);
                    return kAudio_ParamError;
                }
            }
            memcpy(&silent->format, inData, sizeof(silent->format));
            LC32SilentAudioUnit *oldMixer =
                LC32SilentAudioDisconnectMixerLocked(silent);
            pthread_mutex_unlock(&silent->mutex);
            LC32SilentAudioRelease(oldMixer);
            return noErr;
        }
        /* RemoteIO accepts SetRenderCallback on Global or Input bus 0 both
         * before and after AudioUnitInitialize (CRI ADX initializes RemoteIO
         * before installing its render callback). */
        if(inID == kAudioUnitProperty_SetRenderCallback &&
           (inScope == kAudioUnitScope_Global ||
            inScope == kAudioUnitScope_Input) &&
           inElement == 0 &&
           inDataSize == sizeof(silent->renderCallback)) {
            memcpy(&silent->renderCallback, inData,
                sizeof(silent->renderCallback));
            LC32SilentAudioUnit *oldMixer =
                LC32SilentAudioDisconnectMixerLocked(silent);
            pthread_mutex_unlock(&silent->mutex);
            LC32SilentAudioRelease(oldMixer);
            return noErr;
        }
        if(inID == kAudioUnitProperty_MakeConnection &&
           inScope == kAudioUnitScope_Input && inElement == 0 &&
           inDataSize == sizeof(AudioUnitConnection)) {
            if(silent->initialized || silent->renderThreadJoinable) {
                pthread_mutex_unlock(&silent->mutex);
                return kAudioUnitErr_Initialized;
            }
            const AudioUnitConnection *connection = inData;
            if(!connection->sourceAudioUnit) {
                LC32SilentAudioUnit *oldMixer =
                    LC32SilentAudioDisconnectMixerLocked(silent);
                memset(&silent->renderCallback, 0,
                    sizeof(silent->renderCallback));
                silent->format = LC32SilentAudioCanonicalFormat(2);
                pthread_mutex_unlock(&silent->mutex);
                LC32SilentAudioRelease(oldMixer);
                return noErr;
            }
            LC32SilentAudioUnit *mixer =
                LC32SilentAudioMixerForConnection(connection);
            if(!mixer) {
                pthread_mutex_unlock(&silent->mutex);
                return kAudioUnitErr_InvalidPropertyValue;
            }
            LC32SilentAudioRetain(mixer);
            pthread_mutex_lock(&mixer->mutex);
            if(mixer->disposed) {
                pthread_mutex_unlock(&mixer->mutex);
                pthread_mutex_unlock(&silent->mutex);
                LC32SilentAudioRelease(mixer);
                return kAudioUnitErr_InvalidPropertyValue;
            }
            const AudioStreamBasicDescription mixerFormat = mixer->format;
            pthread_mutex_unlock(&mixer->mutex);
            LC32SilentAudioUnit *oldMixer =
                LC32SilentAudioDisconnectMixerLocked(silent);
            silent->connectedMixer = mixer;
            memset(&silent->renderCallback, 0,
                sizeof(silent->renderCallback));
            silent->format = mixerFormat;
            pthread_mutex_unlock(&silent->mutex);
            LC32SilentAudioRelease(oldMixer);
            return noErr;
        }
    } else if(LC32SilentAudioUnitIsMixerUnit(silent)) {
        if(inID == kAudioUnitProperty_ElementCount &&
           inScope == kAudioUnitScope_Input && inElement == 0 &&
           inDataSize == sizeof(UInt32)) {
            if(silent->initialized) {
                pthread_mutex_unlock(&silent->mutex);
                return kAudioUnitErr_Initialized;
            }
            const UInt32 count = *(const UInt32 *)inData;
            if(!count || count > LC32SilentAudioMaximumMixerBuses) {
                pthread_mutex_unlock(&silent->mutex);
                return kAudioUnitErr_InvalidPropertyValue;
            }
            if(count < silent->mixerInputBusCount) {
                memset(&silent->mixerRenderCallbacks[count], 0,
                    (silent->mixerInputBusCount - count) *
                        sizeof(silent->mixerRenderCallbacks[0]));
            }
            silent->mixerInputBusCount = count;
            pthread_mutex_unlock(&silent->mutex);
            return noErr;
        }
        if(inID == kAudioUnitProperty_SetRenderCallback &&
           inScope == kAudioUnitScope_Input &&
           inElement < silent->mixerInputBusCount &&
           inDataSize == sizeof(AURenderCallbackStruct)) {
            memcpy(&silent->mixerRenderCallbacks[inElement], inData,
                sizeof(AURenderCallbackStruct));
            ++silent->mixerInputGenerations[inElement];
            pthread_mutex_unlock(&silent->mutex);
            return noErr;
        }
        /* Mixer inputs accept a new format while initialized and running:
         * Unreal Engine 3 sets each voice's bus to its sound's own format
         * (SInt16 mono at the sound's sample rate) every time it plays. */
        if(inID == kAudioUnitProperty_StreamFormat &&
           inDataSize == sizeof(AudioStreamBasicDescription)) {
            if(inScope == kAudioUnitScope_Input &&
               inElement < silent->mixerInputBusCount) {
                if(!LC32SilentAudioMixerInputFormatIsSupported(inData)) {
                    pthread_mutex_unlock(&silent->mutex);
                    return kAudioUnitErr_FormatNotSupported;
                }
                memcpy(&silent->mixerInputFormats[inElement], inData,
                    sizeof(AudioStreamBasicDescription));
                ++silent->mixerInputGenerations[inElement];
                pthread_mutex_unlock(&silent->mutex);
                return noErr;
            }
            if(inScope == kAudioUnitScope_Output && inElement == 0) {
                if(!LC32SilentAudioSourceOutputFormatIsSupported(inData)) {
                    pthread_mutex_unlock(&silent->mutex);
                    return kAudioUnitErr_FormatNotSupported;
                }
                AudioStreamBasicDescription nextFormat;
                memcpy(&nextFormat, inData, sizeof(nextFormat));
                nextFormat.mReserved = 0;
                if(silent->initialized &&
                   memcmp(&silent->format, &nextFormat,
                       sizeof(nextFormat)) != 0) {
                    pthread_mutex_unlock(&silent->mutex);
                    return kAudioUnitErr_Initialized;
                }
                silent->format = nextFormat;
                pthread_mutex_unlock(&silent->mutex);
                return noErr;
            }
        }
        if(inID == kAudioUnitProperty_SampleRate &&
           inDataSize == sizeof(Float64)) {
            const Float64 rate = *(const Float64 *)inData;
            if(!(rate >= 1.0 && rate <= 384000.0)) {
                pthread_mutex_unlock(&silent->mutex);
                return kAudioUnitErr_InvalidPropertyValue;
            }
            if(inScope == kAudioUnitScope_Input &&
               inElement < silent->mixerInputBusCount) {
                silent->mixerInputFormats[inElement].mSampleRate = rate;
                ++silent->mixerInputGenerations[inElement];
                pthread_mutex_unlock(&silent->mutex);
                return noErr;
            }
            /* UE3 sets the output rate to the session's hardware rate
             * before it connects the mixer to RemoteIO, which then adopts
             * the mixer's output format. */
            if((inScope == kAudioUnitScope_Output ||
                inScope == kAudioUnitScope_Global) && inElement == 0) {
                if(silent->initialized &&
                   silent->format.mSampleRate != rate) {
                    pthread_mutex_unlock(&silent->mutex);
                    return kAudioUnitErr_Initialized;
                }
                silent->format.mSampleRate = rate;
                pthread_mutex_unlock(&silent->mutex);
                return noErr;
            }
        }
    } else if(silent->kind == LC32SilentAudioUnitKindConverter) {
        if(inID == kAudioUnitProperty_SetRenderCallback &&
           (inScope == kAudioUnitScope_Input ||
            inScope == kAudioUnitScope_Global) &&
           inElement == 0 &&
           inDataSize == sizeof(AURenderCallbackStruct)) {
            memcpy(&silent->mixerRenderCallbacks[0], inData,
                sizeof(AURenderCallbackStruct));
            ++silent->mixerInputGenerations[0];
            pthread_mutex_unlock(&silent->mutex);
            return noErr;
        }
        /* EAAudioCore (Burnout Crash!) configures the converter's input
         * StreamFormat (planar SInt16 stereo at hardware sample rate) right
         * after AUGraphInitialize and before AUGraphStart. */
        if(inID == kAudioUnitProperty_StreamFormat &&
           inElement == 0 &&
           inDataSize == sizeof(AudioStreamBasicDescription)) {
            if(inScope == kAudioUnitScope_Input) {
                if(!LC32SilentAudioMixerInputFormatIsSupported(inData)) {
                    pthread_mutex_unlock(&silent->mutex);
                    return kAudioUnitErr_FormatNotSupported;
                }
                memcpy(&silent->mixerInputFormats[0], inData,
                    sizeof(AudioStreamBasicDescription));
                ++silent->mixerInputGenerations[0];
                pthread_mutex_unlock(&silent->mutex);
                return noErr;
            }
            if(inScope == kAudioUnitScope_Output) {
                if(!LC32SilentAudioSourceOutputFormatIsSupported(inData)) {
                    pthread_mutex_unlock(&silent->mutex);
                    return kAudioUnitErr_FormatNotSupported;
                }
                AudioStreamBasicDescription nextFormat;
                memcpy(&nextFormat, inData, sizeof(nextFormat));
                nextFormat.mReserved = 0;
                if(silent->initialized &&
                   memcmp(&silent->format, &nextFormat,
                       sizeof(nextFormat)) != 0) {
                    pthread_mutex_unlock(&silent->mutex);
                    return kAudioUnitErr_Initialized;
                }
                silent->format = nextFormat;
                pthread_mutex_unlock(&silent->mutex);
                return noErr;
            }
        }
        if(inID == kAudioUnitProperty_SampleRate &&
           inElement == 0 &&
           inDataSize == sizeof(Float64)) {
            const Float64 rate = *(const Float64 *)inData;
            if(!(rate >= 1.0 && rate <= 384000.0)) {
                pthread_mutex_unlock(&silent->mutex);
                return kAudioUnitErr_InvalidPropertyValue;
            }
            if(inScope == kAudioUnitScope_Input) {
                silent->mixerInputFormats[0].mSampleRate = rate;
                ++silent->mixerInputGenerations[0];
                pthread_mutex_unlock(&silent->mutex);
                return noErr;
            }
            if(inScope == kAudioUnitScope_Output ||
               inScope == kAudioUnitScope_Global) {
                if(silent->initialized &&
                   silent->format.mSampleRate != rate) {
                    pthread_mutex_unlock(&silent->mutex);
                    return kAudioUnitErr_Initialized;
                }
                silent->format.mSampleRate = rate;
                pthread_mutex_unlock(&silent->mutex);
                return noErr;
            }
        }
    }
    pthread_mutex_unlock(&silent->mutex);
    return kAudioUnitErr_InvalidProperty;
}

OSStatus AudioUnitAddPropertyListener(AudioUnit unit, AudioUnitPropertyID property,
        AudioUnitPropertyListenerProc proc, void *userData) {
    LC32SilentAudioUnit *silent = LC32SilentAudioUnitForHandle(unit);
    if(!silent || !proc) return kAudio_ParamError;
    pthread_mutex_lock(&silent->mutex);
    size_t count = silent->propertyListenerCount;
    if(silent->disposed || count == SIZE_MAX / sizeof(LC32AudioPropertyListener)) {
        pthread_mutex_unlock(&silent->mutex);
        return kAudio_ParamError;
    }
    LC32AudioPropertyListener *listeners = realloc(silent->propertyListeners,
        (count + 1) * sizeof(*listeners));
    if(!listeners) { pthread_mutex_unlock(&silent->mutex); return kAudio_MemFullError; }
    listeners[count] = (LC32AudioPropertyListener){property, proc, userData};
    silent->propertyListeners = listeners;
    silent->propertyListenerCount = count + 1;
    pthread_mutex_unlock(&silent->mutex);
    return noErr;
}

static OSStatus LC32RemovePropertyListener(AudioUnit unit, AudioUnitPropertyID property,
        AudioUnitPropertyListenerProc proc, void *userData, BOOL matchUserData) {
    LC32SilentAudioUnit *silent = LC32SilentAudioUnitForHandle(unit);
    if(!silent || !proc) return kAudio_ParamError;
    pthread_mutex_lock(&silent->mutex);
    size_t remaining = 0;
    for(size_t i = 0; i < silent->propertyListenerCount; ++i) {
        LC32AudioPropertyListener listener = silent->propertyListeners[i];
        if(listener.property != property || listener.proc != proc ||
           (matchUserData && listener.userData != userData))
            silent->propertyListeners[remaining++] = listener;
    }
    silent->propertyListenerCount = remaining;
    pthread_mutex_unlock(&silent->mutex);
    return noErr;
}

OSStatus AudioUnitRemovePropertyListener(AudioUnit unit, AudioUnitPropertyID property,
        AudioUnitPropertyListenerProc proc) {
    return LC32RemovePropertyListener(unit, property, proc, NULL, NO);
}

OSStatus AudioUnitRemovePropertyListenerWithUserData(AudioUnit unit,
        AudioUnitPropertyID property, AudioUnitPropertyListenerProc proc, void *userData) {
    return LC32RemovePropertyListener(unit, property, proc, userData, YES);
}

// Snapshot under the unit lock; guest callbacks may query properties, remove
// themselves, or dispose the unit. No native thread invokes ARM32 pointers.
static void LC32AudioNotifyProperty(LC32SilentAudioUnit *unit,
        AudioUnitPropertyID property, AudioUnitScope scope, AudioUnitElement element) {
    pthread_mutex_lock(&unit->mutex);
    size_t count = unit->propertyListenerCount;
    LC32AudioPropertyListener *snapshot = count ? malloc(count * sizeof(*snapshot)) : NULL;
    if(snapshot) memcpy(snapshot, unit->propertyListeners, count * sizeof(*snapshot));
    LC32SilentAudioRetain(unit);
    pthread_mutex_unlock(&unit->mutex);
    if(snapshot) {
        for(size_t i = 0; i < count; ++i) {
            pthread_mutex_lock(&unit->mutex);
            BOOL disposed = unit->disposed;
            pthread_mutex_unlock(&unit->mutex);
            if(disposed) break;
            if(snapshot[i].property == property)
                snapshot[i].proc(snapshot[i].userData, (AudioUnit)unit, property, scope, element);
        }
        free(snapshot);
    }
    LC32SilentAudioRelease(unit);
}

OSStatus AudioUnitSetProperty(AudioUnit unit, AudioUnitPropertyID property,
        AudioUnitScope scope, AudioUnitElement element, const void *data, UInt32 size) {
    OSStatus result = LC32AudioUnitSetProperty(unit, property, scope, element, data, size);
    if(result == noErr) LC32AudioNotifyProperty((LC32SilentAudioUnit *)unit, property, scope, element);
    return result;
}

OSStatus AudioUnitGetProperty(AudioUnit inUnit, AudioUnitPropertyID inID,
                              AudioUnitScope inScope,
                              AudioUnitElement inElement,
                              void *outData, UInt32 *ioDataSize) {
    LC32SilentAudioUnit *silent = LC32SilentAudioUnitForHandle(inUnit);
    if(!silent || !ioDataSize || (*ioDataSize && !outData))
        return kAudio_ParamError;
    pthread_mutex_lock(&silent->mutex);
    if(inID == kAudioUnitProperty_ClassInfo &&
       inScope == kAudioUnitScope_Global && inElement == 0) {
        const UInt32 required = sizeof(CFPropertyListRef);
        if(*ioDataSize < required) {
            *ioDataSize = required;
            pthread_mutex_unlock(&silent->mutex);
            return kAudio_ParamError;
        }
        const LC32SilentAudioUnitKind kind = silent->kind;
        pthread_mutex_unlock(&silent->mutex);
        OSType type = kAudioUnitType_Output;
        OSType subtype = kAudioUnitSubType_RemoteIO;
        if(kind == LC32SilentAudioUnitKindSpatialMixer) {
            type = kAudioUnitType_Mixer;
            subtype = kAudioUnitSubType_SpatialMixer;
        } else if(kind == LC32SilentAudioUnitKindMultiChannelMixer) {
            type = kAudioUnitType_Mixer;
            subtype = kAudioUnitSubType_MultiChannelMixer;
        } else if(kind == LC32SilentAudioUnitKindConverter) {
            type = kAudioUnitType_FormatConverter;
            subtype = kAudioUnitSubType_AUConverter;
        }
        Class dictClass = objc_getClass("NSDictionary");
        Class numberClass = objc_getClass("NSNumber");
        Class stringClass = objc_getClass("NSString");
        if(!dictClass || !numberClass || !stringClass)
            return kAudio_MemFullError;
        id keys[5] = {
            [stringClass stringWithUTF8String:kAUPresetTypeKey],
            [stringClass stringWithUTF8String:kAUPresetSubtypeKey],
            [stringClass stringWithUTF8String:kAUPresetManufacturerKey],
            [stringClass stringWithUTF8String:kAUPresetVersionKey],
            [stringClass stringWithUTF8String:kAUPresetNameKey],
        };
        id values[5] = {
            [numberClass numberWithUnsignedInt:type],
            [numberClass numberWithUnsignedInt:subtype],
            [numberClass numberWithUnsignedInt:kAudioUnitManufacturer_Apple],
            [numberClass numberWithUnsignedInt:0],
            [stringClass stringWithUTF8String:"Untitled"],
        };
        id dict = [[dictClass alloc] initWithObjects:values forKeys:keys count:5];
        if(!dict) return kAudio_MemFullError;
        *(CFPropertyListRef *)outData = (CFPropertyListRef)dict;
        *ioDataSize = required;
        return noErr;
    }

    if(inID == kAudioUnitProperty_MaximumFramesPerSlice &&
       inScope == kAudioUnitScope_Global && inElement == 0) {
        const UInt32 required = sizeof(UInt32);
        if(*ioDataSize < required) {
            *ioDataSize = required;
            pthread_mutex_unlock(&silent->mutex);
            return kAudio_ParamError;
        }
        *(UInt32 *)outData = silent->maxFramesPerSlice;
        *ioDataSize = required;
        pthread_mutex_unlock(&silent->mutex);
        return noErr;
    }

    if(silent->kind == LC32SilentAudioUnitKindRemoteIO &&
       inID == kAudioOutputUnitProperty_IsRunning &&
       inScope == kAudioUnitScope_Global && inElement == 0) {
        const UInt32 required = sizeof(UInt32);
        if(*ioDataSize < required) {
            *ioDataSize = required;
            pthread_mutex_unlock(&silent->mutex);
            return kAudio_ParamError;
        }
        *(UInt32 *)outData = __atomic_load_n(
            &silent->started, __ATOMIC_ACQUIRE) != 0;
        *ioDataSize = required;
        pthread_mutex_unlock(&silent->mutex);
        return noErr;
    }

    if(silent->kind == LC32SilentAudioUnitKindRemoteIO &&
       inID == kAudioOutputUnitProperty_EnableIO &&
       ((inScope == kAudioUnitScope_Output && inElement == 0) ||
        (inScope == kAudioUnitScope_Input && inElement == 1))) {
        const UInt32 required = sizeof(UInt32);
        if(*ioDataSize < required) {
            *ioDataSize = required;
            pthread_mutex_unlock(&silent->mutex);
            return kAudio_ParamError;
        }
        *(UInt32 *)outData = silent->enableIO[inElement == 0];
        *ioDataSize = required;
        pthread_mutex_unlock(&silent->mutex);
        return noErr;
    }

    if(silent->kind == LC32SilentAudioUnitKindRemoteIO &&
       inID == kAudioUnitProperty_StreamFormat && inElement == 0 &&
       (inScope == kAudioUnitScope_Input ||
        inScope == kAudioUnitScope_Output)) {
        const UInt32 required = sizeof(silent->format);
        if(*ioDataSize < required) {
            *ioDataSize = required;
            pthread_mutex_unlock(&silent->mutex);
            return kAudio_ParamError;
        }
        memcpy(outData, &silent->format, required);
        *ioDataSize = required;
        pthread_mutex_unlock(&silent->mutex);
        return noErr;
    }

    if(silent->kind == LC32SilentAudioUnitKindRemoteIO &&
       inID == kAudioUnitProperty_StreamFormat &&
       inScope == kAudioUnitScope_Output && inElement == 1) {
        const UInt32 required = sizeof(silent->microphoneFormat);
        if(*ioDataSize < required) {
            *ioDataSize = required;
            pthread_mutex_unlock(&silent->mutex);
            return kAudio_ParamError;
        }
        memcpy(outData, &silent->microphoneFormat, required);
        *ioDataSize = required;
        pthread_mutex_unlock(&silent->mutex);
        return noErr;
    }

    if(LC32SilentAudioUnitIsMixerUnit(silent) &&
       inID == kAudioUnitProperty_ElementCount &&
       inScope == kAudioUnitScope_Input && inElement == 0) {
        const UInt32 required = sizeof(UInt32);
        if(*ioDataSize < required) {
            *ioDataSize = required;
            pthread_mutex_unlock(&silent->mutex);
            return kAudio_ParamError;
        }
        *(UInt32 *)outData = silent->mixerInputBusCount;
        *ioDataSize = required;
        pthread_mutex_unlock(&silent->mutex);
        return noErr;
    }

    if(LC32SilentAudioUnitIsSourceUnit(silent) &&
       inID == kAudioUnitProperty_StreamFormat) {
        const AudioStreamBasicDescription *format = NULL;
        if(inScope == kAudioUnitScope_Input &&
                inElement < silent->mixerInputBusCount) {
            format = &silent->mixerInputFormats[inElement];
        } else if(inScope == kAudioUnitScope_Output && inElement == 0) {
            format = &silent->format;
        }
        if(format) {
            const UInt32 required = sizeof(*format);
            if(*ioDataSize < required) {
                *ioDataSize = required;
                pthread_mutex_unlock(&silent->mutex);
                return kAudio_ParamError;
            }
            memcpy(outData, format, required);
            *ioDataSize = required;
            pthread_mutex_unlock(&silent->mutex);
            return noErr;
        }
    }

    if(LC32SilentAudioUnitIsSourceUnit(silent) &&
       inID == kAudioUnitProperty_SampleRate) {
        const AudioStreamBasicDescription *format = NULL;
        if(inScope == kAudioUnitScope_Input &&
                inElement < silent->mixerInputBusCount) {
            format = &silent->mixerInputFormats[inElement];
        } else if((inScope == kAudioUnitScope_Output ||
                   inScope == kAudioUnitScope_Global) && inElement == 0) {
            format = &silent->format;
        }
        if(format) {
            const UInt32 required = sizeof(Float64);
            if(*ioDataSize < required) {
                *ioDataSize = required;
                pthread_mutex_unlock(&silent->mutex);
                return kAudio_ParamError;
            }
            memcpy(outData, &format->mSampleRate, required);
            *ioDataSize = required;
            pthread_mutex_unlock(&silent->mutex);
            return noErr;
        }
    }
    pthread_mutex_unlock(&silent->mutex);
    return kAudioUnitErr_InvalidProperty;
}

/* Like AudioUnit parameters in general, out-of-range 3D mixer values are
 * accepted and pinned to the parameter's range rather than refused. UE3 can
 * ask for a pitch below the mixer's 0.5x minimum. */
static BOOL LC32SilentAudioMixerClampParameter(
        AudioUnitParameterID parameter, AudioUnitParameterValue *value) {
    if(!isfinite(*value)) return NO;
    AudioUnitParameterValue minimum = -INFINITY, maximum = INFINITY;
    switch(parameter) {
        case k3DMixerParam_Azimuth:
            minimum = -180.0f; maximum = 180.0f; break;
        case k3DMixerParam_Elevation:
            minimum = -90.0f; maximum = 90.0f; break;
        case k3DMixerParam_Distance:
            minimum = 0.0f; maximum = 10000.0f; break;
        case k3DMixerParam_Gain:
            minimum = -120.0f; maximum = 20.0f; break;
        case k3DMixerParam_PlaybackRate:
            minimum = 0.5f; maximum = 2.0f; break;
        case k3DMixerParam_Enable:
            minimum = 0.0f; maximum = 1.0f; break;
        default:
            /* MinGain, MaxGain, ReverbBlend, GlobalReverbGain, Occlusion-
             * and ObstructionAttenuation: stored, not rendered. */
            break;
    }
    if(*value < minimum) *value = minimum;
    else if(*value > maximum) *value = maximum;
    return YES;
}

OSStatus AudioUnitSetParameter(AudioUnit inUnit,
                               AudioUnitParameterID inID,
                               AudioUnitScope inScope,
                               AudioUnitElement inElement,
                               AudioUnitParameterValue inValue,
                               UInt32 inBufferOffsetInFrames) {
    (void)inBufferOffsetInFrames;
    LC32SilentAudioUnit *silent = LC32SilentAudioUnitForHandle(inUnit);
    if(!silent) return kAudio_ParamError;

    pthread_mutex_lock(&silent->mutex);
    if(silent->kind == LC32SilentAudioUnitKindRemoteIO &&
       inID == kHALOutputParam_Volume &&
       inScope == kAudioUnitScope_Global && inElement == 0 &&
       isfinite(inValue) && inValue >= 0.0f && inValue <= 1.0f) {
        silent->outputVolume = inValue;
        pthread_mutex_unlock(&silent->mutex);
        return noErr;
    }
    if(silent->kind == LC32SilentAudioUnitKindSpatialMixer &&
       inScope == kAudioUnitScope_Input &&
       inElement < silent->mixerInputBusCount &&
       inID < LC32SilentAudioMixerParameterCount &&
       LC32SilentAudioMixerClampParameter(inID, &inValue)) {
        silent->mixerParameters[inElement][inID] = inValue;
        if(inID == k3DMixerParam_Gain) {
            silent->mixerLinearGains[inElement] =
                powf(10.0f, inValue / 20.0f);
        }
        pthread_mutex_unlock(&silent->mutex);
        return noErr;
    }
    if(silent->kind == LC32SilentAudioUnitKindMultiChannelMixer &&
       isfinite(inValue)) {
        if(inScope == kAudioUnitScope_Input &&
           inElement < silent->mixerInputBusCount) {
            if(inID == kMultiChannelMixerParam_Volume) {
                silent->mixerLinearGains[inElement] = inValue;
                pthread_mutex_unlock(&silent->mutex);
                return noErr;
            }
            if(inID == kMultiChannelMixerParam_Enable) {
                if(inValue < 0.0f) inValue = 0.0f;
                else if(inValue > 1.0f) inValue = 1.0f;
                silent->mixerParameters[inElement][k3DMixerParam_Enable] =
                    inValue;
                pthread_mutex_unlock(&silent->mutex);
                return noErr;
            }
            if(inID == kMultiChannelMixerParam_Pan) {
                if(inValue < -1.0f) inValue = -1.0f;
                else if(inValue > 1.0f) inValue = 1.0f;
                silent->mixerBusPan[inElement] = inValue;
                pthread_mutex_unlock(&silent->mutex);
                return noErr;
            }
        } else if(inScope == kAudioUnitScope_Output && inElement == 0) {
            if(inID == kMultiChannelMixerParam_Volume) {
                silent->mixerOutputVolume = inValue;
                pthread_mutex_unlock(&silent->mutex);
                return noErr;
            }
            if(inID == kMultiChannelMixerParam_Pan) {
                if(inValue < -1.0f) inValue = -1.0f;
                else if(inValue > 1.0f) inValue = 1.0f;
                silent->mixerOutputPan = inValue;
                pthread_mutex_unlock(&silent->mutex);
                return noErr;
            }
        }
    }
    pthread_mutex_unlock(&silent->mutex);
    return kAudioUnitErr_InvalidParameter;
}

OSStatus AudioUnitGetParameter(AudioUnit inUnit,
                               AudioUnitParameterID inID,
                               AudioUnitScope inScope,
                               AudioUnitElement inElement,
                               AudioUnitParameterValue *outValue) {
    LC32SilentAudioUnit *silent = LC32SilentAudioUnitForHandle(inUnit);
    if(!silent || !outValue) return kAudio_ParamError;

    pthread_mutex_lock(&silent->mutex);
    if(silent->kind == LC32SilentAudioUnitKindRemoteIO &&
       inID == kHALOutputParam_Volume &&
       inScope == kAudioUnitScope_Global && inElement == 0) {
        *outValue = silent->outputVolume;
        pthread_mutex_unlock(&silent->mutex);
        return noErr;
    }
    if(silent->kind == LC32SilentAudioUnitKindSpatialMixer &&
       inScope == kAudioUnitScope_Input &&
       inElement < silent->mixerInputBusCount &&
       inID < LC32SilentAudioMixerParameterCount) {
        *outValue = silent->mixerParameters[inElement][inID];
        pthread_mutex_unlock(&silent->mutex);
        return noErr;
    }
    if(silent->kind == LC32SilentAudioUnitKindMultiChannelMixer) {
        if(inScope == kAudioUnitScope_Input &&
           inElement < silent->mixerInputBusCount) {
            if(inID == kMultiChannelMixerParam_Volume) {
                *outValue = silent->mixerLinearGains[inElement];
                pthread_mutex_unlock(&silent->mutex);
                return noErr;
            }
            if(inID == kMultiChannelMixerParam_Enable) {
                *outValue =
                    silent->mixerParameters[inElement][k3DMixerParam_Enable];
                pthread_mutex_unlock(&silent->mutex);
                return noErr;
            }
            if(inID == kMultiChannelMixerParam_Pan) {
                *outValue = silent->mixerBusPan[inElement];
                pthread_mutex_unlock(&silent->mutex);
                return noErr;
            }
        } else if(inScope == kAudioUnitScope_Output && inElement == 0) {
            if(inID == kMultiChannelMixerParam_Volume) {
                *outValue = silent->mixerOutputVolume;
                pthread_mutex_unlock(&silent->mutex);
                return noErr;
            }
            if(inID == kMultiChannelMixerParam_Pan) {
                *outValue = silent->mixerOutputPan;
                pthread_mutex_unlock(&silent->mutex);
                return noErr;
            }
        }
    }
    pthread_mutex_unlock(&silent->mutex);
    return kAudioUnitErr_InvalidParameter;
}

OSStatus AudioUnitAddRenderNotify(AudioUnit inUnit,
                                  AURenderCallback inProc,
                                  void *inProcUserData) {
    LC32SilentAudioUnit *silent = LC32SilentAudioUnitForHandle(inUnit);
    if(!silent || !inProc) return kAudio_ParamError;

    pthread_mutex_lock(&silent->mutex);
    if(silent->renderNotifyCount ==
            SIZE_MAX / sizeof(*silent->renderNotifies)) {
        pthread_mutex_unlock(&silent->mutex);
        return kAudio_MemFullError;
    }
    const size_t newCount = silent->renderNotifyCount + 1;
    LC32SilentAudioRenderNotify *notifies = realloc(
        silent->renderNotifies, newCount * sizeof(*notifies));
    if(!notifies) {
        pthread_mutex_unlock(&silent->mutex);
        return kAudio_MemFullError;
    }
    silent->renderNotifies = notifies;
    notifies[silent->renderNotifyCount] =
        (LC32SilentAudioRenderNotify){
            .proc = inProc,
            .userData = inProcUserData,
        };
    silent->renderNotifyCount = newCount;
    pthread_mutex_unlock(&silent->mutex);
    return noErr;
}

OSStatus AudioUnitRemoveRenderNotify(AudioUnit inUnit,
                                     AURenderCallback inProc,
                                     void *inProcUserData) {
    LC32SilentAudioUnit *silent = LC32SilentAudioUnitForHandle(inUnit);
    if(!silent || !inProc) return kAudio_ParamError;

    pthread_mutex_lock(&silent->mutex);
    size_t index = 0;
    while(index < silent->renderNotifyCount &&
          (silent->renderNotifies[index].proc != inProc ||
           silent->renderNotifies[index].userData != inProcUserData)) {
        ++index;
    }
    if(index == silent->renderNotifyCount) {
        pthread_mutex_unlock(&silent->mutex);
        return kAudio_ParamError;
    }
    --silent->renderNotifyCount;
    if(index < silent->renderNotifyCount) {
        memmove(&silent->renderNotifies[index],
            &silent->renderNotifies[index + 1],
            (silent->renderNotifyCount - index) *
                sizeof(*silent->renderNotifies));
    }
    pthread_mutex_unlock(&silent->mutex);
    return noErr;
}

OSStatus AudioUnitInitialize(AudioUnit inUnit) {
    LC32SilentAudioUnit *silent = LC32SilentAudioUnitForHandle(inUnit);
    if(!silent) return kAudio_ParamError;
    pthread_mutex_lock(&silent->mutex);
    if(silent->initialized) {
        pthread_mutex_unlock(&silent->mutex);
        return noErr;
    }
    if(LC32SilentAudioUnitIsSourceUnit(silent)) {
        silent->initialized = YES;
        pthread_mutex_unlock(&silent->mutex);
        return noErr;
    }
    if(silent->kind != LC32SilentAudioUnitKindRemoteIO ||
       !LC32SilentAudioFormatIsValid(&silent->format)) {
        pthread_mutex_unlock(&silent->mutex);
        return kAudioUnitErr_InvalidPropertyValue;
    }
    const OSStatus status = LC32SilentAudioPrepareThreadLocked(silent);
    if(status != noErr) {
        pthread_mutex_unlock(&silent->mutex);
        return status;
    }
    silent->initialized = YES;
    pthread_mutex_unlock(&silent->mutex);
    return noErr;
}

OSStatus AudioUnitUninitialize(AudioUnit inUnit) {
    LC32SilentAudioUnit *silent = LC32SilentAudioUnitForHandle(inUnit);
    if(!silent) return kAudio_ParamError;
    pthread_mutex_lock(&silent->mutex);
    if(LC32SilentAudioUnitIsSourceUnit(silent)) {
        silent->initialized = NO;
        pthread_mutex_unlock(&silent->mutex);
        return noErr;
    }
    BOOL wasRunning = __atomic_load_n(&silent->started, __ATOMIC_ACQUIRE) != 0;
    const OSStatus status = LC32SilentAudioStopLocked(silent);
    if(status != noErr) {
        pthread_mutex_unlock(&silent->mutex);
        return status;
    }
    silent->initialized = NO;
    pthread_mutex_unlock(&silent->mutex);
    if(wasRunning)
        LC32AudioNotifyProperty(silent, kAudioOutputUnitProperty_IsRunning, kAudioUnitScope_Global, 0);
    return noErr;
}

OSStatus AudioOutputUnitStart(AudioUnit ci) {
    LC32SilentAudioUnit *silent = LC32SilentAudioUnitForHandle(ci);
    if(!silent || silent->kind != LC32SilentAudioUnitKindRemoteIO)
        return kAudio_ParamError;
    pthread_mutex_lock(&silent->mutex);
    if(!silent->initialized) {
        pthread_mutex_unlock(&silent->mutex);
        return kAudioUnitErr_Uninitialized;
    }
    if(__atomic_load_n(&silent->started, __ATOMIC_ACQUIRE)) {
        pthread_mutex_unlock(&silent->mutex);
        return noErr;
    }
    if(silent->joiningRenderThread) {
        pthread_mutex_unlock(&silent->mutex);
        return kAudioUnitErr_CannotDoInCurrentContext;
    }
    if(!silent->renderThreadJoinable) {
        const OSStatus status = LC32SilentAudioPrepareThreadLocked(silent);
        if(status != noErr) {
            pthread_mutex_unlock(&silent->mutex);
            return status;
        }
    }

    uint32_t hostOutputToken = 0;
    const OSStatus outputStatus = (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpRemoteIOOutputStart,
        LC32_AUDIO_U32((uintptr_t)&silent->format),
        LC32_AUDIO_U32(silent->renderFrames),
        LC32_AUDIO_U32((uintptr_t)&hostOutputToken));
    if(outputStatus == noErr && hostOutputToken) {
        __atomic_store_n(&silent->hostOutputToken, hostOutputToken,
            __ATOMIC_RELEASE);
        __atomic_store_n(&silent->hostOutputHealthy, 1,
            __ATOMIC_RELEASE);
#if LC32_TRACE_AUDIO_OUTPUT
        fprintf(stderr,
            "LC32: RemoteIO host output started: token=0x%x frames=%u\n",
            hostOutputToken, silent->renderFrames);
#endif
    } else {
        /* Native Simulator audio can be unavailable (for example status
         * -66628 with no route). Preserve the compatibility pump so FMOD's
         * mixer and game-side timing continue even when output is silent. */
        if(hostOutputToken) {
            (void)LC32_AUDIO_CALL(LC32AudioToolboxOpRemoteIOOutputStop,
                LC32_AUDIO_U32(hostOutputToken));
        }
        __atomic_store_n(&silent->hostOutputToken, 0, __ATOMIC_RELEASE);
        __atomic_store_n(&silent->hostOutputHealthy, 0,
            __ATOMIC_RELEASE);
#if LC32_TRACE_AUDIO_OUTPUT
        fprintf(stderr,
            "LC32: RemoteIO host output unavailable; using silent pacing "
            "(status=%d token=0x%x)\n", (int)outputStatus,
            hostOutputToken);
#endif
    }
    __atomic_store_n(&silent->started, 1, __ATOMIC_RELEASE);
    pthread_mutex_unlock(&silent->mutex);
    LC32AudioNotifyProperty(silent, kAudioOutputUnitProperty_IsRunning, kAudioUnitScope_Global, 0);
    return noErr;
}

OSStatus AudioOutputUnitStop(AudioUnit ci) {
    LC32SilentAudioUnit *silent = LC32SilentAudioUnitForHandle(ci);
    if(!silent || silent->kind != LC32SilentAudioUnitKindRemoteIO)
        return kAudio_ParamError;
    pthread_mutex_lock(&silent->mutex);
    BOOL wasRunning = __atomic_load_n(&silent->started, __ATOMIC_ACQUIRE) != 0;
    const OSStatus status = LC32SilentAudioStopLocked(silent);
    pthread_mutex_unlock(&silent->mutex);
    if(status == noErr && wasRunning)
        LC32AudioNotifyProperty(silent, kAudioOutputUnitProperty_IsRunning, kAudioUnitScope_Global, 0);
    return status;
}

OSStatus AudioUnitRender(AudioUnit inUnit,
                         AudioUnitRenderActionFlags *ioActionFlags,
                         const AudioTimeStamp *inTimeStamp,
                         UInt32 inOutputBusNumber,
                         UInt32 inNumberFrames,
                         AudioBufferList *ioData) {
    (void)ioActionFlags;
    (void)inTimeStamp;
    (void)inOutputBusNumber;
    (void)inNumberFrames;
    if(!LC32SilentAudioUnitForHandle(inUnit) || !ioData ||
            ioData->mNumberBuffers > 64) {
        return kAudio_ParamError;
    }
    for(UInt32 index = 0; index < ioData->mNumberBuffers; ++index) {
        AudioBuffer *buffer = &ioData->mBuffers[index];
        if(buffer->mData && buffer->mDataByteSize)
            memset(buffer->mData, 0, buffer->mDataByteSize);
    }
    return noErr;
}

OSStatus AudioConverterNew(
        const AudioStreamBasicDescription *inSourceFormat,
        const AudioStreamBasicDescription *inDestinationFormat,
        AudioConverterRef *outAudioConverter) {
    if(!outAudioConverter) return kAudio_ParamError;
    *outAudioConverter = NULL;
    if(!inSourceFormat || !inDestinationFormat)
        return kAudio_ParamError;
    uint32_t token = 0;
    const OSStatus status = (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpAudioConverterNew,
        LC32_AUDIO_U32((uintptr_t)inSourceFormat),
        LC32_AUDIO_U32((uintptr_t)inDestinationFormat),
        LC32_AUDIO_U32((uintptr_t)&token));
    if(status == noErr && token)
        *outAudioConverter = (AudioConverterRef)(uintptr_t)token;
    return status;
}

OSStatus AudioConverterDispose(AudioConverterRef inAudioConverter) {
    if(!inAudioConverter) return kAudio_ParamError;
    return (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpAudioConverterDispose,
        LC32_AUDIO_U32((uintptr_t)inAudioConverter));
}

OSStatus AudioConverterReset(AudioConverterRef inAudioConverter) {
    if(!inAudioConverter) return kAudio_ParamError;
    return (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpAudioConverterReset,
        LC32_AUDIO_U32((uintptr_t)inAudioConverter));
}

OSStatus AudioConverterGetProperty(
        AudioConverterRef inAudioConverter,
        AudioConverterPropertyID inPropertyID,
        UInt32 *ioPropertyDataSize,
        void *outPropertyData) {
    if(!inAudioConverter || !ioPropertyDataSize) return kAudio_ParamError;
    if(*ioPropertyDataSize && !outPropertyData) return kAudio_ParamError;
    return (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpAudioConverterGetProperty,
        LC32_AUDIO_U32((uintptr_t)inAudioConverter),
        LC32_AUDIO_U32(inPropertyID),
        LC32_AUDIO_U32((uintptr_t)ioPropertyDataSize),
        LC32_AUDIO_U32((uintptr_t)outPropertyData));
}

OSStatus AudioConverterSetProperty(
        AudioConverterRef inAudioConverter,
        AudioConverterPropertyID inPropertyID,
        UInt32 inPropertyDataSize,
        const void *inPropertyData) {
    if(!inAudioConverter) return kAudio_ParamError;
    if(inPropertyDataSize && !inPropertyData) return kAudio_ParamError;
    return (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpAudioConverterSetProperty,
        LC32_AUDIO_U32((uintptr_t)inAudioConverter),
        LC32_AUDIO_U32(inPropertyID),
        LC32_AUDIO_U32(inPropertyDataSize),
        LC32_AUDIO_U32((uintptr_t)inPropertyData));
}

OSStatus AudioFormatGetPropertyInfo(
        AudioFormatPropertyID inPropertyID,
        UInt32 inSpecifierSize,
        const void *inSpecifier,
        UInt32 *outPropertyDataSize) {
    if(!outPropertyDataSize) return kAudio_ParamError;
    if(inSpecifierSize && !inSpecifier) return kAudio_ParamError;
    return (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpAudioFormatGetPropertyInfo,
        LC32_AUDIO_U32(inPropertyID),
        LC32_AUDIO_U32(inSpecifierSize),
        LC32_AUDIO_U32((uintptr_t)inSpecifier),
        LC32_AUDIO_U32((uintptr_t)outPropertyDataSize));
}

OSStatus AudioFormatGetProperty(
        AudioFormatPropertyID inPropertyID,
        UInt32 inSpecifierSize,
        const void *inSpecifier,
        UInt32 *ioPropertyDataSize,
        void *outPropertyData) {
    if(inSpecifierSize && !inSpecifier) return kAudio_ParamError;
    if(ioPropertyDataSize && *ioPropertyDataSize && !outPropertyData) {
        return kAudio_ParamError;
    }
    return (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpAudioFormatGetProperty,
        LC32_AUDIO_U32(inPropertyID),
        LC32_AUDIO_U32(inSpecifierSize),
        LC32_AUDIO_U32((uintptr_t)inSpecifier),
        LC32_AUDIO_U32((uintptr_t)ioPropertyDataSize),
        LC32_AUDIO_U32((uintptr_t)outPropertyData));
}

OSStatus AudioConverterConvertBuffer(
        AudioConverterRef inAudioConverter,
        UInt32 inInputDataSize,
        const void *inInputData,
        UInt32 *ioOutputDataSize,
        void *outOutputData) {
    if(!inAudioConverter || !ioOutputDataSize) return kAudio_ParamError;
    if((inInputDataSize && !inInputData) ||
       (*ioOutputDataSize && !outOutputData)) {
        return kAudio_ParamError;
    }
    return (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpAudioConverterConvertBuffer,
        LC32_AUDIO_U32((uintptr_t)inAudioConverter),
        LC32_AUDIO_U32(inInputDataSize),
        LC32_AUDIO_U32((uintptr_t)inInputData),
        LC32_AUDIO_U32((uintptr_t)ioOutputDataSize),
        LC32_AUDIO_U32((uintptr_t)outOutputData));
}

OSStatus AudioConverterFillComplexBuffer(
        AudioConverterRef inAudioConverter,
        AudioConverterComplexInputDataProc inInputDataProc,
        void *inInputDataProcUserData,
        UInt32 *ioOutputDataPacketSize,
        AudioBufferList *outOutputData,
        AudioStreamPacketDescription *outPacketDescription) {
    if(!inAudioConverter || !inInputDataProc ||
       !ioOutputDataPacketSize || !outOutputData) {
        return kAudio_ParamError;
    }
    return (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpAudioConverterFillComplexBuffer,
        LC32_AUDIO_U32((uintptr_t)inAudioConverter),
        LC32_AUDIO_U32((uintptr_t)inInputDataProc),
        LC32_AUDIO_U32((uintptr_t)inInputDataProcUserData),
        LC32_AUDIO_U32((uintptr_t)ioOutputDataPacketSize),
        LC32_AUDIO_U32((uintptr_t)outOutputData),
        LC32_AUDIO_U32((uintptr_t)outPacketDescription));
}

OSStatus AudioQueueFlush(AudioQueueRef inAQ) {
    if(!inAQ) return kAudio_ParamError;
    return (OSStatus)LC32_AUDIO_CALL(LC32AudioToolboxOpAudioQueueFlush,
        LC32_AUDIO_U32((uintptr_t)inAQ));
}

OSStatus AudioQueueReset(AudioQueueRef inAQ) {
    if(!inAQ) return kAudio_ParamError;
    return (OSStatus)LC32_AUDIO_CALL(LC32AudioToolboxOpAudioQueueReset,
        LC32_AUDIO_U32((uintptr_t)inAQ));
}

OSStatus AudioQueueSetOfflineRenderFormat(
        AudioQueueRef inAQ,
        const AudioStreamBasicDescription *inFormat,
        const AudioChannelLayout *inLayout) {
    if(!inAQ) return kAudio_ParamError;
    return (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpAudioQueueSetOfflineRenderFormat,
        LC32_AUDIO_U32((uintptr_t)inAQ),
        LC32_AUDIO_U32((uintptr_t)inFormat),
        LC32_AUDIO_U32((uintptr_t)inLayout));
}

OSStatus AudioQueueOfflineRender(AudioQueueRef inAQ,
                                 const AudioTimeStamp *inTimestamp,
                                 AudioQueueBufferRef ioBuffer,
                                 UInt32 inNumberFrames) {
    if(!inAQ || !ioBuffer || !inTimestamp) return kAudio_ParamError;
    return (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpAudioQueueOfflineRender,
        LC32_AUDIO_U32((uintptr_t)inAQ),
        LC32_AUDIO_U32((uintptr_t)inTimestamp),
        LC32_AUDIO_U32((uintptr_t)ioBuffer), LC32_AUDIO_U32(inNumberFrames));
}

// TODO: remaining AudioServices forwarding

OSStatus AudioServicesAddSystemSoundCompletion(
        SystemSoundID inSystemSoundID, CFRunLoopRef inRunLoop,
        CFStringRef inRunLoopMode,
        AudioServicesSystemSoundCompletionProc inCompletionRoutine,
        void *inClientData) {
    (void)inSystemSoundID;
    (void)inRunLoop;
    (void)inRunLoopMode;
    (void)inCompletionRoutine;
    (void)inClientData;
    return noErr;
}

void AudioServicesRemoveSystemSoundCompletion(SystemSoundID inSystemSoundID) {
    (void)inSystemSoundID;
}

OSStatus AudioServicesCreateSystemSoundID(CFURLRef inFileURL, SystemSoundID *outSystemSoundID) {
    //static hostAddr = host_dlsym("AudioServicesCreateSystemSoundID");
    (void)inFileURL;
    if(outSystemSoundID) *outSystemSoundID = 0;
    return noErr;
}

OSStatus AudioServicesDisposeSystemSoundID(SystemSoundID inSystemSoundID) {
    (void)inSystemSoundID;
    return noErr;
}

void AudioServicesPlaySystemSound(SystemSoundID inSystemSoundID) {
    if(inSystemSoundID == kSystemSoundID_Vibrate) {
        (void)LC32_AUDIO_CALL(LC32AudioToolboxOpAudioServicesPlaySystemSound,
            LC32_AUDIO_U32(inSystemSoundID));
    }
}

void AudioServicesPlayAlertSound(SystemSoundID inSystemSoundID) {
    if(inSystemSoundID == kSystemSoundID_Vibrate) {
        (void)LC32_AUDIO_CALL(LC32AudioToolboxOpAudioServicesPlayAlertSound,
            LC32_AUDIO_U32(inSystemSoundID));
    }
}

OSStatus AudioServicesGetPropertyInfo(
        AudioServicesPropertyID inPropertyID, UInt32 inSpecifierSize,
        const void *inSpecifier, UInt32 *outPropertyDataSize,
        Boolean *outWritable) {
    (void)inSpecifierSize;
    (void)inSpecifier;
    switch(inPropertyID) {
        case kAudioServicesPropertyIsUISound:
        case kAudioServicesPropertyCompletePlaybackIfAppDies:
            if(outPropertyDataSize) *outPropertyDataSize = sizeof(UInt32);
            if(outWritable) *outWritable = true;
            return noErr;
        default:
            return kAudioServicesUnsupportedPropertyError;
    }
}

OSStatus AudioServicesGetProperty(
        AudioServicesPropertyID inPropertyID, UInt32 inSpecifierSize,
        const void *inSpecifier, UInt32 *ioPropertyDataSize,
        void *outPropertyData) {
    (void)inSpecifierSize;
    (void)inSpecifier;
    if(!ioPropertyDataSize) return kAudio_ParamError;
    UInt32 value = 0;
    switch(inPropertyID) {
        case kAudioServicesPropertyIsUISound:
            value = 1;
            break;
        case kAudioServicesPropertyCompletePlaybackIfAppDies:
            value = 0;
            break;
        default:
            return kAudioServicesUnsupportedPropertyError;
    }
    if(outPropertyData) {
        if(*ioPropertyDataSize < sizeof(UInt32))
            return kAudioServicesBadPropertySizeError;
        memcpy(outPropertyData, &value, sizeof(UInt32));
    }
    *ioPropertyDataSize = sizeof(UInt32);
    return noErr;
}

OSStatus AudioQueueAddPropertyListener(AudioQueueRef inAQ, AudioQueuePropertyID inID, AudioQueuePropertyListenerProc inProc, void * inUserData) {
    if(!inAQ || !inProc) return kAudio_ParamError;
    return (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpAudioQueueAddPropertyListener,
        LC32_AUDIO_U32((uintptr_t)inAQ), LC32_AUDIO_U32(inID),
        LC32_AUDIO_U32((uintptr_t)inProc),
        LC32_AUDIO_U32((uintptr_t)&LC32AudioQueueInvokePropertyListener),
        LC32_AUDIO_U32((uintptr_t)inUserData));
}

OSStatus AudioServicesSetProperty(AudioServicesPropertyID inPropertyID, UInt32 inSpecifierSize, const void * inSpecifier, UInt32 inPropertyDataSize, const void * inPropertyData) {
    return 0;
}

OSStatus AudioQueueAllocateBuffer(AudioQueueRef inAQ, UInt32 inBufferByteSize, AudioQueueBufferRef * outBuffer) {
    return AudioQueueAllocateBufferWithPacketDescriptions(
        inAQ, inBufferByteSize, 0, outBuffer);
}

OSStatus AudioQueueAllocateBufferWithPacketDescriptions(
        AudioQueueRef inAQ, UInt32 inBufferByteSize,
        UInt32 inNumberPacketDescriptions,
        AudioQueueBufferRef *outBuffer) {
    if(outBuffer) *outBuffer = NULL;
    if(!inAQ || !outBuffer) return kAudio_ParamError;
    if(inBufferByteSize > LC32AudioQueueMaximumAllocationBytes)
        return kAudio_ParamError;
    if(inNumberPacketDescriptions >
            SIZE_MAX / sizeof(AudioStreamPacketDescription)) {
        return kAudio_ParamError;
    }

    const size_t packetBytes = (size_t)inNumberPacketDescriptions *
        sizeof(AudioStreamPacketDescription);
    if(packetBytes > LC32AudioQueueMaximumAllocationBytes)
        return kAudio_ParamError;
    if(sizeof(LC32GuestAudioQueueAllocation) > SIZE_MAX - 7u)
        return kAudio_ParamError;
    const size_t dataOffset = LC32AudioQueueAlign8(
        sizeof(LC32GuestAudioQueueAllocation));
    if((size_t)inBufferByteSize > SIZE_MAX - dataOffset)
        return kAudio_ParamError;
    const size_t unalignedPacketOffset =
        dataOffset + (size_t)inBufferByteSize;
    if(unalignedPacketOffset > SIZE_MAX - 7u) return kAudio_ParamError;
    const size_t packetOffset =
        LC32AudioQueueAlign8(unalignedPacketOffset);
    if(packetOffset > LC32AudioQueueMaximumAllocationBytes ||
       packetBytes > LC32AudioQueueMaximumAllocationBytes - packetOffset) {
        return kAudio_ParamError;
    }

    LC32GuestAudioQueueAllocation *allocation =
        calloc(1, packetOffset + packetBytes);
    if(!allocation) return kAudio_MemFullError;
    allocation->queue = inAQ;
    allocation->buffer.audioDataBytesCapacity = inBufferByteSize;
    allocation->buffer.audioData =
        (uint32_t)(uintptr_t)((uint8_t *)allocation + dataOffset);
    allocation->buffer.packetDescriptionCapacity =
        inNumberPacketDescriptions;
    allocation->buffer.packetDescriptions = inNumberPacketDescriptions
        ? (uint32_t)(uintptr_t)((uint8_t *)allocation + packetOffset) : 0;
    allocation->callbackStorage.packetDescriptions =
        allocation->buffer.packetDescriptions;

    LC32GuestAudioQueueLifecycle *lifecycle =
        LC32AudioQueueAcquireLifecycle(inAQ);
    if(!lifecycle) {
        free(allocation);
        return kAudio_ParamError;
    }

    OSStatus status = (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpAudioQueueAllocateBuffer,
        LC32_AUDIO_U32((uintptr_t)inAQ), LC32_AUDIO_U32(inBufferByteSize),
        LC32_AUDIO_U32(inNumberPacketDescriptions),
        LC32_AUDIO_U32((uintptr_t)&allocation->buffer),
        LC32_AUDIO_U32(allocation->buffer.audioData),
        LC32_AUDIO_U32(allocation->buffer.packetDescriptions),
        LC32_AUDIO_U32((uintptr_t)&allocation->callbackStorage));
    if(status != noErr) {
        LC32AudioQueueReleaseLifecycle(lifecycle);
        free(allocation);
        return status;
    }
    LC32AudioQueueTrackAllocation(allocation);
    *outBuffer = (AudioQueueBufferRef)&allocation->buffer;
    LC32AudioQueueReleaseLifecycle(lifecycle);
    return noErr;
}

OSStatus AudioQueueDispose(AudioQueueRef inAQ, Boolean inImmediate) {
    if(!inAQ) return kAudio_ParamError;
    LC32GuestAudioQueueLifecycle *lifecycle =
        LC32AudioQueueAcquireLifecycle(inAQ);
    if(!lifecycle) return kAudio_ParamError;

    /* Do not hold this mutex while a control thread waits for a callback to
     * leave the native queue. A callback is allowed to reenter AudioQueue APIs;
     * mark the lifecycle first so those calls fail instead of deadlocking on
     * the disposing thread. Keep the users reference until the result has been
     * applied so the lifecycle itself cannot disappear while unlocked. */
    lifecycle->disposing = YES;
    pthread_mutex_unlock(&lifecycle->mutex);

    uint32_t terminal = 0;
    OSStatus status = (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpAudioQueueDispose,
        LC32_AUDIO_U32((uintptr_t)inAQ), LC32_AUDIO_U32(inImmediate),
        LC32_AUDIO_U32((uintptr_t)&terminal),
        LC32_AUDIO_U32((uintptr_t)
            &LC32AudioQueueReleaseDeferredAllocations));

    pthread_mutex_lock(&lifecycle->mutex);
    if(terminal != LC32AudioQueueDisposeTerminalNone) {
        if(terminal == LC32AudioQueueDisposeTerminalReleaseMirrors)
            LC32AudioQueueReleaseAllocations(inAQ);
        LC32AudioQueueRemoveLifecycleLocked(lifecycle);
    } else {
        lifecycle->disposing = NO;
    }
    LC32AudioQueueReleaseLifecycle(lifecycle);
    return status;
}

OSStatus AudioQueueEnqueueBuffer(AudioQueueRef inAQ, AudioQueueBufferRef inBuffer, UInt32 inNumPacketDescs, const AudioStreamPacketDescription * inPacketDescs) {
    if(!inAQ || !inBuffer || (inNumPacketDescs && !inPacketDescs))
        return kAudio_ParamError;
    return (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpAudioQueueEnqueueBuffer,
        LC32_AUDIO_U32((uintptr_t)inAQ),
        LC32_AUDIO_U32((uintptr_t)inBuffer),
        LC32_AUDIO_U32(inNumPacketDescs),
        LC32_AUDIO_U32((uintptr_t)inPacketDescs));
}

OSStatus AudioQueueFreeBuffer(AudioQueueRef inAQ, AudioQueueBufferRef inBuffer) {
    if(!inAQ || !inBuffer) return kAudio_ParamError;
    pthread_mutex_lock(&LC32AudioQueueAllocationsMutex);
    LC32GuestAudioQueueAllocation **cursor = &LC32AudioQueueAllocations;
    while(*cursor && ((AudioQueueBufferRef)&(*cursor)->buffer != inBuffer ||
            (*cursor)->queue != inAQ)) {
        cursor = &(*cursor)->next;
    }
    LC32GuestAudioQueueAllocation *allocation = *cursor;
    if(!allocation) {
        pthread_mutex_unlock(&LC32AudioQueueAllocationsMutex);
        return kAudioQueueErr_InvalidBuffer;
    }
    OSStatus status = (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpAudioQueueFreeBuffer,
        LC32_AUDIO_U32((uintptr_t)inAQ),
        LC32_AUDIO_U32((uintptr_t)inBuffer));
    if(status == noErr) {
        *cursor = allocation->next;
        pthread_mutex_unlock(&LC32AudioQueueAllocationsMutex);
        free(allocation);
    } else {
        pthread_mutex_unlock(&LC32AudioQueueAllocationsMutex);
    }
    return status;
}

OSStatus AudioQueueGetProperty(AudioQueueRef inAQ, AudioQueuePropertyID inID, void * outData, UInt32 * ioDataSize) {
    if(!inAQ || !ioDataSize || (*ioDataSize && !outData))
        return kAudio_ParamError;
    return (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpAudioQueueGetProperty,
        LC32_AUDIO_U32((uintptr_t)inAQ), LC32_AUDIO_U32(inID),
        LC32_AUDIO_U32((uintptr_t)outData),
        LC32_AUDIO_U32((uintptr_t)ioDataSize));
}

OSStatus AudioQueueGetPropertySize(AudioQueueRef inAQ,
        AudioQueuePropertyID inID, UInt32 *outDataSize) {
    if(!inAQ || !outDataSize) return kAudio_ParamError;
    return (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpAudioQueueGetPropertySize,
        LC32_AUDIO_U32((uintptr_t)inAQ), LC32_AUDIO_U32(inID),
        LC32_AUDIO_U32((uintptr_t)outDataSize));
}

OSStatus AudioQueueNewInput(const AudioStreamBasicDescription * inFormat, AudioQueueInputCallback inCallbackProc, void * inUserData, CFRunLoopRef inCallbackRunLoop, CFStringRef inCallbackRunLoopMode, UInt32 inFlags, AudioQueueRef * outAQ) {
    if(outAQ) *outAQ = NULL;
    if(!inFormat || !inCallbackProc || !outAQ) return kAudio_ParamError;
    AudioQueueRef queue = NULL;
    OSStatus status = (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpAudioQueueNewInput,
        LC32_AUDIO_U32((uintptr_t)inFormat),
        LC32_AUDIO_U32((uintptr_t)inCallbackProc),
        LC32_AUDIO_U32((uintptr_t)&LC32AudioQueueInvokeInputCallback),
        LC32_AUDIO_U32((uintptr_t)inUserData),
        inCallbackRunLoop ? [(id)inCallbackRunLoop host_self] : 0,
        inCallbackRunLoopMode ? [(id)inCallbackRunLoopMode host_self] : 0,
        LC32_AUDIO_U32(inFlags),
        LC32_AUDIO_U32((uintptr_t)&queue));
    if(status != noErr) return status;
    if(!queue || !LC32AudioQueueCreateLifecycle(queue)) {
        uint32_t terminal = 0;
        (void)LC32_AUDIO_CALL(LC32AudioToolboxOpAudioQueueDispose,
            LC32_AUDIO_U32((uintptr_t)queue), LC32_AUDIO_U32(YES),
            LC32_AUDIO_U32((uintptr_t)&terminal),
            LC32_AUDIO_U32((uintptr_t)
                &LC32AudioQueueReleaseDeferredAllocations));
        return kAudio_MemFullError;
    }
    *outAQ = queue;
    return noErr;
}

OSStatus AudioQueueNewOutput(
        const AudioStreamBasicDescription *inFormat,
        AudioQueueOutputCallback inCallbackProc, void *inUserData,
        CFRunLoopRef inCallbackRunLoop,
        CFStringRef inCallbackRunLoopMode, UInt32 inFlags,
        AudioQueueRef *outAQ) {
    if(outAQ) *outAQ = NULL;
    if(!inFormat || !inCallbackProc || !outAQ) return kAudio_ParamError;
    AudioQueueRef queue = NULL;
    OSStatus status = (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpAudioQueueNewOutput,
        LC32_AUDIO_U32((uintptr_t)inFormat),
        LC32_AUDIO_U32((uintptr_t)inCallbackProc),
        LC32_AUDIO_U32((uintptr_t)&LC32AudioQueueInvokeOutputCallback),
        LC32_AUDIO_U32((uintptr_t)inUserData),
        inCallbackRunLoop ? [(id)inCallbackRunLoop host_self] : 0,
        inCallbackRunLoopMode ? [(id)inCallbackRunLoopMode host_self] : 0,
        LC32_AUDIO_U32(inFlags),
        LC32_AUDIO_U32((uintptr_t)&queue));
    if(status != noErr) return status;
    if(!queue || !LC32AudioQueueCreateLifecycle(queue)) {
        uint32_t terminal = 0;
        (void)LC32_AUDIO_CALL(LC32AudioToolboxOpAudioQueueDispose,
            LC32_AUDIO_U32((uintptr_t)queue), LC32_AUDIO_U32(YES),
            LC32_AUDIO_U32((uintptr_t)&terminal),
            LC32_AUDIO_U32((uintptr_t)
                &LC32AudioQueueReleaseDeferredAllocations));
        return kAudio_MemFullError;
    }
    *outAQ = queue;
    return noErr;
}

OSStatus AudioQueuePause(AudioQueueRef inAQ) {
    if(!inAQ) return kAudio_ParamError;
    return (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpAudioQueuePause,
        LC32_AUDIO_U32((uintptr_t)inAQ));
}

OSStatus AudioQueueSetProperty(AudioQueueRef inAQ, AudioQueuePropertyID inID, const void * inData, UInt32 inDataSize) {
    if(!inAQ || (inDataSize && !inData)) return kAudio_ParamError;
    return (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpAudioQueueSetProperty,
        LC32_AUDIO_U32((uintptr_t)inAQ), LC32_AUDIO_U32(inID),
        LC32_AUDIO_U32((uintptr_t)inData), LC32_AUDIO_U32(inDataSize));
}

OSStatus AudioQueueStart(AudioQueueRef inAQ, const AudioTimeStamp * inStartTime) {
    if(!inAQ) return kAudio_ParamError;
    return (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpAudioQueueStart,
        LC32_AUDIO_U32((uintptr_t)inAQ),
        LC32_AUDIO_U32((uintptr_t)inStartTime));
}

OSStatus AudioQueueStop(AudioQueueRef inAQ, Boolean inImmediate) {
    if(!inAQ) return kAudio_ParamError;
    return (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpAudioQueueStop,
        LC32_AUDIO_U32((uintptr_t)inAQ), LC32_AUDIO_U32(inImmediate));
}

OSStatus AudioQueueDeviceGetCurrentTime(
        AudioQueueRef inAQ, AudioTimeStamp *outTimeStamp) {
    if(outTimeStamp) memset(outTimeStamp, 0, sizeof(*outTimeStamp));
    if(!inAQ || !outTimeStamp) return kAudio_ParamError;
    return (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpAudioQueueDeviceGetCurrentTime,
        LC32_AUDIO_U32((uintptr_t)inAQ),
        LC32_AUDIO_U32((uintptr_t)outTimeStamp));
}

OSStatus AudioQueueCreateTimeline(AudioQueueRef inAQ,
                                  AudioQueueTimelineRef *outTimeline) {
    if(outTimeline) *outTimeline = NULL;
    if(!inAQ || !outTimeline) return kAudio_ParamError;
    return (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpAudioQueueCreateTimeline,
        LC32_AUDIO_U32((uintptr_t)inAQ),
        LC32_AUDIO_U32((uintptr_t)outTimeline));
}

OSStatus AudioQueueDeviceTranslateTime(AudioQueueRef inAQ,
        const AudioTimeStamp *inTime, AudioTimeStamp *outTime) {
    if(!inAQ || !inTime || !outTime) return kAudio_ParamError;
    return (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpAudioQueueDeviceTranslateTime,
        LC32_AUDIO_U32((uintptr_t)inAQ),
        LC32_AUDIO_U32((uintptr_t)inTime),
        LC32_AUDIO_U32((uintptr_t)outTime));
}

OSStatus AudioQueueDeviceGetNearestStartTime(AudioQueueRef inAQ,
        AudioTimeStamp *ioRequestedStartTime, UInt32 inFlags) {
    if(!inAQ || !ioRequestedStartTime) return kAudio_ParamError;
    return (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpAudioQueueDeviceGetNearestStartTime,
        LC32_AUDIO_U32((uintptr_t)inAQ),
        LC32_AUDIO_U32((uintptr_t)ioRequestedStartTime),
        LC32_AUDIO_U32(inFlags));
}

OSStatus AudioQueueDisposeTimeline(AudioQueueRef inAQ,
                                   AudioQueueTimelineRef inTimeline) {
    if(!inAQ || !inTimeline) return kAudio_ParamError;
    return (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpAudioQueueDisposeTimeline,
        LC32_AUDIO_U32((uintptr_t)inAQ),
        LC32_AUDIO_U32((uintptr_t)inTimeline));
}

OSStatus AudioQueueGetCurrentTime(
        AudioQueueRef inAQ, AudioQueueTimelineRef inTimeline,
        AudioTimeStamp *outTimeStamp,
        Boolean *outTimelineDiscontinuity) {
    if(outTimeStamp) memset(outTimeStamp, 0, sizeof(*outTimeStamp));
    if(outTimelineDiscontinuity) *outTimelineDiscontinuity = false;
    if(!inAQ || (!outTimeStamp && !outTimelineDiscontinuity))
        return kAudio_ParamError;
    if(!inTimeline && outTimelineDiscontinuity)
        return kAudio_ParamError;
    return (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpAudioQueueGetCurrentTime,
        LC32_AUDIO_U32((uintptr_t)inAQ),
        LC32_AUDIO_U32((uintptr_t)inTimeline),
        LC32_AUDIO_U32((uintptr_t)outTimeStamp),
        LC32_AUDIO_U32((uintptr_t)outTimelineDiscontinuity));
}

OSStatus AudioQueueEnqueueBufferWithParameters(
        AudioQueueRef inAQ, AudioQueueBufferRef inBuffer,
        UInt32 inNumPacketDescs,
        const AudioStreamPacketDescription *inPacketDescs,
        UInt32 inTrimFramesAtStart, UInt32 inTrimFramesAtEnd,
        UInt32 inNumParamValues,
        const AudioQueueParameterEvent *inParamValues,
        const AudioTimeStamp *inStartTime,
        AudioTimeStamp *outActualStartTime) {
    if(!inAQ || !inBuffer || (inNumParamValues && !inParamValues))
        return kAudio_ParamError;
    const LC32AudioQueueEnqueueParameters parameters = {
        inTrimFramesAtStart, inTrimFramesAtEnd, inNumParamValues,
        (uint32_t)(uintptr_t)inParamValues, (uint32_t)(uintptr_t)inStartTime,
        (uint32_t)(uintptr_t)outActualStartTime,
    };
    return (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpAudioQueueEnqueueBufferWithParameters,
        LC32_AUDIO_U32((uintptr_t)inAQ),
        LC32_AUDIO_U32((uintptr_t)inBuffer), LC32_AUDIO_U32(inNumPacketDescs),
        LC32_AUDIO_U32((uintptr_t)inPacketDescs),
        LC32_AUDIO_U32((uintptr_t)&parameters));
}

OSStatus AudioQueuePrime(AudioQueueRef inAQ,
                         UInt32 inNumberOfFramesToPrepare,
                         UInt32 *outNumberOfFramesPrepared) {
    if(outNumberOfFramesPrepared) *outNumberOfFramesPrepared = 0;
    if(!inAQ) return kAudio_ParamError;
    return (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpAudioQueuePrime,
        LC32_AUDIO_U32((uintptr_t)inAQ),
        LC32_AUDIO_U32(inNumberOfFramesToPrepare),
        LC32_AUDIO_U32((uintptr_t)outNumberOfFramesPrepared));
}

OSStatus AudioQueueRemovePropertyListener(
        AudioQueueRef inAQ, AudioQueuePropertyID inID,
        AudioQueuePropertyListenerProc inProc, void *inUserData) {
    if(!inAQ || !inProc) return kAudio_ParamError;
    return (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpAudioQueueRemovePropertyListener,
        LC32_AUDIO_U32((uintptr_t)inAQ), LC32_AUDIO_U32(inID),
        LC32_AUDIO_U32((uintptr_t)inProc),
        LC32_AUDIO_U32((uintptr_t)inUserData));
}

OSStatus AudioQueueSetParameter(AudioQueueRef inAQ,
                                AudioQueueParameterID inParamID,
                                AudioQueueParameterValue inValue) {
    if(!inAQ) return kAudio_ParamError;
    union {
        AudioQueueParameterValue value;
        uint32_t bits;
    } representation = { .value = inValue };
    return (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpAudioQueueSetParameter,
        LC32_AUDIO_U32((uintptr_t)inAQ), LC32_AUDIO_U32(inParamID),
        LC32_AUDIO_U32(representation.bits));
}

OSStatus AudioQueueGetParameter(AudioQueueRef inAQ,
        AudioQueueParameterID inParamID, AudioQueueParameterValue *outValue) {
    if(!inAQ || !outValue) return kAudio_ParamError;
    return (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpAudioQueueGetParameter,
        LC32_AUDIO_U32((uintptr_t)inAQ), LC32_AUDIO_U32(inParamID),
        LC32_AUDIO_U32((uintptr_t)outValue));
}

OSStatus AudioSessionInitialize(CFRunLoopRef inRunLoop, CFStringRef inRunLoopMode, AudioSessionInterruptionListener inInterruptionListener, void * inClientData) {
    /*
     * The host half initializes the process-wide legacy AudioSession lazily
     * before the first operation. Interruption callback forwarding remains a
     * separate bridge concern, so retain the compatibility no-op here.
     */
    (void)inRunLoop;
    (void)inRunLoopMode;
    (void)inInterruptionListener;
    (void)inClientData;
    return noErr;
}
OSStatus AudioSessionSetActive(Boolean active) {
    return (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpAudioSessionSetActive,
        LC32_AUDIO_U32(active != false));
}

/* Corona SDK (ALONE...) deactivates with NotifyOthersOnDeactivation when the
 * app resigns active; a missing export aborted the guest at lazy binding. */
OSStatus AudioSessionSetActiveWithFlags(Boolean active, UInt32 inFlags) {
    return (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpAudioSessionSetActiveWithFlags,
        LC32_AUDIO_U32(active != false), LC32_AUDIO_U32(inFlags));
}

OSStatus AudioSessionSetProperty(AudioSessionPropertyID inID, UInt32 inDataSize, const void * inData) {
    if(inDataSize && !inData) return kAudio_ParamError;
    const OSStatus status = (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpAudioSessionSetProperty,
        LC32_AUDIO_U32(inID), LC32_AUDIO_U32(inDataSize),
        LC32_AUDIO_U32((uintptr_t)inData));
    if(status == noErr &&
       inID == kAudioSessionProperty_PreferredHardwareIOBufferDuration &&
       inDataSize == sizeof(Float32)) {
        uint32_t durationBits;
        memcpy(&durationBits, inData, sizeof(durationBits));
        __atomic_store_n(&LC32PreferredIOBufferDurationBits, durationBits,
            __ATOMIC_RELEASE);
    }
    return status;
}

OSStatus AudioSessionAddPropertyListener(
        AudioSessionPropertyID inID,
        AudioSessionPropertyListener inProc,
        void *inClientData) {
    /*
     * Modern AVAudioSession notifications cover the properties used by old
     * applications.  Keep registration source-compatible for now; forwarding
     * the callback itself requires a host-to-guest trampoline and is added
     * independently of the legacy API's basic availability.
     */
    (void)inID;
    (void)inProc;
    (void)inClientData;
    return noErr;
}

OSStatus AudioSessionRemovePropertyListener(AudioSessionPropertyID inID) {
    (void)inID;
    return noErr;
}

OSStatus AudioSessionRemovePropertyListenerWithUserData(
        AudioSessionPropertyID inID,
        AudioSessionPropertyListener inProc,
        void *inClientData) {
    (void)inID;
    (void)inProc;
    (void)inClientData;
    return noErr;
}

OSStatus AudioSessionGetProperty(AudioSessionPropertyID property,
                                 UInt32 *ioDataSize,
                                 void *outData) {
    if(!ioDataSize) return kAudio_ParamError;
    return (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpAudioSessionGetProperty,
        LC32_AUDIO_U32(property),
        LC32_AUDIO_U32((uintptr_t)ioDataSize),
        LC32_AUDIO_U32((uintptr_t)outData));
}

OSStatus AudioSessionGetPropertySize(AudioSessionPropertyID property,
                                     UInt32 *outDataSize) {
    if(!outDataSize) return kAudio_ParamError;
    return (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpAudioSessionGetPropertySize,
        LC32_AUDIO_U32(property),
        LC32_AUDIO_U32((uintptr_t)outDataSize));
}

#pragma mark Audio File Services

OSStatus AudioFileCreateWithURL(
        CFURLRef fileURL,
        AudioFileTypeID fileType,
        const AudioStreamBasicDescription *format,
        AudioFileFlags flags,
        AudioFileID *outAudioFile) {
    if(!fileURL || !format || !outAudioFile) return kAudio_ParamError;
    return (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpAudioFileCreateWithURL,
        [(id)fileURL host_self], LC32_AUDIO_U32(fileType),
        LC32_AUDIO_U32((uintptr_t)format), LC32_AUDIO_U32(flags),
        LC32_AUDIO_U32((uintptr_t)outAudioFile));
}

OSStatus AudioFileOpenURL(CFURLRef fileURL,
                          AudioFilePermissions permissions,
                          AudioFileTypeID fileTypeHint,
                          AudioFileID *outAudioFile) {
    if(!fileURL || !outAudioFile) return kAudio_ParamError;
    return (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpAudioFileOpenURL,
        [(id)fileURL host_self], LC32_AUDIO_U32(permissions),
        LC32_AUDIO_U32(fileTypeHint),
        LC32_AUDIO_U32((uintptr_t)outAudioFile));
}

OSStatus AudioFileOpenWithCallbacks(
        void *clientData, AudioFile_ReadProc readFunction,
        AudioFile_WriteProc writeFunction,
        AudioFile_GetSizeProc getSizeFunction,
        AudioFile_SetSizeProc setSizeFunction,
        AudioFileTypeID fileTypeHint, AudioFileID *outAudioFile) {
    if(outAudioFile) *outAudioFile = NULL;
    if(!readFunction || !getSizeFunction || !outAudioFile)
        return kAudio_ParamError;
    return (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpAudioFileOpenWithCallbacks,
        LC32_AUDIO_U32((uintptr_t)clientData),
        LC32_AUDIO_U32((uintptr_t)readFunction),
        LC32_AUDIO_U32((uintptr_t)writeFunction),
        LC32_AUDIO_U32((uintptr_t)getSizeFunction),
        LC32_AUDIO_U32((uintptr_t)setSizeFunction),
        LC32_AUDIO_U32(fileTypeHint),
        LC32_AUDIO_U32((uintptr_t)outAudioFile));
}

OSStatus AudioFileGetProperty(AudioFileID audioFile,
                              AudioFilePropertyID property,
                              UInt32 *ioDataSize,
                              void *outData) {
    if(!audioFile || !ioDataSize) return kAudio_ParamError;
    return (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpAudioFileGetProperty,
        LC32_AUDIO_U32((uintptr_t)audioFile),
        LC32_AUDIO_U32(property),
        LC32_AUDIO_U32((uintptr_t)ioDataSize),
        LC32_AUDIO_U32((uintptr_t)outData));
}

OSStatus AudioFileGetPropertyInfo(AudioFileID audioFile,
                                  AudioFilePropertyID property,
                                  UInt32 *outDataSize,
                                  UInt32 *isWritable) {
    if(!audioFile) return kAudio_ParamError;
    return (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpAudioFileGetPropertyInfo,
        LC32_AUDIO_U32((uintptr_t)audioFile),
        LC32_AUDIO_U32(property),
        LC32_AUDIO_U32((uintptr_t)outDataSize),
        LC32_AUDIO_U32((uintptr_t)isWritable));
}

OSStatus AudioFileCountUserData(AudioFileID audioFile,
                                UInt32 userDataID,
                                UInt32 *outNumberItems) {
    if(!audioFile || !outNumberItems) return kAudio_ParamError;
    return (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpAudioFileCountUserData,
        LC32_AUDIO_U32((uintptr_t)audioFile),
        LC32_AUDIO_U32(userDataID),
        LC32_AUDIO_U32((uintptr_t)outNumberItems));
}

OSStatus AudioFileGetUserDataSize(AudioFileID audioFile,
                                  UInt32 userDataID,
                                  UInt32 index,
                                  UInt32 *outUserDataSize) {
    if(!audioFile || !outUserDataSize) return kAudio_ParamError;
    return (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpAudioFileGetUserDataSize,
        LC32_AUDIO_U32((uintptr_t)audioFile),
        LC32_AUDIO_U32(userDataID), LC32_AUDIO_U32(index),
        LC32_AUDIO_U32((uintptr_t)outUserDataSize));
}

OSStatus AudioFileGetUserData(AudioFileID audioFile,
                              UInt32 userDataID,
                              UInt32 index,
                              UInt32 *ioUserDataSize,
                              void *outUserData) {
    if(!audioFile || !ioUserDataSize) return kAudio_ParamError;
    return (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpAudioFileGetUserData,
        LC32_AUDIO_U32((uintptr_t)audioFile),
        LC32_AUDIO_U32(userDataID), LC32_AUDIO_U32(index),
        LC32_AUDIO_U32((uintptr_t)ioUserDataSize),
        LC32_AUDIO_U32((uintptr_t)outUserData));
}

OSStatus AudioFileReadBytes(AudioFileID audioFile,
                            Boolean useCache,
                            SInt64 startingByte,
                            UInt32 *ioNumBytes,
                            void *outBuffer) {
    if(!audioFile || !ioNumBytes) return kAudio_ParamError;
    return (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpAudioFileReadBytes,
        LC32_AUDIO_U32((uintptr_t)audioFile), LC32_AUDIO_U32(useCache),
        (uint64_t)startingByte,
        LC32_AUDIO_U32((uintptr_t)ioNumBytes),
        LC32_AUDIO_U32((uintptr_t)outBuffer));
}

OSStatus AudioFileReadPackets(
        AudioFileID audioFile,
        Boolean useCache,
        UInt32 *outNumBytes,
        AudioStreamPacketDescription *outPacketDescriptions,
        SInt64 startingPacket,
        UInt32 *ioNumPackets,
        void *outBuffer) {
    if(!audioFile || !outNumBytes || !ioNumPackets)
        return kAudio_ParamError;
    return (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpAudioFileReadPackets,
        LC32_AUDIO_U32((uintptr_t)audioFile), LC32_AUDIO_U32(useCache),
        LC32_AUDIO_U32((uintptr_t)outNumBytes),
        LC32_AUDIO_U32((uintptr_t)outPacketDescriptions),
        (uint64_t)startingPacket,
        LC32_AUDIO_U32((uintptr_t)ioNumPackets),
        LC32_AUDIO_U32((uintptr_t)outBuffer));
}

OSStatus AudioFileReadPacketData(
        AudioFileID audioFile, Boolean useCache,
        UInt32 *ioNumBytes,
        AudioStreamPacketDescription *outPacketDescriptions,
        SInt64 startingPacket, UInt32 *ioNumPackets,
        void *outBuffer) {
    if(!audioFile || !ioNumBytes || !ioNumPackets)
        return kAudio_ParamError;
    if(*ioNumBytes && !outBuffer) return kAudio_ParamError;
    return (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpAudioFileReadPacketData,
        LC32_AUDIO_U32((uintptr_t)audioFile), LC32_AUDIO_U32(useCache),
        LC32_AUDIO_U32((uintptr_t)ioNumBytes),
        LC32_AUDIO_U32((uintptr_t)outPacketDescriptions),
        (uint64_t)startingPacket,
        LC32_AUDIO_U32((uintptr_t)ioNumPackets),
        LC32_AUDIO_U32((uintptr_t)outBuffer));
}

OSStatus AudioFileWriteBytes(AudioFileID audioFile,
                             Boolean useCache,
                             SInt64 startingByte,
                             UInt32 *ioNumBytes,
                             const void *inBuffer) {
    if(!audioFile || !ioNumBytes) return kAudio_ParamError;
    return (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpAudioFileWriteBytes,
        LC32_AUDIO_U32((uintptr_t)audioFile), LC32_AUDIO_U32(useCache),
        (uint64_t)startingByte,
        LC32_AUDIO_U32((uintptr_t)ioNumBytes),
        LC32_AUDIO_U32((uintptr_t)inBuffer));
}

OSStatus AudioFileWritePackets(
        AudioFileID audioFile,
        Boolean useCache,
        UInt32 numBytes,
        const AudioStreamPacketDescription *packetDescriptions,
        SInt64 startingPacket,
        UInt32 *ioNumPackets,
        const void *buffer) {
    if(!audioFile || !ioNumPackets) return kAudio_ParamError;
    if(numBytes && !buffer) return kAudio_ParamError;
    return (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpAudioFileWritePackets,
        LC32_AUDIO_U32((uintptr_t)audioFile), LC32_AUDIO_U32(useCache),
        LC32_AUDIO_U32(numBytes),
        LC32_AUDIO_U32((uintptr_t)packetDescriptions),
        (uint64_t)startingPacket,
        LC32_AUDIO_U32((uintptr_t)ioNumPackets),
        LC32_AUDIO_U32((uintptr_t)buffer));
}

OSStatus AudioFileClose(AudioFileID audioFile) {
    if(!audioFile) return kAudio_ParamError;
    return (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpAudioFileClose,
        LC32_AUDIO_U32((uintptr_t)audioFile));
}

#pragma mark Audio File Stream Services

OSStatus AudioFileStreamOpen(void *clientData,
        AudioFileStream_PropertyListenerProc propertyListener,
        AudioFileStream_PacketsProc packetsProc, AudioFileTypeID hint,
        AudioFileStreamID *outStream) {
    if(outStream) *outStream = NULL;
    if(!propertyListener || !packetsProc || !outStream)
        return kAudio_ParamError;
    return (OSStatus)LC32_AUDIO_CALL(LC32AudioToolboxOpAudioFileStreamOpen,
        LC32_AUDIO_U32((uintptr_t)clientData),
        LC32_AUDIO_U32((uintptr_t)propertyListener),
        LC32_AUDIO_U32((uintptr_t)packetsProc), LC32_AUDIO_U32(hint),
        LC32_AUDIO_U32((uintptr_t)outStream));
}

OSStatus AudioFileStreamParseBytes(AudioFileStreamID stream, UInt32 size,
        const void *bytes, AudioFileStreamParseFlags flags) {
    return (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpAudioFileStreamParseBytes,
        LC32_AUDIO_U32((uintptr_t)stream), LC32_AUDIO_U32(size),
        LC32_AUDIO_U32((uintptr_t)bytes), LC32_AUDIO_U32(flags));
}

OSStatus AudioFileStreamGetPropertyInfo(AudioFileStreamID stream,
        AudioFileStreamPropertyID property, UInt32 *size, Boolean *writable) {
    return (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpAudioFileStreamGetPropertyInfo,
        LC32_AUDIO_U32((uintptr_t)stream), LC32_AUDIO_U32(property),
        LC32_AUDIO_U32((uintptr_t)size),
        LC32_AUDIO_U32((uintptr_t)writable));
}

OSStatus AudioFileStreamGetProperty(AudioFileStreamID stream,
        AudioFileStreamPropertyID property, UInt32 *size, void *data) {
    return (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpAudioFileStreamGetProperty,
        LC32_AUDIO_U32((uintptr_t)stream), LC32_AUDIO_U32(property),
        LC32_AUDIO_U32((uintptr_t)size), LC32_AUDIO_U32((uintptr_t)data));
}

OSStatus AudioFileStreamSeek(AudioFileStreamID stream, SInt64 packetOffset,
        SInt64 *byteOffset, AudioFileStreamSeekFlags *flags) {
    return (OSStatus)LC32_AUDIO_CALL(LC32AudioToolboxOpAudioFileStreamSeek,
        LC32_AUDIO_U32((uintptr_t)stream), (uint64_t)packetOffset,
        LC32_AUDIO_U32((uintptr_t)byteOffset),
        LC32_AUDIO_U32((uintptr_t)flags));
}

OSStatus AudioFileStreamSetProperty(AudioFileStreamID stream,
        AudioFileStreamPropertyID property, UInt32 size, const void *data) {
    return (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpAudioFileStreamSetProperty,
        LC32_AUDIO_U32((uintptr_t)stream), LC32_AUDIO_U32(property),
        LC32_AUDIO_U32(size), LC32_AUDIO_U32((uintptr_t)data));
}

OSStatus AudioFileStreamClose(AudioFileStreamID stream) {
    return (OSStatus)LC32_AUDIO_CALL(LC32AudioToolboxOpAudioFileStreamClose,
        LC32_AUDIO_U32((uintptr_t)stream));
}

#pragma mark Extended Audio File Services

OSStatus ExtAudioFileOpenURL(CFURLRef url, ExtAudioFileRef *outFile) {
    if(!url || !outFile) return kAudio_ParamError;
    return (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpExtAudioFileOpenURL,
        [(id)url host_self], LC32_AUDIO_U32((uintptr_t)outFile));
}

OSStatus ExtAudioFileWrapAudioFileID(AudioFileID audioFile,
                                    Boolean forWriting,
                                    ExtAudioFileRef *outFile) {
    if(!audioFile || !outFile) return kAudio_ParamError;
    return (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpExtAudioFileWrapAudioFileID,
        LC32_AUDIO_U32((uintptr_t)audioFile), LC32_AUDIO_U32(forWriting),
        LC32_AUDIO_U32((uintptr_t)outFile));
}

OSStatus ExtAudioFileDispose(ExtAudioFileRef file) {
    if(!file) return kAudio_ParamError;
    return (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpExtAudioFileDispose,
        LC32_AUDIO_U32((uintptr_t)file));
}

OSStatus ExtAudioFileGetProperty(ExtAudioFileRef file,
                                 ExtAudioFilePropertyID property,
                                 UInt32 *ioDataSize,
                                 void *outData) {
    if(!file || !ioDataSize) return kAudio_ParamError;
    return (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpExtAudioFileGetProperty,
        LC32_AUDIO_U32((uintptr_t)file), LC32_AUDIO_U32(property),
        LC32_AUDIO_U32((uintptr_t)ioDataSize),
        LC32_AUDIO_U32((uintptr_t)outData));
}

OSStatus ExtAudioFileSetProperty(ExtAudioFileRef file,
                                 ExtAudioFilePropertyID property,
                                 UInt32 dataSize,
                                 const void *data) {
    if(!file || (dataSize && !data)) return kAudio_ParamError;
    return (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpExtAudioFileSetProperty,
        LC32_AUDIO_U32((uintptr_t)file), LC32_AUDIO_U32(property),
        LC32_AUDIO_U32(dataSize), LC32_AUDIO_U32((uintptr_t)data));
}

OSStatus ExtAudioFileRead(ExtAudioFileRef file,
                          UInt32 *ioNumberFrames,
                          AudioBufferList *ioData) {
    if(!file || !ioNumberFrames || !ioData) return kAudio_ParamError;
    return (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpExtAudioFileRead,
        LC32_AUDIO_U32((uintptr_t)file),
        LC32_AUDIO_U32((uintptr_t)ioNumberFrames),
        LC32_AUDIO_U32((uintptr_t)ioData));
}

OSStatus ExtAudioFileSeek(ExtAudioFileRef file, SInt64 frameOffset) {
    if(!file) return kAudio_ParamError;
    return (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpExtAudioFileSeek,
        LC32_AUDIO_U32((uintptr_t)file),
        (uint64_t)frameOffset);
}

OSStatus ExtAudioFileTell(ExtAudioFileRef file, SInt64 *outFrameOffset) {
    if(!file || !outFrameOffset) return kAudio_ParamError;
    return (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpExtAudioFileTell,
        LC32_AUDIO_U32((uintptr_t)file),
        LC32_AUDIO_U32((uintptr_t)outFrameOffset));
}
