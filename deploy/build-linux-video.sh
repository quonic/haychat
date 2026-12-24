#!/usr/bin/env bash
set -euo pipefail

# Builds libhaychat-video.so, the Linux client's video codec (#89, #206, client/vpx): HayChat's
# small C wrapper (client/vpx/native) linked against the system's libvpx (VP9) and libyuv
# (pkg-config vpx and libyuv; Fedora's libvpx-devel and libyuv-devel). The client loads it at
# runtime, next to haychat-client first, so a system without libvpx or libyuv keeps voice and
# chat, without video. Without a libyuv pkg-config file it uses -lyuv.
#
# Usage: deploy/build-linux-video.sh OUT_DIR
#
# Linked against the system libraries rather than bundled copies, like the echo canceller's
# wrapper (deploy/build-linux-webrtc-apm.sh): they get the distribution's fixes, and the
# wrapper builds in seconds. It uses only libvpx's stable C API and libyuv's C functions, so
# a newer libvpx or libyuv of the same soname keeps working; the client refuses a wrapper whose
# HCV_ABI_VERSION differs from its own.

repo_dir=$(cd -- "$(dirname -- "$0")/.." >/dev/null 2>&1 && pwd)

die() {
	echo "build-linux-video.sh: $*" >&2
	exit 1
}

# The wrapper's C API (client/vpx SYMBOL_NAMES, and three more for its tests);
# deploy/build-windows-video.sh has the same list.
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

[[ $# -eq 1 ]] || die "usage: deploy/build-linux-video.sh OUT_DIR"
out_dir=$1
cc=${CC:-}
if [[ -z "$cc" ]]; then
	for candidate in clang gcc cc; do
		if command -v "$candidate" >/dev/null 2>&1; then
			cc=$candidate
			break
		fi
	done
fi
[[ -n "$cc" ]] || die "no C compiler (clang, gcc or cc) on PATH"
command -v pkg-config >/dev/null 2>&1 || die "pkg-config is not on PATH"
pkg-config --exists 'vpx >= 1.8' \
	|| die "libvpx (>= 1.8) development files are missing (Fedora: dnf install libvpx-devel)"
vpx_version=$(pkg-config --modversion vpx)
# The libraries' headers as system headers, so their warnings stay out of ours.
read -r -a cflags <<<"$(pkg-config --cflags vpx | sed 's/-I/-isystem /g')"
read -r -a libs <<<"$(pkg-config --libs vpx)"
# Fedora's libyuv-devel has a pkg-config file; Debian's libyuv-dev and Arch's libyuv ship only
# libyuv.h and libyuv.so, so without one the wrapper links -lyuv when that compiles and links.
if pkg-config --exists libyuv; then
	read -r -a yuv_cflags <<<"$(pkg-config --cflags libyuv | sed 's/-I/-isystem /g')"
	read -r -a yuv_libs <<<"$(pkg-config --libs libyuv)"
	cflags+=("${yuv_cflags[@]}")
	libs+=("${yuv_libs[@]}")
elif printf '#include <libyuv.h>\nint main(void) { return 0; }\n' \
	| "$cc" -x c - -lyuv -o /dev/null >/dev/null 2>&1; then
	libs+=(-lyuv)
else
	die "libyuv development files are missing (Fedora: dnf install libyuv-devel;" \
		"Debian and Ubuntu: apt install libyuv-dev; Arch: pacman -S libyuv)"
fi

src="$repo_dir/client/vpx/native/haychat_video.c"
mkdir -p "$out_dir"
"$cc" -std=c11 -O2 -fPIC -shared -fvisibility=hidden \
	-Wall -Wextra -Wno-unused-parameter \
	"-ffile-prefix-map=$repo_dir/=" \
	"${cflags[@]}" -o "$out_dir/libhaychat-video.so" "$src" \
	-Wl,--no-undefined -Wl,-soname,libhaychat-video.so -Wl,--as-needed "${libs[@]}"

# Every export in the list must be there.
nm_tool=nm
command -v nm >/dev/null 2>&1 || nm_tool=llvm-nm
exports=$("$nm_tool" -D --defined-only "$out_dir/libhaychat-video.so")
for name in "${VIDEO_EXPORTS[@]}"; do
	grep -q " T $name\$" <<<"$exports" || die "libhaychat-video.so does not export $name"
done
echo "==> libhaychat-video.so (libvpx $vpx_version, libyuv): $out_dir" >&2
