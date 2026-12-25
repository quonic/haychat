#!/usr/bin/env bash
set -euo pipefail

# Builds haychat-webpdecoder.lib, the half of libwebp that decodes, for the Windows client's
# picture decoder (#142, picture-decoder/webp_windows_amd64.odin), from the pinned libwebp source
# release. A static library and not a DLL: the decoder's lock-down loads no library that Microsoft
# has not signed. Like the client itself it is cross-built from Linux: clang-cl and llvm-lib (the
# dev image's clang and llvm packages) against a Windows SDK and MSVC CRT in "winsysroot" layout.
# deploy/release-artifacts.sh --windows and ./build.sh windows call it with the sysroot they found
# or downloaded.
#
# Usage: deploy/build-windows-webp.sh SYSROOT OUT_DIR
#
# SSE2 is always used, the SSE4.1 and AVX2 code where the processor has them, as in the library's
# own build. No threads (WEBP_USE_THREAD is not defined): the decoder is one thread, and more of
# them would not have its lock-down's first token. The C runtime is the static one (/MT), so that
# the decoder still needs only KERNEL32.dll and ntdll.dll.
#
# Reproducible: the tarball is checked against LIBWEBP_SHA256 below, the sources and flags are
# fixed, and /Brepro leaves timestamps out, so one clang and one sysroot give the same bytes every
# time (the script prints the library's sha256). The licence and the patent grant in the tarball
# must match deploy/licenses/libwebp-COPYING.txt and libwebp-PATENTS.txt, which the archive ships.
#
# HAYCHAT_WEBP_CACHE keeps the downloaded tarball (default ~/.cache/haychat-webp).

LIBWEBP_VERSION=1.6.0
LIBWEBP_SHA256=e4ab7009bf0629fd11982d4c2aa83964cf244cffba7347ecd39019a9e38c4564
LIBWEBP_URL="https://storage.googleapis.com/downloads.webmproject.org/releases/webp"
LIBWEBP_URL+="/libwebp-$LIBWEBP_VERSION.tar.gz"

# The sources of libwebpdecoder in the release's makefile.unix (LIBWEBPDECODER_OBJS), without
# those for ARM and MIPS.
LIBWEBP_SOURCES=(
	src/dec/{alpha,buffer,frame,idec,io,quant,tree,vp8,vp8l,webp}_dec.c
	src/dsp/{alpha_processing,cpu,dec,dec_clip_tables,filters,lossless,rescaler,upsampling,yuv}.c
	src/dsp/{alpha_processing,dec,filters,lossless,rescaler,upsampling,yuv}_sse2.c
	src/utils/{bit_reader,color_cache,filters,huffman,quant_levels_dec,random}_utils.c
	src/utils/{rescaler,thread}_utils.c
	src/utils/{palette,utils}.c
)
LIBWEBP_SSE41_SOURCES=(
	src/dsp/{alpha_processing,dec,lossless,upsampling,yuv}_sse41.c
)
LIBWEBP_AVX2_SOURCES=(
	src/dsp/lossless_avx2.c
)
# What picture-decoder/webp_windows_amd64.odin calls.
LIBWEBP_SYMBOLS=(
	WebPDecodeRGBAInto
	WebPGetDecoderVersion
)

repo_dir=$(cd -- "$(dirname -- "$0")/.." >/dev/null 2>&1 && pwd)

die() {
	echo "build-windows-webp.sh: $*" >&2
	exit 1
}

[[ $# -eq 2 ]] || die "usage: deploy/build-windows-webp.sh SYSROOT OUT_DIR"
sysroot=$1
out_dir=$2
[[ -d "$sysroot/VC" ]] || die "SYSROOT has no VC directory: $sysroot"
for tool in clang-cl llvm-lib llvm-nm curl sha256sum tar; do
	command -v "$tool" >/dev/null 2>&1 || die "$tool is not on PATH"
done

cache=${HAYCHAT_WEBP_CACHE:-$HOME/.cache/haychat-webp}
tarball="$cache/libwebp-$LIBWEBP_VERSION.tar.gz"
mkdir -p "$cache"
if [[ ! -f "$tarball" ]] || ! echo "$LIBWEBP_SHA256  $tarball" | sha256sum -c --quiet - 2>/dev/null
then
	echo "==> Downloading libwebp $LIBWEBP_VERSION" >&2
	curl -fsSL -o "$tarball.part" "$LIBWEBP_URL"
	mv "$tarball.part" "$tarball"
fi
echo "$LIBWEBP_SHA256  $tarball" | sha256sum -c --quiet - \
	|| die "the libwebp download does not match the pinned checksum"

work_dir=$(mktemp -d -t haychat-webp.XXXXXX)
trap 'rm -rf "$work_dir"' EXIT
tar -xzf "$tarball" -C "$work_dir"
src_dir="$work_dir/libwebp-$LIBWEBP_VERSION"
# sha256sum rather than cmp: the dev image has no diffutils.
for licence in COPYING PATENTS; do
	[[ "$(sha256sum <"$src_dir/$licence")" == \
		"$(sha256sum <"$repo_dir/deploy/licenses/libwebp-$licence.txt")" ]] \
		|| die "libwebp's $licence differs from deploy/licenses/libwebp-$licence.txt; update it"
done

cflags=(
	--target=x86_64-pc-windows-msvc
	/winsysroot "$sysroot"
	/nologo /c /O2 /MT /GS /Brepro /W0
	/DNDEBUG
	"/I$src_dir"
	"/clang:-ffile-prefix-map=$src_dir=libwebp-$LIBWEBP_VERSION"
)
objects=()
compile() {
	local source=$1
	shift
	local object="$work_dir/obj/${source//\//_}.obj"
	mkdir -p "$work_dir/obj"
	# `--` ends the options, so a path that starts like a clang-cl option (/wo..., /U...)
	# stays a source file.
	clang-cl "${cflags[@]}" "$@" "/Fo$object" -- "$src_dir/$source"
	objects+=("$object")
}
echo "==> Compiling libwebp $LIBWEBP_VERSION (the decoder) for Windows (x86-64)" >&2
for source in "${LIBWEBP_SOURCES[@]}"; do
	compile "$source"
done
for source in "${LIBWEBP_SSE41_SOURCES[@]}"; do
	compile "$source" /clang:-msse4.1
done
for source in "${LIBWEBP_AVX2_SOURCES[@]}"; do
	compile "$source" /clang:-mavx2
done

# In the work directory and with relative names, which the library records.
(
	cd "$work_dir/obj"
	llvm-lib /nologo /machine:x64 /out:../haychat-webpdecoder.lib "${objects[@]##*/}"
)
symbols=$(llvm-nm --defined-only --format=just-symbols "$work_dir/haychat-webpdecoder.lib")
for name in "${LIBWEBP_SYMBOLS[@]}"; do
	grep -qx "$name" <<<"$symbols" || die "haychat-webpdecoder.lib does not have $name"
done
mkdir -p "$out_dir"
cp "$work_dir/haychat-webpdecoder.lib" "$out_dir/haychat-webpdecoder.lib"
sha=$(sha256sum "$out_dir/haychat-webpdecoder.lib" | cut -d' ' -f1)
echo "==> haychat-webpdecoder.lib: $sha" >&2
