#!/usr/bin/env bash
set -euo pipefail

# Installs the Odin release pinned in dev/toolchain.env into an Odin root, from the release
# archives on GitHub, each checked against its pinned SHA-256. The PostgreSQL bindings are
# HayChat's own package in server/pg, not a pin here.
#
# Used by dev/Containerfile (which Forgejo CI builds too), deploy/Containerfile, and
# ./build.sh. Changing dev/toolchain.env or this script changes the dev image tag, so
# `./dev.sh` rebuilds the image on its next run.
#
# Usage: dev/bootstrap-odin.sh [--windows] [odin_root]   (default: odin/ in the repository)
#   --windows   also install the Windows archive's files: odin.exe, its linker and LLVM-C.dll,
#               and the vendor collection's Windows libraries (SDL3.dll, SDL3.lib, enet64.lib
#               and the rest). The Windows client's cross-build and its licence check need
#               them; the Linux archive has none.
#
# The two archives hold the same base, core and vendor sources (the Windows one with CRLF line
# ends), so both share one root: the first archive installed provides every file, and later
# ones add only the files the root does not have yet. The root's .haychat-odin file records
# the release and the archives in it. A root whose release differs from the pin is emptied and
# installed again; a non-empty directory without that file is never touched.

script_dir=$(cd -- "$(dirname -- "$0")" >/dev/null 2>&1 && pwd)

die() {
	echo "bootstrap-odin.sh: $*" >&2
	exit 1
}

# Reads KEY=VALUE pins from toolchain.env into pin_KEY variables.
read_pins() {
	local file=$1 line key value
	[[ -f "$file" ]] || die "missing $file"
	while IFS= read -r line || [[ -n "$line" ]]; do
		line=${line%$'\r'}
		[[ -z "$line" || "$line" == \#* ]] && continue
		[[ "$line" =~ ^([A-Z0-9_]+)=([^[:space:]]+)$ ]] || die "bad line in $file: $line"
		key=${BASH_REMATCH[1]}
		value=${BASH_REMATCH[2]}
		printf -v "pin_$key" '%s' "$value"
	done <"$file"
}

want_windows=false
odin_root=
for arg in "$@"; do
	case "$arg" in
		--windows) want_windows=true ;;
		-*) die "unknown option: $arg" ;;
		*)
			[[ -z "$odin_root" ]] || die "usage: dev/bootstrap-odin.sh [--windows] [odin_root]"
			odin_root=$arg
			;;
	esac
done
odin_root=${odin_root:-$script_dir/../odin}

read_pins "$script_dir/toolchain.env"
release=${pin_ODIN_RELEASE:?toolchain.env has no ODIN_RELEASE}
commit=${pin_ODIN_COMMIT:?toolchain.env has no ODIN_COMMIT}
linux_asset=${pin_ODIN_LINUX_AMD64_ASSET:?toolchain.env has no ODIN_LINUX_AMD64_ASSET}
windows_asset=${pin_ODIN_WINDOWS_AMD64_ASSET:?toolchain.env has no ODIN_WINDOWS_AMD64_ASSET}
base_url="https://github.com/odin-lang/Odin/releases/download/$release"

for tool in curl tar sha256sum; do
	command -v "$tool" >/dev/null 2>&1 || die "$tool is required"
done
if $want_windows; then
	command -v unzip >/dev/null 2>&1 || die "unzip is required for --windows"
fi

mkdir -p "$odin_root"
odin_root=$(cd -- "$odin_root" && pwd)
stamp="$odin_root/.haychat-odin"

stamp_value() {
	if [[ -f "$stamp" ]]; then
		sed -n "s/^$1=//p" "$stamp" | head -n 1
	fi
}

installed_release=$(stamp_value release)
installed_platforms=" $(stamp_value platforms) "
if [[ ! -f "$stamp" ]]; then
	if [[ -n "$(ls -A "$odin_root")" ]]; then
		die "$odin_root is not empty and was not installed by this script;" \
			"pass an empty or new directory"
	fi
elif [[ "$installed_release" != "$release" ]]; then
	echo "==> Replacing Odin $installed_release in $odin_root with $release"
	find "$odin_root" -mindepth 1 -delete
	installed_platforms="  "
fi
if [[ ! -f "$stamp" ]]; then
	printf 'release=%s\nplatforms=\n' "$release" >"$stamp"
fi

work_dir=$(mktemp -d -t haychat-odin.XXXXXX)
trap 'rm -rf "$work_dir"' EXIT

# Downloads, checks and extracts one archive, then moves every file the root lacks into it.
install_platform() {
	local platform=$1 asset=$2 sha=$3
	[[ -n "$sha" ]] || die "toolchain.env has no checksum for $asset"
	echo "==> Downloading $asset"
	# A connection can stall without failing, which would hold up a CI job until its limit. Below
	# 100 kB/s for 10 seconds counts as a timeout, which --retry then retries. Not over HTTP/2:
	# there, the retries stay on the connection that stalled.
	curl -fL --http1.1 --retry 5 --speed-limit 100000 --speed-time 10 --progress-bar \
		-o "$work_dir/$asset" "$base_url/$asset"
	echo "$sha  $work_dir/$asset" | sha256sum -c --quiet - \
		|| die "$asset does not match its pinned SHA-256 in dev/toolchain.env"

	local extract="$work_dir/$platform"
	mkdir -p "$extract"
	case "$asset" in
		*.zip) unzip -q "$work_dir/$asset" -d "$extract" ;;
		*) tar -xzf "$work_dir/$asset" -C "$extract" ;;
	esac
	rm -f "$work_dir/$asset"

	# Each archive holds a single top-level folder (dist/, odin-linux-amd64-nightly+DATE/).
	local entries=("$extract"/*)
	[[ ${#entries[@]} -eq 1 && -d "${entries[0]}" ]] \
		|| die "$asset does not hold a single top-level folder"
	local src=${entries[0]} path
	(cd "$src" && find . -mindepth 1 -type d -print0) | while IFS= read -r -d '' path; do
		mkdir -p "$odin_root/$path"
	done
	(cd "$src" && find . \( -type f -o -type l \) -print0) | while IFS= read -r -d '' path; do
		if [[ ! -e "$odin_root/$path" && ! -L "$odin_root/$path" ]]; then
			mv "$src/$path" "$odin_root/$path"
		fi
	done
	rm -rf "$extract"

	installed_platforms+="$platform "
	local words
	read -r -a words <<<"$installed_platforms"
	printf 'release=%s\nplatforms=%s\n' "$release" "${words[*]}" >"$stamp"
}

if [[ "$installed_platforms" != *" linux "* ]]; then
	install_platform linux "$linux_asset" "${pin_ODIN_LINUX_AMD64_SHA256:-}"
fi
if $want_windows && [[ "$installed_platforms" != *" windows "* ]]; then
	install_platform windows "$windows_asset" "${pin_ODIN_WINDOWS_AMD64_SHA256:-}"
fi

[[ -x "$odin_root/odin" ]] || die "$odin_root/odin is missing or not executable"
version=$("$odin_root/odin" version)
[[ "$version" == *":${commit:0:7}"* ]] \
	|| die "$odin_root/odin reports '$version', not commit ${commit:0:7} (dev/toolchain.env)"
echo "$version"
