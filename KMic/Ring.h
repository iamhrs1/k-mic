#pragma once
#include <stdbool.h>
#include <stdint.h>

// Sound on its way from the microphone's callback to the sending thread. One writer, one reader, no locks:
// the callback must never wait for anything.

typedef struct KMRing KMRing;

KMRing *_Nonnull KMRingCreate(void);
void KMRingDestroy(KMRing *_Nonnull ring);

/// For the callback. `newestAt` is when the last of these samples was captured, in host time.
void KMRingWrite(KMRing *_Nonnull ring, const int16_t *_Nonnull samples, int32_t count, uint64_t newestAt);

/// Takes `count` samples if that many are there. `position` is the number of the first one since the ring was made.
/// `newestAt` is when the last one taken was captured. If far too much is waiting, the oldest part is skipped.
bool KMRingRead(KMRing *_Nonnull ring, int16_t *_Nonnull samples, int32_t count, uint64_t *_Nonnull position, uint64_t *_Nonnull newestAt);

uint64_t KMHostTicks(double seconds);
double KMHostSeconds(uint64_t ticks);
