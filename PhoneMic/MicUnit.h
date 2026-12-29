#pragma once
#include <AudioToolbox/AudioToolbox.h>
#include <stdbool.h>
#include <stdint.h>

// Apple's own audio unit for the microphone, used directly: it hands over sound in the smallest pieces the iPhone offers.

typedef struct PMMic PMMic;

PMMic *_Nonnull PMMicCreate(void);

/// Starts. `voice` turns on Apple's voice processing, which iPhone Mic Mode needs. The audio session must be active.
OSStatus PMMicStart(PMMic *_Nonnull mic, bool voice);
void PMMicStop(PMMic *_Nonnull mic);

/// Waits until something new has been captured. False if nothing came in that time.
bool PMMicWait(PMMic *_Nonnull mic, int32_t milliseconds);

/// See PMRingRead. `age` is how long ago the newest of these samples was captured, in microseconds.
bool PMMicRead(PMMic *_Nonnull mic, int16_t *_Nonnull samples, int32_t count, uint64_t *_Nonnull position, uint32_t *_Nonnull age);

/// How many samples the iPhone hands over at a time.
int32_t PMMicBlock(PMMic *_Nonnull mic);
