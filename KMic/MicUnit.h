#pragma once
#include <AudioToolbox/AudioToolbox.h>
#include <stdbool.h>
#include <stdint.h>

// Apple's own audio unit for the microphone, used directly: it hands over sound in the smallest pieces the iPhone offers.

typedef struct KMMic KMMic;

KMMic *_Nonnull KMMicCreate(void);

/// Starts. `voice` turns on Apple's voice processing, which iPhone Mic Mode needs. The audio session must be active.
OSStatus KMMicStart(KMMic *_Nonnull mic, bool voice);
void KMMicStop(KMMic *_Nonnull mic);

/// Waits until something new has been captured. False if nothing came in that time.
bool KMMicWait(KMMic *_Nonnull mic, int32_t milliseconds);

/// See KMRingRead. `age` is how long ago the newest of these samples was captured, in microseconds.
bool KMMicRead(KMMic *_Nonnull mic, int16_t *_Nonnull samples, int32_t count, uint64_t *_Nonnull position, uint32_t *_Nonnull age);

/// How many samples the iPhone hands over at a time.
int32_t KMMicBlock(KMMic *_Nonnull mic);
