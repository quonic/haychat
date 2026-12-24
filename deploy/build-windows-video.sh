#!/usr/bin/env bash
set -euo pipefail

# Builds haychat-video.dll, the Windows client's video codec (#89, #206, client/vpx): HayChat's
# C wrapper (client/vpx/native) linked statically with libvpx 1.17.0 (VP9, with its x86
# assembly and run-time CPU detection) and libyuv, both built from pinned sources. Like the
# client it is cross-built from Linux, but with the MinGW-w64 UCRT toolchain (the dev image's
# ucrt64-gcc, ucrt64-gcc-c++, ucrt64-winpthreads-static and nasm packages) rather than
# clang-cl: libvpx's own configure supports that target (x86_64-win64-gcc) directly, and
# needs no Windows SDK, so the DLL builds in the dev image without one.
# deploy/release-artifacts.sh --windows calls it.
#
# Usage: deploy/build-windows-video.sh OUT_DIR
#
# Sources:
#   - libvpx: the GitHub archive of tag v$LIBVPX_VERSION, checked against LIBVPX_SHA256.
#   - libyuv: has no releases; the commit Fedora 44 packages (LIBYUV_VERSION 1922), fetched
#     as a Gitiles archive. Gitiles makes that tarball anew each time (its bytes differ between
#     downloads), so the pin is LIBYUV_TREE_SHA256: the sha256 of the sorted
#     `sha256sum` list of every file in the extracted tree, which does not depend on the
#     tarball's bytes.
#
# The DLL needs only Windows' own DLLs (KERNEL32 and the Universal C runtime that Windows 10
# and later include): libgcc, the MinGW-w64 runtime's start-up code and winpthreads (libvpx's
# threads) are linked statically. Reproducible: the sources and flags are fixed,
# -ffile-prefix-map drops the build paths, --no-insert-timestamp leaves the PE timestamp out
# and --disable-auto-image-base keeps MinGW's ld from deriving the image base from the output
# path, so one toolchain gives the same bytes every time (the script prints the DLL's sha256).
# The licences in the sources, and the MinGW-w64 runtime's and winpthreads' (ZPL 2.1, one
# text, from the toolchain's packages), must match the copies in deploy/licenses/, which the
# archive ships.
#
# HAYCHAT_VIDEO_CACHE keeps the downloads (default ~/.cache/haychat-video). HAYCHAT_JOBS sets
# the build's parallelism (default: the CPU count).

LIBVPX_VERSION=1.17.0
LIBVPX_SHA256=1020f184046187baa2985dbde38e0691f49c44088bca7a1842b0236c6081dc0a
LIBVPX_URL="https://github.com/webmproject/libvpx/archive/refs/tags/v$LIBVPX_VERSION.tar.gz"
LIBYUV_COMMIT=6067afde563c3946eebd94f146b3824ab7a97a9c
LIBYUV_VERSION=1922
LIBYUV_TREE_SHA256=cec714ff000a4d38b3b9c88d64e5cd3999e7fec197d3c561b58239f4bbe1618f
LIBYUV_URL="https://chromium.googlesource.com/libyuv/libyuv/+archive/$LIBYUV_COMMIT.tar.gz"

CROSS=x86_64-w64-mingw32ucrt-

# libyuv's sources for x86-64 (its CMakeLists.txt's ly_common_source_files; the Arm, RISC-V
# and LoongArch files there compile to nothing on x86).
LIBYUV_SOURCES=(
	compare.cc
	compare_common.cc
	compare_gcc.cc
	compare_win.cc
	convert_argb.cc
	convert.cc
	convert_from_argb.cc
	convert_from.cc
	convert_jpeg.cc
	convert_to_argb.cc
	convert_to_i420.cc
	cpu_id.cc
	mjpeg_decoder.cc
	mjpeg_validate.cc
	planar_functions.cc
	rotate_any.cc
	rotate_argb.cc
	rotate.cc
	rotate_common.cc
	rotate_gcc.cc
	rotate_win.cc
	row_any.cc
	row_common.cc
	row_gcc.cc
	row_win.cc
	scale_any.cc
	scale_argb.cc
	scale.cc
	scale_common.cc
	scale_gcc.cc
	scale_rgb.cc
	scale_uv.cc
	scale_win.cc
	video_common.cc
)

# The wrapper's C API (client/vpx SYMBOL_NAMES, and three more for its tests), the only
# exports; deploy/build-linux-video.sh checks the same list.
VIDEO_EXPORTS=(
	hcv_abi_version
	hcv_vpx_version
	hcv_yuv_version
	hcv_encoder_create
	hcv_encoder_reconfigure
	hcv_encoder_set_bitrate
	hcv_encoder_encode
	hcv_encoder_last_picture
	hcv_encoder_blocks_changed
	hcv_encoder_last_quantizer
	hcv_encoder_error
	hcv_encoder_destroy
	hcv_decoder_create
	hcv_decoder_decode
	hcv_decoder_error
	hcv_decoder_destroy
	hcv_convert_scratch_size
	hcv_convert_to_i420
)

repo_dir=$(cd -- "$(dirname -- "$0")/.." >/dev/null 2>&1 && pwd)
licence_dir="$repo_dir/deploy/licenses"

die() {
	echo "build-windows-video.sh: $*" >&2
	exit 1
}

[[ $# -eq 1 ]] || die "usage: deploy/build-windows-video.sh OUT_DIR"
out_dir=$1
for tool in "${CROSS}gcc" "${CROSS}g++" "${CROSS}ar" "${CROSS}strip" nasm perl make curl \
	sha256sum tar llvm-readobj; do
	command -v "$tool" >/dev/null 2>&1 || die "$tool is not on PATH"
done
jobs=${HAYCHAT_JOBS:-$(nproc)}

cache=${HAYCHAT_VIDEO_CACHE:-$HOME/.cache/haychat-video}
mkdir -p "$cache"

# fetch URL FILE SHA256: downloads into the cache unless a file with that hash is there.
fetch() {
	local url=$1 file="$cache/$2" sha=$3
	if [[ ! -f "$file" ]] || ! echo "$sha  $file" | sha256sum -c --quiet - 2>/dev/null; then
		echo "==> Downloading $2" >&2
		curl -fsSL -o "$file.part" "$url"
		mv "$file.part" "$file"
	fi
	echo "$sha  $file" | sha256sum -c --quiet - \
		|| die "the download of $2 does not match the pinned checksum"
}

# tree_sha256 DIR: the pin of an extracted tree (see the top of this file).
tree_sha256() {
	(cd "$1" && find . -type f -print0 | LC_ALL=C sort -z | xargs -0 sha256sum | sha256sum \
		| cut -d' ' -f1)
}

work_dir=$(mktemp -d -t haychat-video.XXXXXX)
trap 'rm -rf "$work_dir"' EXIT
mkdir -p "$work_dir/src/libyuv" "$work_dir/build/libvpx" "$work_dir/build/libyuv"

fetch "$LIBVPX_URL" "libvpx-$LIBVPX_VERSION.tar.gz" "$LIBVPX_SHA256"
tar -xzf "$cache/libvpx-$LIBVPX_VERSION.tar.gz" -C "$work_dir/src"
vpx_src="$work_dir/src/libvpx-$LIBVPX_VERSION"

# libyuv: a cached tree is used again only while its hash still matches.
yuv_tarball="$cache/libyuv-$LIBYUV_COMMIT.tar.gz"
yuv_src="$work_dir/src/libyuv"
if [[ -f "$yuv_tarball" ]]; then
	tar -xzf "$yuv_tarball" -C "$yuv_src"
fi
if [[ ! -f "$yuv_tarball" ]] || [[ "$(tree_sha256 "$yuv_src")" != "$LIBYUV_TREE_SHA256" ]]; then
	echo "==> Downloading libyuv $LIBYUV_COMMIT" >&2
	rm -rf "$yuv_src"
	mkdir -p "$yuv_src"
	curl -fsSL -o "$yuv_tarball.part" "$LIBYUV_URL"
	mv "$yuv_tarball.part" "$yuv_tarball"
	tar -xzf "$yuv_tarball" -C "$yuv_src"
fi
[[ "$(tree_sha256 "$yuv_src")" == "$LIBYUV_TREE_SHA256" ]] \
	|| die "the libyuv download does not match the pinned tree"
grep -qx "#define LIBYUV_VERSION $LIBYUV_VERSION" "$yuv_src/include/libyuv/version.h" \
	|| die "libyuv's version.h does not say LIBYUV_VERSION $LIBYUV_VERSION"

# Licences (sha256sum rather than cmp, as in the other build scripts).
same_file() {
	[[ "$(sha256sum <"$1")" == "$(sha256sum <"$2")" ]]
}
same_file "$vpx_src/LICENSE" "$licence_dir/libvpx-LICENSE.txt" \
	|| die "libvpx's LICENSE differs from deploy/licenses/libvpx-LICENSE.txt"
same_file "$vpx_src/PATENTS" "$licence_dir/libvpx-PATENTS.txt" \
	|| die "libvpx's PATENTS differs from deploy/licenses/libvpx-PATENTS.txt"
same_file "$vpx_src/third_party/x86inc/LICENSE" "$licence_dir/libvpx-x86inc-LICENSE.txt" \
	|| die "libvpx's x86inc LICENSE differs from deploy/licenses/libvpx-x86inc-LICENSE.txt"
same_file "$yuv_src/LICENSE" "$licence_dir/libyuv-LICENSE.txt" \
	|| die "libyuv's LICENSE differs from deploy/licenses/libyuv-LICENSE.txt"
same_file "$yuv_src/PATENTS" "$licence_dir/libyuv-PATENTS.txt" \
	|| die "libyuv's PATENTS differs from deploy/licenses/libyuv-PATENTS.txt"
# The MinGW-w64 runtime and winpthreads linked into the DLL, from the Fedora packages.
for package in ucrt64-crt ucrt64-winpthreads; do
	copying="/usr/share/licenses/$package/COPYING"
	[[ -f "$copying" ]] || die "$copying is missing; check the MinGW-w64 licence by hand"
	same_file "$copying" "$licence_dir/mingw-w64-COPYING.txt" \
		|| die "$copying differs from deploy/licenses/mingw-w64-COPYING.txt"
done

prefix_map="-ffile-prefix-map=$work_dir/="
echo "==> Building libvpx $LIBVPX_VERSION for Windows (x86-64, MinGW-w64 UCRT)" >&2
(
	cd "$work_dir/build/libvpx"
	# Relative to the build directory, so the configure line libvpx records
	# (vpx_codec_build_config) is the same in every build.
	CROSS=$CROSS ../../src/libvpx-$LIBVPX_VERSION/configure \
		--target=x86_64-win64-gcc --as=nasm \
		--enable-vp9 --disable-vp8 --enable-realtime-only \
		--enable-static --disable-shared --enable-multithread --enable-runtime-cpu-detect \
		--disable-examples --disable-tools --disable-docs --disable-unit-tests \
		--disable-install-docs --disable-install-bins --disable-webm-io --disable-libyuv \
		--disable-debug --disable-debug-libs \
		"--extra-cflags=$prefix_map" "--extra-cxxflags=$prefix_map" \
		>configure.log 2>&1 || { tail -40 configure.log >&2; exit 1; }
	make -j"$jobs" libvpx.a >build.log 2>&1 || { tail -40 build.log >&2; exit 1; }
)

echo "==> Building libyuv $LIBYUV_VERSION for Windows" >&2
yuv_objects=()
for source in "${LIBYUV_SOURCES[@]}"; do
	object="$work_dir/build/libyuv/${source%.cc}.o"
	"${CROSS}g++" -std=c++11 -O2 -fno-exceptions -fno-rtti -fomit-frame-pointer -w \
		"$prefix_map" "-I$yuv_src/include" -c "$yuv_src/source/$source" -o "$object"
	yuv_objects+=("$object")
done
rm -f "$work_dir/build/libyuv.a"
"${CROSS}ar" rcsD "$work_dir/build/libyuv.a" "${yuv_objects[@]}"

echo "==> Linking haychat-video.dll" >&2
"${CROSS}gcc" -std=c11 -O2 -Wall -Wextra -Wno-unused-parameter "$prefix_map" \
	"-ffile-prefix-map=$repo_dir/=" \
	"-I$vpx_src" "-I$yuv_src/include" \
	-c "$repo_dir/client/vpx/native/haychat_video.c" -o "$work_dir/build/haychat_video.o"
dll="$work_dir/build/haychat-video.dll"
# g++ drives the link for libyuv's (unused) C++ runtime references; everything is static.
# HCV_EXPORT marks the wrapper's functions dllexport, so MinGW exports only them.
"${CROSS}g++" -shared -s -o "$dll" "$work_dir/build/haychat_video.o" \
	"$work_dir/build/libyuv.a" "$work_dir/build/libvpx/libvpx.a" \
	-static -static-libgcc -static-libstdc++ \
	-Wl,--no-insert-timestamp -Wl,--disable-auto-image-base -Wl,--exclude-libs,ALL

# Every export in the list, and nothing else.
exports=$(llvm-readobj --coff-exports "$dll")
for name in "${VIDEO_EXPORTS[@]}"; do
	grep -q "Name: $name\$" <<<"$exports" || die "haychat-video.dll does not export $name"
done
count=$(grep -c "Name: " <<<"$exports")
[[ "$count" -eq ${#VIDEO_EXPORTS[@]} ]] \
	|| die "haychat-video.dll exports $count names, not ${#VIDEO_EXPORTS[@]}"
imports=$(llvm-readobj --coff-imports "$dll" | sed -n 's/^ *Name: \(.*\.dll\)$/\1/Ip' | sort -u)
# Only Windows' own DLLs: no MinGW runtime DLL (libgcc_s, libstdc++, libwinpthread).
if grep -qiE 'libgcc|libstdc|libwinpthread' <<<"$imports"; then
	die "haychat-video.dll imports a MinGW runtime DLL: $(tr '\n' ' ' <<<"$imports")"
fi
mkdir -p "$out_dir"
cp "$dll" "$out_dir/haychat-video.dll"
echo "==> haychat-video.dll: $(sha256sum "$dll" | cut -d' ' -f1)," \
	"$(stat -c %s "$dll") bytes, imports $(tr '\n' ' ' <<<"$imports")" >&2
