// AUConverter ('aufc'/'conv') in an AUGraph connected to RemoteIO, covering
// EAAudioCore's (Burnout Crash!) setup order and callback conventions:
// - RemoteIO and AUConverter added and connected before AUGraphOpen;
// - render callback installed on AUConverter input bus 0;
// - planar SInt16 stereo input StreamFormat (0x24, without IsPacked) at 48 kHz
//   set AFTER AUGraphInitialize and before AUGraphStart;
// - callback returns mData=NULL/mDataByteSize=0 while the ring is empty, then
//   substitutes its own planar SInt16 buffers (including a partial-length
//   quantum);
// - switching to mono input while running upmixes at unity gain (no -3 dB pan).
#include <AudioToolbox/AudioToolbox.h>

#include <math.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

enum {
    kPhaseRing = 0,
    kPhaseSwitchingToMono = 1,
    kPhaseMono = 2,
};

static const Float64 kInputRate = 48000.0;
static const Float64 kOutputRate = 44100.0;

typedef struct {
    _Atomic(uint32_t) phase;
    _Atomic(uint32_t) calls;
    _Atomic(uint32_t) emptyCalls;
    _Atomic(uint32_t) partialCalls;
    _Atomic(uint32_t) fullCalls;
    _Atomic(uint32_t) callbackValid;
    _Atomic(uint32_t) silentCycles;
    _Atomic(uint32_t) stereoAudibleCycles;
    _Atomic(uint32_t) monoAudibleCycles;
    _Atomic(uint32_t) outputValid;
    _Atomic(uint32_t) monoCalls;
} State;

static State state = {
    .callbackValid = 1,
    .outputValid = 1,
};

static SInt16 ringLeft[4096];
static SInt16 ringRight[4096];

/* Plain load + store for single-writer counters (avoids -O0 Thumb CAS cmp). */
static void bump(_Atomic(uint32_t) *counter, uint32_t amount) {
    atomic_store(counter, atomic_load(counter) + amount);
}

static int near(Float32 value, Float32 expected) {
    return fabsf(value - expected) < 0.002f;
}

static OSStatus converter_callback(void *refCon,
        AudioUnitRenderActionFlags *flags, const AudioTimeStamp *time,
        UInt32 bus, UInt32 frames, AudioBufferList *buffers) {
    (void)refCon; (void)flags; (void)time;
    const uint32_t phase = atomic_load(&state.phase);
    if(bus != 0 || !frames || frames > 4096 || !buffers) {
        atomic_store(&state.callbackValid, 0);
        return kAudio_ParamError;
    }

    if(phase == kPhaseSwitchingToMono) {
        if(buffers->mNumberBuffers == 2 &&
           buffers->mBuffers[0].mNumberChannels == 1 &&
           buffers->mBuffers[1].mNumberChannels == 1) {
            buffers->mBuffers[0].mDataByteSize = 0;
            buffers->mBuffers[0].mData = NULL;
            buffers->mBuffers[1].mDataByteSize = 0;
            buffers->mBuffers[1].mData = NULL;
            return noErr;
        }
    }

    if(phase != kPhaseRing) {
        if(buffers->mNumberBuffers != 1 ||
           buffers->mBuffers[0].mNumberChannels != 1 ||
           buffers->mBuffers[0].mDataByteSize != frames * sizeof(SInt16) ||
           !buffers->mBuffers[0].mData) {
            atomic_store(&state.callbackValid, 0);
            return kAudio_ParamError;
        }
        SInt16 *samples = buffers->mBuffers[0].mData;
        for(UInt32 frame = 0; frame < frames; ++frame) samples[frame] = 16384;
        bump(&state.monoCalls, 1);
        return noErr;
    }

    if(buffers->mNumberBuffers != 2 ||
       buffers->mBuffers[0].mNumberChannels != 1 ||
       buffers->mBuffers[1].mNumberChannels != 1) {
        atomic_store(&state.callbackValid, 0);
        return kAudio_ParamError;
    }

    const uint32_t call = atomic_load(&state.calls);
    bump(&state.calls, 1);

    // Calls 0..1: empty ring buffer (EAAudioCore sets mData=NULL, size=0).
    if(call < 2) {
        buffers->mBuffers[0].mNumberChannels = 1;
        buffers->mBuffers[0].mDataByteSize = 0;
        buffers->mBuffers[0].mData = NULL;
        buffers->mBuffers[1].mNumberChannels = 1;
        buffers->mBuffers[1].mDataByteSize = 0;
        buffers->mBuffers[1].mData = NULL;
        bump(&state.emptyCalls, 1);
        return noErr;
    }

    // Call 2: partial buffer (half the requested frames) via caller-owned ring.
    UInt32 count = frames;
    if(call == 2) {
        count = frames / 2;
        if(!count) count = 1;
        bump(&state.partialCalls, 1);
    } else {
        bump(&state.fullCalls, 1);
    }

    buffers->mBuffers[0].mNumberChannels = 1;
    buffers->mBuffers[0].mDataByteSize = count * sizeof(SInt16);
    buffers->mBuffers[0].mData = ringLeft;
    buffers->mBuffers[1].mNumberChannels = 1;
    buffers->mBuffers[1].mDataByteSize = count * sizeof(SInt16);
    buffers->mBuffers[1].mData = ringRight;
    return noErr;
}

static OSStatus output_notify(void *refCon,
        AudioUnitRenderActionFlags *flags, const AudioTimeStamp *time,
        UInt32 bus, UInt32 frames, AudioBufferList *buffers) {
    (void)refCon; (void)time; (void)bus;
    if(!(*flags & kAudioUnitRenderAction_PostRender)) return noErr;
    if(*flags & kAudioUnitRenderAction_PostRenderError) {
        atomic_store(&state.outputValid, 0);
        return noErr;
    }
    if(*flags & kAudioUnitRenderAction_OutputIsSilence) {
        bump(&state.silentCycles, 1);
        return noErr;
    }
    if(!buffers || buffers->mNumberBuffers != 2 ||
       !buffers->mBuffers[0].mData || !buffers->mBuffers[1].mData) {
        atomic_store(&state.outputValid, 0);
        return noErr;
    }
    const Float32 *left = buffers->mBuffers[0].mData;
    const Float32 *right = buffers->mBuffers[1].mData;
    const uint32_t phase = atomic_load(&state.phase);
    if(phase == kPhaseSwitchingToMono) return noErr;

    if(phase == kPhaseRing) {
        // Skip the initial partial cycle and the transition right after it.
        if(atomic_load(&state.fullCalls) < 3) return noErr;
        for(UInt32 frame = 0; frame < frames; ++frame) {
            if(!near(left[frame], 0.5f) || !near(right[frame], -0.25f)) {
                printf("stereo frame %u: %f %f (want 0.5 -0.25)\n",
                    (unsigned)frame, left[frame], right[frame]);
                atomic_store(&state.outputValid, 0);
                return noErr;
            }
        }
        bump(&state.stereoAudibleCycles, 1);
    } else if(phase == kPhaseMono) {
        if(atomic_load(&state.monoCalls) < 3) return noErr;
        for(UInt32 frame = 0; frame < frames; ++frame) {
            if(!near(left[frame], 0.5f) || !near(right[frame], 0.5f)) {
                printf("mono frame %u: %f %f (want 0.5 0.5)\n",
                    (unsigned)frame, left[frame], right[frame]);
                atomic_store(&state.outputValid, 0);
                return noErr;
            }
        }
        bump(&state.monoAudibleCycles, 1);
    }
    return noErr;
}

static int report(const char *name, int passed) {
    printf("%s: %s\n", name, passed ? "PASS" : "FAIL");
    return passed;
}

int main(void) {
    setvbuf(stdout, NULL, _IONBF, 0);
    for(UInt32 i = 0; i < 4096; ++i) {
        ringLeft[i] = 16384;  // +0.5
        ringRight[i] = -8192; // -0.25
    }

    int ok = 1;

    // 1. AudioComponentFindNext discovers AUConverter both directly and by wildcard.
    const AudioComponentDescription anyDesc = {0, 0, 0, 0, 0};
    unsigned foundCount = 0;
    AudioComponent iter = NULL;
    while((iter = AudioComponentFindNext(iter, &anyDesc)) != NULL) {
        ++foundCount;
    }
    const AudioComponentDescription convDesc = {
        kAudioUnitType_FormatConverter, kAudioUnitSubType_AUConverter,
        kAudioUnitManufacturer_Apple, 0, 0,
    };
    AudioComponent convComp = AudioComponentFindNext(NULL, &convDesc);
    ok &= report("converter-discovery",
        foundCount >= 3 && convComp != NULL &&
        AudioComponentFindNext(convComp, &convDesc) == NULL);

    // 2. Burnout Crash / EAAudioCore AUGraph setup order.
    const AudioComponentDescription outputDesc = {
        kAudioUnitType_Output, kAudioUnitSubType_RemoteIO,
        kAudioUnitManufacturer_Apple, 0, 0,
    };
    AUGraph graph = NULL;
    AUNode outputNode = 0;
    AUNode converterNode = 0;
    AudioUnit outputUnit = NULL;
    AudioUnit converterUnit = NULL;
    int setupOK = NewAUGraph(&graph) == noErr && graph &&
        AUGraphAddNode(graph, &outputDesc, &outputNode) == noErr &&
        AUGraphAddNode(graph, &convDesc, &converterNode) == noErr &&
        AUGraphConnectNodeInput(graph, converterNode, 0, outputNode, 0) == noErr &&
        AUGraphOpen(graph) == noErr &&
        AUGraphNodeInfo(graph, outputNode, NULL, &outputUnit) == noErr &&
        outputUnit != NULL &&
        AUGraphNodeInfo(graph, converterNode, NULL, &converterUnit) == noErr &&
        converterUnit != NULL;

    AURenderCallbackStruct cb = {converter_callback, NULL};
    setupOK &= AUGraphSetNodeInputCallback(graph, converterNode, 0, &cb) == noErr;
    setupOK &= AudioUnitAddRenderNotify(outputUnit, output_notify, NULL) == noErr;

    // Verify output format & sample rate property validation before init.
    AudioStreamBasicDescription badOutFormat = {
        .mSampleRate = kOutputRate,
        .mFormatID = kAudioFormatLinearPCM,
        .mFormatFlags = kAudioFormatFlagIsSignedInteger |
            kAudioFormatFlagIsPacked,
        .mBytesPerPacket = 4,
        .mFramesPerPacket = 1,
        .mBytesPerFrame = 4,
        .mChannelsPerFrame = 2,
        .mBitsPerChannel = 16,
    };
    setupOK &= AudioUnitSetProperty(converterUnit, kAudioUnitProperty_StreamFormat,
        kAudioUnitScope_Output, 0, &badOutFormat, sizeof(badOutFormat)) ==
        kAudioUnitErr_FormatNotSupported;

    AudioStreamBasicDescription goodOutFormat = {
        .mSampleRate = kOutputRate,
        .mFormatID = kAudioFormatLinearPCM,
        .mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked |
            kAudioFormatFlagIsNonInterleaved,
        .mBytesPerPacket = sizeof(Float32),
        .mFramesPerPacket = 1,
        .mBytesPerFrame = sizeof(Float32),
        .mChannelsPerFrame = 2,
        .mBitsPerChannel = 32,
    };
    setupOK &= AudioUnitSetProperty(converterUnit, kAudioUnitProperty_StreamFormat,
        kAudioUnitScope_Output, 0, &goodOutFormat, sizeof(goodOutFormat)) == noErr;

    setupOK &= AUGraphInitialize(graph) == noErr;

    // Changing output format to a different rate while initialized must fail.
    goodOutFormat.mSampleRate = 48000.0;
    setupOK &= AudioUnitSetProperty(converterUnit, kAudioUnitProperty_StreamFormat,
        kAudioUnitScope_Output, 0, &goodOutFormat, sizeof(goodOutFormat)) ==
        kAudioUnitErr_Initialized;

    // Burnout Crash sets planar SInt16 (0x24, no IsPacked) AFTER AUGraphInitialize.
    AudioStreamBasicDescription eaInputFormat = {
        .mSampleRate = kInputRate,
        .mFormatID = kAudioFormatLinearPCM,
        .mFormatFlags = kAudioFormatFlagIsSignedInteger |
            kAudioFormatFlagIsNonInterleaved,
        .mBytesPerPacket = sizeof(SInt16),
        .mFramesPerPacket = 1,
        .mBytesPerFrame = sizeof(SInt16),
        .mChannelsPerFrame = 2,
        .mBitsPerChannel = 16,
    };
    setupOK &= AudioUnitSetProperty(converterUnit, kAudioUnitProperty_StreamFormat,
        kAudioUnitScope_Input, 0, &eaInputFormat, sizeof(eaInputFormat)) == noErr;

    AudioStreamBasicDescription queried = {0};
    UInt32 queriedSize = sizeof(queried);
    setupOK &= AudioUnitGetProperty(converterUnit, kAudioUnitProperty_StreamFormat,
        kAudioUnitScope_Input, 0, &queried, &queriedSize) == noErr &&
        queried.mSampleRate == kInputRate &&
        queried.mBitsPerChannel == 16 &&
        queried.mChannelsPerFrame == 2;

    setupOK &= AUGraphStart(graph) == noErr;
    ok &= report("converter-setup", setupOK);
    if(!setupOK) {
        if(graph) DisposeAUGraph(graph);
        return 1;
    }

    for(int wait = 0; wait < 200 &&
            atomic_load(&state.stereoAudibleCycles) < 6; ++wait) {
        usleep(10000);
    }

    ok &= report("converter-empty-and-partial",
        atomic_load(&state.emptyCalls) == 2 &&
        atomic_load(&state.partialCalls) == 1 &&
        atomic_load(&state.silentCycles) >= 1);
    ok &= report("converter-stereo-sint16-48k",
        atomic_load(&state.stereoAudibleCycles) >= 6);

    // 3. Switch to mono SInt16 while running: verify unity gain on both channels.
    atomic_store(&state.phase, kPhaseSwitchingToMono);
    AudioStreamBasicDescription monoInputFormat = {
        .mSampleRate = 44100.0,
        .mFormatID = kAudioFormatLinearPCM,
        .mFormatFlags = kAudioFormatFlagIsSignedInteger |
            kAudioFormatFlagIsPacked,
        .mBytesPerPacket = sizeof(SInt16),
        .mFramesPerPacket = 1,
        .mBytesPerFrame = sizeof(SInt16),
        .mChannelsPerFrame = 1,
        .mBitsPerChannel = 16,
    };
    int monoSetOK = AudioUnitSetProperty(converterUnit,
        kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0,
        &monoInputFormat, sizeof(monoInputFormat)) == noErr;
    for(int wait = 0; monoSetOK && wait < 200 &&
            atomic_load(&state.monoCalls) < 1; ++wait) {
        usleep(10000);
    }
    atomic_store(&state.phase, kPhaseMono);

    for(int wait = 0; wait < 200 &&
            atomic_load(&state.monoAudibleCycles) < 6; ++wait) {
        usleep(10000);
    }

    ok &= report("converter-mono-unity",
        monoSetOK && atomic_load(&state.monoAudibleCycles) >= 6);
    ok &= report("converter-callback-and-output-valid",
        atomic_load(&state.callbackValid) && atomic_load(&state.outputValid));

    int teardownOK = AUGraphStop(graph) == noErr &&
        AUGraphUninitialize(graph) == noErr &&
        AUGraphClose(graph) == noErr &&
        DisposeAUGraph(graph) == noErr;
    ok &= report("converter-teardown", teardownOK);
    return ok ? 0 : 1;
}
