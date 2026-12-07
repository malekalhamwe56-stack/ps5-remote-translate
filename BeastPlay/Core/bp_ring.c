// SPDX-License-Identifier: LicenseRef-AGPL-3.0-only-OpenSSL
#include "bp_ring.h"

#include <stdatomic.h>
#include <stdlib.h>

struct BPRing {
	size_t capacity;
	atomic_size_t head; // total samples written
	atomic_size_t tail; // total samples read
	int16_t data[];
};

BPRing *bp_ring_create(size_t capacity)
{
	if(!capacity)
		return NULL;
	BPRing *ring = calloc(1, sizeof(BPRing) + capacity * sizeof(int16_t));
	if(!ring)
		return NULL;
	ring->capacity = capacity;
	atomic_init(&ring->head, 0);
	atomic_init(&ring->tail, 0);
	return ring;
}

void bp_ring_free(BPRing *ring)
{
	free(ring);
}

size_t bp_ring_write(BPRing *ring, const int16_t *samples, size_t count)
{
	size_t head = atomic_load_explicit(&ring->head, memory_order_relaxed);
	size_t tail = atomic_load_explicit(&ring->tail, memory_order_acquire);
	size_t space = ring->capacity - (head - tail);
	if(count > space)
		count = space;
	for(size_t i = 0; i < count; i++)
		ring->data[(head + i) % ring->capacity] = samples[i];
	atomic_store_explicit(&ring->head, head + count, memory_order_release);
	return count;
}

size_t bp_ring_read(BPRing *ring, int16_t *out, size_t count)
{
	size_t tail = atomic_load_explicit(&ring->tail, memory_order_relaxed);
	size_t head = atomic_load_explicit(&ring->head, memory_order_acquire);
	if(count > head - tail)
		count = head - tail;
	for(size_t i = 0; i < count; i++)
		out[i] = ring->data[(tail + i) % ring->capacity];
	atomic_store_explicit(&ring->tail, tail + count, memory_order_release);
	return count;
}

void bp_ring_skip(BPRing *ring, size_t count)
{
	size_t tail = atomic_load_explicit(&ring->tail, memory_order_relaxed);
	size_t head = atomic_load_explicit(&ring->head, memory_order_acquire);
	if(count > head - tail)
		count = head - tail;
	atomic_store_explicit(&ring->tail, tail + count, memory_order_release);
}

size_t bp_ring_available(const BPRing *ring)
{
	size_t head = atomic_load_explicit(&((BPRing *)ring)->head, memory_order_acquire);
	size_t tail = atomic_load_explicit(&((BPRing *)ring)->tail, memory_order_acquire);
	return head - tail;
}
