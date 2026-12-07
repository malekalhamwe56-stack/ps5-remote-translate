// SPDX-License-Identifier: LicenseRef-AGPL-3.0-only-OpenSSL
// Lock-free ring for one writer (network thread) and one reader (audio thread).
#ifndef BP_RING_H
#define BP_RING_H

#include <stddef.h>
#include <stdint.h>

typedef struct BPRing BPRing;

BPRing *bp_ring_create(size_t capacity);
void bp_ring_free(BPRing *ring);
/// Writer side. Returns how many samples fitted.
size_t bp_ring_write(BPRing *ring, const int16_t *samples, size_t count);
/// Reader side. Returns how many samples were copied.
size_t bp_ring_read(BPRing *ring, int16_t *out, size_t count);
/// Reader side. Discards the oldest samples to bound latency.
void bp_ring_skip(BPRing *ring, size_t count);
size_t bp_ring_available(const BPRing *ring);

#endif
