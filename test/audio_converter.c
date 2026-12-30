#include <AudioToolbox/AudioToolbox.h>

#include <stdint.h>
#include <stdio.h>
#include <string.h>

enum {
    kInputFrameCount = 12,
    kMaximumFramesPerCallback = 3,
};

typedef struct {
    AudioConverterRef converter;
    const SInt16 *samples;
    UInt32 sampleCount;
    UInt32 nextSample;
    UInt32 callbackCount;
    int callbackValid;
} ConverterInputState;

typedef struct {
    AudioConverterRef converter;
    SInt16 samples[2];
    UInt32 callbackCount;
    UInt32 requestedPackets;
    int callbackValid;
} RetainedConverterInputState;

static ConverterInputState *expectedInputState;
static RetainedConverterInputState *expectedRetainedInputState;

static OSStatus converter_input_callback(
        AudioConverterRef converter,
        UInt32 *ioNumberDataPackets,
        AudioBufferList *ioData,
        AudioStreamPacketDescription **outDataPacketDescription,
        void *userData) {
    ConverterInputState *state = expectedInputState;
    if(!state || userData != state || converter != state->converter ||
       !ioNumberDataPackets || !ioData) {
        if(state) state->callbackValid = 0;
        return kAudio_ParamError;
    }

    ++state->callbackCount;
    if(outDataPacketDescription) *outDataPacketDescription = NULL;

    UInt32 packetCount = *ioNumberDataPackets;
    const UInt32 remaining = state->sampleCount - state->nextSample;
    if(packetCount > remaining) packetCount = remaining;
    if(packetCount > kMaximumFramesPerCallback)
        packetCount = kMaximumFramesPerCallback;

    /* Deliberately replace the converter-provided pointer. This mirrors old
     * clients such as PvZ, whose callbacks reference guest-owned PCM rather
     * than filling storage supplied by AudioConverter. */
    ioData->mNumberBuffers = 1;
    ioData->mBuffers[0].mNumberChannels = 1;
    ioData->mBuffers[0].mDataByteSize =
        packetCount * (UInt32)sizeof(SInt16);
    ioData->mBuffers[0].mData = packetCount
        ? (void *)(state->samples + state->nextSample) : NULL;
    *ioNumberDataPackets = packetCount;
    state->nextSample += packetCount;
    return noErr;
}

static OSStatus retained_converter_input_callback(
        AudioConverterRef converter,
        UInt32 *ioNumberDataPackets,
        AudioBufferList *ioData,
        AudioStreamPacketDescription **outDataPacketDescription,
        void *userData) {
    RetainedConverterInputState *state = expectedRetainedInputState;
    if(!state || userData != state || converter != state->converter ||
       !ioNumberDataPackets || !ioData || ioData->mNumberBuffers != 1) {
        if(state) state->callbackValid = 0;
        return kAudio_ParamError;
    }

    ++state->callbackCount;
    if(outDataPacketDescription) *outDataPacketDescription = NULL;
    if(state->callbackCount != 1) {
        *ioNumberDataPackets = 0;
        return noErr;
    }

    state->requestedPackets = *ioNumberDataPackets;
    ioData->mBuffers[0].mNumberChannels = 1;
    ioData->mBuffers[0].mDataByteSize = sizeof(state->samples);
    ioData->mBuffers[0].mData = state->samples;
    /* The input count is a minimum, not a capacity. Returning more lets the
     * converter retain the second packet for the following Fill call. */
    *ioNumberDataPackets = 2;
    return noErr;
}

typedef struct {
    AudioConverterRef converter;
    SInt16 samples[2];
    UInt32 callbackCount;
    OSStatus resetStatus;
    int callbackValid;
} ReentrantResetInputState;

static OSStatus reentrant_reset_input_callback(
        AudioConverterRef converter, UInt32 *ioNumberDataPackets,
        AudioBufferList *ioData,
        AudioStreamPacketDescription **outDataPacketDescription,
        void *inUserData) {
    ReentrantResetInputState *state = (ReentrantResetInputState *)inUserData;
    if(!state || converter != state->converter || !ioNumberDataPackets ||
       !ioData || ioData->mNumberBuffers < 1) {
        if(state) state->callbackValid = 0;
        if(ioNumberDataPackets) *ioNumberDataPackets = 0;
        return kAudio_ParamError;
    }

    ++state->callbackCount;
    if(outDataPacketDescription) *outDataPacketDescription = NULL;
    if(state->callbackCount != 1) {
        *ioNumberDataPackets = 0;
        return noErr;
    }

    ioData->mBuffers[0].mNumberChannels = 1;
    ioData->mBuffers[0].mDataByteSize = sizeof(state->samples);
    ioData->mBuffers[0].mData = state->samples;
    *ioNumberDataPackets = 2;
    state->resetStatus = AudioConverterReset(converter);
    return noErr;
}

static AudioStreamBasicDescription pcm_format(void) {
    AudioStreamBasicDescription format = {0};
    format.mSampleRate = 44100.0;
    format.mFormatID = kAudioFormatLinearPCM;
    format.mFormatFlags = kAudioFormatFlagIsSignedInteger |
        kAudioFormatFlagIsPacked;
    format.mBytesPerPacket = sizeof(SInt16);
    format.mFramesPerPacket = 1;
    format.mBytesPerFrame = sizeof(SInt16);
    format.mChannelsPerFrame = 1;
    format.mBitsPerChannel = 16;
    return format;
}

int main(void) {
    setvbuf(stdout, NULL, _IONBF, 0);
    int passed = 1;
    const AudioStreamBasicDescription format = pcm_format();

    /* Call through an unannotated type so the deliberate invalid-argument
     * regression does not itself produce a compile-time nonnull warning. */
    OSStatus (*newConverter)(const AudioStreamBasicDescription *,
        const AudioStreamBasicDescription *, AudioConverterRef *) =
        AudioConverterNew;

    AudioConverterRef invalidConverter =
        (AudioConverterRef)(uintptr_t)0x12345678;
    const OSStatus invalidStatus = newConverter(
        NULL, &format, &invalidConverter);
    const int invalidNewPassed = invalidStatus != noErr &&
        invalidConverter == NULL;
    passed &= invalidNewPassed;
    printf("audio-converter-invalid-new-clears-result: %s (%d)\n",
        invalidNewPassed ? "PASS" : "FAIL", (int)invalidStatus);

    AudioConverterRef converter = NULL;
    const OSStatus newStatus = newConverter(
        &format, &format, &converter);
    const int newPassed = newStatus == noErr && converter != NULL;
    passed &= newPassed;
    printf("audio-converter-new: %s (%d)\n",
        newPassed ? "PASS" : "FAIL", (int)newStatus);
    if(!newPassed) return 1;

    static const SInt16 input[kInputFrameCount] = {
        0, 1, -1, 1234, -2345, 8192,
        -8192, 16384, -16384, 32767, -32768, 42,
    };
    SInt16 output[kInputFrameCount] = {0};
    ConverterInputState state = {
        .converter = converter,
        .samples = input,
        .sampleCount = kInputFrameCount,
        .callbackValid = 1,
    };
    expectedInputState = &state;

    UInt32 outputFrameCount = kInputFrameCount;
    AudioBufferList outputData = {
        .mNumberBuffers = 1,
        .mBuffers = {{
            .mNumberChannels = 1,
            .mDataByteSize = sizeof(output),
            .mData = output,
        }},
    };
    const OSStatus fillStatus = AudioConverterFillComplexBuffer(
        converter, converter_input_callback, &state,
        &outputFrameCount, &outputData, NULL);
    expectedInputState = NULL;

    const int fillPassed = fillStatus == noErr &&
        state.callbackValid && state.callbackCount >= 2 &&
        state.nextSample == kInputFrameCount &&
        outputFrameCount == kInputFrameCount &&
        outputData.mNumberBuffers == 1 &&
        outputData.mBuffers[0].mNumberChannels == 1 &&
        outputData.mBuffers[0].mDataByteSize == sizeof(output) &&
        outputData.mBuffers[0].mData == output &&
        memcmp(input, output, sizeof(output)) == 0;
    passed &= fillPassed;
    printf("audio-converter-fill-guest-buffer-callback: %s "
           "(status=%d callbacks=%u input=%u output=%u bytes=%u)\n",
        fillPassed ? "PASS" : "FAIL", (int)fillStatus,
        (unsigned int)state.callbackCount,
        (unsigned int)state.nextSample,
        (unsigned int)outputFrameCount,
        (unsigned int)outputData.mBuffers[0].mDataByteSize);

    AudioConverterRef retainedConverter = NULL;
    const OSStatus retainedNewStatus = newConverter(
        &format, &format, &retainedConverter);
    RetainedConverterInputState retainedState = {
        .converter = retainedConverter,
        .samples = {123, -456},
        .callbackValid = 1,
    };
    SInt16 retainedOutput[2] = {0};
    OSStatus retainedFirstStatus = kAudio_ParamError;
    OSStatus retainedSecondStatus = kAudio_ParamError;
    if(retainedNewStatus == noErr && retainedConverter) {
        expectedRetainedInputState = &retainedState;
        for(UInt32 index = 0; index < 2; ++index) {
            UInt32 frameCount = 1;
            AudioBufferList outputList = {
                .mNumberBuffers = 1,
                .mBuffers = {{
                    .mNumberChannels = 1,
                    .mDataByteSize = sizeof(retainedOutput[index]),
                    .mData = &retainedOutput[index],
                }},
            };
            OSStatus status = AudioConverterFillComplexBuffer(
                retainedConverter, retained_converter_input_callback,
                &retainedState, &frameCount, &outputList, NULL);
            if(index == 0) retainedFirstStatus = status;
            else retainedSecondStatus = status;
            if(status != noErr || frameCount != 1 ||
               outputList.mBuffers[0].mDataByteSize != sizeof(SInt16)) {
                retainedState.callbackValid = 0;
            }
        }
        expectedRetainedInputState = NULL;
    }
    const int retainedPassed = retainedNewStatus == noErr &&
        retainedState.callbackValid && retainedState.requestedPackets == 1 &&
        retainedState.callbackCount == 1 &&
        retainedFirstStatus == noErr && retainedSecondStatus == noErr &&
        memcmp(retainedState.samples, retainedOutput,
            sizeof(retainedOutput)) == 0;
    passed &= retainedPassed;
    printf("audio-converter-retains-extra-input: %s "
           "(new=%d first=%d second=%d requested=%u callbacks=%u)\n",
        retainedPassed ? "PASS" : "FAIL", (int)retainedNewStatus,
        (int)retainedFirstStatus, (int)retainedSecondStatus,
        (unsigned int)retainedState.requestedPackets,
        (unsigned int)retainedState.callbackCount);
    if(retainedConverter) {
        const OSStatus retainedDisposeStatus =
            AudioConverterDispose(retainedConverter);
        passed &= retainedDisposeStatus == noErr;
    }

    OSStatus (*resetConverter)(AudioConverterRef) = AudioConverterReset;
    const OSStatus nullResetStatus = resetConverter(NULL);
    const OSStatus invalidResetStatus = resetConverter(
        (AudioConverterRef)(uintptr_t)0x12345678);
    const int invalidResetPassed = nullResetStatus != noErr &&
        invalidResetStatus != noErr;
    passed &= invalidResetPassed;
    printf("audio-converter-reset-invalid: %s (null=%d invalid=%d)\n",
        invalidResetPassed ? "PASS" : "FAIL",
        (int)nullResetStatus, (int)invalidResetStatus);

    AudioConverterRef resetTestConverter = NULL;
    const OSStatus resetNewStatus = newConverter(
        &format, &format, &resetTestConverter);
    RetainedConverterInputState resetRetainedState = {
        .converter = resetTestConverter,
        .samples = {321, -654},
        .callbackValid = 1,
    };
    SInt16 resetFirstSample = 0;
    SInt16 resetAfterSample = 0;
    UInt32 resetAfterFrames = 1;
    OSStatus resetFillBeforeStatus = kAudio_ParamError;
    OSStatus resetStatus = kAudio_ParamError;
    OSStatus resetFillAfterStatus = kAudio_ParamError;
    if(resetNewStatus == noErr && resetTestConverter) {
        expectedRetainedInputState = &resetRetainedState;
        UInt32 frameCount = 1;
        AudioBufferList firstList = {
            .mNumberBuffers = 1,
            .mBuffers = {{
                .mNumberChannels = 1,
                .mDataByteSize = sizeof(resetFirstSample),
                .mData = &resetFirstSample,
            }},
        };
        resetFillBeforeStatus = AudioConverterFillComplexBuffer(
            resetTestConverter, retained_converter_input_callback,
            &resetRetainedState, &frameCount, &firstList, NULL);
        if(resetFillBeforeStatus != noErr || frameCount != 1 ||
           resetFirstSample != resetRetainedState.samples[0]) {
            resetRetainedState.callbackValid = 0;
        }
        resetStatus = AudioConverterReset(resetTestConverter);
        AudioBufferList afterList = {
            .mNumberBuffers = 1,
            .mBuffers = {{
                .mNumberChannels = 1,
                .mDataByteSize = sizeof(resetAfterSample),
                .mData = &resetAfterSample,
            }},
        };
        resetFillAfterStatus = AudioConverterFillComplexBuffer(
            resetTestConverter, retained_converter_input_callback,
            &resetRetainedState, &resetAfterFrames, &afterList, NULL);
        expectedRetainedInputState = NULL;
    }
    const int resetFlushesPassed = resetNewStatus == noErr &&
        resetRetainedState.callbackValid &&
        resetFillBeforeStatus == noErr &&
        resetStatus == noErr &&
        resetFillAfterStatus == noErr &&
        resetRetainedState.callbackCount == 2 &&
        resetAfterFrames == 0;
    passed &= resetFlushesPassed;
    printf("audio-converter-reset-flushes-buffer: %s "
           "(new=%d before=%d reset=%d after=%d callbacks=%u afterFrames=%u)\n",
        resetFlushesPassed ? "PASS" : "FAIL",
        (int)resetNewStatus, (int)resetFillBeforeStatus,
        (int)resetStatus, (int)resetFillAfterStatus,
        (unsigned int)resetRetainedState.callbackCount,
        (unsigned int)resetAfterFrames);
    if(resetTestConverter) {
        const OSStatus resetDisposeStatus =
            AudioConverterDispose(resetTestConverter);
        const OSStatus disposedResetStatus =
            resetConverter(resetTestConverter);
        const int disposedResetPassed = resetDisposeStatus == noErr &&
            disposedResetStatus != noErr;
        passed &= disposedResetPassed;
        printf("audio-converter-reset-after-dispose: %s (dispose=%d reset=%d)\n",
            disposedResetPassed ? "PASS" : "FAIL",
            (int)resetDisposeStatus, (int)disposedResetStatus);
    }

    AudioConverterRef reentrantConverter = NULL;
    const OSStatus reentrantNewStatus = newConverter(
        &format, &format, &reentrantConverter);
    ReentrantResetInputState reentrantState = {
        .converter = reentrantConverter,
        .samples = {777, -888},
        .resetStatus = kAudio_ParamError,
        .callbackValid = 1,
    };
    SInt16 reentrantFirstSample = 0;
    SInt16 reentrantAfterSample = 0;
    UInt32 reentrantAfterFrames = 1;
    OSStatus reentrantFirstStatus = kAudio_ParamError;
    OSStatus reentrantAfterStatus = kAudio_ParamError;
    if(reentrantNewStatus == noErr && reentrantConverter) {
        UInt32 firstFrames = 1;
        AudioBufferList firstList = {
            .mNumberBuffers = 1,
            .mBuffers = {{
                .mNumberChannels = 1,
                .mDataByteSize = sizeof(reentrantFirstSample),
                .mData = &reentrantFirstSample,
            }},
        };
        reentrantFirstStatus = AudioConverterFillComplexBuffer(
            reentrantConverter, reentrant_reset_input_callback,
            &reentrantState, &firstFrames, &firstList, NULL);
        if(reentrantFirstStatus != noErr || firstFrames != 1 ||
           reentrantFirstSample != reentrantState.samples[0]) {
            reentrantState.callbackValid = 0;
        }
        AudioBufferList afterList = {
            .mNumberBuffers = 1,
            .mBuffers = {{
                .mNumberChannels = 1,
                .mDataByteSize = sizeof(reentrantAfterSample),
                .mData = &reentrantAfterSample,
            }},
        };
        reentrantAfterStatus = AudioConverterFillComplexBuffer(
            reentrantConverter, reentrant_reset_input_callback,
            &reentrantState, &reentrantAfterFrames, &afterList, NULL);
        const OSStatus reentrantDisposeStatus =
            AudioConverterDispose(reentrantConverter);
        passed &= reentrantDisposeStatus == noErr;
    }
    const int reentrantResetPassed = reentrantNewStatus == noErr &&
        reentrantState.callbackValid &&
        reentrantState.resetStatus == noErr &&
        reentrantFirstStatus == noErr &&
        reentrantAfterStatus == noErr &&
        reentrantState.callbackCount == 2 &&
        reentrantAfterFrames == 0;
    passed &= reentrantResetPassed;
    printf("audio-converter-reset-reentrant: %s "
           "(new=%d first=%d reset=%d after=%d callbacks=%u afterFrames=%u)\n",
        reentrantResetPassed ? "PASS" : "FAIL",
        (int)reentrantNewStatus, (int)reentrantFirstStatus,
        (int)reentrantState.resetStatus, (int)reentrantAfterStatus,
        (unsigned int)reentrantState.callbackCount,
        (unsigned int)reentrantAfterFrames);

    const OSStatus disposeStatus = AudioConverterDispose(converter);
    const int disposePassed = disposeStatus == noErr;
    passed &= disposePassed;
    printf("audio-converter-dispose: %s (%d)\n",
        disposePassed ? "PASS" : "FAIL", (int)disposeStatus);

    /* AudioConverterConvertBuffer tests (direct PCM conversion + error paths). */
    OSStatus (*convertBuffer)(AudioConverterRef, UInt32, const void *,
        UInt32 *, void *) = AudioConverterConvertBuffer;
    const SInt16 directInput[4] = { 1234, -5678, 32767, -32768 };
    SInt16 directOutput[4] = { 0, 0, 0, 0 };
    UInt32 directOutputSize = sizeof(directOutput);
    const OSStatus invalidConvertStatus = convertBuffer(
        invalidConverter, sizeof(directInput), directInput,
        &directOutputSize, directOutput);
    AudioConverterRef directConverter = NULL;
    const OSStatus directNewStatus = AudioConverterNew(
        &format, &format, &directConverter);
    OSStatus directConvertStatus = kAudio_ParamError;
    OSStatus directNullSizeStatus = noErr;
    OSStatus directTooSmallStatus = noErr;
    SInt16 sentinelOutput[2] = { 0x1111, 0x2222 };
    UInt32 smallSize = sizeof(SInt16);
    if(directNewStatus == noErr && directConverter) {
        directNullSizeStatus = convertBuffer(
            directConverter, sizeof(directInput), directInput, NULL,
            directOutput);
        directOutputSize = sizeof(directOutput);
        directConvertStatus = convertBuffer(
            directConverter, sizeof(directInput), directInput,
            &directOutputSize, directOutput);
        directTooSmallStatus = convertBuffer(
            directConverter, sizeof(directInput), directInput,
            &smallSize, sentinelOutput);
        passed &= AudioConverterDispose(directConverter) == noErr;
    }
    const int directConvertPassed =
        invalidConvertStatus == kAudio_ParamError &&
        directNewStatus == noErr &&
        directNullSizeStatus == kAudio_ParamError &&
        directConvertStatus == noErr &&
        directOutputSize == sizeof(directInput) &&
        memcmp(directOutput, directInput, sizeof(directInput)) == 0 &&
        directTooSmallStatus != noErr &&
        sentinelOutput[1] == 0x2222;
    passed &= directConvertPassed;
    printf("audio-converter-convert-buffer: %s "
           "(invalid=%d new=%d nullSize=%d status=%d outSize=%u tooSmall=%d)\n",
        directConvertPassed ? "PASS" : "FAIL",
        (int)invalidConvertStatus, (int)directNewStatus,
        (int)directNullSizeStatus, (int)directConvertStatus,
        (unsigned int)directOutputSize, (int)directTooSmallStatus);

    /* AudioConverterGetProperty / AudioConverterSetProperty tests. */
    AudioStreamBasicDescription halfRateFormat = format;
    halfRateFormat.mSampleRate = 22050.0;
    AudioConverterRef propConverter = NULL;
    const OSStatus propNewStatus = AudioConverterNew(
        &format, &halfRateFormat, &propConverter);
    UInt32 maxOutputPacketSize = 0;
    UInt32 maxOutputPacketSizeBytes = sizeof(maxOutputPacketSize);
    OSStatus maxOutputPacketStatus = kAudio_ParamError;
    UInt32 calcInputSize = 64;
    UInt32 calcInputBytes = sizeof(calcInputSize);
    OSStatus calcInputStatus = kAudio_ParamError;
    UInt32 srcQuality = kAudioConverterQuality_High;
    OSStatus setQualityStatus = kAudio_ParamError;
    UInt32 readQuality = 0;
    UInt32 readQualityBytes = sizeof(readQuality);
    OSStatus getQualityStatus = kAudio_ParamError;
    AudioStreamBasicDescription currentOutASBD = {0};
    UInt32 currentOutASBDBytes = sizeof(currentOutASBD);
    OSStatus getOutASBDStatus = kAudio_ParamError;
    UInt32 unsupportedSize = 4;
    UInt32 unsupportedValue = 0;
    OSStatus unsupportedGetStatus = noErr;
    OSStatus unsupportedSetStatus = noErr;
    if(propNewStatus == noErr && propConverter) {
        maxOutputPacketStatus = AudioConverterGetProperty(
            propConverter, kAudioConverterPropertyMaximumOutputPacketSize,
            &maxOutputPacketSizeBytes, &maxOutputPacketSize);
        calcInputStatus = AudioConverterGetProperty(
            propConverter, kAudioConverterPropertyCalculateInputBufferSize,
            &calcInputBytes, &calcInputSize);
        setQualityStatus = AudioConverterSetProperty(
            propConverter, kAudioConverterSampleRateConverterQuality,
            sizeof(srcQuality), &srcQuality);
        getQualityStatus = AudioConverterGetProperty(
            propConverter, kAudioConverterSampleRateConverterQuality,
            &readQualityBytes, &readQuality);
        getOutASBDStatus = AudioConverterGetProperty(
            propConverter, kAudioConverterCurrentOutputStreamDescription,
            &currentOutASBDBytes, &currentOutASBD);
        unsupportedGetStatus = AudioConverterGetProperty(
            propConverter, kAudioConverterPropertySettings,
            &unsupportedSize, &unsupportedValue);
        unsupportedSetStatus = AudioConverterSetProperty(
            propConverter, kAudioConverterPropertySettings,
            sizeof(unsupportedValue), &unsupportedValue);
        passed &= AudioConverterDispose(propConverter) == noErr;
    }
    const int converterPropsPassed =
        propNewStatus == noErr &&
        maxOutputPacketStatus == noErr &&
        maxOutputPacketSizeBytes == sizeof(UInt32) &&
        maxOutputPacketSize == sizeof(SInt16) &&
        calcInputStatus == noErr &&
        calcInputBytes == sizeof(UInt32) &&
        calcInputSize >= 128 &&
        setQualityStatus == noErr &&
        getQualityStatus == noErr &&
        readQuality == kAudioConverterQuality_High &&
        getOutASBDStatus == noErr &&
        currentOutASBDBytes == sizeof(AudioStreamBasicDescription) &&
        currentOutASBD.mFormatID == kAudioFormatLinearPCM &&
        currentOutASBD.mSampleRate == 22050.0 &&
        unsupportedGetStatus == kAudioConverterErr_PropertyNotSupported &&
        unsupportedSetStatus == kAudioConverterErr_PropertyNotSupported;
    passed &= converterPropsPassed;
    printf("audio-converter-properties: %s "
           "(xops=%d/%u cibs=%d/%u srcq=%d/%d/0x%x acod=%d unsup=%d/%d)\n",
        converterPropsPassed ? "PASS" : "FAIL",
        (int)maxOutputPacketStatus, (unsigned int)maxOutputPacketSize,
        (int)calcInputStatus, (unsigned int)calcInputSize,
        (int)setQualityStatus, (int)getQualityStatus,
        (unsigned int)readQuality, (int)getOutASBDStatus,
        (int)unsupportedGetStatus, (int)unsupportedSetStatus);

    /* AudioFormatGetPropertyInfo / AudioFormatGetProperty tests. */
    UInt32 aacFormatID = kAudioFormatMPEG4AAC;
    UInt32 decodersSize = 0;
    const OSStatus decodersInfoStatus = AudioFormatGetPropertyInfo(
        kAudioFormatProperty_Decoders, sizeof(aacFormatID), &aacFormatID,
        &decodersSize);
    AudioClassDescription decoders[16];
    memset(decoders, 0, sizeof(decoders));
    UInt32 decodersOutSize = decodersSize <= sizeof(decoders)
        ? decodersSize : (UInt32)sizeof(decoders);
    const OSStatus decodersGetStatus = AudioFormatGetProperty(
        kAudioFormatProperty_Decoders, sizeof(aacFormatID), &aacFormatID,
        &decodersOutSize, decoders);
    int foundAACDecoder = 0;
    const UInt32 decoderCount =
        (decodersGetStatus == noErr && decodersOutSize <= sizeof(decoders))
            ? (decodersOutSize / sizeof(AudioClassDescription)) : 0;
    for(UInt32 i = 0; i < decoderCount; ++i) {
        if(decoders[i].mType == kAudioDecoderComponentType &&
           decoders[i].mSubType == kAudioFormatMPEG4AAC) {
            foundAACDecoder = 1;
        }
    }

    UInt32 vbr = 99;
    UInt32 vbrSize = sizeof(vbr);
    const OSStatus vbrStatus = AudioFormatGetProperty(
        kAudioFormatProperty_FormatIsVBR, sizeof(format), &format,
        &vbrSize, &vbr);

    AudioStreamBasicDescription infoASBD = {0};
    infoASBD.mFormatID = kAudioFormatLinearPCM;
    infoASBD.mSampleRate = 44100.0;
    infoASBD.mChannelsPerFrame = 2;
    infoASBD.mBitsPerChannel = 16;
    infoASBD.mFormatFlags = kAudioFormatFlagIsSignedInteger |
        kAudioFormatFlagIsPacked;
    UInt32 infoASBDSize = sizeof(infoASBD);
    const OSStatus fmtInfoStatus = AudioFormatGetProperty(
        kAudioFormatProperty_FormatInfo, 0, NULL, &infoASBDSize, &infoASBD);

    AudioChannelLayout stereoLayout = {0};
    stereoLayout.mChannelLayoutTag = kAudioChannelLayoutTag_Stereo;
    const OSStatus validateLayoutStatus = AudioFormatGetProperty(
        kAudioFormatProperty_ValidateChannelLayout, sizeof(stereoLayout),
        &stereoLayout, NULL, NULL);

    UInt32 unsupportedFormatInfoSize = 0;
    const OSStatus unsupportedFormatInfoStatus = AudioFormatGetPropertyInfo(
        kAudioFormatProperty_FormatName, sizeof(format), &format,
        &unsupportedFormatInfoSize);

    const int audioFormatPropsPassed =
        decodersInfoStatus == noErr &&
        decodersSize >= sizeof(AudioClassDescription) &&
        (decodersSize % sizeof(AudioClassDescription)) == 0 &&
        decodersGetStatus == noErr &&
        foundAACDecoder &&
        vbrStatus == noErr &&
        vbrSize == sizeof(UInt32) &&
        vbr == 0 &&
        fmtInfoStatus == noErr &&
        infoASBD.mBytesPerFrame == 4 &&
        infoASBD.mBytesPerPacket == 4 &&
        validateLayoutStatus == noErr &&
        unsupportedFormatInfoStatus == kAudioFormatUnsupportedPropertyError;
    passed &= audioFormatPropsPassed;
    printf("audio-format-properties: %s "
           "(decInfo=%d/%u decGet=%d found=%d vbr=%d/%u fmti=%d/%u vacl=%d unsup=%d)\n",
        audioFormatPropsPassed ? "PASS" : "FAIL",
        (int)decodersInfoStatus, (unsigned int)decodersSize,
        (int)decodersGetStatus, foundAACDecoder,
        (int)vbrStatus, (unsigned int)vbr,
        (int)fmtInfoStatus, (unsigned int)infoASBD.mBytesPerFrame,
        (int)validateLayoutStatus, (int)unsupportedFormatInfoStatus);

    return !passed;
}
