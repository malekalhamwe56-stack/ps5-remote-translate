// SPDX-License-Identifier: LicenseRef-AGPL-3.0-only-OpenSSL
// Rewrites a real Annex-B stream through our parser; tests/run.sh checks it still decodes identically.
#include "bp_annexb.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

int main(int argc, char **argv)
{
	if(argc != 4)
		return 2;
	bool hevc = !strcmp(argv[1], "hevc");
	FILE *in = fopen(argv[2], "rb");
	FILE *out = fopen(argv[3], "wb");
	if(!in || !out)
		return 2;
	fseek(in, 0, SEEK_END);
	size_t size = (size_t)ftell(in);
	fseek(in, 0, SEEK_SET);
	uint8_t *buf = malloc(size), *avcc = malloc(size * 2);
	if(!buf || !avcc || fread(buf, 1, size, in) != size)
		return 2;
	const uint8_t start[4] = { 0, 0, 0, 1 };
	size_t pos = 0;
	BPNal nal;
	while(bp_annexb_next(buf, size, &pos, &nal))
	{
		BPNalKind kind = bp_nal_kind(&nal, hevc);
		if(kind == BP_NAL_VPS || kind == BP_NAL_SPS || kind == BP_NAL_PPS)
		{
			fwrite(start, 1, 4, out);
			fwrite(nal.data, 1, nal.size, out);
		}
	}
	size_t len = bp_annexb_to_avcc(buf, size, hevc, avcc, size * 2);
	if(!len)
		return 1;
	for(size_t i = 0; i + 4 <= len;)
	{
		size_t n = ((size_t)avcc[i] << 24) | ((size_t)avcc[i + 1] << 16) | ((size_t)avcc[i + 2] << 8) | avcc[i + 3];
		i += 4;
		if(n > len - i)
			return 1;
		fwrite(start, 1, 4, out);
		fwrite(avcc + i, 1, n, out);
		i += n;
	}
	fclose(in);
	fclose(out);
	free(buf);
	free(avcc);
	return 0;
}
