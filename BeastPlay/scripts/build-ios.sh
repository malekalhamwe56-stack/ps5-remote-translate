#!/bin/bash
# SPDX-License-Identifier: LicenseRef-AGPL-3.0-only-OpenSSL
# Builds every native library for iPhone (arm64) from source into build/ios.
# Needs macOS with Xcode, plus: cmake ninja pkg-config protoc python3.
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
SRC="$ROOT/build/src"
OUT="$ROOT/build/ios"
WORK="$ROOT/build/work"
IOS_MIN=18.0
JOBS=$(sysctl -n hw.ncpu)

CHIAKI_COMMIT=43728af2e639fecb8a7af1cd68c29820a40de973
OPENSSL_TAG=openssl-3.5.10
OPUS_TAG=v1.5.2
LIBEVENT_TAG=release-2.1.12-stable

# OpenSSL, Opus and libevent are slow to build, so they are kept in $OUT (cached in CI)
# until their versions change. chiaki-ng and the bridge are rebuilt every time.
DEPS_STAMP="$OUT/.deps-$OPENSSL_TAG-$OPUS_TAG-$LIBEVENT_TAG-ios$IOS_MIN"
rm -rf "$SRC" "$WORK" "$OUT/lib/libbeastall.a"
mkdir -p "$SRC" "$WORK"

clone() { git clone --quiet --depth 1 --branch "$2" "$1" "$SRC/$3"; }

git init --quiet "$SRC/chiaki-ng"
git -C "$SRC/chiaki-ng" remote add origin https://github.com/streetpea/chiaki-ng
git -C "$SRC/chiaki-ng" fetch --quiet --depth 1 origin "$CHIAKI_COMMIT"
git -C "$SRC/chiaki-ng" checkout --quiet FETCH_HEAD
git -C "$SRC/chiaki-ng" submodule update --quiet --init --depth 1 \
	third-party/nanopb third-party/jerasure third-party/gf-complete third-party/curl
git -C "$SRC/chiaki-ng" apply "$ROOT/patches/ios-deployment-target.patch"
git -C "$SRC/chiaki-ng" apply "$ROOT/patches/udp-receive-buffer.patch"

IOS=(-G Ninja -DCMAKE_BUILD_TYPE=Release -DCMAKE_SYSTEM_NAME=iOS -DCMAKE_OSX_SYSROOT=iphoneos
	-DCMAKE_OSX_ARCHITECTURES=arm64 -DCMAKE_SYSTEM_PROCESSOR=arm64 -DCMAKE_OSX_DEPLOYMENT_TARGET=$IOS_MIN
	-DCMAKE_INSTALL_PREFIX="$OUT" -DCMAKE_POLICY_VERSION_MINIMUM=3.5 -DBUILD_SHARED_LIBS=OFF)

if [ ! -f "$DEPS_STAMP" ]; then
rm -rf "$OUT"
mkdir -p "$OUT"

clone https://github.com/openssl/openssl "$OPENSSL_TAG" openssl
clone https://github.com/xiph/opus "$OPUS_TAG" opus
clone https://github.com/libevent/libevent "$LIBEVENT_TAG" libevent

echo "== OpenSSL"
(
	cd "$SRC/openssl"
	./Configure ios64-xcrun no-shared no-tests no-apps no-docs no-dso no-engine \
		--prefix="$OUT" --libdir=lib -mios-version-min=$IOS_MIN >/dev/null
	make -j"$JOBS" build_libs >/dev/null
	make install_dev >/dev/null
)

echo "== Opus"
cmake -S "$SRC/opus" -B "$WORK/opus" "${IOS[@]}" -DOPUS_BUILD_PROGRAMS=OFF -DOPUS_BUILD_TESTING=OFF >/dev/null
cmake --build "$WORK/opus" --target install

echo "== libevent"
cmake -S "$SRC/libevent" -B "$WORK/libevent" "${IOS[@]}" -DEVENT__LIBRARY_TYPE=STATIC \
	-DEVENT__DISABLE_OPENSSL=ON -DEVENT__DISABLE_MBEDTLS=ON -DEVENT__DISABLE_TESTS=ON \
	-DEVENT__DISABLE_REGRESS=ON -DEVENT__DISABLE_SAMPLES=ON -DEVENT__DISABLE_BENCHMARK=ON >/dev/null
cmake --build "$WORK/libevent" --target install

touch "$DEPS_STAMP"
else
	echo "OpenSSL, Opus and libevent already built."
fi

echo "== chiaki-ng and bridge"
python3 -m venv "$WORK/venv"
"$WORK/venv/bin/pip" install --quiet protobuf setuptools

# Only look at our own iOS libraries, never at the Mac's Homebrew ones.
export PKG_CONFIG_LIBDIR="$OUT/lib/pkgconfig"
export PKG_CONFIG_PATH=

cmake -S "$ROOT/Core" -B "$WORK/core" "${IOS[@]}" \
	-DCHIAKI_SOURCE_DIR="$SRC/chiaki-ng" \
	-DPython_EXECUTABLE="$WORK/venv/bin/python3" -DPYTHON_EXECUTABLE="$WORK/venv/bin/python3" \
	-DPROTOC="$(command -v protoc)" -DPKG_CONFIG_EXECUTABLE="$(command -v pkg-config)" \
	-DCMAKE_FIND_ROOT_PATH="$OUT" \
	-DCMAKE_FIND_ROOT_PATH_MODE_LIBRARY=BOTH -DCMAKE_FIND_ROOT_PATH_MODE_INCLUDE=BOTH \
	-DCMAKE_FIND_ROOT_PATH_MODE_PACKAGE=BOTH \
	-DOPENSSL_ROOT_DIR="$OUT" -DOPENSSL_INCLUDE_DIR="$OUT/include" \
	-DOPENSSL_CRYPTO_LIBRARY="$OUT/lib/libcrypto.a" -DOPENSSL_SSL_LIBRARY="$OUT/lib/libssl.a" \
	-DOpus_INCLUDE_DIRS="$OUT/include" -DOpus_LIBRARIES="$OUT/lib/libopus.a" \
	-DCURL_USE_LIBPSL=OFF -DCURL_USE_LIBSSH2=OFF -DUSE_NGHTTP2=OFF -DUSE_LIBIDN2=OFF \
	-DCURL_BROTLI=OFF -DCURL_ZSTD=OFF -DCURL_DISABLE_LDAP=ON \
	-DENABLE_CURL_MANUAL=OFF -DBUILD_LIBCURL_DOCS=OFF -DBUILD_MISC_DOCS=OFF
cmake --build "$WORK/core"

echo "== merge"
libs=()
while IFS= read -r lib; do libs+=("$lib"); done < <(find "$WORK/core" -name '*.a')
libtool -static -o "$OUT/lib/libbeastall.a" "${libs[@]}" \
	"$OUT/lib/libssl.a" "$OUT/lib/libcrypto.a" "$OUT/lib/libopus.a" "$OUT/lib/libevent.a"
echo "Built $OUT/lib/libbeastall.a from ${#libs[@]} project libraries plus OpenSSL, Opus and libevent."
