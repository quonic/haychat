#!/usr/bin/env bash
set -euo pipefail

# Cross-builds the Windows trial of the picture decoder's lock-down (README.md) on Linux.
#
# Usage: dev/tools/picture-lockdown-trial/build.sh [OUT_DIR]
#   OUT_DIR   default build/picture-lockdown-trial; gets the trial's two programs, HayChat's own
#             picture decoder as the release builds it, and a zip with them and START-HERE.txt
#
# Needs what ./build.sh windows needs: odin on PATH, lld-link, LLVM's tools, clang-cl and python3,
# and Microsoft's libraries (deploy/windows-sdk-root.sh).

repo_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)
trial_dir=$repo_dir/dev/tools/picture-lockdown-trial
out_dir=${1:-$repo_dir/build/picture-lockdown-trial}
launcher=haychat-lockdown-trial.exe
decoder=haychat-trial-decoder.exe
product=haychat-picture-decoder.exe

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

"$repo_dir/deploy/build-windows-webp.sh" "$sysroot" "$out_dir/webp"
"$repo_dir/deploy/build-windows-picture-decoder.sh" "$sysroot" "$out_dir/webp" \
	"$out_dir/$product" -o:speed

# Notepad on an older Windows 10 shows a text without carriage returns as one line.
sed 's/$/\r/' "$trial_dir/START-HERE.txt" >"$out_dir/START-HERE.txt"
cd "$out_dir"
rm -f haychat-lockdown-trial.zip
python3 -m zipfile -c haychat-lockdown-trial.zip START-HERE.txt "$launcher" "$decoder" "$product"
sha256sum "$PWD/haychat-lockdown-trial.zip"
