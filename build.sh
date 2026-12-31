#!/usr/bin/env bash
# The pin_* variables come from dev/toolchain.env through read_pins.
# shellcheck disable=SC2154
set -euo pipefail

# Builds HayChat from source on Linux with the Odin release the project pins
# (dev/toolchain.env), which it downloads into odin/. No containers: the system libraries come
# from your distribution, and `./build.sh deps` says which packages provide them.
#
# Usage: ./build.sh [COMMAND...] [--debug]
#
# Commands (default: linux):
#   linux        the server and the Linux client             -> build/linux/
#   server       the server only                             -> build/linux/haychat-server
#   client       the Linux client, its picture decoder and wrapper libraries  -> build/linux/
#   windows      the Windows client, cross-built from Linux  -> build/windows/
#   all          linux and windows
#   deps         check the system libraries and tools, and print the packages to install
#   odin         install the pinned Odin into odin/ (the build commands do this themselves)
#   odin-latest  print the newest Odin release's pins in dev/toolchain.env's format
#   clean        remove build/linux/ and build/windows/
#
# Options:
#   --debug      build with -debug instead of -o:speed
#
# The Windows client needs the Odin release's Windows files (fetched into the same odin/),
# Microsoft's MSVC CRT and Windows SDK libraries (downloaded with xwin after you accept
# Microsoft's licence; see deploy/windows-sdk-root.sh), and lld-link. Its picture decoder needs
# clang-cl and LLVM's tools for WebP pictures. Its rnnoise.dll,
# haychat-webrtc-apm.dll and haychat-video.dll come from the HayChat release pinned in
# dev/toolchain.env. Building those from source, and release archives with licences, is
# deploy/release-artifacts.sh's job.
#
# See docs/building.md.

repo_dir=$(cd -- "$(dirname -- "$0")" >/dev/null 2>&1 && pwd)
odin_root="$repo_dir/odin"
odin="$odin_root/odin"
linux_out="$repo_dir/build/linux"
windows_out="$repo_dir/build/windows"

die() {
	echo "build.sh: $*" >&2
	exit 1
}

log_step() {
	echo "==> $*"
}

warn() {
	echo "build.sh: warning: $*" >&2
}

usage() {
	sed -n '/^# Usage:/,/^# See docs/p' "$0" | sed 's/^# \{0,1\}//'
}

# ── Pins ──────────────────────────────────────────────────────────

# Reads dev/toolchain.env into pin_KEY variables (the same parser as dev/bootstrap-odin.sh).
read_pins() {
	local file="$repo_dir/dev/toolchain.env" line
	while IFS= read -r line || [[ -n "$line" ]]; do
		line=${line%$'\r'}
		[[ -z "$line" || "$line" == \#* ]] && continue
		[[ "$line" =~ ^([A-Z0-9_]+)=([^[:space:]]+)$ ]] || die "bad line in $file: $line"
		printf -v "pin_${BASH_REMATCH[1]}" '%s' "${BASH_REMATCH[2]}"
	done <"$file"
}

# ── Dependencies ──────────────────────────────────────────────────

distro_family() {
	local id="" id_like=""
	if [[ -r /etc/os-release ]]; then
		# shellcheck source=/dev/null
		id=$(. /etc/os-release && echo "${ID:-}")
		# shellcheck source=/dev/null
		id_like=$(. /etc/os-release && echo "${ID_LIKE:-}")
	fi
	case " $id $id_like " in
		*" fedora "* | *" rhel "*) echo fedora ;;
		*" debian "* | *" ubuntu "*) echo debian ;;
		*" arch "*) echo arch ;;
		*) echo other ;;
	esac
}

have_tool() {
	command -v "$1" >/dev/null 2>&1
}

# The dynamic linker's cache (ldconfig -p), read once.
library_cache=
library_cache_read=false

# True when FILE (libfoo.so for linking, libfoo.so.N at runtime) is in the dynamic linker's
# cache, or else in clang's library search path.
have_library() {
	if ! $library_cache_read; then
		local ldconfig
		for ldconfig in ldconfig /sbin/ldconfig /usr/sbin/ldconfig; do
			if have_tool "$ldconfig"; then
				library_cache=$("$ldconfig" -p 2>/dev/null || true)
				break
			fi
		done
		library_cache_read=true
	fi
	if grep -q "^[[:space:]]*$1 (" <<<"$library_cache"; then
		return 0
	fi
	local path
	have_tool clang || return 1
	path=$(clang -print-file-name="$1" 2>/dev/null) || return 1
	[[ "$path" == /* && -e "$path" ]]
}

have_pkgconfig() {
	have_tool pkg-config && pkg-config --exists "$1"
}

# One dependency per line: KIND|CHECK|WHAT|FEDORA|DEBIAN|ARCH|TARGETS
#   KIND     required (the build fails without it) or optional (a feature is off without it)
#   CHECK    tool:NAME, lib:FILE or pc:MODULE
#   TARGETS  the build commands that need it: server, client, windows
# Package names are for Fedora 44, Debian 13 / Ubuntu 25.04 and Arch; "-" means the
# distribution does not package it.
DEPENDENCIES=()
dependency() {
	DEPENDENCIES+=("$1|$2|$3|$4|$5|$6|$7")
}

dependency required tool:clang "Odin links with clang" \
	clang clang clang "server client windows"
dependency required lib:libenet.so "ENet networking" \
	enet-devel libenet-dev enet "server client"
dependency required lib:libpq.so "PostgreSQL client library" \
	libpq-devel libpq-dev postgresql-libs server
dependency required lib:libSDL3.so "SDL3 window and audio" \
	SDL3-devel libsdl3-dev sdl3 client
dependency required lib:libSDL3_ttf.so "SDL3_ttf text" \
	SDL3_ttf-devel libsdl3-ttf-dev sdl3_ttf client
dependency optional lib:libopus.so.0 "voice (Opus codec)" \
	opus libopus0 opus client
dependency optional lib:librnnoise.so.0 "noise suppression (RNNoise)" \
	rnnoise - rnnoise client
dependency optional tool:pkg-config "building the wrapper libraries" \
	pkgconf-pkg-config pkg-config pkgconf client
dependency optional "pc:webrtc-audio-processing-2 >= 2.0" "echo cancellation (WebRTC APM 2)" \
	"webrtc-audio-processing-devel gcc-c++" - webrtc-audio-processing client
dependency optional "pc:vpx >= 1.8" "video (libvpx)" \
	libvpx-devel libvpx-dev libvpx client
dependency optional lib:libyuv.so "video (libyuv)" \
	libyuv-devel libyuv-dev libyuv client
dependency optional "pc:libpipewire-0.3 >= 0.3.40" "screen sharing on Wayland (PipeWire)" \
	pipewire-devel libpipewire-0.3-dev libpipewire client
dependency optional lib:libwebp.so.7 "WebP pictures" \
	libwebp libwebp7 libwebp client
dependency optional lib:libfontconfig.so.1 "text in Chinese, Arabic, Thai and other scripts" \
	fontconfig libfontconfig1 fontconfig client
dependency optional lib:libX11.so.6 "screen sharing and push-to-talk on X11" \
	libX11 libx11-6 libx11 client
dependency optional lib:libXext.so.6 "screen sharing on X11 (MIT-SHM)" \
	libXext libxext6 libxext client
dependency optional lib:libXfixes.so.3 "screen sharing on X11 (cursor)" \
	libXfixes libxfixes3 libxfixes client
dependency optional lib:libXrandr.so.2 "screen sharing on X11 (mode changes)" \
	libXrandr libxrandr2 libxrandr client
dependency optional lib:libdbus-1.so.3 "push-to-talk and screen sharing on Wayland (portals)" \
	dbus-libs libdbus-1-3 dbus client
dependency required tool:lld-link "linking the Windows client" \
	lld lld lld windows
dependency required tool:llvm-readobj "checking the Windows picture decoder" \
	llvm llvm llvm windows
dependency optional tool:clang-cl "WebP pictures in the Windows client" \
	clang clang-tools clang windows
dependency optional tool:llvm-lib "WebP pictures in the Windows client" \
	llvm llvm llvm windows
dependency required tool:unzip "unpacking the Windows archives" \
	unzip unzip unzip windows

check_dependency() {
	local check=$1
	case "$check" in
		tool:*) have_tool "${check#tool:}" ;;
		lib:*) have_library "${check#lib:}" ;;
		pc:*) have_pkgconfig "${check#pc:}" ;;
	esac
}

# Checks the dependencies of the given targets, prints a report and the install command.
# Returns 1 when a required one is missing.
check_dependencies() {
	local targets=" $* " family entry kind check what fedora debian arch needed
	local missing_required=0 missing_any=false packages=() unpackaged=()
	family=$(distro_family)
	for tool in curl tar sha256sum; do
		have_tool "$tool" || die "$tool is required"
	done
	echo "Dependencies for: $*"
	for entry in "${DEPENDENCIES[@]}"; do
		IFS='|' read -r kind check what fedora debian arch needed <<<"$entry"
		local wanted=false target
		for target in $needed; do
			[[ "$targets" == *" $target "* ]] && wanted=true
		done
		$wanted || continue
		if check_dependency "$check"; then
			printf '  ok       %-40s %s\n' "${check#*:}" "$what"
			continue
		fi
		printf '  %-8s %-40s %s\n' "MISSING" "${check#*:}" "$what ($kind)"
		missing_any=true
		if [[ "$kind" == required ]]; then
			missing_required=1
		fi
		local package
		case "$family" in
			fedora) package=$fedora ;;
			debian) package=$debian ;;
			arch) package=$arch ;;
			*) package="" ;;
		esac
		if [[ "$package" == "-" ]]; then
			unpackaged+=("$what")
		elif [[ -n "$package" ]]; then
			local words
			read -r -a words <<<"$package"
			packages+=("${words[@]}")
		fi
	done
	if [[ ${#packages[@]} -gt 0 ]]; then
		local unique
		unique=$(printf '%s\n' "${packages[@]}" | awk '!seen[$0]++' | tr '\n' ' ')
		case "$family" in
			fedora) echo "Install them with: sudo dnf install $unique" ;;
			debian) echo "Install them with: sudo apt install $unique" ;;
			arch) echo "Install them with: sudo pacman -S --needed $unique" ;;
		esac
	elif [[ "$family" == other ]] && $missing_any; then
		echo "Install the missing libraries' development packages from your distribution."
	fi
	local item
	for item in "${unpackaged[@]}"; do
		echo "Your distribution does not package what $item needs; the client runs without it."
	done
	return "$missing_required"
}

# ── Odin ──────────────────────────────────────────────────────────

ensure_odin() {
	local args=()
	if [[ "${1:-}" == windows ]]; then
		args+=(--windows)
	fi
	log_step "Odin $pin_ODIN_RELEASE in odin/"
	"$repo_dir/dev/bootstrap-odin.sh" "${args[@]}" "$odin_root" \
		|| die "could not install Odin into $odin_root"
	# The odin binary finds its collections through ODIN_ROOT when it is set; a ODIN_ROOT from
	# your environment must not point it at another Odin.
	export ODIN_ROOT="$odin_root"
}

print_latest_odin() {
	have_tool python3 || die "odin-latest needs python3"
	python3 -I - <<'EOF'
import json, urllib.request

def get(url):
    request = urllib.request.Request(url, headers={"Accept": "application/vnd.github+json"})
    with urllib.request.urlopen(request) as response:
        return json.load(response)

api = "https://api.github.com/repos/odin-lang/Odin"
release = get(api + "/releases/latest")
tag = release["tag_name"]
ref = get(api + "/git/ref/tags/" + tag)["object"]
if ref["type"] == "tag":
    ref = get(ref["url"])["object"]

# The name and sha256 of the release's one archive for a platform. The name is matched by its
# words, not built from the tag: dev-2026-12a's archives end in -christmas.
def archive(system, extension):
    found = [
        asset for asset in release["assets"]
        if asset["name"].endswith(extension)
        and {"odin", system, "amd64"} <= set(asset["name"][:-len(extension)].split("-"))
    ]
    if len(found) != 1:
        names = ", ".join(asset["name"] for asset in found) or "none"
        raise SystemExit(f"{tag}: expected one {system} amd64 {extension} archive, found {names}")
    name, digest = found[0]["name"], found[0].get("digest") or ""
    if not digest.startswith("sha256:"):
        raise SystemExit(f"{name}: no sha256 digest in the release; download it and hash it")
    return name, digest[len("sha256:"):]

linux_name, linux_sha = archive("linux", ".tar.gz")
windows_name, windows_sha = archive("windows", ".zip")

print(f"ODIN_RELEASE={tag}")
print(f"ODIN_COMMIT={ref['sha']}")
print(f"ODIN_LINUX_AMD64_ASSET={linux_name}")
print(f"ODIN_LINUX_AMD64_SHA256={linux_sha}")
print(f"ODIN_WINDOWS_AMD64_ASSET={windows_name}")
print(f"ODIN_WINDOWS_AMD64_SHA256={windows_sha}")
EOF
}

# ── Builds ────────────────────────────────────────────────────────

build_flags=(-o:speed)

build_server() {
	log_step "Building the server"
	mkdir -p "$linux_out"
	"$odin" build server "${build_flags[@]}" -out:"$linux_out/haychat-server"
}

build_linux_client() {
	log_step "Building the Linux client"
	mkdir -p "$linux_out"
	"$odin" build client "${build_flags[@]}" -out:"$linux_out/haychat-client"

	# The program the client starts for each picture (#142), from next to itself.
	log_step "Building the picture decoder"
	"$odin" build picture-decoder "${build_flags[@]}" -out:"$linux_out/haychat-picture-decoder"

	# The wrapper libraries the client loads from next to itself. Each one is optional: without
	# it the client starts and only that feature is off.
	local wrapper
	for wrapper in webrtc-apm:"echo cancellation" video:video screencast:"Wayland screen sharing"; do
		local name=${wrapper%%:*} feature=${wrapper#*:}
		log_step "Building the $feature wrapper (deploy/build-linux-$name.sh)"
		if ! "$repo_dir/deploy/build-linux-$name.sh" "$linux_out"; then
			warn "skipped the $feature wrapper; the client runs without $feature"
		fi
	done
}

build_windows_client() {
	log_step "Building the Windows client"
	local sysroot
	if ! sysroot=$("$repo_dir/deploy/windows-sdk-root.sh" --no-download); then
		if [[ -z "${HAYCHAT_ACCEPT_MSVC_LICENSE:-}" ]]; then
			[[ -t 0 ]] || die "the Windows client needs Microsoft's MSVC CRT and Windows SDK" \
				"libraries: set HAYCHAT_ACCEPT_MSVC_LICENSE=1 to download them with xwin," \
				"or HAYCHAT_WINDOWS_SDK_ROOT to a winsysroot you have"
			cat <<'EOF'
The Windows client links against Microsoft's MSVC C runtime and Windows SDK libraries.
xwin (https://github.com/Jake-Shadle/xwin) downloads them, about 1 GB, into
~/.cache/haychat-xwin (or HAYCHAT_XWIN_CACHE), and doing so accepts Microsoft's licence
terms for the Visual Studio build tools and the Windows SDK on your behalf.
EOF
			local answer
			read -r -p "Accept Microsoft's licence terms and download them? [y/N] " answer
			[[ "$answer" == [yY] || "$answer" == [yY][eE][sS] ]] \
				|| die "the Windows client was not built"
			export HAYCHAT_ACCEPT_MSVC_LICENSE=1
		fi
		sysroot=$("$repo_dir/deploy/windows-sdk-root.sh")
	fi

	mkdir -p "$windows_out"
	"$odin" build client -target:windows_amd64 "${build_flags[@]}" -linker:lld \
		-windows-sdk-root:"$sysroot" -out:"$windows_out/haychat-client.exe"
	# What a haychat:// link starts, without a console (#311). Odin has -subsystem on Windows only.
	"$odin" build link-opener -target:windows_amd64 "${build_flags[@]}" -linker:lld \
		-windows-sdk-root:"$sysroot" -extra-linker-flags:/subsystem:windows \
		-out:"$windows_out/haychat-link-opener.exe"
	# SDL3, SDL3_ttf, and the libopus the client loads for voice, from Odin's vendor collection.
	cp "$odin_root/vendor/sdl3/SDL3.dll" "$odin_root/vendor/sdl3/ttf/SDL3_ttf.dll" \
		"$odin_root/vendor/sdl3/mixer/libopus-0.dll" "$windows_out/"
	fetch_release_dlls "$windows_out"

	# The program the client starts for each picture (#142), from next to itself, with libwebp
	# built from its source: Windows has none, and the decoder may not load a DLL.
	log_step "Building the picture decoder"
	local webp_dir="$repo_dir/.cache/webp-windows"
	if ! "$repo_dir/deploy/build-windows-webp.sh" "$sysroot" "$webp_dir"; then
		warn "built the picture decoder without libwebp; the client shows no WebP pictures"
		webp_dir=""
	fi
	PATH="$odin_root:$PATH" "$repo_dir/deploy/build-windows-picture-decoder.sh" "$sysroot" \
		"$webp_dir" "$windows_out/haychat-picture-decoder.exe" "${build_flags[@]}"
}

# Copies rnnoise.dll, haychat-webrtc-apm.dll and haychat-video.dll from the pinned HayChat
# release's Windows zip (cached in .cache/haychat-dlls/) into DIR.
fetch_release_dlls() {
	local dest=$1 tag=$pin_HAYCHAT_DLL_RELEASE sha=$pin_HAYCHAT_DLL_ZIP_SHA256
	local name="haychat-client-$tag-windows-x86_64.zip"
	local cache="$repo_dir/.cache/haychat-dlls"
	local zip="$cache/$name"
	mkdir -p "$cache"
	if [[ ! -f "$zip" ]] || ! echo "$sha  $zip" | sha256sum -c --quiet - >/dev/null 2>&1; then
		log_step "Downloading the Windows DLLs from HayChat $tag"
		curl -fL --retry 3 --progress-bar -o "$zip.part" "$pin_HAYCHAT_DLL_BASE_URL/$tag/$name"
		echo "$sha  $zip.part" | sha256sum -c --quiet - \
			|| die "$name does not match HAYCHAT_DLL_ZIP_SHA256 in dev/toolchain.env"
		mv "$zip.part" "$zip"
	fi
	local dll listing
	listing=$(unzip -Z1 "$zip")
	for dll in rnnoise.dll haychat-webrtc-apm.dll haychat-video.dll; do
		if grep -q "/$dll\$" <<<"$listing"; then
			unzip -q -o -j "$zip" "*/$dll" -d "$dest"
		else
			rm -f "$dest/$dll"
			warn "HayChat $tag has no $dll; the Windows client runs without it" \
				"(move HAYCHAT_DLL_RELEASE in dev/toolchain.env to a release that has it)"
		fi
	done
}

# ── Main ──────────────────────────────────────────────────────────

commands=()
for arg in "$@"; do
	case "$arg" in
		--debug) build_flags=(-debug) ;;
		-h | --help | help)
			usage
			exit 0
			;;
		linux | server | client | windows | all | deps | odin | odin-latest | clean)
			commands+=("$arg")
			;;
		*) die "unknown command or option: $arg (./build.sh help)" ;;
	esac
done
[[ ${#commands[@]} -gt 0 ]] || commands=(linux)

read_pins
want_server=false
want_client=false
want_windows=false
for command in "${commands[@]}"; do
	case "$command" in
		linux)
			want_server=true
			want_client=true
			;;
		server) want_server=true ;;
		client) want_client=true ;;
		windows) want_windows=true ;;
		all)
			want_server=true
			want_client=true
			want_windows=true
			;;
		deps)
			check_dependencies server client windows
			exit $?
			;;
		odin)
			"$repo_dir/dev/bootstrap-odin.sh" "$odin_root"
			exit 0
			;;
		odin-latest)
			print_latest_odin
			exit 0
			;;
		clean)
			rm -rf "$linux_out" "$windows_out"
			log_step "Removed build/linux and build/windows"
			exit 0
			;;
	esac
done

targets=()
$want_server && targets+=(server)
$want_client && targets+=(client)
$want_windows && targets+=(windows)
check_dependencies "${targets[@]}" || die "install the missing required packages first"

if $want_windows; then
	ensure_odin windows
else
	ensure_odin
fi

$want_server && build_server
$want_client && build_linux_client
$want_windows && build_windows_client

log_step "Done:"
for dir in "$linux_out" "$windows_out"; do
	if [[ -d "$dir" ]]; then
		(cd "$repo_dir" && ls -1d "${dir#"$repo_dir"/}"/*)
	fi
done
