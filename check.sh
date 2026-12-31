#!/usr/bin/env bash
set -euo pipefail

# Runs the compile checks and every test suite the way CI does. Tests fail on any memory
# leak or bad free, so ownership mistakes are caught before review.
#
# Usage: ./check.sh   (needs odin on PATH; `./dev.sh check` runs it in the dev container)

script_dir=$(cd -- "$(dirname -- "$0")" >/dev/null 2>&1 && pwd)
cd "$script_dir"

test_flags=(-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_FANCY=false)

# The Opus and voice engine tests skip when libopus cannot be loaded. CI must not skip them
# silently, so a missing libopus fails the suite here. HAYCHAT_REQUIRE_OPUS=0 allows the skip.
export HAYCHAT_REQUIRE_OPUS=${HAYCHAT_REQUIRE_OPUS:-1}
# The same for RNNoise (librnnoise.so.0, #170): the noise suppression tests skip without it.
# HAYCHAT_REQUIRE_RNNOISE=0 allows the skip.
export HAYCHAT_REQUIRE_RNNOISE=${HAYCHAT_REQUIRE_RNNOISE:-1}
# The same for echo cancellation (#171): the wrapper around the system's webrtc-audio-processing
# 2.x is built here, and the tests load it from HAYCHAT_WEBRTC_APM_LIBRARY.
# HAYCHAT_REQUIRE_WEBRTC_APM=0 allows the skip (and the build to fail).
export HAYCHAT_REQUIRE_WEBRTC_APM=${HAYCHAT_REQUIRE_WEBRTC_APM:-1}
apm_dir=$(mktemp -d -t haychat-webrtc-apm.XXXXXX)
video_dir=$(mktemp -d -t haychat-video.XXXXXX)
screencast_dir=$(mktemp -d -t haychat-screencast.XXXXXX)
server_dir=$(mktemp -d -t haychat-server.XXXXXX)
picture_dir=$(mktemp -d -t haychat-picture.XXXXXX)
trap 'rm -rf "$apm_dir" "$video_dir" "$screencast_dir" "$server_dir" "$picture_dir"' EXIT
echo "==> deploy/build-linux-webrtc-apm.sh"
if deploy/build-linux-webrtc-apm.sh "$apm_dir"; then
	export HAYCHAT_WEBRTC_APM_LIBRARY="$apm_dir/libhaychat-webrtc-apm.so"
elif [[ "$HAYCHAT_REQUIRE_WEBRTC_APM" == "1" ]]; then
	exit 1
fi
# The same for video (#206): the wrapper around the system's libvpx and libyuv is built here,
# and the codec and engine tests load it from HAYCHAT_VIDEO_LIBRARY.
# HAYCHAT_REQUIRE_VIDEO_TESTS=0 allows the skip (and the build to fail).
export HAYCHAT_REQUIRE_VIDEO_TESTS=${HAYCHAT_REQUIRE_VIDEO_TESTS:-1}
echo "==> deploy/build-linux-video.sh"
if deploy/build-linux-video.sh "$video_dir"; then
	export HAYCHAT_VIDEO_LIBRARY="$video_dir/libhaychat-video.so"
elif [[ "$HAYCHAT_REQUIRE_VIDEO_TESTS" == "1" ]]; then
	exit 1
fi
# The same for screen sharing on Linux (#210): the PipeWire wrapper is built here and the
# screen source tests load it from HAYCHAT_SCREENCAST_LIBRARY; they also run the mock
# ScreenCast portal on a private dbus-daemon and X11 capture on Xvfb.
# HAYCHAT_REQUIRE_SCREENCAST_TESTS=0 allows the skips (and the build to fail).
export HAYCHAT_REQUIRE_SCREENCAST_TESTS=${HAYCHAT_REQUIRE_SCREENCAST_TESTS:-1}
echo "==> deploy/build-linux-screencast.sh"
if deploy/build-linux-screencast.sh "$screencast_dir"; then
	export HAYCHAT_SCREENCAST_LIBRARY="$screencast_dir/libhaychat-screencast.so"
elif [[ "$HAYCHAT_REQUIRE_SCREENCAST_TESTS" == "1" ]]; then
	exit 1
fi

# The rules that neither the compiler nor a test sees, first because it takes a second.
echo "==> dev/lint.sh"
dev/lint.sh
echo "==> odin test dev/tools/repo-lint"
odin test dev/tools/repo-lint "${test_flags[@]}" -vet -strict-style

# Release archives and the server image must carry every licence their contents need. This
# needs only the Odin root, so a pin bump that drops or moves a licence file fails here.
echo "==> deploy/release-artifacts.sh --check-licences"
deploy/release-artifacts.sh --check-licences

echo "==> odin check server"
odin check server

# A test that needs PostgreSQL passes without it, so one that is missing from the list in
# dev/live-proof.sh runs nowhere and nobody notices.
echo "==> dev/live-proof.sh runs every PostgreSQL test"
sql_tests_asking=$(awk '
	/^[[:alnum:]_]+ :: proc/ { name = $1 }
	/^[[:space:]]*\/\// || /^DATABASE_SQL_TEST_ENV ::/ { next }
	/DATABASE_SQL_TEST_ENV/ { print "server." name }' server/*_test.odin | LC_ALL=C sort -u)
sql_tests_listed=$(grep -E '^SQL_(FAILURE_TEST|TESTS)\+?=' dev/live-proof.sh |
	grep -oE 'server\.[[:alnum:]_]+' | LC_ALL=C sort -u)
if [[ -z "$sql_tests_asking" || "$sql_tests_asking" != "$sql_tests_listed" ]]; then
	echo "SQL_TESTS in dev/live-proof.sh is not the tests that ask for DATABASE_SQL_TEST_ENV:" >&2
	echo "(first column: asks and is not listed; second: listed and does not ask)" >&2
	LC_ALL=C comm -3 <(echo "$sql_tests_asking") <(echo "$sql_tests_listed") >&2
	exit 1
fi

# A failed assert ends its test without the test's defers. A lock that one of them gives back is
# then held for good, and the next test that takes it hangs the whole run (#292). So a test holds
# a lock of its package through a procedure that gives it back with testing.cleanup, as
# testHoldLock does. A helper that cannot fail may lock and unlock. A lock is the package's by its
# name alone or as a field of a package-level value; a field of anything else is an object that
# goes with its test.
#
# This reads lines, not Odin, and does not see: a helper that cannot fail itself but calls one
# that asserts between its lock and its unlock; a lock held with defer in a procedure that has a
# testing.cleanup for something else; a lock taken through a pointer.
echo "==> failed tests give their locks back"
package_values=$(find client server common picture-decoder -name '*.odin' \
	-exec sed -nE 's/^([[:alnum:]_]+) *:(=|[^:]).*/\1/p' {} + | sort -u)
held_locks=$(find client server common picture-decoder -name '*_test.odin' -exec \
	env PACKAGE_VALUES="$package_values" awk '
	BEGIN {
		count = split(ENVIRON["PACKAGE_VALUES"], names, "\n")
		for (i = 1; i <= count; i++) packages[names[i]] = 1
	}
	# Whether the lock in the text that match found is one of the package.
	function ofPackage(name) {
		sub(/^[^&]*&/, "", name)
		sub(/\)$/, "", name)
		return !index(name, ".") || substr(name, 1, index(name, ".") - 1) in packages
	}
	/^[[:alnum:]_]+ :: proc/ { at = 0; unlocks = 0; cleanup = 0; fails = 0 }
	# Comments, also behind code, but not what looks like one in a string.
	{ sub(/\/\/[^"]*$/, "") }
	/testing\.cleanup\(/ { cleanup = 1 }
	/\^testing\.T|assertf?\(|panicf?\(/ { fails = 1 }
	match($0, /sync\.[a-z_]*unlock\(&[[:alnum:]_.]+\)/) {
		if (ofPackage(substr($0, RSTART, RLENGTH))) unlocks = 1
		next
	}
	match($0, /sync\.[a-z_]*(lock|guard)\(&[[:alnum:]_.]+\)/) {
		if (ofPackage(substr($0, RSTART, RLENGTH))) { at = FNR; line = $0 }
	}
	/^}/ {
		if (at && !cleanup && (fails || !unlocks)) print FILENAME ":" at ":" line
		at = 0
	}' {} +)
if [[ -n "$held_locks" ]]; then
	echo "$held_locks" >&2
	echo "use testHoldLock (client), routerTestLock (server) or testing.cleanup" >&2
	exit 1
fi

# libpq's own calls wait for PostgreSQL without a limit (#291). The server's statements go through
# databaseExec and databaseExecParams (server/database_statement.odin); tests may use libpq's.
echo "==> the server runs no statement without a limit"
if grep -nE 'pg\.(exec|exec_params|prepare|exec_prepared|describe_[a-z]+|close_[a-z]+|fn)\>' \
	--exclude='*_test.odin' server/*.odin; then
	echo "use databaseExec or databaseExecParams (server/database_statement.odin)" >&2
	exit 1
fi

# The test hooks (HAYCHAT_TEST_*, such as the server's sweep trigger, #144) exist only in the
# builds the tests and proofs make: no release build file turns one on, and a server built
# without a define, as they build it, has none in it. The proofs check their plain clients.
echo "==> no test hooks in release builds"
release_build_files=(deploy build.sh build.ps1 .forgejo/workflows/release.yml)
if ! ls -d "${release_build_files[@]}" >/dev/null ||
	grep -rn HAYCHAT_TEST_ "${release_build_files[@]}"; then
	echo "A release build file is missing or names a HAYCHAT_TEST_ define" >&2
	exit 1
fi
odin build server -out:"$server_dir/haychat-server"
if grep -q HAYCHAT_TEST_ "$server_dir/haychat-server"; then
	echo "A normal server build contains a HAYCHAT_TEST_ hook" >&2
	exit 1
fi

# The picture decoder (#142): the ordinary program, and the two builds that prove its lock-down
# (one tries to get out, the other never locks itself down).
echo "==> odin build picture-decoder"
odin check picture-decoder -vet -strict-style
odin build picture-decoder -o:speed -out:"$picture_dir/haychat-picture-decoder"
odin build picture-decoder -o:speed -out:"$picture_dir/test-attempts" \
	-define:HAYCHAT_TEST_PICTURE_ATTEMPTS=true
odin build picture-decoder -o:speed -out:"$picture_dir/test-no-lockdown" \
	-define:HAYCHAT_TEST_PICTURE_NO_LOCKDOWN=true
if grep -q HAYCHAT_TEST_ "$picture_dir/haychat-picture-decoder" ||
	! grep -q HAYCHAT_TEST_ "$picture_dir/test-attempts" ||
	! grep -q HAYCHAT_TEST_ "$picture_dir/test-no-lockdown"; then
	echo "The normal picture decoder has a HAYCHAT_TEST_ hook, or a test build has none" >&2
	exit 1
fi

# The Windows one is only checked here, since nothing here can run it: dev/windows-picture-check.sh
# builds and runs it in a virtual machine.
echo "==> odin check picture-decoder and client/picturehost (windows_amd64)"
odin check picture-decoder -target:windows_amd64 -vet -strict-style \
	-define:HAYCHAT_PICTURE_WEBP=true
odin check picture-decoder -target:windows_amd64 -vet -strict-style \
	-define:HAYCHAT_TEST_PICTURE_ATTEMPTS=true -define:HAYCHAT_TEST_PICTURE_NO_LOCKDOWN=true
odin check picture-decoder/attempts/targeting -no-entry-point -target:windows_amd64 \
	-vet -strict-style
odin check client/picturehost -no-entry-point -target:windows_amd64 -vet -strict-style
# `odin check` leaves tests out without a word, and a program for Windows cannot be linked without
# Microsoft's libraries, which the dev image does not have. So the tests are checked as ordinary
# files, in a copy without the mark that makes them tests.
echo "==> odin check their tests (windows_amd64)"
mkdir -p "$picture_dir/windows-tests/client"
cp -r client/picture client/picturehost "$picture_dir/windows-tests/client/"
cp -r picture-decoder "$picture_dir/windows-tests/"
find "$picture_dir/windows-tests" -name '*_test.odin' -exec sed -i '/^#+test$/d' {} +
if ! grep -q '^testEveryAttemptIsRefused ::' \
	"$picture_dir/windows-tests/client/picturehost/host_windows_amd64_test.odin" ||
	grep -rq '^#+test' "$picture_dir/windows-tests"; then
	echo "The Windows tests moved, or are still marked as tests" >&2
	exit 1
fi
odin check "$picture_dir/windows-tests/client/picturehost" -no-entry-point \
	-target:windows_amd64 -vet -strict-style
odin check "$picture_dir/windows-tests/picture-decoder" -target:windows_amd64 -vet -strict-style \
	-define:HAYCHAT_PICTURE_WEBP=true

echo "==> odin check client (linux_amd64)"
odin check client -target:linux_amd64

# Checking does not link, so the Windows target is verified from Linux.
echo "==> odin check client (windows_amd64)"
odin check client -target:windows_amd64

echo "==> odin test common"
odin test common "${test_flags[@]}"

echo "==> odin test common/enetdatagram"
odin test common/enetdatagram "${test_flags[@]}" -vet -strict-style

# In a zone with daylight saving, so the local times in the edit history are checked in winter
# and summer (client/local_time_test.odin). The rule string needs no zone database.
echo "==> odin test client"
TZ="CET-1CEST,M3.5.0,M10.5.0/3" odin test client "${test_flags[@]}"

# The fault hooks (client/voice_faults.odin, ClientVideoFaults in client/video_network.odin) exist
# only in a HAYCHAT_TEST_FAULTS build, so their unit tests run in one; dev/voice-proof.sh and
# dev/video-proof.sh exercise the hooks end to end.
echo "==> odin test client (HAYCHAT_TEST_FAULTS, fault hooks only)"
fault_tests=client.testVoiceReceiveFaultsAreAbsentFromNormalBuilds
fault_tests+=,client.testVoiceReceiveFaultsDropAndDelayDeterministically
fault_tests+=,client.testVoiceReceiveFaultsStallOnce
fault_tests+=,client.testVideoFaultsAreAbsentFromNormalBuilds,client.testVideoFaultsLoseEvenly
fault_tests+=,client.testVideoFaultsKnowRepairsByTheirFlag
odin test client "${test_flags[@]}" -define:HAYCHAT_TEST_FAULTS=true \
	-define:ODIN_TEST_NAMES="$fault_tests"

# A second computer for an account (#86) exists only in a HAYCHAT_TEST_DEVICE_LISTS build until its
# last package (client/test_device.odin), for dev/device-proof.sh.
echo "==> odin test client (HAYCHAT_TEST_DEVICE_LISTS, the test device only)"
device_tests=client.testDeviceFileIsAbsentFromNormalBuilds
device_tests+=,client.testDeviceAddWritesAnotherComputer
odin test client "${test_flags[@]}" -define:HAYCHAT_TEST_DEVICE_LISTS=true \
	-define:ODIN_TEST_NAMES="$device_tests"

echo "==> odin test client/ui"
odin test client/ui "${test_flags[@]}"

# The bidirectional algorithm (#333) against Unicode's own test files; without the package that has
# them (dev/install-packages.sh) those tests would only skip.
echo "==> odin test client/bidi"
HAYCHAT_REQUIRE_BIDI_TESTS=${HAYCHAT_REQUIRE_BIDI_TESTS:-1} \
	odin test client/bidi "${test_flags[@]}" -vet -strict-style

# The system's fonts, with fonts the tests make; without libfontconfig those of the Linux side would
# only skip.
echo "==> odin test client/systemfont"
HAYCHAT_REQUIRE_SYSTEM_FONT_TESTS=${HAYCHAT_REQUIRE_SYSTEM_FONT_TESTS:-1} \
	odin test client/systemfont "${test_flags[@]}" -vet -strict-style

# The session bus client that push-to-talk and screen sharing use, against buses that never answer
# (#368).
echo "==> odin test client/dbusload"
HAYCHAT_REQUIRE_HOTKEY_TESTS=${HAYCHAT_REQUIRE_HOTKEY_TESTS:-1} \
	odin test client/dbusload "${test_flags[@]}" -vet -strict-style

# The global push-to-talk backends against Xvfb and a mock portal on a private dbus-daemon
# (dev/install-packages.sh installs them); without them the tests would only skip.
echo "==> odin test client/hotkey"
HAYCHAT_REQUIRE_HOTKEY_TESTS=${HAYCHAT_REQUIRE_HOTKEY_TESTS:-1} \
	odin test client/hotkey "${test_flags[@]}" -vet -strict-style

# Whether the desktop asks for less motion (#142), against a mock portal on a dbus-daemon like the
# hotkeys' one.
echo "==> odin test client/motion"
HAYCHAT_REQUIRE_HOTKEY_TESTS=${HAYCHAT_REQUIRE_HOTKEY_TESTS:-1} \
	odin test client/motion "${test_flags[@]}" -vet -strict-style

# The count of flashes (#142) against WCAG's words, read slowly, with random patterns. As fast as
# the client has it, because the bound on what a picture may cost is a time as well.
echo "==> odin test client/flash"
HAYCHAT_FLASH_RUNS=${HAYCHAT_FLASH_RUNS:-300} \
	odin test client/flash "${test_flags[@]}" -o:speed -vet -strict-style

# Screen capture on Linux (#210): the ScreenCast portal client against a mock portal on a
# private dbus-daemon, and XShm capture on Xvfb.
echo "==> odin test client/screencast"
odin test client/screencast "${test_flags[@]}" -vet -strict-style

echo "==> odin test client/rnnoise"
odin test client/rnnoise "${test_flags[@]}" -vet -strict-style

echo "==> odin test client/webrtcapm"
odin test client/webrtcapm "${test_flags[@]}" -vet -strict-style

echo "==> odin test client/vpx"
odin test client/vpx "${test_flags[@]}" -vet -strict-style

# Pictures: files read for their size and turn and cleaned of their details (#142, #287), the
# decoders on our own and on hostile files, and the client's side with real processes, which must
# not get out of the lock-down. Without libwebp or the builds above they would skip;
# HAYCHAT_REQUIRE_PICTURE_TESTS=0 allows it.
export HAYCHAT_REQUIRE_PICTURE_TESTS=${HAYCHAT_REQUIRE_PICTURE_TESTS:-1}
echo "==> odin test client/picture"
odin test client/picture "${test_flags[@]}" -vet -strict-style

echo "==> odin test picture-decoder"
odin test picture-decoder "${test_flags[@]}" -vet -strict-style

echo "==> odin test client/picturehost"
HAYCHAT_PICTURE_TEST_DECODERS="$picture_dir" \
	odin test client/picturehost "${test_flags[@]}" -vet -strict-style

# The same 100,000 changed pictures of each kind every time, so this finds what a change broke.
# For new ones: dev/picture-fuzz.sh.
echo "==> dev/tools/picture-fuzz with AddressSanitizer"
odin build dev/tools/picture-fuzz -o:speed -sanitize:address -vet -strict-style \
	-out:"$picture_dir/picture-fuzz"
fuzz_jobs=()
for kind in png jpeg gif header profile; do
	# A decoder leaves its memory to the end of its process, so leaks are not looked for.
	ASAN_OPTIONS=detect_leaks=0 "$picture_dir/picture-fuzz" "$kind" 0 100000 \
		"$picture_dir/$kind.number" &
	fuzz_jobs+=("$kind:$!")
done
for job in "${fuzz_jobs[@]}"; do
	if ! wait "${job#*:}"; then
		echo "dev/tools/picture-fuzz ${job%:*} failed at case" \
			"$(cat "$picture_dir/${job%:*}.number")" >&2
		exit 1
	fi
done

# Which GIFs the count of flashes stops (its clips are not in the repository).
echo "==> odin check dev/tools/gif-flashes"
odin check dev/tools/gif-flashes -vet -strict-style

echo "==> odin test client/toneanalysis"
odin test client/toneanalysis "${test_flags[@]}"

# The live voice proof's tone checker (dev/voice-proof.sh builds and runs it).
echo "==> odin test dev/tools/voice-check"
odin test dev/tools/voice-check "${test_flags[@]}"

# The accounts dev/e2ee-signin-measure.sh seeds (#259).
echo "==> odin check dev/tools/key-seed"
odin check dev/tools/key-seed

# The recording forwarder of dev/sign-in-proof.sh (#290).
echo "==> odin check dev/tools/udp-tap"
odin check dev/tools/udp-tap -vet -strict-style

# The crowd of dev/registration-proof.sh (#419).
echo "==> odin check dev/tools/many-peers"
odin check dev/tools/many-peers

# What Windows starts for a haychat:// link (#311): its main is Windows only.
echo "==> odin check link-opener (windows_amd64)"
odin check link-opener -target:windows_amd64 -vet -strict-style

echo "==> odin test link-opener"
odin test link-opener "${test_flags[@]}" -vet -strict-style

# The #172 WASAPI capture probe: Windows only, so it is checked for Windows (checking does not
# link) and its platform-neutral parts are tested here.
echo "==> odin check dev/tools/wasapi-probe (windows_amd64)"
odin check dev/tools/wasapi-probe -target:windows_amd64 -vet -strict-style

echo "==> odin test dev/tools/wasapi-probe"
odin test dev/tools/wasapi-probe "${test_flags[@]}" -vet -strict-style

# The trial of a lock-down for the picture decoder on Windows (#142, I0): Windows only as well.
echo "==> odin check dev/tools/picture-lockdown-trial (windows_amd64)"
odin check dev/tools/picture-lockdown-trial/launcher -target:windows_amd64 -vet -strict-style
odin check dev/tools/picture-lockdown-trial/decoder -target:windows_amd64 -vet -strict-style

# Router and database tests share process-wide state, so the server suite runs serially.
echo "==> odin test server"
odin test server "${test_flags[@]}" -define:ODIN_TEST_THREADS=1

# Device lists (#86, DEVICE_LISTS_ENABLED in server/database_devices.odin) are refused by a normal
# build until an account can have a second device: testDeviceGateIsClosed fails in the run above if
# they are not. The router's tests of them do something only in this build, so the suite runs again.
echo "==> odin test server (HAYCHAT_TEST_DEVICE_LISTS)"
odin test server "${test_flags[@]}" -define:ODIN_TEST_THREADS=1 \
	-define:HAYCHAT_TEST_DEVICE_LISTS=true

# The sweep trigger (server/attachment_sweep_trigger.odin, #144) exists only in a
# HAYCHAT_TEST_SWEEP build, so its unit test runs in one; dev/attachment-proof.sh uses it.
echo "==> odin test server (HAYCHAT_TEST_SWEEP, sweep trigger only)"
sweep_tests=server.testAttachmentSweepTriggerIsAbsentFromNormalBuilds
sweep_tests+=,server.testAttachmentSweepTriggerRunsTheHourlyPasses
odin test server "${test_flags[@]}" -define:ODIN_TEST_THREADS=1 \
	-define:HAYCHAT_TEST_SWEEP=true -define:ODIN_TEST_NAMES="$sweep_tests"
