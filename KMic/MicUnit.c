#include "MicUnit.h"
#include "Ring.h"
#include <dispatch/dispatch.h>
#include <mach/mach_time.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

enum { Rate = 48000, MostFrames = 8192 };

struct KMMic {
    AudioUnit unit;
    KMRing *ring;
    dispatch_semaphore_t arrived;
    _Atomic int32_t block;
    int16_t samples[MostFrames];
};

// Runs on the system's sound thread: no memory, no locks, no Swift.
static OSStatus Captured(void *context, AudioUnitRenderActionFlags *flags, const AudioTimeStamp *time, UInt32 bus, UInt32 frames, AudioBufferList *unused) {
    KMMic *mic = context;
    if (frames > MostFrames) return kAudioUnitErr_TooManyFramesToProcess;
    AudioBufferList list;
    list.mNumberBuffers = 1;
    list.mBuffers[0].mNumberChannels = 1;
    list.mBuffers[0].mDataByteSize = frames * sizeof(int16_t);
    list.mBuffers[0].mData = mic->samples;
    OSStatus status = AudioUnitRender(mic->unit, flags, time, 1, frames, &list);
    if (status != noErr) return status;
    uint64_t start = (time->mFlags & kAudioTimeStampHostTimeValid) ? time->mHostTime : mach_absolute_time() - KMHostTicks((double)frames / Rate);
    KMRingWrite(mic->ring, mic->samples, (int32_t)frames, start + KMHostTicks((double)frames / Rate));
    atomic_store_explicit(&mic->block, (int32_t)frames, memory_order_relaxed);
    dispatch_semaphore_signal(mic->arrived);
    return noErr;
}

// Voice processing wants an output as well. It only ever gets silence.
static OSStatus Silence(void *context, AudioUnitRenderActionFlags *flags, const AudioTimeStamp *time, UInt32 bus, UInt32 frames, AudioBufferList *list) {
    for (UInt32 i = 0; i < list->mNumberBuffers; i++) memset(list->mBuffers[i].mData, 0, list->mBuffers[i].mDataByteSize);
    *flags |= kAudioUnitRenderAction_OutputIsSilence;
    return noErr;
}

KMMic *KMMicCreate(void) {
    KMMic *mic = calloc(1, sizeof(KMMic));
    mic->ring = KMRingCreate();
    mic->arrived = dispatch_semaphore_create(0);
    return mic;
}

static OSStatus Prepare(KMMic *mic, bool voice) {
    AudioComponentDescription kind = {
        .componentType = kAudioUnitType_Output,
        .componentSubType = voice ? kAudioUnitSubType_VoiceProcessingIO : kAudioUnitSubType_RemoteIO,
        .componentManufacturer = kAudioUnitManufacturer_Apple
    };
    AudioComponent component = AudioComponentFindNext(NULL, &kind);
    if (component == NULL) return kAudioUnitErr_FailedInitialization;
    OSStatus status = AudioComponentInstanceNew(component, &mic->unit);
    if (status != noErr) { mic->unit = NULL; return status; }

    const UInt32 on = 1, output = voice ? 1 : 0;
    status = AudioUnitSetProperty(mic->unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, &on, sizeof on);
    if (status != noErr) return status;
    status = AudioUnitSetProperty(mic->unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0, &output, sizeof output);
    if (status != noErr) return status;

    AudioStreamBasicDescription format = {
        .mSampleRate = Rate, .mFormatID = kAudioFormatLinearPCM, .mFormatFlags = kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
        .mBytesPerPacket = 2, .mFramesPerPacket = 1, .mBytesPerFrame = 2, .mChannelsPerFrame = 1, .mBitsPerChannel = 16
    };
    status = AudioUnitSetProperty(mic->unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1, &format, sizeof format);
    if (status != noErr) return status;

    AURenderCallbackStruct captured = { .inputProc = Captured, .inputProcRefCon = mic };
    status = AudioUnitSetProperty(mic->unit, kAudioOutputUnitProperty_SetInputCallback, kAudioUnitScope_Global, 1, &captured, sizeof captured);
    if (status != noErr) return status;

    if (voice) {
        status = AudioUnitSetProperty(mic->unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &format, sizeof format);
        if (status != noErr) return status;
        AURenderCallbackStruct silence = { .inputProc = Silence, .inputProcRefCon = mic };
        status = AudioUnitSetProperty(mic->unit, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &silence, sizeof silence);
        if (status != noErr) return status;
        // Other apps on the iPhone should not get quieter. Not essential, so a refusal doesn't matter.
        AUVoiceIOOtherAudioDuckingConfiguration ducking = { .mEnableAdvancedDucking = false, .mDuckingLevel = kAUVoiceIOOtherAudioDuckingLevelMin };
        AudioUnitSetProperty(mic->unit, kAUVoiceIOProperty_OtherAudioDuckingConfiguration, kAudioUnitScope_Global, 0, &ducking, sizeof ducking);
    }

    // Voice processing sometimes refuses at first, for example just after another app has used it.
    for (int i = 0; ; i++) {
        status = AudioUnitInitialize(mic->unit);
        if (status == noErr || i == 4) break;
        usleep(100000);
    }
    if (status != noErr) return status;
    return AudioOutputUnitStart(mic->unit);
}

OSStatus KMMicStart(KMMic *mic, bool voice) {
    KMMicStop(mic);
    OSStatus status = Prepare(mic, voice);
    if (status != noErr) KMMicStop(mic);
    return status;
}

void KMMicStop(KMMic *mic) {
    if (mic->unit == NULL) return;
    AudioOutputUnitStop(mic->unit);
    AudioUnitUninitialize(mic->unit);
    AudioComponentInstanceDispose(mic->unit);
    mic->unit = NULL;
}

bool KMMicWait(KMMic *mic, int32_t milliseconds) {
    return dispatch_semaphore_wait(mic->arrived, dispatch_time(DISPATCH_TIME_NOW, (int64_t)milliseconds * 1000000)) == 0;
}

bool KMMicRead(KMMic *mic, int16_t *samples, int32_t count, uint64_t *position, uint32_t *age) {
    uint64_t newestAt;
    if (!KMRingRead(mic->ring, samples, count, position, &newestAt)) return false;
    uint64_t now = mach_absolute_time();
    *age = now > newestAt ? (uint32_t)(KMHostSeconds(now - newestAt) * 1e6) : 0;
    return true;
}

int32_t KMMicBlock(KMMic *mic) { return atomic_load_explicit(&mic->block, memory_order_relaxed); }
