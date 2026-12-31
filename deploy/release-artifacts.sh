#!/usr/bin/env bash
set -euo pipefail

# Builds the HayChat release archives: the server binary, the Linux client, and (with
# --windows) the Windows client, cross-built from Linux. Runs where the pinned Odin toolchain
# is on PATH: the dev image (`./dev.sh shell`) or the release workflow's Fedora 44 job.
#
# Usage:
#   deploy/release-artifacts.sh VERSION OUT_DIR [--windows]
#   deploy/release-artifacts.sh --check-licences
#   deploy/release-artifacts.sh --stage-licences server|linux|windows DIR
#
# Output in OUT_DIR:
#   haychat-server-VERSION-linux-x86_64.tar.gz    server binary, SQL helpers, deploy docs,
#                                                 notices, licences
#   haychat-client-VERSION-linux-x86_64.tar.gz    client binary, the picture decoder
#                                                 (haychat-picture-decoder), the echo
#                                                 canceller wrapper
#                                                 (libhaychat-webrtc-apm.so), the video
#                                                 codec wrapper (libhaychat-video.so),
#                                                 the PipeWire screen capture wrapper
#                                                 (libhaychat-screencast.so), README.txt,
#                                                 notices, licences
#   haychat-client-VERSION-windows-x86_64.zip     client.exe, the picture decoder
#                                                 (haychat-picture-decoder.exe), the link
#                                                 opener (haychat-link-opener.exe), SDL3,
#                                                 libopus, RNNoise, WebRTC audio processing
#                                                 and video (haychat-video.dll) DLLs,
#                                                 README.txt, notices, licences
#   SHA256SUMS
#
# Every archive carries THIRD_PARTY_NOTICES.txt and the licence texts its contents need (the
# *_LICENCES tables below). --check-licences verifies, without building anything or needing
# the Windows SDK, that every licence source exists in the repository and the pinned Odin
# toolchain, that SDL3.dll and SDL3_ttf.dll are still the builds THIRD_PARTY_NOTICES.md
# describes, that rnnoise.dll, haychat-webrtc-apm.dll and haychat-video.dll (built from
# source by deploy/build-windows-rnnoise.sh, deploy/build-windows-webrtc-apm.sh and
# deploy/build-windows-video.sh), the Linux libhaychat-webrtc-apm.so and libhaychat-video.so,
# haychat-picture-decoder on both systems and the Windows haychat-link-opener.exe are named where
# they ship, and that the required credits are present; ./check.sh runs it, and every build
# runs it first. --stage-licences copies one artifact's notices and
# licences into DIR, which is what the builds below and deploy/Containerfile use.
#
# --windows needs two things:
#   - The Odin root's Windows files (vendor/sdl3/SDL3.dll, SDL3.lib, the SDL3_ttf files,
#     vendor/sdl3/mixer/libopus-0.dll, vendor/ENet/lib/enet64.lib), which only the Windows
#     release archive has: dev/bootstrap-odin.sh --windows installs them, as the dev image and
#     CI do.
#   - A Windows SDK and MSVC CRT in "winsysroot" layout, from deploy/windows-sdk-root.sh: set
#     HAYCHAT_WINDOWS_SDK_ROOT to one, or set HAYCHAT_ACCEPT_MSVC_LICENSE=1 to download them
#     with xwin, which accepts Microsoft's licence terms for the Visual Studio build tools and
#     Windows SDK on your behalf. The download is about 1 GB and is cached in
#     HAYCHAT_XWIN_CACHE (default ~/.cache/haychat-xwin).
# It also downloads the pinned RNNoise source release (deploy/build-windows-rnnoise.sh, cached in
# HAYCHAT_RNNOISE_CACHE) and the pinned webrtc-audio-processing and abseil releases
# (deploy/build-windows-webrtc-apm.sh, cached in HAYCHAT_WEBRTC_APM_CACHE), and builds
# rnnoise.dll and haychat-webrtc-apm.dll with the same sysroot. haychat-video.dll (#206) is
# built with the dev image's MinGW-w64 toolchain instead, from the pinned libvpx and libyuv
# sources (deploy/build-windows-video.sh, cached in HAYCHAT_VIDEO_CACHE). The picture decoder
# (#142) contains the decoding half of the pinned libwebp release (deploy/build-windows-webp.sh,
# cached in HAYCHAT_WEBP_CACHE).
#
# The Linux client's libhaychat-webrtc-apm.so (#171) is built against the system's
# webrtc-audio-processing 2.x headers (deploy/build-linux-webrtc-apm.sh; the dev image's
# webrtc-audio-processing-devel), so building needs those, and running needs that library.
# The same for libhaychat-video.so (#206) and libvpx and libyuv (deploy/build-linux-video.sh;
# libvpx-devel and libyuv-devel), and libhaychat-screencast.so (#210) and libpipewire-0.3
# (deploy/build-linux-screencast.sh; pipewire-devel).

# The FreeType credit names the year of the FreeType inside SDL3_ttf.dll (FreeType 2.13.2,
# 2023, read with TTF_GetFreeTypeVersion under Wine). A different DLL may carry a different
# FreeType, so a change of its hash fails --check-licences until someone re-checks the version,
# updates the year in THIRD_PARTY_NOTICES.md and deploy/client-README-windows.txt, and pins
# the new hash here.
SDL3_TTF_DLL_SHA256=95a20af07f194f057b6e778bee0ce608d3c90c3dbd64a4b5120dc4879f43a6be

# THIRD_PARTY_NOTICES.md lists the third-party code inside SDL3.dll (SDL 3.4.22: HIDAPI,
# yuv2rgb, fdlibm and others), read from that SDL's source and the VisualC/SDL/SDL.vcxproj
# that builds the release DLL. A new SDL may bundle other code, so a change of the DLL's hash
# fails --check-licences until someone re-checks that list and the licence texts in
# deploy/licenses/, and pins the new hash here. Check src/audio/wasapi/SDL_wasapi.c of the new
# SDL too: while the stream role code there is under `#if 0`, the client's "Communications"
# role (voiceSDLStreamRole) does nothing on Windows; once it is live, SDL's capture gets
# Windows' communications processing and the in-app noise suppression and echo canceller must
# not run on top of it (docs/plan/2026-11-25-wasapi-communications-capture.md).
SDL3_DLL_SHA256=6cffcf8abea2d0368ac7685e1e9bdf02a4f8d02bc33f623801f5898de70c9aa1
FREETYPE_CREDIT="Portions of this software are copyright © 2023 The FreeType Project"
TWEMOJI_CREDIT="Twemoji by Twitter, Inc. and contributors"
WORDS_CREDIT="Word list by the Electronic Frontier Foundation"

# Licence files per artifact, as SOURCE:DEST. SOURCE is repo:PATH (in this repository) or
# odin:PATH (in the pinned Odin root); DEST is relative to the artifact's top folder.
# THIRD_PARTY_NOTICES.md says why each artifact needs each file.
SERVER_LICENCES=(
	repo:LICENSE:LICENSE
	repo:THIRD_PARTY_NOTICES.md:THIRD_PARTY_NOTICES.txt
	odin:LICENSE:licenses/Odin-LICENSE.txt
	odin:base/runtime/LICENSE-compiler-rt.txt:licenses/compiler-rt-LICENSE.txt
	repo:server/pg/LICENSE:licenses/pg-LICENSE.txt
)
LINUX_CLIENT_LICENCES=(
	repo:LICENSE:LICENSE.txt
	repo:THIRD_PARTY_NOTICES.md:THIRD_PARTY_NOTICES.txt
	repo:client/assets/fonts/InterVariable-OFL.txt:licenses/InterVariable-OFL.txt
	repo:client/assets/fonts/Twemoji-Mozilla-CCBY.txt:licenses/Twemoji-Mozilla-CCBY.txt
	repo:client/assets/words/eff-long-wordlist-CCBY.txt:licenses/eff-long-wordlist-CCBY.txt
	odin:LICENSE:licenses/Odin-LICENSE.txt
	odin:base/runtime/LICENSE-compiler-rt.txt:licenses/compiler-rt-LICENSE.txt
	odin:vendor/ENet/LICENSE:licenses/ENet-LICENSE.txt
	# libhaychat-webrtc-apm.so compiles in WebRTC's header code; the library itself is the
	# system's.
	repo:deploy/licenses/webrtc-LICENSE.txt:licenses/webrtc-LICENSE.txt
	repo:deploy/licenses/webrtc-PATENTS.txt:licenses/webrtc-PATENTS.txt
	# libhaychat-video.so compiles in libvpx's and libyuv's header code; the libraries
	# themselves are the system's. haychat-video.dll contains both.
	repo:deploy/licenses/libvpx-LICENSE.txt:licenses/libvpx-LICENSE.txt
	repo:deploy/licenses/libvpx-PATENTS.txt:licenses/libvpx-PATENTS.txt
	repo:deploy/licenses/libyuv-LICENSE.txt:licenses/libyuv-LICENSE.txt
	repo:deploy/licenses/libyuv-PATENTS.txt:licenses/libyuv-PATENTS.txt
)
# Only the Linux archive: libhaychat-screencast.so (#210) compiles in PipeWire's SPA header
# code; libpipewire itself is the system's. Windows has no PipeWire.
LINUX_ONLY_CLIENT_LICENCES=(
	repo:deploy/licenses/pipewire-COPYING.txt:licenses/pipewire-COPYING.txt
)
# The Windows client also ships the DLLs (and the code inside them) and links ENet statically.
WINDOWS_CLIENT_LICENCES=(
	"${LINUX_CLIENT_LICENCES[@]}"
	odin:vendor/sdl3/LICENSE.txt:licenses/SDL3-LICENSE.txt
	odin:vendor/sdl3/ttf/LICENSE.txt:licenses/SDL3_ttf-LICENSE.txt
	odin:vendor/sdl3/ttf/LICENSE.freetype.txt:licenses/LICENSE.freetype.txt
	odin:vendor/sdl3/ttf/LICENSE.harfbuzz.txt:licenses/LICENSE.harfbuzz.txt
	odin:vendor/sdl3/ttf/LICENSE.plutosvg.txt:licenses/LICENSE.plutosvg.txt
	odin:vendor/sdl3/ttf/LICENSE.plutovg.txt:licenses/LICENSE.plutovg.txt
	odin:vendor/sdl3/mixer/LICENSE.opus.txt:licenses/opus-LICENSE.txt
	repo:deploy/licenses/hidapi-LICENSE-bsd.txt:licenses/hidapi-LICENSE-bsd.txt
	repo:deploy/licenses/yuv2rgb-LICENSE.txt:licenses/yuv2rgb-LICENSE.txt
	repo:deploy/licenses/rnnoise-COPYING.txt:licenses/rnnoise-LICENSE.txt
	repo:deploy/licenses/webrtc-third-party.txt:licenses/webrtc-third-party.txt
	repo:deploy/licenses/abseil-LICENSE.txt:licenses/abseil-LICENSE.txt
	repo:deploy/licenses/libvpx-x86inc-LICENSE.txt:licenses/libvpx-x86inc-LICENSE.txt
	repo:deploy/licenses/mingw-w64-COPYING.txt:licenses/mingw-w64-COPYING.txt
	# haychat-picture-decoder.exe contains libwebp's decoder; the Linux one loads the system's.
	repo:deploy/licenses/libwebp-COPYING.txt:licenses/libwebp-LICENSE.txt
	repo:deploy/licenses/libwebp-PATENTS.txt:licenses/libwebp-PATENTS.txt
)

repo_dir=$(cd -- "$(dirname -- "$0")/.." >/dev/null 2>&1 && pwd)

die() {
	echo "release-artifacts.sh: $*" >&2
	exit 1
}

log_step() {
	echo "==> $*"
}

usage_error() {
	die "usage: deploy/release-artifacts.sh VERSION OUT_DIR [--windows]" \
		"| --check-licences | --stage-licences server|linux|windows DIR"
}

resolve_odin_root() {
	if [[ -n "${ODIN_ROOT:-}" ]]; then
		echo "$ODIN_ROOT"
		return 0
	fi
	command -v odin >/dev/null 2>&1 || die "odin is not on PATH (run inside ./dev.sh shell)"
	odin root
}

is_lfs_pointer() {
	head -c 64 "$1" | grep -q '^version https://git-lfs'
}

# Prints the licence table of one artifact, one SOURCE:DEST entry per line.
licence_table() {
	case "$1" in
		server) printf '%s\n' "${SERVER_LICENCES[@]}" ;;
		linux) printf '%s\n' "${LINUX_CLIENT_LICENCES[@]}" "${LINUX_ONLY_CLIENT_LICENCES[@]}" ;;
		windows) printf '%s\n' "${WINDOWS_CLIENT_LICENCES[@]}" ;;
		*) die "unknown artifact: $1 (server, linux, or windows)" ;;
	esac
}

licence_source_path() {
	local source=$1
	case "$source" in
		repo:*) echo "$repo_dir/${source#repo:}" ;;
		odin:*) echo "$odin_root/${source#odin:}" ;;
		*) die "bad licence source: $source" ;;
	esac
}

# Prints one line per problem with ARTIFACT's licence sources. A licence file that is
# missing, empty, or a Git LFS placeholder would otherwise ship broken or not at all.
licence_table_problems() {
	local artifact=$1 entry source path
	while IFS= read -r entry; do
		source=${entry%:*}
		path=$(licence_source_path "$source")
		if [[ ! -f "$path" ]]; then
			echo "$artifact: missing $path"
		elif [[ ! -s "$path" ]]; then
			echo "$artifact: empty $path"
		elif is_lfs_pointer "$path"; then
			echo "$artifact: $path is a Git LFS pointer, not the licence text"
		fi
	done < <(licence_table "$artifact")
}

# SHA-256 of a file, or of the file a Git LFS pointer stands for (its oid), so the check
# works on a checkout whose DLLs were never fetched.
content_sha256() {
	local path=$1
	if is_lfs_pointer "$path"; then
		sed -n 's/^oid sha256:\([0-9a-f]\{64\}\)$/\1/p' "$path"
	else
		sha256sum "$path" | cut -d' ' -f1
	fi
}

# Prints a problem when a shipped DLL is missing or is not the build THIRD_PARTY_NOTICES.md
# describes; ADVICE says what to re-check before pinning the new hash.
pinned_dll_problem() {
	local path=$1 expected_sha=$2 advice=$3 sha
	if [[ ! -f "$path" ]]; then
		echo "windows: missing $path"
		return 0
	fi
	sha=$(content_sha256 "$path")
	if [[ "$sha" != "$expected_sha" ]]; then
		echo "windows: ${path##*/} changed (sha256 $sha): $advice"
	fi
}

# Checks every artifact's licence sources and the required credits. Needs only the
# repository and the Odin root: no build, no Windows SDK, no Git LFS download.
check_licences() {
	local problems=() line artifact
	for artifact in server linux windows; do
		while IFS= read -r line; do
			problems+=("$line")
		done < <(licence_table_problems "$artifact")
	done

	local sdl_dir="$odin_root/vendor/sdl3" advice
	advice="re-check the third-party code it bundles (THIRD_PARTY_NOTICES.md) and the licence"
	advice+=" texts in deploy/licenses/, and pin the new SDL3_DLL_SHA256"
	line=$(pinned_dll_problem "$sdl_dir/SDL3.dll" "$SDL3_DLL_SHA256" "$advice")
	if [[ -n "$line" ]]; then
		problems+=("$line")
	fi
	advice="check the FreeType version inside it, update the FreeType credit year, and pin"
	advice+=" the new SDL3_TTF_DLL_SHA256"
	line=$(pinned_dll_problem "$sdl_dir/ttf/SDL3_ttf.dll" "$SDL3_TTF_DLL_SHA256" "$advice")
	if [[ -n "$line" ]]; then
		problems+=("$line")
	fi

	local file
	for file in THIRD_PARTY_NOTICES.md deploy/client-README-windows.txt; do
		grep -qF "$FREETYPE_CREDIT" "$repo_dir/$file" \
			|| problems+=("$file lacks the FreeType credit: $FREETYPE_CREDIT")
		# The Windows zip carries rnnoise.dll (built from source, so no hash pin above); both
		# documents must name it with its licence.
		grep -qF "rnnoise.dll" "$repo_dir/$file" \
			|| problems+=("$file does not name rnnoise.dll (RNNoise, BSD-3-Clause)")
		# The same for haychat-webrtc-apm.dll (#171: WebRTC audio processing and abseil).
		grep -qF "haychat-webrtc-apm.dll" "$repo_dir/$file" \
			|| problems+=("$file does not name haychat-webrtc-apm.dll (WebRTC, abseil)")
		# And haychat-video.dll (#206: libvpx, libyuv, the MinGW-w64 runtime).
		grep -qF "haychat-video.dll" "$repo_dir/$file" \
			|| problems+=("$file does not name haychat-video.dll (libvpx, libyuv)")
		# And haychat-picture-decoder.exe (#142: libwebp).
		grep -qF "haychat-picture-decoder.exe" "$repo_dir/$file" \
			|| problems+=("$file does not name haychat-picture-decoder.exe (libwebp)")
		grep -qF "haychat-link-opener.exe" "$repo_dir/$file" \
			|| problems+=("$file does not name haychat-link-opener.exe (#311)")
	done
	for file in THIRD_PARTY_NOTICES.md deploy/client-README-linux.txt; do
		grep -qF "libhaychat-webrtc-apm.so" "$repo_dir/$file" \
			|| problems+=("$file does not name libhaychat-webrtc-apm.so (#171)")
		grep -qF "libhaychat-video.so" "$repo_dir/$file" \
			|| problems+=("$file does not name libhaychat-video.so (#206)")
		grep -qF "libhaychat-screencast.so" "$repo_dir/$file" \
			|| problems+=("$file does not name libhaychat-screencast.so (#210)")
		grep -qF "haychat-picture-decoder" "$repo_dir/$file" \
			|| problems+=("$file does not name haychat-picture-decoder (#142)")
	done
	for file in THIRD_PARTY_NOTICES.md deploy/client-README-windows.txt \
		deploy/client-README-linux.txt; do
		grep -qF "$TWEMOJI_CREDIT" "$repo_dir/$file" \
			|| problems+=("$file lacks the Twemoji attribution: $TWEMOJI_CREDIT")
		grep -qF "$WORDS_CREDIT" "$repo_dir/$file" \
			|| problems+=("$file lacks the word list's attribution: $WORDS_CREDIT")
		grep -qF "THIRD_PARTY_NOTICES" "$repo_dir/$file" \
			|| [[ "$file" == THIRD_PARTY_NOTICES.md ]] \
			|| problems+=("$file does not point to THIRD_PARTY_NOTICES.txt")
	done

	if [[ ${#problems[@]} -gt 0 ]]; then
		printf 'release-artifacts.sh: %s\n' "${problems[@]}" >&2
		die "licence check failed (Odin root $odin_root)"
	fi
	log_step "Licence sources present for the server, Linux client, and Windows client"
}

# Copies ARTIFACT's notices and licence files into DIR (created if needed).
stage_licences() {
	local artifact=$1 dest=$2 problems entry source path
	# Validated here because licence_table runs in a subshell below, where die cannot stop us.
	case "$artifact" in
		server | linux | windows) ;;
		*) die "unknown artifact: $artifact (server, linux, or windows)" ;;
	esac
	problems=$(licence_table_problems "$artifact")
	[[ -z "$problems" ]] || die "$problems"
	while IFS= read -r entry; do
		source=${entry%:*}
		path=$(licence_source_path "$source")
		mkdir -p "$dest/$(dirname -- "${entry##*:}")"
		cp "$path" "$dest/${entry##*:}"
	done < <(licence_table "$artifact")
	if [[ "$artifact" == windows ]]; then
		# Like README.txt: CRLF line ends for Windows text editors.
		sed -i 's/$/\r/' "$dest/THIRD_PARTY_NOTICES.txt"
	fi
}

case "${1:-}" in
	--check-licences)
		[[ $# -eq 1 ]] || usage_error
		odin_root=$(resolve_odin_root)
		check_licences
		exit 0
		;;
	--stage-licences)
		[[ $# -eq 3 ]] || usage_error
		odin_root=$(resolve_odin_root)
		stage_licences "$2" "$3"
		log_step "Staged the $2 notices and licences in $3"
		exit 0
		;;
esac

[[ $# -ge 2 && $# -le 3 ]] || usage_error
version=$1
out_dir=$2
build_windows=false
if [[ $# -eq 3 ]]; then
	[[ "$3" == "--windows" ]] || die "unknown option: $3"
	build_windows=true
fi
[[ "$version" =~ ^[A-Za-z0-9._-]+$ ]] || die "VERSION may use letters, digits, . _ -"

command -v odin >/dev/null 2>&1 || die "odin is not on PATH (run inside ./dev.sh shell)"
odin_root=$(resolve_odin_root)
# Fail before a long build, so a toolchain pin bump can never drop a licence silently.
check_licences
mkdir -p "$out_dir"
out_dir=$(cd -- "$out_dir" && pwd)
work_dir=$(mktemp -d -t haychat-release.XXXXXX)
trap 'rm -rf "$work_dir"' EXIT

cd "$repo_dir"

# Writes a zip of DIR's contents (DIR itself as the top folder) to ARCHIVE. Python's zipfile
# module is used because the dev image has python3 but no zip tool.
make_zip() {
	local archive=$1 dir=$2
	(cd "$(dirname -- "$dir")" && python3 -m zipfile -c "$archive" "$(basename -- "$dir")")
}

# ── Server ────────────────────────────────────────────────────────

log_step "Building the server"
server_dir="$work_dir/haychat-server-$version"
mkdir -p "$server_dir/sql"
odin build server -o:speed -out:"$server_dir/haychat-server"
stage_licences server "$server_dir"
cp deploy/README.md "$server_dir/DEPLOY.md"
cp .env.example "$server_dir/env.example"
cp server/sql/auth_bootstrap.sql deploy/sql/make-admin.sql deploy/sql/create-invite.sql \
	deploy/sql/set-registration-mode.sql deploy/sql/set-restricted.sql \
	deploy/sql/attachment-usage.sql deploy/sql/remove-attachment.sql \
	deploy/sql/truncate-room-log.sql deploy/sql/delete-v1-history.sql \
	deploy/sql/new-history-id.sql "$server_dir/sql/"
tar -C "$work_dir" -czf "$out_dir/haychat-server-$version-linux-x86_64.tar.gz" \
	"haychat-server-$version"

# ── Linux client ──────────────────────────────────────────────────

log_step "Building the Linux client"
linux_dir="$work_dir/haychat-$version-linux"
mkdir -p "$linux_dir"
odin build client -o:speed -out:"$linux_dir/haychat-client"
# The program the client starts for each picture (#142), from next to itself.
odin build picture-decoder -o:speed -out:"$linux_dir/haychat-picture-decoder"
# The echo canceller's wrapper (#171), the video codec's (#206) and the PipeWire screen
# capture's (#210), next to the client, which loads them from there.
"$repo_dir/deploy/build-linux-webrtc-apm.sh" "$linux_dir"
"$repo_dir/deploy/build-linux-video.sh" "$linux_dir"
"$repo_dir/deploy/build-linux-screencast.sh" "$linux_dir"
stage_licences linux "$linux_dir"
sed "s/@VERSION@/$version/g" deploy/client-README-linux.txt >"$linux_dir/README.txt"
tar -C "$work_dir" -czf "$out_dir/haychat-client-$version-linux-x86_64.tar.gz" \
	"haychat-$version-linux"

# ── Windows client ────────────────────────────────────────────────

# The Windows libraries the client links and ships come from the Odin root's Windows files.
check_windows_odin_files() {
	local file
	for file in vendor/sdl3/SDL3.dll vendor/sdl3/SDL3.lib vendor/sdl3/ttf/SDL3_ttf.dll \
		vendor/sdl3/ttf/SDL3_ttf.lib vendor/sdl3/mixer/libopus-0.dll vendor/ENet/lib/enet64.lib; do
		if [[ ! -f "$odin_root/$file" ]] || is_lfs_pointer "$odin_root/$file"; then
			die "$odin_root has no $file; install the Windows files with" \
				"dev/bootstrap-odin.sh --windows $odin_root"
		fi
	done
}

if $build_windows; then
	log_step "Building the Windows client"
	check_windows_odin_files
	sysroot=$("$repo_dir/deploy/windows-sdk-root.sh")
	windows_dir="$work_dir/haychat-$version-windows"
	mkdir -p "$windows_dir"
	odin build client -target:windows_amd64 -o:speed -linker:lld \
		-windows-sdk-root:"$sysroot" -out:"$windows_dir/haychat-client.exe"
	# What a haychat:// link starts, without a console (#311). Odin has -subsystem on Windows only.
	odin build link-opener -target:windows_amd64 -o:speed -linker:lld \
		-windows-sdk-root:"$sysroot" -extra-linker-flags:/subsystem:windows \
		-out:"$windows_dir/haychat-link-opener.exe"
	# libopus-0.dll is the copy Odin ships for SDL3_mixer. The client loads it at runtime for
	# voice, looking next to haychat-client.exe first (client/opus).
	cp "$odin_root/vendor/sdl3/SDL3.dll" "$odin_root/vendor/sdl3/ttf/SDL3_ttf.dll" \
		"$odin_root/vendor/sdl3/mixer/libopus-0.dll" "$windows_dir/"
	# rnnoise.dll (noise suppression, #170) is built from the pinned RNNoise source release
	# with the same sysroot. The client loads it at runtime, next to haychat-client.exe first.
	"$repo_dir/deploy/build-windows-rnnoise.sh" "$sysroot" "$windows_dir"
	# haychat-webrtc-apm.dll (echo cancellation, #171): webrtc-audio-processing and abseil
	# from their pinned source releases, linked statically with HayChat's wrapper.
	"$repo_dir/deploy/build-windows-webrtc-apm.sh" "$sysroot" "$windows_dir"
	# haychat-video.dll (video, #206): libvpx and libyuv from pinned sources, linked
	# statically with HayChat's wrapper by the MinGW-w64 toolchain (no sysroot needed).
	"$repo_dir/deploy/build-windows-video.sh" "$windows_dir"
	# The program the client starts for each picture (#142), from next to itself, with libwebp's
	# decoder from its pinned source release linked in.
	"$repo_dir/deploy/build-windows-webp.sh" "$sysroot" "$work_dir/webp"
	"$repo_dir/deploy/build-windows-picture-decoder.sh" "$sysroot" "$work_dir/webp" \
		"$windows_dir/haychat-picture-decoder.exe" -o:speed
	stage_licences windows "$windows_dir"
	sed "s/@VERSION@/$version/g" deploy/client-README-windows.txt \
		| sed 's/$/\r/' >"$windows_dir/README.txt"
	rm -f "$out_dir/haychat-client-$version-windows-x86_64.zip"
	make_zip "$out_dir/haychat-client-$version-windows-x86_64.zip" "$windows_dir"
fi

(cd "$out_dir" && sha256sum haychat-*"-$version-"* >SHA256SUMS)
log_step "Release archives in $out_dir:"
cat "$out_dir/SHA256SUMS"
