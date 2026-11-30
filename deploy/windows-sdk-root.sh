#!/usr/bin/env bash
set -euo pipefail

# Prints the path of a Windows SDK and MSVC CRT in "winsysroot" layout, for cross-building the
# Windows client from Linux (odin build ... -linker:lld -windows-sdk-root:PATH) and for
# deploy/build-windows-rnnoise.sh and deploy/build-windows-webrtc-apm.sh. Used by
# deploy/release-artifacts.sh --windows and ./build.sh windows.
#
# Usage: deploy/windows-sdk-root.sh [--no-download]
#   --no-download   print the path only when no download is needed; exit 3 otherwise
#
#   HAYCHAT_WINDOWS_SDK_ROOT     an existing winsysroot; printed as it is
#   HAYCHAT_ACCEPT_MSVC_LICENSE  =1 downloads the SDK and CRT with xwin
#                                (https://github.com/Jake-Shadle/xwin), which accepts
#                                Microsoft's licence terms for the Visual Studio build tools
#                                and Windows SDK on your behalf. About 1 GB of downloads.
#   HAYCHAT_XWIN_CACHE           where xwin and the sysroot are kept
#                                (default ~/.cache/haychat-xwin)
#
# Progress goes to stderr; only the path goes to stdout.

XWIN_VERSION=0.10.0
XWIN_SHA256=d870eb4b2f390878af6da1ccd3cf321d22fcb72720984853b4be732ae597fc88

die() {
	echo "windows-sdk-root.sh: $*" >&2
	exit 1
}

no_download=false
case "${1:-}" in
	"") ;;
	--no-download) no_download=true ;;
	*) die "usage: deploy/windows-sdk-root.sh [--no-download]" ;;
esac

if [[ -n "${HAYCHAT_WINDOWS_SDK_ROOT:-}" ]]; then
	[[ -d "$HAYCHAT_WINDOWS_SDK_ROOT/VC" ]] \
		|| die "HAYCHAT_WINDOWS_SDK_ROOT has no VC directory: $HAYCHAT_WINDOWS_SDK_ROOT"
	echo "$HAYCHAT_WINDOWS_SDK_ROOT"
	exit 0
fi

cache=${HAYCHAT_XWIN_CACHE:-$HOME/.cache/haychat-xwin}
sysroot="$cache/winsysroot"
if [[ -d "$sysroot/VC" ]]; then
	echo "$sysroot"
	exit 0
fi
if $no_download; then
	exit 3
fi
[[ "${HAYCHAT_ACCEPT_MSVC_LICENSE:-}" == "1" ]] \
	|| die "the Windows build needs HAYCHAT_WINDOWS_SDK_ROOT, or HAYCHAT_ACCEPT_MSVC_LICENSE=1" \
		"to download the Windows SDK and MSVC CRT with xwin (see the header of this script)"

xwin="$cache/xwin-$XWIN_VERSION/xwin"
mkdir -p "$cache"
if [[ ! -x "$xwin" ]]; then
	name="xwin-$XWIN_VERSION-x86_64-unknown-linux-musl"
	url="https://github.com/Jake-Shadle/xwin/releases/download/$XWIN_VERSION/$name.tar.gz"
	curl -fsSL -o "$cache/xwin.tar.gz" "$url" >&2
	echo "$XWIN_SHA256  $cache/xwin.tar.gz" | sha256sum -c --quiet - >&2 \
		|| die "xwin download does not match the pinned checksum"
	mkdir -p "$cache/xwin-$XWIN_VERSION"
	tar -xzf "$cache/xwin.tar.gz" -C "$cache/xwin-$XWIN_VERSION" --strip-components=1
	rm -f "$cache/xwin.tar.gz"
fi
echo "==> Downloading the Windows SDK and MSVC CRT with xwin $XWIN_VERSION" >&2
# lld-link's /winsysroot expects Microsoft's "x64" directory names.
"$xwin" --accept-license --cache-dir "$cache/downloads" --arch x86_64 \
	splat --use-winsysroot-style --preserve-ms-arch-notation --output "$sysroot" >&2
rm -rf "$cache/downloads"
echo "$sysroot"
