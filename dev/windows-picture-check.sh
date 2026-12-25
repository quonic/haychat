#!/usr/bin/env bash
set -euo pipefail
shopt -s inherit_errexit

# Runs the picture tests on Windows, in the virtual machine of dev/windows-vm.sh (#142): what
# decodes the pictures, and the client's side with real processes, which must not get out of the
# lock-down. Manual, never in CI: run it after a change to picture-decoder, client/picturehost, the
# Odin pin or libwebp. docs/windows-vm.md says more.
#
# Usage: dev/windows-picture-check.sh [FILE...]
#   FILE   a picture to show with `client --picture-check` as well
#
# HAYCHAT_PICTURE_LONG_MINUTES=N also lets decoders play GIFs, and wait with one, for N minutes:
# Windows does work of its own in every process after a while. After a change to the lock-down use
# 35, on every Windows there is.
#
# The virtual machine must be running (dev/windows-vm.sh start) and keeps running. Needs odin with
# its Windows files on PATH, lld-link, LLVM's tools and clang-cl, and Microsoft's libraries as
# ./build.sh windows does (deploy/windows-sdk-root.sh).

repo_dir=$(cd -- "$(dirname -- "$0")/.." >/dev/null 2>&1 && pwd)
vm=$repo_dir/dev/windows-vm.sh
# This folder is copied into the VM as it is.
out_dir=$repo_dir/build/windows-picture-check/pictures
vm_dir='C:\haychat-test\pictures'

die() {
	echo "windows-picture-check.sh: $*" >&2
	exit 1
}

for file in "$@"; do
	[[ -f "$file" ]] || die "no such file: $file"
done
long_minutes=${HAYCHAT_PICTURE_LONG_MINUTES:-0}
[[ "$long_minutes" =~ ^(0|[1-9][0-9]*)$ ]] \
	|| die "HAYCHAT_PICTURE_LONG_MINUTES is not a whole number: $long_minutes"
sysroot=$("$repo_dir/deploy/windows-sdk-root.sh" --no-download) \
	|| die "no Windows libraries: run ./build.sh windows once, or set HAYCHAT_WINDOWS_SDK_ROOT"
# Never an older program than the source.
rm -rf "$out_dir"
mkdir -p "$out_dir"

webp_dir=$repo_dir/build/windows-picture-check/webp
"$repo_dir/deploy/build-windows-webp.sh" "$sysroot" "$webp_dir"

echo "==> Building the decoders and the tests"
flags=(-target:windows_amd64 -linker:lld -windows-sdk-root:"$sysroot")
test_flags=("${flags[@]}" -build-mode:test -vet -strict-style
	-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_FANCY=false)
build_decoder() {
	"$repo_dir/deploy/build-windows-picture-decoder.sh" "$sysroot" "$webp_dir" \
		"$out_dir/$1.exe" -o:speed -vet -strict-style "${@:2}"
}
jobs=()
wait_for_builds() {
	local job
	for job in "${jobs[@]}"; do
		wait "$job" || die "a build failed"
	done
	jobs=()
}
# Two at a time.
build_decoder haychat-picture-decoder &
jobs+=($!)
build_decoder test-attempts -define:HAYCHAT_TEST_PICTURE_ATTEMPTS=true &
jobs+=($!)
wait_for_builds
build_decoder test-no-lockdown -define:HAYCHAT_TEST_PICTURE_ATTEMPTS=true \
	-define:HAYCHAT_TEST_PICTURE_NO_LOCKDOWN=true &
jobs+=($!)
odin build "$repo_dir/client/picturehost" "${test_flags[@]}" -out:"$out_dir/host-tests.exe" &
jobs+=($!)
wait_for_builds
odin build "$repo_dir/picture-decoder" "${test_flags[@]}" -out:"$out_dir/decoder-tests.exe" \
	-define:HAYCHAT_PICTURE_WEBP=true -extra-linker-flags:"/LIBPATH:$webp_dir" &
jobs+=($!)
if [[ $# -gt 0 ]]; then
	odin build "$repo_dir/client" "${flags[@]}" -o:speed -out:"$out_dir/haychat-client.exe" &
	jobs+=($!)
fi
wait_for_builds
if ((long_minutes > 0)); then
	odin build "$repo_dir/client/picturehost" "${test_flags[@]}" -out:"$out_dir/long-test.exe" \
		-define:ODIN_TEST_NAMES=picturehost.testPlayersLiveLong
fi
if grep -q HAYCHAT_TEST_ "$out_dir/haychat-picture-decoder.exe" \
	|| ! grep -q HAYCHAT_TEST_ "$out_dir/test-no-lockdown.exe"; then
	die "the normal picture decoder has a HAYCHAT_TEST_ hook, or the test build has none"
fi

checked=()
if [[ $# -gt 0 ]]; then
	odin_root=$(odin root)
	cp "$odin_root/vendor/sdl3/SDL3.dll" "$odin_root/vendor/sdl3/ttf/SDL3_ttf.dll" "$out_dir/"
	for file in "$@"; do
		cp -- "$file" "$out_dir/"
		checked+=("$vm_dir\\${file##*/}")
	done
fi

echo "==> Copying them into the VM"
"$vm" ssh "if (Test-Path $vm_dir) { Remove-Item -Recurse -Force $vm_dir }"
"$vm" copy "$out_dir" C:/haychat-test/

# As the ordinary user on the desktop: a session of its own is what a lock-down could be broken out
# of.
run() {
	echo "==> $1"
	"$vm" desktop --cwd "$vm_dir" --env "HAYCHAT_PICTURE_TEST_DECODERS=$vm_dir" \
		--env HAYCHAT_REQUIRE_PICTURE_TESTS=1 "${run_options[@]}" -- "$vm_dir\\$1" "${@:2}"
}
run_options=(--timeout 300)
status=0
run decoder-tests.exe || status=1
run host-tests.exe || status=1
if [[ ${#checked[@]} -gt 0 ]]; then
	run haychat-client.exe --picture-check "${checked[@]}" || status=1
fi
if ((long_minutes > 0)); then
	run_options=(--env "HAYCHAT_PICTURE_LONG_MINUTES=$long_minutes"
		--timeout $((long_minutes * 60 + 120)))
	run long-test.exe || status=1
fi
exit "$status"
