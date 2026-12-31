#include "Ring.h"
#include <mach/mach_time.h>
#include <stdatomic.h>
#include <stdlib.h>

enum { Size = 1 << 15, Mask = Size - 1, Rate = 48000, MostWaiting = Rate / 10 };    // 0.68 s of room, 0.1 s used at most

struct KMRing {
    int16_t samples[Size];
    _Atomic uint64_t written;       // how many samples have ever been written
    _Atomic uint64_t newestAt;
    uint64_t read;                  // belongs to the reader
};

KMRing *KMRingCreate(void) { return calloc(1, sizeof(KMRing)); }
void KMRingDestroy(KMRing *ring) { free(ring); }

void KMRingWrite(KMRing *ring, const int16_t *samples, int32_t count, uint64_t newestAt) {
    uint64_t at = atomic_load_explicit(&ring->written, memory_order_relaxed);
    for (int32_t i = 0; i < count; i++) ring->samples[(at + i) & Mask] = samples[i];
    atomic_store_explicit(&ring->newestAt, newestAt, memory_order_relaxed);
    atomic_store_explicit(&ring->written, at + count, memory_order_release);
}

bool KMRingRead(KMRing *ring, int16_t *samples, int32_t count, uint64_t *position, uint64_t *newestAt) {
    uint64_t written = atomic_load_explicit(&ring->written, memory_order_acquire);
    uint64_t newest = atomic_load_explicit(&ring->newestAt, memory_order_relaxed);
    if (written - ring->read > MostWaiting) ring->read = written - count;       // the app was held up: old sound is no use
    if (written - ring->read < (uint64_t)count) return false;
    for (int32_t i = 0; i < count; i++) samples[i] = ring->samples[(ring->read + i) & Mask];
    *position = ring->read;
    ring->read += count;
    *newestAt = newest - KMHostTicks((double)(written - ring->read) / Rate);
    return true;
}

static double SecondsPerTick(void) {
    mach_timebase_info_data_t base;
    mach_timebase_info(&base);
    return (double)base.numer / base.denom / 1e9;
}

uint64_t KMHostTicks(double seconds) { return (uint64_t)(seconds / SecondsPerTick()); }
double KMHostSeconds(uint64_t ticks) { return (double)ticks * SecondsPerTick(); }
