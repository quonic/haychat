#!/usr/bin/env bash
set -euo pipefail
shopt -s inherit_errexit

# Runs all of the client's tests on Windows, in the virtual machine of dev/windows-vm.sh, and then
# the real client on made-up profiles (dev/windows-vm/profile-cases.ps1). Manual, never in CI: run
# it before a release. docs/windows-vm.md says more.
#
# Usage: dev/windows-client-check.sh CLIENT_DIR [TEST_PROGRAM]
#   CLIENT_DIR     the Windows client with its libraries: an unpacked release archive, or
#                  build/windows of ./build.sh windows
#   TEST_PROGRAM   the client's test program for Windows, built before. Without it this builds it,
#                  with odin on PATH, lld-link and Microsoft's libraries (deploy/windows-sdk-root.sh)
#
# HAYCHAT_CLIENT_CHECK=tests or =profiles runs only that part.
#
# The virtual machine must be running (dev/windows-vm.sh start) and keeps running. What an earlier
# check left in C:\haychat-test\client-check, \cases and \real there is deleted.

repo_dir=$(cd -- "$(dirname -- "$0")/.." >/dev/null 2>&1 && pwd)
vm=$repo_dir/dev/windows-vm.sh
# This folder is copied into the VM as it is.
out_dir=$repo_dir/build/windows-client-check/client-check
vm_dir='C:\haychat-test\client-check'
powershell='C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe'

die() {
	echo "windows-client-check.sh: $*" >&2
	exit 1
}

[[ $# -eq 1 || $# -eq 2 ]] || die "usage: dev/windows-client-check.sh CLIENT_DIR [TEST_PROGRAM]"
client_dir=$1
program=${2:-}
part=${HAYCHAT_CLIENT_CHECK:-all}
[[ "$part" =~ ^(all|tests|profiles)$ ]] || die "HAYCHAT_CLIENT_CHECK is not tests or profiles: $part"
for file in haychat-client.exe SDL3.dll SDL3_ttf.dll libopus-0.dll rnnoise.dll \
	haychat-webrtc-apm.dll haychat-video.dll; do
	[[ -f "$client_dir/$file" ]] || die "no $file in $client_dir"
done
[[ -z "$program" || -f "$program" ]] || die "no such file: $program"

# Never an older program than the source.
rm -rf "$out_dir"
# Nothing here may look for a profile in the VM's own folders.
mkdir -p "$out_dir/appdata"
cp -- "$client_dir"/*.exe "$client_dir"/*.dll "$repo_dir/dev/windows-vm/profile-cases.ps1" "$out_dir/"
if [[ "$part" != profiles ]]; then
	if [[ -n "$program" ]]; then
		cp -- "$program" "$out_dir/client-tests.exe"
	else
		sysroot=$("$repo_dir/deploy/windows-sdk-root.sh" --no-download) \
			|| die "no Windows libraries: run ./build.sh windows once, or set HAYCHAT_WINDOWS_SDK_ROOT"
		echo "==> Building the tests"
		odin build "$repo_dir/client" -build-mode:test -target:windows_amd64 -linker:lld \
			-windows-sdk-root:"$sysroot" -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true \
			-define:ODIN_TEST_FANCY=false -out:"$out_dir/client-tests.exe"
	fi
fi

echo "==> Copying them into the VM"
"$vm" ssh "foreach (\$d in '$vm_dir', 'C:\\haychat-test\\cases', 'C:\\haychat-test\\real') {
	if (Test-Path \$d) { cmd /c rmdir /s /q \$d } }"
"$vm" copy "$out_dir" C:/haychat-test/

# As the ordinary user on the desktop, like somebody who uses HayChat.
cases() {
	"$vm" desktop --cwd "$vm_dir" --env "APPDATA=$vm_dir\\appdata" --timeout 900 -- \
		"$powershell" -NoProfile -ExecutionPolicy Bypass -File "$vm_dir\\profile-cases.ps1" "$@"
}
status=0
if [[ "$part" != profiles ]]; then
	echo "==> The tests"
	# As in check.sh: a test that needs one of the libraries must not skip for want of it.
	required=()
	for name in OPUS RNNOISE WEBRTC_APM VIDEO_TESTS; do
		required+=(--env "HAYCHAT_REQUIRE_$name=1")
	done
	log=$out_dir/../client-tests.log
	"$vm" desktop --cwd "$vm_dir" --env "APPDATA=$vm_dir\\appdata" "${required[@]}" \
		--timeout 1200 -- "$vm_dir\\client-tests.exe" 2>&1 | tee "$log" || status=1
	grep -q 'All tests were successful' "$log" || status=1
	echo "==> Skipped on Windows, all or a part of the test:"
	sed -nE 's/^\[WARN.*[[:punct:]]([A-Za-z0-9_]+)\(\)\] (skipp(ed|ing).*)$/  \1: \2/p' "$log" | sort | uniq -c
fi
if [[ "$part" != tests ]]; then
	echo "==> Real profiles"
	cases -Only none
	"$vm" ssh "powershell -NoProfile -ExecutionPolicy Bypass -File $vm_dir\\profile-cases.ps1 -Prepare" \
		>/dev/null
	cases || status=1
fi
((status == 0)) && echo "==> Everything passed" || echo "==> Something failed" >&2
exit "$status"
