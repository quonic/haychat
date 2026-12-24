#!/usr/bin/env bash
set -euo pipefail

# Cross-builds haychat-picture-decoder.exe, the program the Windows client starts for each picture
# (#142, picture-decoder/), and checks that Windows can start it in the client's lock-down.
#
# Usage: deploy/build-windows-picture-decoder.sh SYSROOT WEBP_DIR OUT_FILE [ODIN_FLAG...]
#   SYSROOT    as deploy/windows-sdk-root.sh prints it
#   WEBP_DIR   where deploy/build-windows-webp.sh put haychat-webpdecoder.lib, or "" for a decoder
#              that refuses WebP pictures
#
# Needs odin on PATH, lld-link and llvm-readobj.

repo_dir=$(cd -- "$(dirname -- "$0")/.." >/dev/null 2>&1 && pwd)

die() {
	echo "build-windows-picture-decoder.sh: $*" >&2
	exit 1
}

[[ $# -ge 3 ]] || die "usage: SYSROOT WEBP_DIR OUT_FILE [ODIN_FLAG...]"
sysroot=$1
webp_dir=$2
out_file=$3
flags=(-target:windows_amd64 -linker:lld -windows-sdk-root:"$sysroot" "${@:4}")

# No console, which would start a process of its own. bcrypt.dll comes with Odin's random numbers,
# which the decoder never asks for. Windows would load it at the start, on a second thread that does
# not have the token for it, and some starts would fail; like this it is never loaded. (build.ps1
# has these flags too.)
link_flags="/SUBSYSTEM:WINDOWS /ENTRY:wmainCRTStartup /DELAYLOAD:bcrypt.dll delayimp.lib"
if [[ -n "$webp_dir" ]]; then
	[[ -f "$webp_dir/haychat-webpdecoder.lib" ]] || die "no haychat-webpdecoder.lib in $webp_dir"
	webp_dir=$(cd -- "$webp_dir" && pwd)
	[[ "$webp_dir" != *" "* ]] || die "a path with a space does not work here: $webp_dir"
	link_flags+=" /LIBPATH:$webp_dir"
	flags+=(-define:HAYCHAT_PICTURE_WEBP=true)
fi
odin build "$repo_dir/picture-decoder" "${flags[@]}" -extra-linker-flags:"$link_flags" \
	-out:"$out_file"

# The lock-down lets the decoder load nothing else: not the window system, which most libraries of
# Windows bring, and only at the start.
imports=$(llvm-readobj --coff-imports "$out_file" \
	| awk '/^[A-Za-z]*Import \{/ { kind = $1 } /^  Name: / { print kind, tolower($2) }' | sort)
expected=$'DelayImport bcrypt.dll\nImport kernel32.dll\nImport ntdll.dll'
if [[ "$imports" != "$expected" ]]; then
	rm -f "$out_file"
	die "the decoder may import kernel32.dll and ntdll.dll, and bcrypt.dll late, but has:" \
		$'\n'"$imports"
fi
