#!/usr/bin/env bash
set -euo pipefail

# Cross-builds the Windows trial of the picture decoder's lock-down (README.md) on Linux.
#
# Usage: dev/tools/picture-lockdown-trial/build.sh [OUT_DIR]
#   OUT_DIR   default build/picture-lockdown-trial; gets the two programs and a zip with both
#
# Needs odin on PATH, lld-link and python3, and Microsoft's libraries as ./build.sh windows
# does (deploy/windows-sdk-root.sh).

repo_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)
trial_dir=$repo_dir/dev/tools/picture-lockdown-trial
out_dir=${1:-$repo_dir/build/picture-lockdown-trial}
launcher=haychat-lockdown-trial.exe
decoder=haychat-trial-decoder.exe

if ! sysroot=$("$repo_dir/deploy/windows-sdk-root.sh" --no-download); then
	echo "build.sh: no Windows libraries: run ./build.sh windows once, or set" \
		"HAYCHAT_WINDOWS_SDK_ROOT" >&2
	exit 1
fi
mkdir -p "$out_dir"
flags=(-target:windows_amd64 -o:speed -vet -strict-style -linker:lld
	-windows-sdk-root:"$sysroot")

odin build "$trial_dir/launcher" "${flags[@]}" -out:"$out_dir/$launcher"

# No console, which would start a process of its own. And bcrypt.dll, which Odin's random numbers
# would bring, only when it is needed, which is never: Windows loads it on a second thread, that
# one does not have the token for the start, and some starts would fail.
link_flags="/SUBSYSTEM:WINDOWS /ENTRY:wmainCRTStartup /DELAYLOAD:bcrypt.dll delayimp.lib"
odin build "$trial_dir/decoder" "${flags[@]}" -extra-linker-flags:"$link_flags" \
	-out:"$out_dir/$decoder"

cd "$out_dir"
rm -f haychat-lockdown-trial.zip
python3 -m zipfile -c haychat-lockdown-trial.zip "$launcher" "$decoder"
echo "$out_dir/haychat-lockdown-trial.zip"
