#!/usr/bin/env bash
set -euo pipefail

# Builds libhaychat-screencast.so, the Linux client's PipeWire screen capture (#89, #210,
# client/screencast): HayChat's small C wrapper (client/screencast/native) linked against the
# system's libpipewire-0.3 (pkg-config libpipewire-0.3; Fedora's pipewire-devel). The client
# loads it at runtime, next to haychat-client first, so a system without PipeWire still starts
# the client and keeps every other kind of video; only the Wayland screen share (screen:portal)
# then says why it is unavailable.
#
# Usage: deploy/build-linux-screencast.sh OUT_DIR
#
# Linked against the system library like the video codec's wrapper
# (deploy/build-linux-video.sh): PipeWire's stream API is stable across 0.3 and 1.x, and the
# client refuses a wrapper whose HCS_ABI_VERSION differs from its own. Windows has no PipeWire,
# so there is no Windows build.

repo_dir=$(cd -- "$(dirname -- "$0")/.." >/dev/null 2>&1 && pwd)

die() {
	echo "build-linux-screencast.sh: $*" >&2
	exit 1
}

# The wrapper's C API (client/screencast SYMBOL_NAMES).
SCREENCAST_EXPORTS=(
	hcs_abi_version
	hcs_pipewire_version
	hcs_stream_open
	hcs_stream_next_frame
	hcs_stream_state
	hcs_stream_stats
	hcs_convert_10_bit
	hcs_stream_close
)

[[ $# -eq 1 ]] || die "usage: deploy/build-linux-screencast.sh OUT_DIR"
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
pkg-config --exists 'libpipewire-0.3 >= 0.3.40' \
	|| die "libpipewire (>= 0.3.40) development files are missing" \
		"(Fedora: dnf install pipewire-devel)"
pipewire_version=$(pkg-config --modversion libpipewire-0.3)
# PipeWire's headers as system headers, so their warnings stay out of ours.
read -r -a cflags <<<"$(pkg-config --cflags libpipewire-0.3 | sed 's/-I/-isystem /g')"
read -r -a libs <<<"$(pkg-config --libs libpipewire-0.3)"

src="$repo_dir/client/screencast/native/haychat_screencast.c"
mkdir -p "$out_dir"
"$cc" -std=c11 -O2 -fPIC -shared -fvisibility=hidden -pthread \
	-Wall -Wextra -Wno-unused-parameter -Wno-missing-field-initializers \
	"-ffile-prefix-map=$repo_dir/=" \
	"${cflags[@]}" -o "$out_dir/libhaychat-screencast.so" "$src" \
	-Wl,--no-undefined -Wl,-soname,libhaychat-screencast.so -Wl,--as-needed "${libs[@]}"

# Every export the client calls must be there.
nm_tool=nm
command -v nm >/dev/null 2>&1 || nm_tool=llvm-nm
exports=$("$nm_tool" -D --defined-only "$out_dir/libhaychat-screencast.so")
for name in "${SCREENCAST_EXPORTS[@]}"; do
	grep -q " T $name\$" <<<"$exports" || die "libhaychat-screencast.so does not export $name"
done
echo "==> libhaychat-screencast.so (libpipewire $pipewire_version): $out_dir" >&2
