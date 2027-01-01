#include <AudioToolbox/AudioToolbox.h>
#include <mach/mach_time.h>

#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

typedef struct {
    AudioUnit unit;
    volatile uint32_t callbackCount;
    volatile uint32_t callbackValid;
    volatile uint32_t lastFrameCount;
    volatile uint32_t renderErrorsRemaining;
    volatile uint32_t lastRenderWasError;
    volatile uint32_t reentrantStopAttempted;
    volatile OSStatus reentrantStopStatus;
    volatile uint32_t notifyExpected;
    volatile uint32_t notifyValid;
    volatile uint32_t notifyPreCount;
    volatile uint32_t notifyPostCount;
    volatile uint32_t notifyPostErrorCount;
    volatile uint32_t selfNotifyValid;
    volatile uint32_t selfNotifyPreCount;
    volatile uint32_t selfNotifyPostCount;
    volatile uint32_t selfNotifyRemoveAttempted;
    volatile OSStatus selfNotifyRemoveStatus;
    uint64_t lastCallbackNs;
    uint64_t minCallbackGapNs;
    uint32_t burstGapCount;
} OutputState;

static uint64_t monotonic_ns(void) {
    static mach_timebase_info_data_t tb = {0, 0};
    if(!tb.denom) mach_timebase_info(&tb);
    return (mach_absolute_time() * tb.numer) / tb.denom;
}

static OSStatus input_callback(void *refCon,
                               AudioUnitRenderActionFlags *actionFlags,
                               const AudioTimeStamp *timeStamp,
                               UInt32 busNumber, UInt32 frameCount,
                               AudioBufferList *data) {
    (void)actionFlags;
    (void)timeStamp;
    (void)busNumber;
    (void)frameCount;
    (void)data;
    ++*(int *)refCon;
    return noErr;
}

static int notify_arguments_valid(OutputState *state,
                                  AudioUnitRenderActionFlags *actionFlags,
                                  const AudioTimeStamp *timeStamp,
                                  UInt32 bus,
                                  UInt32 frameCount,
                                  AudioBufferList *buffers) {
    return state && actionFlags && timeStamp &&
        (timeStamp->mFlags & kAudioTimeStampSampleTimeValid) != 0 &&
        bus == 0 && frameCount > 0 && frameCount <= 4096 && buffers &&
        buffers->mNumberBuffers == 1;
}

static OSStatus render_notify_callback(
        void *refCon, AudioUnitRenderActionFlags *actionFlags,
        const AudioTimeStamp *timeStamp, UInt32 bus, UInt32 frameCount,
        AudioBufferList *buffers) {
    OutputState *state = (OutputState *)refCon;
    if(!notify_arguments_valid(state, actionFlags, timeStamp, bus,
                               frameCount, buffers)) {
        if(state) state->notifyValid = 0;
        return kAudio_ParamError;
    }

    const int pre =
        (*actionFlags & kAudioUnitRenderAction_PreRender) != 0;
    const int post =
        (*actionFlags & kAudioUnitRenderAction_PostRender) != 0;
    if(pre == post) {
        state->notifyValid = 0;
        return kAudio_ParamError;
    }

    if(pre) {
        if((*actionFlags & kAudioUnitRenderAction_PostRenderError) != 0 ||
           state->notifyPreCount != state->notifyPostCount ||
           state->callbackCount != state->notifyPostCount) {
            state->notifyValid = 0;
        }
        ++state->notifyPreCount;
        return noErr;
    }

    const int postHasError =
        (*actionFlags & kAudioUnitRenderAction_PostRenderError) != 0;
    if(state->notifyPreCount != state->notifyPostCount + 1 ||
       state->callbackCount != state->notifyPreCount ||
       postHasError != (state->lastRenderWasError != 0)) {
        state->notifyValid = 0;
    }
    if(postHasError) {
        ++state->notifyPostErrorCount;
    } else {
        const UInt32 requiredBytes = frameCount * 4u;
        if(buffers->mBuffers[0].mNumberChannels != 2 ||
           !buffers->mBuffers[0].mData ||
           buffers->mBuffers[0].mDataByteSize != requiredBytes) {
            state->notifyValid = 0;
        }
    }
    ++state->notifyPostCount;
    return noErr;
}

static OSStatus self_removing_notify_callback(
        void *refCon, AudioUnitRenderActionFlags *actionFlags,
        const AudioTimeStamp *timeStamp, UInt32 bus, UInt32 frameCount,
        AudioBufferList *buffers) {
    OutputState *state = (OutputState *)refCon;
    if(!notify_arguments_valid(state, actionFlags, timeStamp, bus,
                               frameCount, buffers)) {
        if(state) state->selfNotifyValid = 0;
        return kAudio_ParamError;
    }

    const int pre =
        (*actionFlags & kAudioUnitRenderAction_PreRender) != 0;
    const int post =
        (*actionFlags & kAudioUnitRenderAction_PostRender) != 0;
    if(pre == post) {
        state->selfNotifyValid = 0;
        return kAudio_ParamError;
    }

    if(pre) {
        if(state->selfNotifyPreCount != state->selfNotifyPostCount ||
           state->selfNotifyRemoveAttempted) {
            state->selfNotifyValid = 0;
        }
        ++state->selfNotifyPreCount;
        state->selfNotifyRemoveAttempted = 1;
        state->selfNotifyRemoveStatus = AudioUnitRemoveRenderNotify(
            state->unit, self_removing_notify_callback, state);
    } else {
        if(state->selfNotifyPreCount != state->selfNotifyPostCount + 1)
            state->selfNotifyValid = 0;
        ++state->selfNotifyPostCount;
    }
    return noErr;
}

static OSStatus render_callback(void *refCon,
                                AudioUnitRenderActionFlags *actionFlags,
                                const AudioTimeStamp *timeStamp,
                                UInt32 bus,
                                UInt32 frameCount,
                                AudioBufferList *buffers) {
    OutputState *state = (OutputState *)refCon;
    const UInt32 requiredBytes = frameCount * 4u;
    const int valid = state && actionFlags && timeStamp && bus == 0 &&
        frameCount > 0 && frameCount <= 4096 && buffers &&
        buffers->mNumberBuffers == 1 &&
        buffers->mBuffers[0].mNumberChannels == 2 &&
        buffers->mBuffers[0].mData &&
        buffers->mBuffers[0].mDataByteSize == requiredBytes &&
        (!state->notifyExpected ||
         (state->notifyPreCount == state->callbackCount + 1 &&
          state->notifyPostCount == state->callbackCount));
    if(!valid) {
        if(state) state->callbackValid = 0;
        return kAudio_ParamError;
    }

    int16_t *samples = (int16_t *)buffers->mBuffers[0].mData;
    for(UInt32 frame = 0; frame < frameCount; ++frame) {
        const int16_t sample = (frame & 16u) ? 1800 : -1800;
        samples[frame * 2] = sample;
        samples[frame * 2 + 1] = sample;
    }
    buffers->mBuffers[0].mDataByteSize = requiredBytes;
    state->lastFrameCount = frameCount;
    const uint64_t nowNs = monotonic_ns();
    if(state->callbackCount >= 2 && state->lastCallbackNs) {
        const uint64_t gapNs = nowNs - state->lastCallbackNs;
        if(!state->minCallbackGapNs || gapNs < state->minCallbackGapNs)
            state->minCallbackGapNs = gapNs;
        if(gapNs < 2000000ULL)
            ++state->burstGapCount;
    }
    state->lastCallbackNs = nowNs;
    const int returnError = state->renderErrorsRemaining != 0;
    if(returnError) --state->renderErrorsRemaining;
    state->lastRenderWasError = returnError;
    ++state->callbackCount;
    if(!state->reentrantStopAttempted && state->unit) {
        state->reentrantStopAttempted = 1;
        state->reentrantStopStatus = AudioOutputUnitStop(state->unit);
    }
    return returnError ? kAudio_ParamError : noErr;
}

static int report_status(const char *name, OSStatus status) {
    const int passed = status == noErr;
    printf("%s: %s (%d)\n", name, passed ? "PASS" : "FAIL",
        (int)status);
    return passed;
}

int main(void) {
    setvbuf(stdout, NULL, _IONBF, 0);
    int passed = 1;

    AudioComponentDescription description = {
        .componentType = kAudioUnitType_Output,
        .componentSubType = kAudioUnitSubType_RemoteIO,
        .componentManufacturer = kAudioUnitManufacturer_Apple,
    };
    AudioComponent component = AudioComponentFindNext(NULL, &description);
    const int found = component != NULL;
    passed &= found;
    printf("audio-unit-output-find-remoteio: %s\n",
        found ? "PASS" : "FAIL");
    if(!found) return 1;

    AudioUnit unit = NULL;
    OSStatus newStatus = AudioComponentInstanceNew(component, &unit);
    passed &= report_status("audio-unit-output-new", newStatus);
    if(newStatus != noErr || !unit) return 1;

    const Float32 preferredDuration = 1024.0f / 24000.0f;
    passed &= report_status("audio-unit-output-buffer-duration",
        AudioSessionSetProperty(
            kAudioSessionProperty_PreferredHardwareIOBufferDuration,
            sizeof(preferredDuration), &preferredDuration));

    AudioStreamBasicDescription format = {0};
    format.mSampleRate = 24000.0;
    format.mFormatID = kAudioFormatLinearPCM;
    format.mFormatFlags = kAudioFormatFlagIsSignedInteger |
        kAudioFormatFlagIsPacked;
    format.mBytesPerPacket = 4;
    format.mFramesPerPacket = 1;
    format.mBytesPerFrame = 4;
    format.mChannelsPerFrame = 2;
    format.mBitsPerChannel = 16;
    passed &= report_status("audio-unit-output-format",
        AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat,
            kAudioUnitScope_Input, 0, &format, sizeof(format)));

    /* Gameloft VOX (N.O.V.A. 3) order: enable the microphone bus, set the
     * microphone-side format and an input callback, then the render
     * callback. The input callback must never run (nothing is captured). */
    const UInt32 enableInput = 1;
    passed &= report_status("audio-unit-output-enable-input",
        AudioUnitSetProperty(unit, kAudioOutputUnitProperty_EnableIO,
            kAudioUnitScope_Input, 1, &enableInput, sizeof(enableInput)));
    AudioStreamBasicDescription microphoneFormat = format;
    microphoneFormat.mBytesPerPacket = 2;
    microphoneFormat.mBytesPerFrame = 2;
    microphoneFormat.mChannelsPerFrame = 1;
    passed &= report_status("audio-unit-output-microphone-format",
        AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat,
            kAudioUnitScope_Output, 1, &microphoneFormat,
            sizeof(microphoneFormat)));
    AudioStreamBasicDescription readMicrophoneFormat = {0};
    UInt32 readMicrophoneSize = sizeof(readMicrophoneFormat);
    const OSStatus readMicrophoneStatus = AudioUnitGetProperty(unit,
        kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1,
        &readMicrophoneFormat, &readMicrophoneSize);
    const int microphoneReadBack = readMicrophoneStatus == noErr &&
        readMicrophoneSize == sizeof(readMicrophoneFormat) &&
        readMicrophoneFormat.mChannelsPerFrame == 1 &&
        readMicrophoneFormat.mBytesPerFrame == 2;
    passed &= microphoneReadBack;
    printf("audio-unit-output-microphone-format-read: %s (%d)\n",
        microphoneReadBack ? "PASS" : "FAIL", (int)readMicrophoneStatus);
    static int inputCallbackRuns;
    AURenderCallbackStruct inputCallback = {
        .inputProc = input_callback,
        .inputProcRefCon = &inputCallbackRuns,
    };
    passed &= report_status("audio-unit-output-input-callback",
        AudioUnitSetProperty(unit,
            kAudioOutputUnitProperty_SetInputCallback,
            kAudioUnitScope_Global, 1, &inputCallback,
            sizeof(inputCallback)));

    OutputState state = {
        .unit = unit,
        .callbackValid = 1,
        .renderErrorsRemaining = 1,
        .notifyExpected = 1,
        .notifyValid = 1,
        .selfNotifyValid = 1,
    };
    AURenderCallbackStruct callback = {
        .inputProc = render_callback,
        .inputProcRefCon = &state,
    };
    passed &= report_status("audio-unit-output-callback",
        AudioUnitSetProperty(unit, kAudioUnitProperty_SetRenderCallback,
            kAudioUnitScope_Global, 0, &callback, sizeof(callback)));
    passed &= report_status("audio-unit-output-add-render-notify",
        AudioUnitAddRenderNotify(unit, render_notify_callback, &state));
    passed &= report_status("audio-unit-output-add-self-removing-notify",
        AudioUnitAddRenderNotify(unit, self_removing_notify_callback,
            &state));

    UInt32 maximumFrames = 0;
    UInt32 maximumFramesSize = sizeof(maximumFrames);
    OSStatus maximumFramesStatus = AudioUnitGetProperty(unit,
        kAudioUnitProperty_MaximumFramesPerSlice,
        kAudioUnitScope_Global, 0, &maximumFrames, &maximumFramesSize);
    const int maximumFramesValid = maximumFramesStatus == noErr &&
        maximumFramesSize == sizeof(maximumFrames) && maximumFrames == 4096;
    passed &= maximumFramesValid;
    printf("audio-unit-output-maximum-frames: %s (%u)\n",
        maximumFramesValid ? "PASS" : "FAIL", (unsigned)maximumFrames);

    passed &= report_status("audio-unit-output-initialize",
        AudioUnitInitialize(unit));
    passed &= report_status("audio-unit-output-start",
        AudioOutputUnitStart(unit));
    usleep(300000);
    passed &= report_status("audio-unit-output-stop",
        AudioOutputUnitStop(unit));

    const uint32_t firstCount = state.callbackCount;
    const int firstRunValid = state.callbackValid && firstCount >= 1 &&
        state.lastFrameCount == 1024;
    passed &= firstRunValid;
    printf("audio-unit-output-rendered: %s (callbacks=%u frames=%u)\n",
        firstRunValid ? "PASS" : "FAIL", (unsigned)firstCount,
        (unsigned)state.lastFrameCount);
    const int inputCallbackIdle = inputCallbackRuns == 0;
    passed &= inputCallbackIdle;
    printf("audio-unit-output-input-callback-idle: %s (%d)\n",
        inputCallbackIdle ? "PASS" : "FAIL", inputCallbackRuns);

    const int notifyValid = state.notifyValid &&
        state.notifyPreCount == firstCount &&
        state.notifyPostCount == firstCount &&
        state.notifyPostErrorCount == 1;
    passed &= notifyValid;
    printf("audio-unit-output-render-notify: %s (pre=%u post=%u "
        "errors=%u)\n", notifyValid ? "PASS" : "FAIL",
        (unsigned)state.notifyPreCount,
        (unsigned)state.notifyPostCount,
        (unsigned)state.notifyPostErrorCount);

    const int selfNotifyValid = state.selfNotifyValid &&
        state.selfNotifyPreCount == 1 &&
        state.selfNotifyPostCount == 1 &&
        state.selfNotifyRemoveAttempted &&
        state.selfNotifyRemoveStatus == noErr;
    passed &= selfNotifyValid;
    printf("audio-unit-output-self-remove-notify: %s (pre=%u post=%u "
        "status=%d)\n", selfNotifyValid ? "PASS" : "FAIL",
        (unsigned)state.selfNotifyPreCount,
        (unsigned)state.selfNotifyPostCount,
        (int)state.selfNotifyRemoveStatus);

    const int reentrantStopSafe = state.reentrantStopAttempted &&
        state.reentrantStopStatus ==
            kAudioUnitErr_CannotDoInCurrentContext;
    passed &= reentrantStopSafe;
    printf("audio-unit-output-reentrant-stop: %s (%d)\n",
        reentrantStopSafe ? "PASS" : "FAIL",
        (int)state.reentrantStopStatus);

    usleep(100000);
    const uint32_t stoppedCount = state.callbackCount;
    const int stoppedIsQuiescent = stoppedCount == firstCount;
    passed &= stoppedIsQuiescent;
    printf("audio-unit-output-stop-quiescent: %s\n",
        stoppedIsQuiescent ? "PASS" : "FAIL");

    passed &= report_status("audio-unit-output-remove-render-notify",
        AudioUnitRemoveRenderNotify(unit, render_notify_callback, &state));
    state.notifyExpected = 0;
    const uint32_t removedNotifyPreCount = state.notifyPreCount;
    const uint32_t removedNotifyPostCount = state.notifyPostCount;

    passed &= report_status("audio-unit-output-restart",
        AudioOutputUnitStart(unit));
    usleep(200000);
    passed &= report_status("audio-unit-output-restop",
        AudioOutputUnitStop(unit));
    const uint32_t secondCount = state.callbackCount;
    const int restartRendered = secondCount > stoppedCount;
    passed &= restartRendered;
    printf("audio-unit-output-restart-rendered: %s (callbacks=%u)\n",
        restartRendered ? "PASS" : "FAIL", (unsigned)secondCount);

    const int removedNotifyQuiescent =
        state.notifyPreCount == removedNotifyPreCount &&
        state.notifyPostCount == removedNotifyPostCount;
    passed &= removedNotifyQuiescent;
    printf("audio-unit-output-removed-notify-quiescent: %s\n",
        removedNotifyQuiescent ? "PASS" : "FAIL");

    passed &= report_status("audio-unit-output-uninitialize",
        AudioUnitUninitialize(unit));
    passed &= report_status("audio-unit-output-dispose",
        AudioComponentInstanceDispose(unit));

    /* CRI ADX (e.g. Ace Combat Xi) initializes RemoteIO before installing its
     * render callback. Verify post-initialize SetRenderCallback on both Global
     * and Input scopes. */
    AudioUnit lateUnit = NULL;
    passed &= report_status("audio-unit-output-late-new",
        AudioComponentInstanceNew(component, &lateUnit));
    if(lateUnit) {
        OutputState lateState = {
            .unit = lateUnit,
            .callbackValid = 1,
            .reentrantStopAttempted = 1,
        };
        AURenderCallbackStruct lateCallback = {
            .inputProc = render_callback,
            .inputProcRefCon = &lateState,
        };
        passed &= report_status("audio-unit-output-late-format",
            AudioUnitSetProperty(lateUnit, kAudioUnitProperty_StreamFormat,
                kAudioUnitScope_Input, 0, &format, sizeof(format)));
        passed &= report_status("audio-unit-output-late-initialize",
            AudioUnitInitialize(lateUnit));
        passed &= report_status("audio-unit-output-late-callback-global",
            AudioUnitSetProperty(lateUnit, kAudioUnitProperty_SetRenderCallback,
                kAudioUnitScope_Global, 0, &lateCallback, sizeof(lateCallback)));
        passed &= report_status("audio-unit-output-late-start-global",
            AudioOutputUnitStart(lateUnit));
        usleep(200000);
        passed &= report_status("audio-unit-output-late-stop-global",
            AudioOutputUnitStop(lateUnit));
        const uint32_t lateGlobalCount = lateState.callbackCount;
        const int lateGlobalRendered = lateState.callbackValid &&
            lateGlobalCount >= 1;
        passed &= lateGlobalRendered;
        printf("audio-unit-output-late-global-rendered: %s (callbacks=%u)\n",
            lateGlobalRendered ? "PASS" : "FAIL", (unsigned)lateGlobalCount);

        passed &= report_status("audio-unit-output-late-callback-input",
            AudioUnitSetProperty(lateUnit, kAudioUnitProperty_SetRenderCallback,
                kAudioUnitScope_Input, 0, &lateCallback, sizeof(lateCallback)));
        passed &= report_status("audio-unit-output-late-start-input",
            AudioOutputUnitStart(lateUnit));
        usleep(200000);
        passed &= report_status("audio-unit-output-late-stop-input",
            AudioOutputUnitStop(lateUnit));
        const uint32_t lateInputCount = lateState.callbackCount;
        const int lateInputRendered = lateState.callbackValid &&
            lateInputCount > lateGlobalCount;
        passed &= lateInputRendered;
        printf("audio-unit-output-late-input-rendered: %s (callbacks=%u)\n",
            lateInputRendered ? "PASS" : "FAIL", (unsigned)lateInputCount);

        passed &= report_status("audio-unit-output-late-uninitialize",
            AudioUnitUninitialize(lateUnit));
        passed &= report_status("audio-unit-output-late-dispose",
            AudioComponentInstanceDispose(lateUnit));
    }

    /* CRI Atom (e.g. Miku Flick/02) initializes RemoteIO before setting
     * StreamFormat and SetRenderCallback. Verify default-format init,
     * post-initialize StreamFormat update while stopped, rejection while
     * running, and rendered buffer geometry matching the new format. */
    AudioUnit postInitUnit = NULL;
    passed &= report_status("audio-unit-output-post-init-new",
        AudioComponentInstanceNew(component, &postInitUnit));
    if(postInitUnit) {
        OutputState postInitState = {
            .unit = postInitUnit,
            .callbackValid = 1,
            .reentrantStopAttempted = 1,
        };
        AURenderCallbackStruct postInitCallback = {
            .inputProc = render_callback,
            .inputProcRefCon = &postInitState,
        };
        passed &= report_status("audio-unit-output-post-init-initialize",
            AudioUnitInitialize(postInitUnit));
        passed &= report_status("audio-unit-output-post-init-format",
            AudioUnitSetProperty(postInitUnit, kAudioUnitProperty_StreamFormat,
                kAudioUnitScope_Input, 0, &format, sizeof(format)));
        passed &= report_status("audio-unit-output-post-init-callback",
            AudioUnitSetProperty(postInitUnit,
                kAudioUnitProperty_SetRenderCallback,
                kAudioUnitScope_Input, 0, &postInitCallback,
                sizeof(postInitCallback)));
        passed &= report_status("audio-unit-output-post-init-start",
            AudioOutputUnitStart(postInitUnit));
        const OSStatus runningFormatStatus = AudioUnitSetProperty(postInitUnit,
            kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0,
            &format, sizeof(format));
        const int runningFormatRejected =
            runningFormatStatus == kAudioUnitErr_Initialized;
        passed &= runningFormatRejected;
        printf("audio-unit-output-post-init-running-format-rejected: %s (%d)\n",
            runningFormatRejected ? "PASS" : "FAIL", (int)runningFormatStatus);
        usleep(200000);
        passed &= report_status("audio-unit-output-post-init-stop",
            AudioOutputUnitStop(postInitUnit));
        const uint32_t postInitCount = postInitState.callbackCount;
        const int postInitRendered = postInitState.callbackValid &&
            postInitCount >= 1 && postInitState.lastFrameCount == 1024;
        passed &= postInitRendered;
        printf("audio-unit-output-post-init-rendered: %s (callbacks=%u frames=%u)\n",
            postInitRendered ? "PASS" : "FAIL", (unsigned)postInitCount,
            (unsigned)postInitState.lastFrameCount);

        passed &= report_status("audio-unit-output-post-init-uninitialize",
            AudioUnitUninitialize(postInitUnit));
        passed &= report_status("audio-unit-output-post-init-dispose",
            AudioComponentInstanceDispose(postInitUnit));
    }

    /* Square Enix SQEX_SDLIB (e.g. Final Fantasy IV): requests a 5 ms
     * hardware IO buffer duration (220 frames at 44.1 kHz). Verify RemoteIO
     * renders cleanly at 220 frames per quantum under the sub-slice host ring
     * floor and shuts down without hanging. */
    const Float32 shortDuration = 0.005f;
    passed &= report_status("audio-unit-output-short-buffer-duration",
        AudioSessionSetProperty(
            kAudioSessionProperty_PreferredHardwareIOBufferDuration,
            sizeof(shortDuration), &shortDuration));
    AudioUnit shortUnit = NULL;
    passed &= report_status("audio-unit-output-short-new",
        AudioComponentInstanceNew(component, &shortUnit));
    if(shortUnit) {
        AudioStreamBasicDescription shortFormat = format;
        shortFormat.mSampleRate = 44100.0;
        OutputState shortState = {
            .unit = shortUnit,
            .callbackValid = 1,
            .reentrantStopAttempted = 1,
        };
        AURenderCallbackStruct shortCallback = {
            .inputProc = render_callback,
            .inputProcRefCon = &shortState,
        };
        passed &= report_status("audio-unit-output-short-format",
            AudioUnitSetProperty(shortUnit, kAudioUnitProperty_StreamFormat,
                kAudioUnitScope_Input, 0, &shortFormat, sizeof(shortFormat)));
        passed &= report_status("audio-unit-output-short-callback",
            AudioUnitSetProperty(shortUnit,
                kAudioUnitProperty_SetRenderCallback,
                kAudioUnitScope_Input, 0, &shortCallback,
                sizeof(shortCallback)));
        passed &= report_status("audio-unit-output-short-initialize",
            AudioUnitInitialize(shortUnit));
        passed &= report_status("audio-unit-output-short-start",
            AudioOutputUnitStart(shortUnit));
        usleep(250000);
        passed &= report_status("audio-unit-output-short-stop",
            AudioOutputUnitStop(shortUnit));
        const uint32_t shortCount = shortState.callbackCount;
        const int shortRendered = shortState.callbackValid &&
            shortCount >= 10 && shortState.lastFrameCount == 220;
        passed &= shortRendered;
        printf("audio-unit-output-short-rendered: %s (callbacks=%u frames=%u)\n",
            shortRendered ? "PASS" : "FAIL", (unsigned)shortCount,
            (unsigned)shortState.lastFrameCount);
        passed &= report_status("audio-unit-output-short-uninitialize",
            AudioUnitUninitialize(shortUnit));
        passed &= report_status("audio-unit-output-short-dispose",
            AudioComponentInstanceDispose(shortUnit));
    }

    /* Unity 4 / FMOD Ex (e.g. Honkai Gakuen): 256 frames at 24 kHz (10.67 ms).
     * Verify consecutive render callbacks stay paced apart rather than firing
     * back-to-back within <2 ms when AudioQueue returns buffers in pairs. */
    const Float32 fmodDuration = 256.0f / 24000.0f;
    passed &= report_status("audio-unit-output-fmod-buffer-duration",
        AudioSessionSetProperty(
            kAudioSessionProperty_PreferredHardwareIOBufferDuration,
            sizeof(fmodDuration), &fmodDuration));
    AudioUnit fmodUnit = NULL;
    passed &= report_status("audio-unit-output-fmod-new",
        AudioComponentInstanceNew(component, &fmodUnit));
    if(fmodUnit) {
        OutputState fmodState = {
            .unit = fmodUnit,
            .callbackValid = 1,
            .reentrantStopAttempted = 1,
        };
        AURenderCallbackStruct fmodCallback = {
            .inputProc = render_callback,
            .inputProcRefCon = &fmodState,
        };
        passed &= report_status("audio-unit-output-fmod-format",
            AudioUnitSetProperty(fmodUnit, kAudioUnitProperty_StreamFormat,
                kAudioUnitScope_Input, 0, &format, sizeof(format)));
        passed &= report_status("audio-unit-output-fmod-callback",
            AudioUnitSetProperty(fmodUnit,
                kAudioUnitProperty_SetRenderCallback,
                kAudioUnitScope_Input, 0, &fmodCallback,
                sizeof(fmodCallback)));
        passed &= report_status("audio-unit-output-fmod-initialize",
            AudioUnitInitialize(fmodUnit));
        passed &= report_status("audio-unit-output-fmod-start",
            AudioOutputUnitStart(fmodUnit));
        usleep(350000);
        passed &= report_status("audio-unit-output-fmod-stop",
            AudioOutputUnitStop(fmodUnit));
        const uint32_t fmodCount = fmodState.callbackCount;
        const int fmodPaced = fmodState.callbackValid &&
            fmodCount >= 15 && fmodState.lastFrameCount == 256 &&
            fmodState.burstGapCount == 0 &&
            fmodState.minCallbackGapNs >= 4000000ULL;
        passed &= fmodPaced;
        printf("audio-unit-output-fmod-paced: %s (callbacks=%u frames=%u "
            "minGapMs=%.2f burstGaps=%u)\n",
            fmodPaced ? "PASS" : "FAIL", (unsigned)fmodCount,
            (unsigned)fmodState.lastFrameCount,
            (double)fmodState.minCallbackGapNs / 1e6,
            (unsigned)fmodState.burstGapCount);
        passed &= report_status("audio-unit-output-fmod-uninitialize",
            AudioUnitUninitialize(fmodUnit));
        passed &= report_status("audio-unit-output-fmod-dispose",
            AudioComponentInstanceDispose(fmodUnit));
    }
    return !passed;
}
