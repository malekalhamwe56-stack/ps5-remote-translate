// SPDX-License-Identifier: LicenseRef-AGPL-3.0-only-OpenSSL
#include "bp_annexb.h"

#include <string.h>

// Index of the next 00 00 01 at or after `from`, or `size` if none.
static size_t find_start_code(const uint8_t *buf, size_t size, size_t from)
{
	for(size_t i = from; i + 3 <= size; i++)
	{
		if(buf[i] == 0 && buf[i + 1] == 0 && buf[i + 2] == 1)
			return i;
	}
	return size;
}

bool bp_annexb_next(const uint8_t *buf, size_t size, size_t *pos, BPNal *out)
{
	while(*pos < size)
	{
		size_t start = find_start_code(buf, size, *pos);
		if(start == size)
			break;
		start += 3;
		size_t next = find_start_code(buf, size, start);
		size_t end = next;
		// Zero bytes before a start code (4-byte form, trailing_zero_8bits) are not payload.
		while(end > start && buf[end - 1] == 0)
			end--;
		*pos = next;
		if(end > start)
		{
			out->data = buf + start;
			out->size = end - start;
			return true;
		}
	}
	*pos = size;
	return false;
}

BPNalKind bp_nal_kind(const BPNal *nal, bool hevc)
{
	if(!nal->size)
		return BP_NAL_OTHER;
	if(hevc)
	{
		switch((nal->data[0] >> 1) & 0x3f)
		{
			case 32: return BP_NAL_VPS;
			case 33: return BP_NAL_SPS;
			case 34: return BP_NAL_PPS;
			case 35: return BP_NAL_AUD;
			default: return BP_NAL_OTHER;
		}
	}
	switch(nal->data[0] & 0x1f)
	{
		case 7: return BP_NAL_SPS;
		case 8: return BP_NAL_PPS;
		case 9: return BP_NAL_AUD;
		default: return BP_NAL_OTHER;
	}
}

size_t bp_annexb_to_avcc(const uint8_t *buf, size_t size, bool hevc, uint8_t *out, size_t cap)
{
	size_t pos = 0;
	size_t written = 0;
	BPNal nal;
	while(bp_annexb_next(buf, size, &pos, &nal))
	{
		if(bp_nal_kind(&nal, hevc) != BP_NAL_OTHER)
			continue;
		if(nal.size > UINT32_MAX || cap - written < 4 || cap - written - 4 < nal.size)
			return 0;
		uint32_t n = (uint32_t)nal.size;
		out[written++] = (uint8_t)(n >> 24);
		out[written++] = (uint8_t)(n >> 16);
		out[written++] = (uint8_t)(n >> 8);
		out[written++] = (uint8_t)n;
		memcpy(out + written, nal.data, nal.size);
		written += nal.size;
	}
	return written;
}
