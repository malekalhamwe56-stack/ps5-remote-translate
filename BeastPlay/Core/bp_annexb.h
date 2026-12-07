// SPDX-License-Identifier: LicenseRef-AGPL-3.0-only-OpenSSL
// The console sends H.264/HEVC as Annex-B; VideoToolbox wants length-prefixed NAL units.
#ifndef BP_ANNEXB_H
#define BP_ANNEXB_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

typedef struct {
	const uint8_t *data; // first byte after the start code
	size_t size;
} BPNal;

typedef enum {
	BP_NAL_OTHER = 0, // picture data and anything else the decoder should see
	BP_NAL_VPS = 1,
	BP_NAL_SPS = 2,
	BP_NAL_PPS = 3,
	BP_NAL_AUD = 4
} BPNalKind;

/// Iterates NAL units. Start with *pos = 0. Returns false when there are no more.
bool bp_annexb_next(const uint8_t *buf, size_t size, size_t *pos, BPNal *out);
BPNalKind bp_nal_kind(const BPNal *nal, bool hevc);
/// Copies picture NAL units as 4-byte big-endian length + payload, skipping parameter
/// sets and delimiters. Returns the bytes written; 0 if there is nothing or `cap` is too small.
size_t bp_annexb_to_avcc(const uint8_t *buf, size_t size, bool hevc, uint8_t *out, size_t cap);

#endif
