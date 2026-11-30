#!/usr/bin/env bash
set -euo pipefail

# Checks the camera source (#209) on SDL's real PipeWire camera driver, in a throwaway container
# with its own D-Bus, PipeWire and WirePlumber: GStreamer's videotestsrc behind pipewiresink
# stands in for cameras (Video/Source nodes), so no real camera is ever opened and the host's
# PipeWire session is never reached (the container gets no host sockets or devices). It builds
# the client and runs `client --camera-probe` against them: the device list and the mode the
# source picks, frames with their rate and a BMP of one, an MJPG-only camera refused, a camera
# removed while it streams, and the V4L2 driver with no devices. Manual, not in CI (it needs
# podman and the network for the packages); see docs/video-manual-test.md.
#
# Only the repository is mounted (read-only); the container has no host devices, no host
# PipeWire or D-Bus socket, and no XDG runtime directory of the host.
#
# Usage: dev/video-camera-check.sh   (runs in the dev image, built by ./dev.sh if missing)
#
# Environment:
#   HAYCHAT_CAMERA_CHECK_KEEP   a host directory to copy the logs and frame BMPs into

runHost() {
	local repoDir keepArgs=()
	repoDir=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
	if ! command -v podman >/dev/null; then
		echo "video-camera-check: podman is required" >&2
		exit 1
	fi
	if [[ -n ${HAYCHAT_CAMERA_CHECK_KEEP:-} ]]; then
		mkdir -p "$HAYCHAT_CAMERA_CHECK_KEEP"
		keepArgs=(-v "$(cd "$HAYCHAT_CAMERA_CHECK_KEEP" && pwd):/keep")
	fi
	# The dev image has the Odin toolchain and the video library's build dependencies; its tag is
	# the hash dev.sh uses, and dev.sh builds it when it is missing.
	local image tag
	tag=$(cat "$repoDir/dev/Containerfile" "$repoDir/dev/install-packages.sh" \
		"$repoDir/dev/toolchain.env" "$repoDir/dev/bootstrap-odin.sh" | sha256sum | cut -c1-12)
	image=localhost/haychat-dev:$tag
	if ! podman image exists "$image"; then
		"$repoDir/dev.sh" image
	fi
	# SELinux labelling is disabled rather than relabelling the repository with :z, as in dev.sh.
	# The source is mounted read-only; the build goes to the container's /work.
	exec podman run --rm --init --security-opt label=disable \
		-v "$repoDir:/src:ro" "${keepArgs[@]}" "$image" \
		bash /src/dev/video-camera-check.sh --in-container
}

# ---------------------------------------------------------------------------------------------
# Everything below runs inside the container, as root, with its own runtime and config dirs.

WORK=/work/camera-check
LOGS=$WORK/logs
CLIENT=$WORK/haychat-client
failures=0
scenario=""
YUY2_480P=video/x-raw,format=YUY2,width=640,height=480,framerate=30/1
NV12_720P=video/x-raw,format=NV12,width=1280,height=720,framerate=30/1
cameraPIDs=()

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
	log "installing PipeWire, WirePlumber and GStreamer"
	mkdir -p "$WORK" "$LOGS"
	if ! dnf install -y -q --setopt=install_weak_deps=False pipewire wireplumber pipewire-utils \
		pipewire-gstreamer gstreamer1 gstreamer1-plugins-base gstreamer1-plugins-good \
		dbus-daemon jq procps-ng >"$LOGS/dnf.log" 2>&1; then
		cat "$LOGS/dnf.log" >&2
		exit 1
	fi
	echo "  $(pipewire --version | tail -1), $(wireplumber --version | tail -1)"
	echo "  $(rpm -q SDL3), $(gst-launch-1.0 --version | head -1)"
}

buildClient() {
	log "building the client and libhaychat-video"
	(cd /src && odin build client -out:"$CLIENT") >"$LOGS/build.log" 2>&1 \
		|| { tail -30 "$LOGS/build.log" >&2; exit 1; }
	(cd /src && deploy/build-linux-video.sh "$WORK/video") >"$LOGS/video-build.log" 2>&1 \
		|| { tail -30 "$LOGS/video-build.log" >&2; exit 1; }
	export HAYCHAT_VIDEO_LIBRARY=$WORK/video/libhaychat-video.so
}

startPipeWire() {
	log "starting a private D-Bus, PipeWire and WirePlumber"
	export XDG_RUNTIME_DIR=$WORK/run XDG_CONFIG_HOME=$WORK/config XDG_STATE_HOME=$WORK/state
	export DBUS_SESSION_BUS_ADDRESS=unix:path=$XDG_RUNTIME_DIR/bus
	mkdir -p "$XDG_RUNTIME_DIR" "$XDG_CONFIG_HOME" "$XDG_STATE_HOME"
	chmod 700 "$XDG_RUNTIME_DIR"
	dbus-daemon --session --fork --address="$DBUS_SESSION_BUS_ADDRESS"
	pipewire >"$LOGS/pipewire.log" 2>&1 &
	local tries=0
	until pw-cli info 0 >/dev/null 2>&1; do
		tries=$((tries + 1))
		if ((tries >= 50)) || ! pgrep -x pipewire >/dev/null; then
			echo "video-camera-check: PipeWire did not start" >&2
			tail -20 "$LOGS/pipewire.log" >&2
			exit 1
		fi
		sleep 0.1
	done
	wireplumber >"$LOGS/wireplumber.log" 2>&1 &
	sleep 1
}

# startCamera NAME CAPS [ENCODER]: a Video/Source node called NAME producing CAPS, SMPTE colour
# bars (grey, yellow, cyan, green, magenta, red, blue across the top two thirds).
startCamera() {
	local name=$1 caps=$2 encoder=${3:-}
	local pipeline=(videotestsrc is-live=true pattern=smpte ! "$caps")
	if [[ -n $encoder ]]; then
		pipeline+=(! "$encoder")
	fi
	# gst-launch joins its arguments and parses them again: the structure is quoted, and the
	# name inside it quoted again, so a name with spaces stays one value.
	gst-launch-1.0 -q "${pipeline[@]}" ! pipewiresink mode=provide \
		"stream-properties=\"props,media.class=Video/Source,node.description=\\\"$name\\\"\"" \
		>"$LOGS/camera-${name// /-}.log" 2>&1 &
	cameraPIDs+=($!)
	local tries=0
	until pw-dump 2>/dev/null | jq -e --arg name "$name" \
		'.[] | select(.info.props["node.description"] == $name)' >/dev/null; do
		tries=$((tries + 1))
		if ((tries >= 50)); then
			fail "the camera node \"$name\" did not appear"
			return 1
		fi
		sleep 0.1
	done
}

stopCameras() {
	local pid
	for pid in "${cameraPIDs[@]}"; do
		kill "$pid" 2>/dev/null || true
		wait "$pid" 2>/dev/null || true
	done
	cameraPIDs=()
	sleep 0.5
}

# probe NAME ARGS...: runs the probe on the PipeWire driver, its JSON lines in $LOGS/NAME.json.
probe() {
	local name=$1
	shift
	local status=0
	SDL_CAMERA_DRIVER=${PROBE_DRIVER:-pipewire} timeout 60 "$CLIENT" --camera-probe "$@" \
		>"$LOGS/$name.json" 2>"$LOGS/$name.err" || status=$?
	return $status
}

# jsonHas NAME FILTER: whether a line of NAME's output matches the jq filter.
jsonHas() {
	jq -e -s "$2" "$LOGS/$1.json" >/dev/null 2>&1
}

checkList() {
	scenario="list"
	log "listing two cameras: YUY2 640x480 and NV12 1280x720"
	startCamera "HayChat Test Camera" "$YUY2_480P" \
		|| return 0
	startCamera "HayChat HD Camera" "$NV12_720P" \
		|| return 0
	if ! probe list; then
		fail "the probe failed: $(cat "$LOGS/list.json" "$LOGS/list.err")"
		return
	fi
	jsonHas list 'any(.[]; .event == "driver" and .driver == "pipewire")' \
		&& pass "SDL runs its PipeWire camera driver" || fail "not the PipeWire driver"
	for name in "HayChat Test Camera" "HayChat HD Camera"; do
		jsonHas list "any(.[]; .event == \"camera\" and .name == \"$name\")" \
			&& pass "lists \"$name\"" || fail "\"$name\" is not listed"
	done
	jsonHas list 'any(.[]; .event == "format" and .format == "YUY2" and .width == 640
		and .chosen)' && pass "picks YUY2 640x480" || fail "YUY2 640x480 not picked"
	jsonHas list 'any(.[]; .event == "format" and .format == "NV12" and .width == 1280
		and .chosen)' && pass "picks NV12 1280x720" || fail "NV12 1280x720 not picked"
}

# bmpPixel FILE X Y: "B G R" of a 24-bit bottom-up BMP's pixel.
bmpPixel() {
	local file=$1 x=$2 y=$3 width height rowSize
	width=$(od -An -tu4 -j 18 -N 4 "$file" | tr -d ' ')
	height=$(od -An -tu4 -j 22 -N 4 "$file" | tr -d ' ')
	rowSize=$(((width * 3 + 3) / 4 * 4))
	od -An -tu1 -j $((54 + (height - 1 - y) * rowSize + x * 3)) -N 3 "$file" | xargs
}

# checkBars NAME FILE: the BMP holds the SMPTE bars in their colours, so neither the camera
# format's planes nor the conversion swapped red and blue (or U and V).
checkBars() {
	local name=$1 file=$2 width height red blue
	if [[ ! -s $file ]] || ! head -c 2 "$file" | grep -q BM; then
		fail "\"$name\": no BMP"
		return 0
	fi
	width=$(od -An -tu4 -j 18 -N 4 "$file" | tr -d ' ')
	height=$(od -An -tu4 -j 22 -N 4 "$file" | tr -d ' ')
	# The middle of the sixth bar (red) and the seventh (blue), a quarter of the way down.
	read -r -a red <<<"$(bmpPixel "$file" $((width * 11 / 14)) $((height / 4)))"
	read -r -a blue <<<"$(bmpPixel "$file" $((width * 13 / 14)) $((height / 4)))"
	if ((red[2] > 150 && red[0] < 60 && red[1] < 60 && blue[0] > 150 && blue[2] < 60 \
		&& blue[1] < 60)); then
		pass "\"$name\": a ${width}x${height} BMP with red and blue bars where they belong"
	else
		fail "\"$name\": bars' colours (B G R) red bar ${red[*]}, blue bar ${blue[*]}"
	fi
}

checkFrames() {
	scenario="frames"
	log "grabbing frames from each camera"
	local name file
	for name in "HayChat Test Camera" "HayChat HD Camera"; do
		file=frames-${name// /-}
		if ! probe "$file" --open "camera:$name" --frames 60 --bmp "$WORK/$file.bmp"; then
			fail "\"$name\": $(cat "$LOGS/$file.json" "$LOGS/$file.err" | tail -3)"
			continue
		fi
		jsonHas "$file" '[.[] | select(.event == "frame")] | length == 60' \
			&& pass "\"$name\": 60 frames" || fail "\"$name\": not 60 frames"
		jsonHas "$file" '[.[] | select(.event == "frame") | .timestamp] as $t
			| [range(1; $t | length) | $t[.] > $t[. - 1]] | all' \
			&& pass "\"$name\": timestamps increase" || fail "\"$name\": timestamps out of order"
		jsonHas "$file" 'any(.[]; .event == "summary" and .measuredFPS > 24
			and .measuredFPS < 36)' \
			&& pass "\"$name\": about 30 fps ($(jq -s -r '.[] | select(.event == "summary")
				| .measuredFPS | floor' "$LOGS/$file.json"))" \
			|| fail "\"$name\": the rate is not about 30 fps"
		checkBars "$name" "$WORK/$file.bmp"
	done
	# 360p from the HD camera: it offers only 1280x720, which the engine scales down.
	if probe frames-360p --open "camera:HayChat HD Camera" --frames 5 --resolution 360p; then
		jsonHas frames-360p 'any(.[]; .event == "opened" and .width == 1280)' \
			&& pass "360p opens the only mode, 1280x720" || fail "360p did not open 1280x720"
	else
		fail "360p: $(tail -2 "$LOGS/frames-360p.json")"
	fi
	# The default camera (no name) opens too.
	probe frames-default --open --frames 5 && pass "the default camera opens" \
		|| fail "the default camera: $(tail -2 "$LOGS/frames-default.json")"
	! probe missing --open "camera:No Such Camera" --frames 1 \
		&& jsonHas missing 'any(.[]; .event == "error"
			and (.message | startswith("No camera is named")))' \
		&& pass "an unknown name is refused" || fail "an unknown name was not refused"
	stopCameras
}

checkMJPG() {
	scenario="mjpg"
	log "an MJPG-only camera"
	startCamera "HayChat MJPG Camera" "video/x-raw,width=640,height=480,framerate=30/1" \
		"jpegenc" || return 0
	probe mjpg-list || true
	jsonHas mjpg-list 'any(.[]; .event == "format" and .format == "MJPG" and (.usable | not))' \
		&& pass "MJPG is listed as unusable" \
		|| echo "  note: SDL listed no MJPG mode: $(jq -s -c '[.[] | select(.event == "format")]' \
			"$LOGS/mjpg-list.json")"
	if probe mjpg --open "camera:HayChat MJPG Camera" --frames 1 --timeout-ms 5000; then
		fail "an MJPG-only camera opened"
	else
		jsonHas mjpg 'any(.[]; .event == "error" and (.message | contains("cannot read")))' \
			&& pass "refused: $(jq -s -r '.[] | select(.event == "error") | .message' \
				"$LOGS/mjpg.json")" \
			|| fail "not refused for its format: $(tail -1 "$LOGS/mjpg.json")"
	fi
	stopCameras
}

checkRemoval() {
	scenario="removal"
	log "a camera removed while it streams"
	startCamera "HayChat Test Camera" "$YUY2_480P" \
		|| return 0
	local started status=0
	probe removal --open "camera:HayChat Test Camera" --frames 100000 --timeout-ms 30000 &
	local probePID=$!
	sleep 3
	started=$(date +%s%N)
	stopCameras
	wait "$probePID" || status=$?
	local endedMS=$((($(date +%s%N) - started) / 1000000))
	# SDL 3.4's PipeWire driver does not report a removed node: its frames stop, and the
	# source's stall timeout (3 s) ends it. V4L2 reports the removal (docs/video-manual-test.md).
	if ((status == 1)) && jsonHas removal \
		'any(.[]; .event == "error" and (.message == "The camera was disconnected"
			or .message == "The camera stopped sending pictures"))' && ((endedMS < 6000)); then
		pass "the source ended ${endedMS} ms after the removal: $(jq -s -r \
			'.[] | select(.event == "error") | .message' "$LOGS/removal.json")"
	else
		fail "status $status after ${endedMS} ms: $(tail -2 "$LOGS/removal.json")"
	fi
	jsonHas removal '[.[] | select(.event == "frame")] | length > 30' \
		&& pass "frames came before the removal" || fail "no frames before the removal"
	! probe none --open --frames 1 && jsonHas none \
		'any(.[]; .event == "error" and .message == "No camera was found")' \
		&& pass "no camera: \"No camera was found\"" \
		|| fail "no camera: $(tail -1 "$LOGS/none.json")"
}

checkV4L2() {
	scenario="v4l2"
	log "the V4L2 driver with no /dev/video devices"
	if PROBE_DRIVER=v4l2 probe v4l2 && jsonHas v4l2 'any(.[]; .event == "driver"
		and .driver == "v4l2")' && ! jsonHas v4l2 'any(.[]; .event == "camera")'; then
		pass "V4L2 starts and lists nothing"
	else
		fail "$(cat "$LOGS/v4l2.json" "$LOGS/v4l2.err" | tail -2)"
	fi
}

runContainer() {
	installTools
	buildClient
	startPipeWire
	checkList
	checkFrames
	checkMJPG
	checkRemoval
	checkV4L2
	if [[ -d /keep ]]; then
		cp -r "$LOGS" /keep/
		cp "$WORK"/*.bmp /keep/ 2>/dev/null || true
	fi
	if ((failures > 0)); then
		echo "video-camera-check: $failures check(s) failed; logs in $LOGS" >&2
		exit 1
	fi
	echo "video-camera-check: all checks passed"
}

if [[ ${1:-} == "--in-container" ]]; then
	runContainer
else
	runHost
fi
