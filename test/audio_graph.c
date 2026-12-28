#include <AudioToolbox/AudioToolbox.h>
#include <CoreFoundation/CoreFoundation.h>
#include <math.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

// The pre-iOS-9 variant is no longer declared by the current SDK.
extern OSStatus AudioUnitRemovePropertyListener(AudioUnit, AudioUnitPropertyID,
    AudioUnitPropertyListenerProc);

static int failures;
static unsigned callbacks;
static unsigned propertyCallbacks, runningChanges;
static unsigned graphNotifyPre, graphNotifyPost;
static float mixerObservedLeft, mixerObservedRight;
static unsigned mixerObservedValid;
static UInt32 mixerMaxObservedFrames;
static unsigned mixerRemovedNotifyHits;

static void check(const char *name, int passed) {
    printf("audio-graph-%s: %s\n", name, passed ? "PASS" : "FAIL");
    failures += !passed;
}
static int nearf(float value, float expected) {
    return fabsf(value - expected) < 0.005f;
}
static OSStatus render(void *context, AudioUnitRenderActionFlags *flags,
        const AudioTimeStamp *time, UInt32 bus, UInt32 frames, AudioBufferList *buffers) {
    (void)flags; (void)time; (void)bus; (void)frames;
    if(context != &callbacks || !buffers) return kAudio_ParamError;
    for(UInt32 i = 0; i < buffers->mNumberBuffers; ++i)
        memset(buffers->mBuffers[i].mData, 0, buffers->mBuffers[i].mDataByteSize);
    __atomic_store_n(&callbacks, 1, __ATOMIC_RELAXED);
    return noErr;
}
static OSStatus graphRenderNotify(void *context, AudioUnitRenderActionFlags *flags,
        const AudioTimeStamp *time, UInt32 bus, UInt32 frames, AudioBufferList *buffers) {
    (void)time; (void)bus; (void)frames;
    if(!flags || !buffers) return kAudio_ParamError;
    if(context == &graphNotifyPre) {
        if(*flags & kAudioUnitRenderAction_PreRender) {
            unsigned v = __atomic_load_n(&graphNotifyPre, __ATOMIC_RELAXED);
            __atomic_store_n(&graphNotifyPre, v + 1, __ATOMIC_RELAXED);
        }
        if(*flags & kAudioUnitRenderAction_PostRender) {
            unsigned v = __atomic_load_n(&graphNotifyPost, __ATOMIC_RELAXED);
            __atomic_store_n(&graphNotifyPost, v + 1, __ATOMIC_RELAXED);
        }
    } else if(context == &mixerObservedValid &&
              (*flags & kAudioUnitRenderAction_PostRender) &&
              !(*flags & kAudioUnitRenderAction_PostRenderError) &&
              buffers->mNumberBuffers == 2 &&
              buffers->mBuffers[0].mData && buffers->mBuffers[1].mData &&
              frames > 0) {
        if(!__atomic_load_n(&mixerObservedValid, __ATOMIC_RELAXED)) {
            mixerObservedLeft = ((const Float32 *)buffers->mBuffers[0].mData)[0];
            mixerObservedRight = ((const Float32 *)buffers->mBuffers[1].mData)[0];
            __atomic_store_n(&mixerObservedValid, 1, __ATOMIC_RELEASE);
        }
        if(__atomic_load_n(&mixerRemovedNotifyHits, __ATOMIC_RELAXED) != 0) {
            unsigned hits = __atomic_load_n(&mixerRemovedNotifyHits, __ATOMIC_RELAXED);
            __atomic_store_n(&mixerRemovedNotifyHits, hits + 1, __ATOMIC_RELAXED);
        }
    }
    return noErr;
}
static OSStatus mixerBusRender(void *context, AudioUnitRenderActionFlags *flags,
        const AudioTimeStamp *time, UInt32 bus, UInt32 frames, AudioBufferList *buffers) {
    (void)flags; (void)time; (void)bus;
    const float value = *(const float *)context;
    if(!buffers || buffers->mNumberBuffers != 2) return kAudio_ParamError;
    UInt32 prevMax = __atomic_load_n(&mixerMaxObservedFrames, __ATOMIC_RELAXED);
    if(frames > prevMax)
        __atomic_store_n(&mixerMaxObservedFrames, frames, __ATOMIC_RELAXED);
    for(UInt32 ch = 0; ch < 2; ++ch) {
        Float32 *samples = buffers->mBuffers[ch].mData;
        for(UInt32 f = 0; f < frames; ++f) samples[f] = value;
    }
    return noErr;
}
static int checkClassInfoSubtype(AudioUnit unit, OSType expectedSubtype) {
    CFPropertyListRef info = NULL;
    UInt32 size = sizeof(info);
    if(AudioUnitGetProperty(unit, kAudioUnitProperty_ClassInfo,
            kAudioUnitScope_Global, 0, &info, &size) != noErr ||
       !info || size != sizeof(info)) {
        return 0;
    }
    CFNumberRef subtypeVal = CFDictionaryGetValue((CFDictionaryRef)info,
        CFSTR(kAUPresetSubtypeKey));
    SInt32 subtype = 0;
    int ok = subtypeVal && CFNumberGetValue(subtypeVal, kCFNumberSInt32Type, &subtype) &&
        (OSType)subtype == expectedSubtype;
    CFRelease(info);
    return ok;
}
static void testMultiChannelMixerAndRenderNotify(void) {
    AUGraph graph = NULL;
    check("mcmx-create", NewAUGraph(&graph) == noErr && graph);
    if(!graph) return;

    AudioComponentDescription ioDesc = {kAudioUnitType_Output, kAudioUnitSubType_RemoteIO,
        kAudioUnitManufacturer_Apple, 0, 0};
    AudioComponentDescription mixerDesc = {kAudioUnitType_Mixer, kAudioUnitSubType_MultiChannelMixer,
        kAudioUnitManufacturer_Apple, 0, 0};
    AUNode ioNode = 0, mixerNode = 0;
    check("mcmx-add-io", AUGraphAddNode(graph, &ioDesc, &ioNode) == noErr && ioNode);
    check("mcmx-add-mixer", AUGraphAddNode(graph, &mixerDesc, &mixerNode) == noErr && mixerNode);
    check("notify-invalid", AUGraphAddRenderNotify(NULL, graphRenderNotify, NULL) == kAudio_ParamError &&
        AUGraphAddRenderNotify(graph, NULL, NULL) == kAudio_ParamError &&
        AUGraphRemoveRenderNotify(graph, graphRenderNotify, &graphNotifyPre) == kAudio_ParamError);
    check("notify-before-open", AUGraphAddRenderNotify(graph, graphRenderNotify, &graphNotifyPre) == noErr);
    check("mcmx-open", AUGraphOpen(graph) == noErr);

    AudioUnit ioUnit = NULL, mixerUnit = NULL;
    check("mcmx-node-info", AUGraphNodeInfo(graph, ioNode, NULL, &ioUnit) == noErr && ioUnit &&
        AUGraphNodeInfo(graph, mixerNode, NULL, &mixerUnit) == noErr && mixerUnit);
    check("classinfo-io", checkClassInfoSubtype(ioUnit, kAudioUnitSubType_RemoteIO));
    check("classinfo-mcmx", checkClassInfoSubtype(mixerUnit, kAudioUnitSubType_MultiChannelMixer));

    UInt32 busCount = 0, size = sizeof(busCount);
    check("mcmx-default-buses", AudioUnitGetProperty(mixerUnit, kAudioUnitProperty_ElementCount,
        kAudioUnitScope_Input, 0, &busCount, &size) == noErr && busCount == 8);
    busCount = 4;
    check("mcmx-set-buses", AudioUnitSetProperty(mixerUnit, kAudioUnitProperty_ElementCount,
        kAudioUnitScope_Input, 0, &busCount, sizeof(busCount)) == noErr);

    UInt32 maxFrames = 128, gotFrames = 0;
    size = sizeof(gotFrames);
    check("max-frames-set-get", AudioUnitSetProperty(mixerUnit, kAudioUnitProperty_MaximumFramesPerSlice,
        kAudioUnitScope_Global, 0, &maxFrames, sizeof(maxFrames)) == noErr &&
        AudioUnitGetProperty(mixerUnit, kAudioUnitProperty_MaximumFramesPerSlice,
            kAudioUnitScope_Global, 0, &gotFrames, &size) == noErr && gotFrames == 128);
    UInt32 badFrames = 0;
    check("max-frames-invalid", AudioUnitSetProperty(mixerUnit, kAudioUnitProperty_MaximumFramesPerSlice,
        kAudioUnitScope_Global, 0, &badFrames, sizeof(badFrames)) == kAudioUnitErr_InvalidPropertyValue);

    AudioStreamBasicDescription fmt = {44100.0, kAudioFormatLinearPCM,
        kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved,
        4, 1, 4, 2, 32, 0};
    float bus0Val = 0.4f, bus1Val = 0.2f;
    AURenderCallbackStruct cb0 = {mixerBusRender, &bus0Val};
    AURenderCallbackStruct cb1 = {mixerBusRender, &bus1Val};
    check("mcmx-input-setup",
        AUGraphSetNodeInputCallback(graph, mixerNode, 0, &cb0) == noErr &&
        AUGraphSetNodeInputCallback(graph, mixerNode, 1, &cb1) == noErr &&
        AudioUnitSetProperty(mixerUnit, kAudioUnitProperty_StreamFormat,
            kAudioUnitScope_Input, 0, &fmt, sizeof(fmt)) == noErr &&
        AudioUnitSetProperty(mixerUnit, kAudioUnitProperty_StreamFormat,
            kAudioUnitScope_Input, 1, &fmt, sizeof(fmt)) == noErr &&
        AudioUnitSetProperty(mixerUnit, kAudioUnitProperty_StreamFormat,
            kAudioUnitScope_Output, 0, &fmt, sizeof(fmt)) == noErr);

    Float64 rate = 44100.0;
    check("mcmx-output-rate", AudioUnitSetProperty(mixerUnit, kAudioUnitProperty_SampleRate,
        kAudioUnitScope_Output, 0, &rate, sizeof(rate)) == noErr);

    // Bus 0: enabled=1, vol=0.5, pan=-1 (left only -> L=0.2, R=0.0).
    // Bus 1: enabled=0 (muted even though vol=1.0).
    // Output master volume: 0.5 -> expected L=0.1, R=0.0.
    AudioUnitParameterValue param = 0;
    check("mcmx-params",
        AudioUnitSetParameter(mixerUnit, kMultiChannelMixerParam_Enable, kAudioUnitScope_Input, 0, 1.0f, 0) == noErr &&
        AudioUnitSetParameter(mixerUnit, kMultiChannelMixerParam_Volume, kAudioUnitScope_Input, 0, 0.5f, 0) == noErr &&
        AudioUnitSetParameter(mixerUnit, kMultiChannelMixerParam_Pan, kAudioUnitScope_Input, 0, -1.0f, 0) == noErr &&
        AudioUnitSetParameter(mixerUnit, kMultiChannelMixerParam_Enable, kAudioUnitScope_Input, 1, 0.0f, 0) == noErr &&
        AudioUnitSetParameter(mixerUnit, kMultiChannelMixerParam_Volume, kAudioUnitScope_Output, 0, 0.5f, 0) == noErr &&
        AudioUnitGetParameter(mixerUnit, kMultiChannelMixerParam_Enable, kAudioUnitScope_Input, 1, &param) == noErr &&
        nearf(param, 0.0f) &&
        AudioUnitGetParameter(mixerUnit, kMultiChannelMixerParam_Volume, kAudioUnitScope_Output, 0, &param) == noErr &&
        nearf(param, 0.5f));

    check("mcmx-connect", AUGraphConnectNodeInput(graph, mixerNode, 0, ioNode, 0) == noErr);
    check("notify-after-open", AUGraphAddRenderNotify(graph, graphRenderNotify, &mixerObservedValid) == noErr);
    check("mcmx-init", AUGraphInitialize(graph) == noErr);
    check("max-frames-initialized-error", AudioUnitSetProperty(mixerUnit,
        kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0,
        &maxFrames, sizeof(maxFrames)) == kAudioUnitErr_Initialized);

    __atomic_store_n(&graphNotifyPre, 0, __ATOMIC_RELAXED);
    __atomic_store_n(&graphNotifyPost, 0, __ATOMIC_RELAXED);
    __atomic_store_n(&mixerObservedValid, 0, __ATOMIC_RELAXED);
    __atomic_store_n(&mixerMaxObservedFrames, 0, __ATOMIC_RELAXED);
    __atomic_store_n(&mixerRemovedNotifyHits, 0, __ATOMIC_RELAXED);
    check("mcmx-start", AUGraphStart(graph) == noErr);
    for(unsigned i = 0; i < 100 && !__atomic_load_n(&mixerObservedValid, __ATOMIC_ACQUIRE); ++i)
        usleep(10000);
    check("notify-fired", __atomic_load_n(&graphNotifyPre, __ATOMIC_RELAXED) > 0 &&
        __atomic_load_n(&graphNotifyPost, __ATOMIC_RELAXED) > 0);
    check("mcmx-mix-output", __atomic_load_n(&mixerObservedValid, __ATOMIC_ACQUIRE) != 0 &&
        nearf(mixerObservedLeft, 0.1f) && nearf(mixerObservedRight, 0.0f));
    check("max-frames-enforced",
        __atomic_load_n(&mixerMaxObservedFrames, __ATOMIC_RELAXED) > 0 &&
        __atomic_load_n(&mixerMaxObservedFrames, __ATOMIC_RELAXED) <= 128);

    check("notify-remove", AUGraphRemoveRenderNotify(graph, graphRenderNotify, &mixerObservedValid) == noErr &&
        AUGraphRemoveRenderNotify(graph, graphRenderNotify, &mixerObservedValid) == kAudio_ParamError);
    check("mcmx-close-reopen", AUGraphClose(graph) == noErr && AUGraphOpen(graph) == noErr);
    __atomic_store_n(&graphNotifyPre, 0, __ATOMIC_RELAXED);
    __atomic_store_n(&mixerRemovedNotifyHits, 1, __ATOMIC_RELAXED);
    check("mcmx-reopen-notify", AUGraphInitialize(graph) == noErr && AUGraphStart(graph) == noErr);
    for(unsigned i = 0; i < 100 && !__atomic_load_n(&graphNotifyPre, __ATOMIC_RELAXED); ++i)
        usleep(10000);
    check("notify-persists-reopen", __atomic_load_n(&graphNotifyPre, __ATOMIC_RELAXED) > 0);
    check("notify-removed-stays-silent",
        __atomic_load_n(&mixerRemovedNotifyHits, __ATOMIC_RELAXED) == 1);
    check("notify-remove-first", AUGraphRemoveRenderNotify(graph, graphRenderNotify, &graphNotifyPre) == noErr);
    check("mcmx-dispose", DisposeAUGraph(graph) == noErr);
}
static void propertyChanged(void *context, AudioUnit unit, AudioUnitPropertyID property,
        AudioUnitScope scope, AudioUnitElement element) {
    if(context == &propertyCallbacks) {
        AudioStreamBasicDescription format = {0}; UInt32 size = sizeof(format);
        if(AudioUnitGetProperty(unit, property, scope, element, &format, &size) == noErr &&
           format.mSampleRate == 24000) ++propertyCallbacks;
        AudioUnitRemovePropertyListenerWithUserData(unit, property, propertyChanged, context);
    } else if(context == &runningChanges) {
        ++runningChanges;
    }
}
int main(void) {
    setvbuf(stdout, NULL, _IONBF, 0);
    AUGraph graph = NULL;
    check("create", NewAUGraph(&graph) == noErr && graph);
    if(!graph) return 1;
    Boolean value = true;
    check("initially-closed", AUGraphIsOpen(graph, &value) == noErr && !value);
    check("start-uninitialized", AUGraphStart(graph) == kAudioUnitErr_Uninitialized);
    AudioComponentDescription description = {kAudioUnitType_Output, kAudioUnitSubType_RemoteIO,
        kAudioUnitManufacturer_Apple, 0, 0};
    AUNode output = 0;
    check("add-output", AUGraphAddNode(graph, &description, &output) == noErr && output);
    UInt32 count = 0; AUNode id = 0;
    check("count", AUGraphGetNodeCount(graph, &count) == noErr && count == 1);
    check("index", AUGraphGetIndNode(graph, 0, &id) == noErr && id == output);
    AudioComponentDescription returned = {0}; AudioUnit unit = (AudioUnit)1;
    check("metadata-before-open", AUGraphNodeInfo(graph, output, &returned, &unit) == noErr &&
        !unit && memcmp(&description, &returned, sizeof(description)) == 0);
    AURenderCallbackStruct callback = {render, &callbacks};
    check("callback-before-open", AUGraphSetNodeInputCallback(graph, output, 0, &callback) == noErr);
    check("invalid-node", AUGraphNodeInfo(graph, -1, NULL, NULL) == kAUGraphErr_NodeNotFound);
    check("self-connection", AUGraphConnectNodeInput(graph, output, 0, output, 0) == kAUGraphErr_InvalidConnection);
    check("open", AUGraphOpen(graph) == noErr && AUGraphIsOpen(graph, &value) == noErr && value);
    CAShow(graph);
    CAShowFile(NULL, stdout);
    check("open-idempotent", AUGraphOpen(graph) == noErr);
    check("node-unit", AUGraphNodeInfo(graph, output, NULL, &unit) == noErr && unit);
    AudioStreamBasicDescription format = {24000, kAudioFormatLinearPCM,
        kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked, 4, 1, 4, 2, 16, 0};
    check("property-listener-add", AudioUnitAddPropertyListener(unit,
        kAudioUnitProperty_StreamFormat, propertyChanged, &propertyCallbacks) == noErr);
    check("set-format", AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat,
        kAudioUnitScope_Input, 0, &format, sizeof(format)) == noErr);
    check("property-listener-reentrant", propertyCallbacks == 1);
    AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat,
        kAudioUnitScope_Input, 0, &format, sizeof(format));
    check("property-listener-removed", propertyCallbacks == 1);
    check("running-listener-add", AudioUnitAddPropertyListener(unit,
        kAudioOutputUnitProperty_IsRunning, propertyChanged, &runningChanges) == noErr);
    // Exercise callback updates after the graph has opened, too.
    check("callback-after-open", AUGraphSetNodeInputCallback(graph, output, 0, &callback) == noErr);
    check("initialize", AUGraphInitialize(graph) == noErr &&
        AUGraphIsInitialized(graph, &value) == noErr && value);
    check("start", AUGraphStart(graph) == noErr && AUGraphIsRunning(graph, &value) == noErr && value);
    for(unsigned i = 0; i < 100 && !__atomic_load_n(&callbacks, __ATOMIC_RELAXED); ++i) usleep(10000);
    check("guest-callback-renders", __atomic_load_n(&callbacks, __ATOMIC_RELAXED) != 0);
    check("stop", AUGraphStop(graph) == noErr && AUGraphIsRunning(graph, &value) == noErr && !value);
    check("running-notifications", runningChanges == 2);
    check("direct-unit-restart", AudioOutputUnitStart(unit) == noErr);
    check("uninitialize-running-unit", AudioUnitUninitialize(unit) == noErr &&
        runningChanges == 4);
    check("running-listener-remove", AudioUnitRemovePropertyListener(unit,
        kAudioOutputUnitProperty_IsRunning, propertyChanged) == noErr);
    check("uninitialize", AUGraphUninitialize(graph) == noErr &&
        AUGraphIsInitialized(graph, &value) == noErr && !value);
    check("close", AUGraphClose(graph) == noErr && AUGraphIsOpen(graph, &value) == noErr && !value);
    check("close-preserves-nodes", AUGraphGetNodeCount(graph, &count) == noErr && count == 1);
    check("reopen", AUGraphOpen(graph) == noErr &&
        AUGraphNodeInfo(graph, output, NULL, &unit) == noErr && unit);
    check("dispose", DisposeAUGraph(graph) == noErr);
    check("null-output", NewAUGraph(NULL) == kAudio_ParamError);
    testMultiChannelMixerAndRenderNotify();
    return failures ? 1 : 0;
}
