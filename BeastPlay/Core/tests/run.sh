#!/bin/sh
# SPDX-License-Identifier: LicenseRef-AGPL-3.0-only-OpenSSL
# Usage: tests/run.sh /path/to/chiaki-ng   (Linux; needs the chiaki build dependencies and ffmpeg)
set -eu
CORE=$(cd "$(dirname "$0")/.." && pwd)
CHIAKI=$(cd "$1" && pwd)
BUILD=$(mktemp -d)
trap 'rm -rf "$BUILD"' EXIT

cmake -S "$CORE" -B "$BUILD/cmake" -DCMAKE_BUILD_TYPE=Release -DCHIAKI_SOURCE_DIR="$CHIAKI" \
	-DBP_BUILD_TESTS=ON -DBP_FETCH_DEPS=OFF >/dev/null
cmake --build "$BUILD/cmake" -j >/dev/null
"$BUILD/cmake/test_core"

# Parser, ring and round trip again with memory and undefined-behaviour checks.
cc -g -fsanitize=address,undefined -fno-sanitize-recover=all -I"$CORE" \
	"$CORE/tests/roundtrip.c" "$CORE/bp_annexb.c" -o "$BUILD/roundtrip"
for codec in h264 hevc; do
	lib=libx264; quiet=""
	if [ "$codec" = hevc ]; then lib=libx265; quiet="-x265-params log-level=error"; fi
	ffmpeg -v error -f lavfi -i testsrc2=size=640x360:rate=30 -frames:v 60 -pix_fmt yuv420p \
		-c:v $lib $quiet -f $codec "$BUILD/in.$codec"
	"$BUILD/roundtrip" $codec "$BUILD/in.$codec" "$BUILD/out.$codec"
	ffmpeg -v error -i "$BUILD/in.$codec" -f framemd5 "$BUILD/in.md5" -y
	ffmpeg -v error -i "$BUILD/out.$codec" -f framemd5 "$BUILD/out.md5" -y
	grep -v '^#' "$BUILD/in.md5" | awk -F, '{print $NF}' > "$BUILD/in.sums"
	grep -v '^#' "$BUILD/out.md5" | awk -F, '{print $NF}' > "$BUILD/out.sums"
	test "$(wc -l < "$BUILD/in.sums")" -eq 60
	cmp "$BUILD/in.sums" "$BUILD/out.sums"
	echo "PASS $codec: 60 decoded frames identical after parsing"
done
