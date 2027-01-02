#!/usr/bin/env bash
set -euo pipefail

# Checks the client's Wayland screen share source (screen:portal, #210) end to end in a
# throwaway dev container: a private PipeWire and WirePlumber, a stand-in screen cast node
# (dev/tools/screencast-producer.c: a known picture in BGRx, RGBx, NV12 or 10 bits per
# colour, a size change, a stop, or DMA-BUF only), and a fake portal
# (dev/tools/screencast-fake-portal, the unit tests' mock ScreenCast portal on a private
# dbus-daemon) whose OpenPipeWireRemote connects to that PipeWire. `client --screen-check` then
# goes through the portal flow, negotiates the stream through libhaychat-screencast.so and reads
# the frames. Never the host's PipeWire, the host's portal or a real screen. Manual, not in CI
# (it installs PipeWire in the container).
#
# Usage: dev/screencast-pipewire-check.sh   (needs podman and network access for the packages)

runHost() {
	local repoDir
	repoDir=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
	# The dev image (Odin, pipewire-devel); the repository is only read from /src.
	exec "$repoDir/dev.sh" shell bash /src/dev/screencast-pipewire-check.sh --in-container
}

# ---------------------------------------------------------------------------------------------
# Everything below runs inside the container, with its own runtime directory and buses.

WORK=/work
LOGS=$WORK/logs
failures=0
scenario=""
producerPid=""
portalPid=""
portalAddress=""

log() {
	echo "==> $*"
}

fail() {
	echo "FAIL [$scenario]: $*" >&2
	failures=$((failures + 1))
}

pass() {
	echo "  ok: $*"
}

installTools() {
	log "installing PipeWire and WirePlumber in the container"
	mkdir -p "$WORK" "$LOGS"
	if ! dnf install -y -q --setopt=install_weak_deps=False pipewire wireplumber \
		pipewire-utils jq >"$WORK/dnf.log" 2>&1; then
		cat "$WORK/dnf.log" >&2
		exit 1
	fi
	echo "  $(pipewire --version | tail -1), $(wireplumber --version | tail -1)"
}

buildTools() {
	log "building libhaychat-screencast.so, the test producer, the fake portal and the client"
	/src/deploy/build-linux-screencast.sh "$WORK/lib"
	# shellcheck disable=SC2046
	cc -std=c11 -O2 -Wall -Wextra -Wno-unused-parameter -Wno-missing-field-initializers \
		$(pkg-config --cflags libpipewire-0.3) -o "$WORK/producer" \
		/src/dev/tools/screencast-producer.c $(pkg-config --libs libpipewire-0.3)
	odin build /src/dev/tools/screencast-fake-portal -out:"$WORK/fake-portal"
	odin build /src/client -out:"$WORK/haychat-client"
}

startAudio() {
	mkdir -p "$XDG_RUNTIME_DIR" "$XDG_CONFIG_HOME" "$XDG_STATE_HOME"
	chmod 700 "$XDG_RUNTIME_DIR"
	dbus-daemon --session --fork --address="$DBUS_SESSION_BUS_ADDRESS"
	pipewire >"$LOGS/pipewire.log" 2>&1 &
	local tries=0
	until pw-cli info 0 >/dev/null 2>&1; do
		if ((tries >= 50)); then
			echo "PipeWire did not start" >&2
			tail -20 "$LOGS/pipewire.log" >&2
			exit 1
		fi
		sleep 0.1
		tries=$((tries + 1))
	done
	wireplumber >"$LOGS/wireplumber.log" 2>&1 &
	sleep 1
	pass "private PipeWire and WirePlumber at $XDG_RUNTIME_DIR"
}

# Starts the producer with the given arguments and waits for its node ID.
startProducer() {
	local name=${scenario// /-}
	"$WORK/producer" "$@" >"$LOGS/$name.producer.out" 2>"$LOGS/$name.producer.err" &
	producerPid=$!
	local tries=0
	until grep -q '^node_id=' "$LOGS/$name.producer.out" 2>/dev/null; do
		if ((tries >= 50)) || ! kill -0 "$producerPid" 2>/dev/null; then
			fail "the producer did not create its node"
			cat "$LOGS/$name.producer.err" >&2
			return 1
		fi
		sleep 0.1
		tries=$((tries + 1))
	done
	nodeID=$(sed -n 's/^node_id=//p' "$LOGS/$name.producer.out" | head -1)
}

# Starts the fake portal for nodeID; its stdin is a FIFO the scenario writes commands to.
startPortal() {
	local name=${scenario// /-}
	rm -f "$WORK/portal.in"
	mkfifo "$WORK/portal.in"
	"$WORK/fake-portal" --node "$nodeID" --remote "$XDG_RUNTIME_DIR/pipewire-0" \
		--dir "$XDG_RUNTIME_DIR" <"$WORK/portal.in" >"$LOGS/$name.portal.out" \
		2>"$LOGS/$name.portal.err" &
	portalPid=$!
	exec 7>"$WORK/portal.in"
	local tries=0
	until grep -q '^address=' "$LOGS/$name.portal.out" 2>/dev/null; do
		if ((tries >= 50)) || ! kill -0 "$portalPid" 2>/dev/null; then
			fail "the fake portal did not start"
			cat "$LOGS/$name.portal.err" >&2
			return 1
		fi
		sleep 0.1
		tries=$((tries + 1))
	done
	portalAddress=$(sed -n 's/^address=//p' "$LOGS/$name.portal.out" | head -1)
}

stopScenario() {
	if [[ -n $portalPid ]]; then
		exec 7>&- || true
		wait "$portalPid" 2>/dev/null || true
		portalPid=""
	fi
	if [[ -n $producerPid ]]; then
		kill "$producerPid" 2>/dev/null || true
		wait "$producerPid" 2>/dev/null || true
		producerPid=""
	fi
}

# Runs the client's screen check against the fake portal; the JSON summary goes to $result.
runCheck() {
	local name=${scenario// /-}
	set +e
	"$WORK/haychat-client" --screen-check screen:portal@15 --bus "$portalAddress" "$@" \
		>"$LOGS/$name.check.json" 2>"$LOGS/$name.check.err"
	checkStatus=$?
	set -e
	result=$(tail -1 "$LOGS/$name.check.json")
	echo "  client: $(cat "$LOGS/$name.check.err" | tr '\n' ' ')"
}

expectJSON() {
	local filter=$1 description=$2
	if jq -e "$filter" >/dev/null <<<"$result"; then
		pass "$description"
	else
		fail "$description: $filter is false for $result"
	fi
}

expectStatus() {
	if [[ $checkStatus == "$1" ]]; then
		pass "exit status $1"
	else
		fail "want exit status $1, got $checkStatus"
	fi
}

# The format that the producer was asked for, last.
expectNegotiated() {
	local got
	got=$(sed -n 's/^producer: format \([^ ]*\) .*/\1/p' \
		"$LOGS/${scenario// /-}.producer.err" | tail -1)
	if [[ $got == "$1" ]]; then
		pass "the producer sends $1"
	else
		fail "want the producer to send $1, got ${got:-no format}"
	fi
}

PROBES=(--probe 4,4 --probe 100,100 --probe 600,300)

runScenarios() {
	scenario="BGRx frames"
	log "$scenario (640x360 BGRx, restore token, cursor and persist asked)"
	if startProducer --size 640x360 --format BGRx && startPortal; then
		runCheck --frames 30 --persist "${PROBES[@]}"
		expectStatus 0
		expectJSON '.frames == 30 and .width == 640 and .height == 360' "30 frames of 640x360"
		expectJSON '.format == "BGRX"' "negotiated BGRx"
		expectJSON '[.probes[].rgb] == ["ffffff","ff0000","0000ff"]' "the picture's colours"
		expectJSON '.fps > 12 and .fps < 17' "paced at about 15 fps"
		expectJSON '.restoreToken == "token-1"' "the portal's restore token"
		echo record >&7
		sleep 0.3
		if grep -q 'cursor=2 persist=2' "$LOGS/${scenario// /-}.portal.out"; then
			pass "SelectSources asked for an embedded cursor and persistence"
		else
			fail "SelectSources options: $(grep record "$LOGS/${scenario// /-}.portal.out")"
		fi
	fi
	stopScenario

	scenario="RGBx frames"
	log "$scenario"
	if startProducer --size 640x360 --format RGBx && startPortal; then
		runCheck --frames 20 "${PROBES[@]}"
		expectStatus 0
		expectJSON '.format == "RGBX"' "negotiated RGBx"
		expectJSON '[.probes[].rgb] == ["ffffff","ff0000","0000ff"]' "the picture's colours"
	fi
	stopScenario

	scenario="NV12 frames"
	log "$scenario"
	if startProducer --size 640x360 --format NV12 && startPortal; then
		runCheck --frames 20 "${PROBES[@]}"
		expectStatus 0
		expectJSON '.format == "NV12" and .width == 640 and .height == 360' "negotiated NV12"
		expectJSON '[.probes[].rgb] == ["ebebeb","515151","292929"]' "the picture's luma"
	fi
	stopScenario

	# A monitor with 10 bits per colour may offer nothing else in shared memory (#429).
	local format client
	for format in xRGB_210LE xBGR_210LE ARGB_210LE ABGR_210LE; do
		scenario="$format frames"
		log "$scenario"
		client=BGRX
		if [[ $format == ?BGR_* ]]; then client=RGBX; fi
		if startProducer --size 640x360 --format "$format" && startPortal; then
			runCheck --frames 20 "${PROBES[@]}"
			expectStatus 0
			expectNegotiated "$format"
			expectJSON ".format == \"$client\"" "brought down to 8 bits as $client"
			expectJSON '[.probes[].rgb] == ["ffffff","ff0000","0000ff"]' "the picture's colours"
		fi
		stopScenario
	done

	scenario="8 bits before 10"
	log "$scenario (xRGB_210LE offered first, then RGBx)"
	if startProducer --size 640x360 --format xRGB_210LE --also RGBx && startPortal; then
		runCheck --frames 20 "${PROBES[@]}"
		expectStatus 0
		expectNegotiated RGBx
		expectJSON '[.probes[].rgb] == ["ffffff","ff0000","0000ff"]' "the picture's colours"
	fi
	stopScenario

	scenario="size change"
	log "$scenario (640x360, then 800x450 after 30 frames)"
	if startProducer --size 640x360 --resize-after 30 --resize 800x450 && startPortal; then
		runCheck --frames 60 --probe 700,400
		expectStatus 0
		expectJSON '.sizes == ["640x360","800x450"]' "both sizes, in order"
		expectJSON '.width == 800 and .height == 450 and .formatChanges >= 2' "renegotiated"
		expectJSON '.probes[0].rgb == "0000ff"' "the new size's picture"
	fi
	stopScenario

	scenario="stream ends"
	log "$scenario (the producer stops after 45 frames)"
	if startProducer --size 640x360 --stop-after 45 && startPortal; then
		runCheck --frames 1000 --seconds 20
		expectStatus 3
		expectJSON '.frames > 5 and (.ended | length) > 0' "ended with a reason"
		echo "  reason: $(jq -r .ended <<<"$result")"
	fi
	stopScenario

	scenario="stopped from the desktop"
	log "$scenario (the portal's Closed signal)"
	if startProducer --size 640x360 && startPortal; then
		runCheck --frames 1000 --seconds 20 &
		local checkPid=$!
		sleep 3
		echo close >&7
		wait "$checkPid" || true
		# runCheck ran in a subshell: read its output here.
		result=$(tail -1 "$LOGS/${scenario// /-}.check.json")
		expectJSON '.ended == "the screen share was stopped from the desktop"' "the desktop's stop"
		expectJSON '.frames > 20' "frames until then"
	fi
	stopScenario

	scenario="DMA-BUF only"
	log "$scenario (shared memory is all the client accepts)"
	if startProducer --size 640x360 --dmabuf-only && startPortal; then
		runCheck --frames 10 --seconds 20
		expectStatus 1
		expectJSON '.opened == false' "refused"
		echo "  reason: $(jq -r .error <<<"$result")"
	fi
	stopScenario
	scenario=""
}

runContainer() {
	export HOME=/root
	export XDG_RUNTIME_DIR=$WORK/run
	export XDG_CONFIG_HOME=$WORK/config
	export XDG_STATE_HOME=$WORK/state
	export DBUS_SESSION_BUS_ADDRESS=unix:path=$XDG_RUNTIME_DIR/bus
	export HAYCHAT_SCREENCAST_LIBRARY=$WORK/lib/libhaychat-screencast.so
	unset WAYLAND_DISPLAY DISPLAY
	installTools
	buildTools
	startAudio
	runScenarios
	if ((failures > 0)); then
		echo "screencast-pipewire-check: $failures check(s) failed (logs in the container)" >&2
		tail -n 30 "$LOGS"/*.err >&2 || true
		exit 1
	fi
	log "the portal source negotiates, reads, follows size changes and ends as designed"
}

if [[ ${1:-} == --in-container ]]; then
	runContainer
else
	runHost
fi
