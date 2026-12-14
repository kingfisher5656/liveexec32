// Spatial mixer inputs in their own formats, as Unreal Engine 3 drives them
// (Infinity Blade III): 64 buses, SInt16 mono at the sound's sample rate set
// while the graph runs, a mixer output sample rate, idle voices whose render
// callback returns an error, out-of-range pitch values. A last phase plays a
// planar Float32 stereo ramp at 32 kHz into 48 kHz and checks buffer
// alignment, continuous input timestamps and the interpolated output.
#include <AudioToolbox/AudioToolbox.h>

#include <math.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

enum {
    kBusCount = 64,
    kVoiceBus = 40,
    kIdleBus = 41,
    kClampBus = 50,
    kStereoBus = 63,
    kRampBus = 20,
};

// LC32_MIXER_TEST_LARGE_QUANTUM builds lc32-audio-unit-mixer-large-quantum:
// 4096-frame render cycles and a 96 kHz ramp (two input frames per output
// frame), so each cycle's ~8192-frame pull is split at MaximumFramesPerSlice.
#ifndef LC32_MIXER_TEST_LARGE_QUANTUM
#define LC32_MIXER_TEST_LARGE_QUANTUM 0
#endif

static const Float64 kOutputRate = 48000.0;
#if LC32_MIXER_TEST_LARGE_QUANTUM
static const UInt32 kQuantumFrames = 4096;
static const Float64 kRampRate = 96000.0;
static const Float32 kRampSlope = 1.0e-6f; // per input frame
#else
static const UInt32 kQuantumFrames = 512; // RemoteIO default
static const Float64 kRampRate = 32000.0;
static const Float32 kRampSlope = 1.0e-5f; // per input frame
#endif

typedef struct {
    _Atomic(uint32_t) voiceCalls;
    _Atomic(uint32_t) voiceFrames;
    _Atomic(uint32_t) voiceValid;
    _Atomic(uint32_t) idleCalls;
    _Atomic(uint32_t) stereoCalls;
    _Atomic(uint32_t) stereoValid;
    _Atomic(uint32_t) outputFrames;
    _Atomic(uint32_t) audibleCycles;
    _Atomic(uint32_t) outputValid;
    _Atomic(uint32_t) stereoPhase;
    _Atomic(uint32_t) rampCalls;
    _Atomic(uint32_t) rampValid;
    _Atomic(uint32_t) rampNextFrame;
    _Atomic(uint32_t) rampChecked;
    _Atomic(uint32_t) rampOutputValid;
    _Atomic(uint32_t) quantumFrames;
    Float32 rampLastLeft;
    int rampHaveLast;
} State;

/* Every counter has one writer (the render thread). Plain load + store, as
 * in audio_unit_spatial_mixer.c: at -O0 a read-modify-write atomic becomes a
 * Thumb CAS loop with a high-register CMP of two low registers (0x4508),
 * which the emulator rejects as UNPREDICTABLE. */
static void bump(_Atomic(uint32_t) *counter, uint32_t amount) {
    atomic_store(counter, atomic_load(counter) + amount);
}

static State state = {
    .voiceValid = 1,
    .stereoValid = 1,
    .outputValid = 1,
    .rampValid = 1,
    .rampOutputValid = 1,
};

// UE3's voice callback: writes SInt16 mono frames, inNumberFrames of them.
static OSStatus voice_callback(void *refCon,
        AudioUnitRenderActionFlags *flags, const AudioTimeStamp *time,
        UInt32 bus, UInt32 frames, AudioBufferList *buffers) {
    (void)refCon; (void)flags; (void)time;
    if(bus != kVoiceBus || !frames || frames > 4096 || !buffers ||
       buffers->mNumberBuffers != 1 ||
       buffers->mBuffers[0].mNumberChannels != 1 ||
       buffers->mBuffers[0].mDataByteSize != frames * sizeof(SInt16) ||
       !buffers->mBuffers[0].mData) {
        atomic_store(&state.voiceValid, 0);
        return kAudio_ParamError;
    }
    SInt16 *samples = buffers->mBuffers[0].mData;
    for(UInt32 frame = 0; frame < frames; ++frame) samples[frame] = 16384;
    bump(&state.voiceFrames, frames);
    bump(&state.voiceCalls, 1);
    return noErr;
}

// A finished UE3 voice: zero-fills and returns -1 until the game stops it.
static OSStatus idle_callback(void *refCon,
        AudioUnitRenderActionFlags *flags, const AudioTimeStamp *time,
        UInt32 bus, UInt32 frames, AudioBufferList *buffers) {
    (void)refCon; (void)flags; (void)time; (void)bus;
    if(buffers && buffers->mNumberBuffers == 1 &&
       buffers->mBuffers[0].mData)
        memset(buffers->mBuffers[0].mData, 0x7f,
            buffers->mBuffers[0].mDataByteSize);
    (void)frames;
    bump(&state.idleCalls, 1);
    return -1;
}

// Interleaved SInt16 stereo, enabled only in the second phase.
static OSStatus stereo_callback(void *refCon,
        AudioUnitRenderActionFlags *flags, const AudioTimeStamp *time,
        UInt32 bus, UInt32 frames, AudioBufferList *buffers) {
    (void)refCon; (void)flags; (void)time;
    if(bus != kStereoBus || !frames || !buffers ||
       buffers->mNumberBuffers != 1 ||
       buffers->mBuffers[0].mNumberChannels != 2 ||
       buffers->mBuffers[0].mDataByteSize != frames * 2 * sizeof(SInt16) ||
       !buffers->mBuffers[0].mData) {
        atomic_store(&state.stereoValid, 0);
        return kAudio_ParamError;
    }
    SInt16 *samples = buffers->mBuffers[0].mData;
    for(UInt32 frame = 0; frame < frames; ++frame) {
        samples[2 * frame] = 8192;      // left 0.25
        samples[2 * frame + 1] = -8192; // right -0.25
    }
    bump(&state.stereoCalls, 1);
    return noErr;
}

// Planar Float32 stereo ramp: left = n * slope, right = -left, where n is the
// input frame number. Each pull must continue where the last one ended, in
// mSampleTime too, on 16-byte-aligned buffers.
static OSStatus ramp_callback(void *refCon,
        AudioUnitRenderActionFlags *flags, const AudioTimeStamp *time,
        UInt32 bus, UInt32 frames, AudioBufferList *buffers) {
    (void)refCon; (void)flags;
    const uint32_t next = atomic_load(&state.rampNextFrame);
    if(bus != kRampBus || !frames || frames > 4096 || !time ||
       !(time->mFlags & kAudioTimeStampSampleTimeValid) ||
       time->mSampleTime != (Float64)next || !buffers ||
       buffers->mNumberBuffers != 2 ||
       buffers->mBuffers[0].mNumberChannels != 1 ||
       buffers->mBuffers[1].mNumberChannels != 1 ||
       buffers->mBuffers[0].mDataByteSize != frames * sizeof(Float32) ||
       buffers->mBuffers[1].mDataByteSize != frames * sizeof(Float32) ||
       ((uintptr_t)buffers->mBuffers[0].mData & 15) ||
       ((uintptr_t)buffers->mBuffers[1].mData & 15)) {
        if(time && time->mSampleTime != (Float64)next)
            printf("ramp sample time %.0f, expected %u\n",
                time->mSampleTime, next);
        atomic_store(&state.rampValid, 0);
        return kAudio_ParamError;
    }
    Float32 *left = buffers->mBuffers[0].mData;
    Float32 *right = buffers->mBuffers[1].mData;
    for(UInt32 frame = 0; frame < frames; ++frame) {
        left[frame] = (Float32)(next + frame) * kRampSlope;
        right[frame] = -left[frame];
    }
    atomic_store(&state.rampNextFrame, next + frames);
    bump(&state.rampCalls, 1);
    return noErr;
}

// Linear interpolation of the ramp: consecutive output frames differ by
// slope x (32000 / 48000), across render cycles too.
static void check_ramp_output(const Float32 *left, const Float32 *right,
        UInt32 frames) {
    const Float32 delta = kRampSlope * (Float32)(kRampRate / kOutputRate);
    for(UInt32 frame = 0; frame < frames; ++frame) {
        if(fabsf(right[frame] + left[frame]) > 1.0e-6f ||
           (state.rampHaveLast &&
            fabsf(left[frame] - state.rampLastLeft - delta) >
                0.1f * delta)) {
            printf("ramp output frame %u: %.7f %.7f after %.7f\n",
                (unsigned)frame, left[frame], right[frame],
                state.rampLastLeft);
            atomic_store(&state.rampOutputValid, 0);
            return;
        }
        state.rampLastLeft = left[frame];
        state.rampHaveLast = 1;
    }
    bump(&state.rampChecked, 1);
}

static int near(Float32 value, Float32 expected) {
    return fabsf(value - expected) < 0.002f;
}

static OSStatus output_notify(void *refCon,
        AudioUnitRenderActionFlags *flags, const AudioTimeStamp *time,
        UInt32 bus, UInt32 frames, AudioBufferList *buffers) {
    (void)refCon; (void)time; (void)bus;
    if(!(*flags & kAudioUnitRenderAction_PostRender)) return noErr;
    bump(&state.outputFrames, frames);
    atomic_store(&state.quantumFrames, frames);
    if(*flags & (kAudioUnitRenderAction_OutputIsSilence |
                 kAudioUnitRenderAction_PostRenderError))
        return noErr;
    if(!buffers || buffers->mNumberBuffers != 2) {
        atomic_store(&state.outputValid, 0);
        return noErr;
    }
    const Float32 *left = buffers->mBuffers[0].mData;
    const Float32 *right = buffers->mBuffers[1].mData;
    const int rampPhase = (int)atomic_load(&state.stereoPhase);
    if(rampPhase == 3) return noErr; // switching over to the ramp bus
    if(rampPhase == 4) {
        check_ramp_output(left, right, frames);
        return noErr;
    }
    // Voice: 0.5 centred = 0.5 * cos(45 deg) on each side. Stereo bus at
    // unity gain adds +0.25 left / -0.25 right in phase 2.
    const int phase = (int)atomic_load(&state.stereoPhase);
    const Float32 centre = 0.5f * 0.70710678f;
    const Float32 expectedLeft = centre + (phase == 2 ? 0.25f : 0.0f);
    const Float32 expectedRight = centre - (phase == 2 ? 0.25f : 0.0f);
    if(phase == 1) return noErr; // stereo bus switching on mid-cycle
    for(UInt32 frame = 0; frame < frames; ++frame) {
        if(!near(left[frame], expectedLeft) ||
           !near(right[frame], expectedRight)) {
            printf("unexpected output frame %u: %f %f (want %f %f)\n",
                (unsigned)frame, left[frame], right[frame],
                expectedLeft, expectedRight);
            atomic_store(&state.outputValid, 0);
            return noErr;
        }
    }
    bump(&state.audibleCycles, 1);
    return noErr;
}

static int report(const char *name, int passed) {
    printf("%s: %s\n", name, passed ? "PASS" : "FAIL");
    return passed;
}

static AudioStreamBasicDescription sint16(Float64 rate, UInt32 channels) {
    return (AudioStreamBasicDescription){
        .mSampleRate = rate,
        .mFormatID = kAudioFormatLinearPCM,
        .mFormatFlags = kAudioFormatFlagIsSignedInteger |
            kAudioFormatFlagIsPacked,
        .mBytesPerPacket = 2 * channels,
        .mFramesPerPacket = 1,
        .mBytesPerFrame = 2 * channels,
        .mChannelsPerFrame = channels,
        .mBitsPerChannel = 16,
    };
}

static void wait_for(_Atomic(uint32_t) *counter, uint32_t target) {
    for(unsigned attempt = 0; attempt < 1000 &&
            atomic_load(counter) < target; ++attempt)
        usleep(10000);
}

int main(void) {
    setvbuf(stdout, NULL, _IONBF, 0);
    int passed = 1;

    AUGraph graph = NULL;
    AUNode outputNode = 0, mixerNode = 0;
    AudioComponentDescription outputDescription = {
        kAudioUnitType_Output, kAudioUnitSubType_RemoteIO,
        kAudioUnitManufacturer_Apple, 0, 0};
    AudioComponentDescription mixerDescription = {
        /* UE3 asks for kAudioUnitSubType_AU3DMixerEmbedded, also '3dem'. */
        kAudioUnitType_Mixer, kAudioUnitSubType_SpatialMixer,
        kAudioUnitManufacturer_Apple, 0, 0};
    AudioUnit mixer = NULL;
    passed &= report("mixer-formats-graph",
        NewAUGraph(&graph) == noErr &&
        AUGraphAddNode(graph, &outputDescription, &outputNode) == noErr &&
        AUGraphAddNode(graph, &mixerDescription, &mixerNode) == noErr &&
        AUGraphOpen(graph) == noErr &&
        AUGraphNodeInfo(graph, mixerNode, NULL, &mixer) == noErr && mixer);
    if(!mixer) return 1;

    UInt32 count = 129;
    passed &= report("mixer-formats-bus-count-limit",
        AudioUnitSetProperty(mixer, kAudioUnitProperty_ElementCount,
            kAudioUnitScope_Input, 0, &count, sizeof(count)) ==
            kAudioUnitErr_InvalidPropertyValue);
    count = kBusCount;
    UInt32 readCount = 0, size = sizeof(readCount);
    passed &= report("mixer-formats-64-buses",
        AudioUnitSetProperty(mixer, kAudioUnitProperty_ElementCount,
            kAudioUnitScope_Input, 0, &count, sizeof(count)) == noErr &&
        AudioUnitGetProperty(mixer, kAudioUnitProperty_ElementCount,
            kAudioUnitScope_Input, 0, &readCount, &size) == noErr &&
        readCount == kBusCount);

    // UE3 disables every bus and silences it before any sound plays.
    int setupOK = 1;
    for(UInt32 bus = 0; bus < kBusCount; ++bus) {
        setupOK &= AudioUnitSetParameter(mixer, k3DMixerParam_Enable,
            kAudioUnitScope_Input, bus, 0.0f, 0) == noErr;
        setupOK &= AudioUnitSetParameter(mixer, k3DMixerParam_Gain,
            kAudioUnitScope_Input, bus, -120.0f, 0) == noErr;
    }
    AURenderCallbackStruct voice = {voice_callback, NULL};
    AURenderCallbackStruct idle = {idle_callback, NULL};
    AURenderCallbackStruct stereo = {stereo_callback, NULL};
    setupOK &= AUGraphSetNodeInputCallback(graph, mixerNode, kVoiceBus,
        &voice) == noErr;
    setupOK &= AUGraphSetNodeInputCallback(graph, mixerNode, kIdleBus,
        &idle) == noErr;
    setupOK &= AUGraphSetNodeInputCallback(graph, mixerNode, kStereoBus,
        &stereo) == noErr;
    passed &= report("mixer-formats-high-bus-setup", setupOK);

    AudioStreamBasicDescription eightBit = sint16(22050.0, 1);
    eightBit.mFormatFlags = kAudioFormatFlagIsPacked;
    eightBit.mBitsPerChannel = 8;
    eightBit.mBytesPerFrame = eightBit.mBytesPerPacket = 1;
    passed &= report("mixer-formats-unsupported-format",
        AudioUnitSetProperty(mixer, kAudioUnitProperty_StreamFormat,
            kAudioUnitScope_Input, kVoiceBus, &eightBit,
            sizeof(eightBit)) == kAudioUnitErr_FormatNotSupported);

    AudioUnitParameterValue pitch = 0;
    passed &= report("mixer-formats-pitch-clamped",
        AudioUnitSetParameter(mixer, k3DMixerParam_PlaybackRate,
            kAudioUnitScope_Input, kClampBus, 0.4f, 0) == noErr &&
        AudioUnitGetParameter(mixer, k3DMixerParam_PlaybackRate,
            kAudioUnitScope_Input, kClampBus, &pitch) == noErr &&
        pitch == 0.5f);

    AudioUnit output = NULL;
    passed &= report("mixer-formats-connect",
        AUGraphNodeInfo(graph, outputNode, NULL, &output) == noErr &&
        output &&
        AudioUnitAddRenderNotify(output, output_notify, NULL) == noErr &&
        AUGraphConnectNodeInput(graph, mixerNode, 0, outputNode, 0) ==
            noErr);

    // The output rate is set after the connection here (UE3 sets it
    // before); RemoteIO must still render at the mixer's rate.
    Float64 rate = kOutputRate;
    Float64 readRate = 0;
    size = sizeof(readRate);
    passed &= report("mixer-formats-output-sample-rate",
        AudioUnitSetProperty(mixer, kAudioUnitProperty_SampleRate,
            kAudioUnitScope_Output, 0, &rate, sizeof(rate)) == noErr &&
        AudioUnitGetProperty(mixer, kAudioUnitProperty_SampleRate,
            kAudioUnitScope_Output, 0, &readRate, &size) == noErr &&
        readRate == kOutputRate);
#if LC32_MIXER_TEST_LARGE_QUANTUM
    const Float32 duration = 4096.0f / (Float32)kOutputRate;
    passed &= report("mixer-formats-4096-frame-quantum",
        AudioSessionSetProperty(
            kAudioSessionProperty_PreferredHardwareIOBufferDuration,
            sizeof(duration), &duration) == noErr);
#endif
    AudioStreamBasicDescription remoteFormat = {0};
    size = sizeof(remoteFormat);
    passed &= report("mixer-formats-start",
        AUGraphInitialize(graph) == noErr &&
        AudioUnitGetProperty(output, kAudioUnitProperty_StreamFormat,
            kAudioUnitScope_Input, 0, &remoteFormat, &size) == noErr &&
        remoteFormat.mSampleRate == kOutputRate &&
        AUGraphStart(graph) == noErr);

    // Play: per-bus format while running, then unity gain, centre, enable.
    AudioStreamBasicDescription voiceFormat = sint16(22050.0, 1);
    AudioStreamBasicDescription readFormat = {0};
    size = sizeof(readFormat);
    passed &= report("mixer-formats-sint16-while-running",
        AudioUnitSetProperty(mixer, kAudioUnitProperty_StreamFormat,
            kAudioUnitScope_Input, kVoiceBus, &voiceFormat,
            sizeof(voiceFormat)) == noErr &&
        AudioUnitGetProperty(mixer, kAudioUnitProperty_StreamFormat,
            kAudioUnitScope_Input, kVoiceBus, &readFormat, &size) ==
            noErr &&
        memcmp(&readFormat, &voiceFormat, sizeof(readFormat)) == 0);
    const uint32_t outputBeforePlay = atomic_load(&state.outputFrames);
    passed &= report("mixer-formats-play",
        AudioUnitSetParameter(mixer, k3DMixerParam_Distance,
            kAudioUnitScope_Input, kVoiceBus, 1.0f, 0) == noErr &&
        AudioUnitSetParameter(mixer, k3DMixerParam_Azimuth,
            kAudioUnitScope_Input, kVoiceBus, 0.0f, 0) == noErr &&
        AudioUnitSetParameter(mixer, k3DMixerParam_Gain,
            kAudioUnitScope_Input, kVoiceBus, 0.0f, 0) == noErr &&
        AudioUnitSetParameter(mixer, k3DMixerParam_PlaybackRate,
            kAudioUnitScope_Input, kVoiceBus, 1.0f, 0) == noErr &&
        AudioUnitSetParameter(mixer, k3DMixerParam_Gain,
            kAudioUnitScope_Input, kIdleBus, 0.0f, 0) == noErr &&
        AudioUnitSetParameter(mixer, k3DMixerParam_Enable,
            kAudioUnitScope_Input, kIdleBus, 1.0f, 0) == noErr &&
        AudioUnitSetParameter(mixer, k3DMixerParam_Enable,
            kAudioUnitScope_Input, kVoiceBus, 1.0f, 0) == noErr);

    wait_for(&state.audibleCycles, 20);
    const uint32_t outputFrames = atomic_load(&state.outputFrames);
    const uint32_t voiceFrames = atomic_load(&state.voiceFrames);
    passed &= report("mixer-formats-idle-voice-does-not-mute-mix",
        atomic_load(&state.audibleCycles) >= 20 &&
        atomic_load(&state.idleCalls) > 0 &&
        atomic_load(&state.outputValid));
    // 22.05 kHz into 48 kHz: 0.459 input frames per output frame, give or
    // take the render cycles in flight around the two reads (allow two).
    const int64_t played = (int64_t)outputFrames - outputBeforePlay;
    const int64_t drift = (int64_t)voiceFrames -
        (int64_t)((double)played * 22050.0 / kOutputRate);
    passed &= report("mixer-formats-resampled-pull",
        atomic_load(&state.voiceValid) && voiceFrames > 0 &&
        played >= 8192 && drift > -(int64_t)kQuantumFrames &&
        drift < (int64_t)kQuantumFrames);
    passed &= report("mixer-formats-quantum",
        atomic_load(&state.quantumFrames) == kQuantumFrames);
    printf("voice frames %u, output frames %lld, voice calls %u\n",
        voiceFrames, (long long)played, atomic_load(&state.voiceCalls));

    atomic_store(&state.stereoPhase, 1);
    AudioStreamBasicDescription stereoFormat = sint16(44100.0, 2);
    passed &= report("mixer-formats-stereo-input",
        AudioUnitSetProperty(mixer, kAudioUnitProperty_StreamFormat,
            kAudioUnitScope_Input, kStereoBus, &stereoFormat,
            sizeof(stereoFormat)) == noErr &&
        AudioUnitSetParameter(mixer, k3DMixerParam_Gain,
            kAudioUnitScope_Input, kStereoBus, 0.0f, 0) == noErr &&
        AudioUnitSetParameter(mixer, k3DMixerParam_Enable,
            kAudioUnitScope_Input, kStereoBus, 1.0f, 0) == noErr);
    wait_for(&state.stereoCalls, 3);
    usleep(50000);
    const uint32_t before = atomic_load(&state.audibleCycles);
    atomic_store(&state.stereoPhase, 2);
    wait_for(&state.audibleCycles, before + 10);
    passed &= report("mixer-formats-stereo-mixed",
        atomic_load(&state.stereoValid) &&
        atomic_load(&state.audibleCycles) >= before + 10 &&
        atomic_load(&state.outputValid));

    // Ramp phase: only the planar stereo ramp bus plays.
    atomic_store(&state.stereoPhase, 3);
    AudioStreamBasicDescription rampFormat = {
        .mSampleRate = kRampRate,
        .mFormatID = kAudioFormatLinearPCM,
        .mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked |
            kAudioFormatFlagIsNonInterleaved,
        .mBytesPerPacket = sizeof(Float32),
        .mFramesPerPacket = 1,
        .mBytesPerFrame = sizeof(Float32),
        .mChannelsPerFrame = 2,
        .mBitsPerChannel = 32,
    };
    AURenderCallbackStruct ramp = {ramp_callback, NULL};
    passed &= report("mixer-formats-ramp-setup",
        AudioUnitSetParameter(mixer, k3DMixerParam_Enable,
            kAudioUnitScope_Input, kVoiceBus, 0.0f, 0) == noErr &&
        AudioUnitSetParameter(mixer, k3DMixerParam_Enable,
            kAudioUnitScope_Input, kIdleBus, 0.0f, 0) == noErr &&
        AudioUnitSetParameter(mixer, k3DMixerParam_Enable,
            kAudioUnitScope_Input, kStereoBus, 0.0f, 0) == noErr &&
        AudioUnitSetProperty(mixer, kAudioUnitProperty_SetRenderCallback,
            kAudioUnitScope_Input, kRampBus, &ramp, sizeof(ramp)) == noErr &&
        AudioUnitSetProperty(mixer, kAudioUnitProperty_StreamFormat,
            kAudioUnitScope_Input, kRampBus, &rampFormat,
            sizeof(rampFormat)) == noErr &&
        AudioUnitSetParameter(mixer, k3DMixerParam_Gain,
            kAudioUnitScope_Input, kRampBus, 0.0f, 0) == noErr &&
        AudioUnitSetParameter(mixer, k3DMixerParam_Enable,
            kAudioUnitScope_Input, kRampBus, 1.0f, 0) == noErr);
    wait_for(&state.rampCalls, 3);
    usleep(50000);
    atomic_store(&state.stereoPhase, 4);
    wait_for(&state.rampChecked, 30);
    passed &= report("mixer-formats-ramp-pulls",
        atomic_load(&state.rampValid) && atomic_load(&state.rampCalls) > 30);
    passed &= report("mixer-formats-ramp-interpolated",
        atomic_load(&state.rampChecked) >= 30 &&
        atomic_load(&state.rampOutputValid));

    passed &= report("mixer-formats-stop",
        AUGraphStop(graph) == noErr &&
        AUGraphUninitialize(graph) == noErr &&
        AUGraphClose(graph) == noErr && DisposeAUGraph(graph) == noErr);
    return !passed;
}
