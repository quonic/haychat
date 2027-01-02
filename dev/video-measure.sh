#!/usr/bin/env bash
set -euo pipefail

# Video measurements (#89 design 11.3, #212): manual, not in CI. Headless clients on this host
# send the synthetic sources (client/video_synthetic.odin: a webcam-like YUY2 camera and a
# desktop-like BGRx screen, both carrying their frame index and capture time) through a real
# server, and the script reports what docs/video-manual-test.md records under Measurements:
#
#   1. idle:     every process's CPU in voice with nothing streaming (subtracted below)
#   2. streams:  camera 1280x720@30 at 1500 kbps to one viewer and to three, screen 1920x1080
#                at 15 and at 30 fps at 3000 kbps to one: the sender's capture and encode
#                threads (with libvpx's workers) and network half, each
#                viewer's receive thread (reassembly, decode) and network worker, the server's
#                network thread (the relay), frames, bitrates, per-frame encode, convert and
#                decode times, and capture-to-decode latency (p50, p95, max) read from the marks
#   3. loss:     the camera and the 15 fps screen at 1 %, 5 % and 10 % of the viewer's video
#                datagrams dropped (the faults build's video-loss, which hits its NACKs too):
#                decoded frame rate, frames lost, fragments lost, asked for and repaired,
#                keyframes, keyframe requests sent and heard by the sender, the layer, the
#                time spent waiting for a keyframe, the longest freeze, and the time back to the
#                top layer once the loss stops. The round trip on one host is near zero, which
#                flatters repairs (#223), so the runs repeat with each of
#                HAYCHAT_VIDEO_MEASURE_DELAYS (50 and 100 ms) added to it (video-delay)
#   4. bitrate:  sent against target while an admin lowers the camera's and the screen's cap to
#                half and back
#   5. relay:    two senders with a camera and a 30 fps screen each and
#                HAYCHAT_VIDEO_MEASURE_RELAY_VIEWERS (12) viewers watching all four at Full, so
#                the allocator holds the default 100 Mbps budget: the server's network thread
#                and the datagrams the viewers receive. These viewers have no video library
#                (they reassemble and report, but decode nothing), so one host can run them.
#   6. large:    a 2560x1440 30 fps screen at 20 Mbit/s (#284), whose keyframes alone are larger
#                than the 512 KiB of the relay's first cache, to a viewer with 50 ms more round
#                trip that drops 1 % and 5 %, once while it watches and once from before it
#                opens the screen. It needs a server with a HAYCHAT_VIDEO_MAX_KBPS_PER_SESSION
#                of 25000 or more and packets to match, as --measure starts it
#   7. detail:   a 3840x2160 screen at 50 Mbit/s, whose first keyframe would be larger than a
#                video frame may be (#351), at 30 and 60 fps in a plaintext room and at 30 fps
#                in an encrypted one: the time to the viewer's first picture, frames sent, too
#                large and encoded again, and the encode times. The same server limits as 6
#
# CPU comes from /proc/PID/task/*/stat, grouped by thread name (common.setThreadName; libvpx
# names its own workers vpx_enc_worker and vpx_tile_worker, counted with the encode and the
# decode), in percent of one core over the window; a process's total and its network worker are given as
# the increase over the idle window. The clients and the server are built with -o:speed, as
# released. Latency is from the moment the source drew the picture to the moment the viewer's
# decoder put it out: it leaves out a real camera's exposure and USB transfer, the GUI's
# redraw (up to one frame at the stream's rate) and the display.
#
# dev/live-proof.sh --measure runs it against its throwaway server (`./dev.sh live --measure`)
# and passes the server's PID; it never runs in CI. It changes the server's video settings and
# restores them, also after a failure. The raw samples stay in HAYCHAT_VIDEO_MEASURE_KEEP (a
# directory) when it is set; HAYCHAT_VIDEO_MEASURE_SECONDS sets the measuring windows (20) and
# HAYCHAT_VIDEO_MEASURE_STAGES the stages to run ("1 2 3 4 5 6 7"; without 1, CPU is not relative
# to idle).
#
# Usage: dev/video-measure.sh [HOST:PORT]   (default 127.0.0.1:12345)

repo_dir=$(cd -- "$(dirname -- "$0")/.." >/dev/null 2>&1 && pwd)
server_address=${1:-127.0.0.1:12345}
server_pid=${HAYCHAT_MEASURE_SERVER_PID:-}
window_secs=${HAYCHAT_VIDEO_MEASURE_SECONDS:-20}
relay_viewers=${HAYCHAT_VIDEO_MEASURE_RELAY_VIEWERS:-12}
delays=${HAYCHAT_VIDEO_MEASURE_DELAYS-50 100}
stages=" ${HAYCHAT_VIDEO_MEASURE_STAGES:-1 2 3 4 5 6 7} "
keep_dir=${HAYCHAT_VIDEO_MEASURE_KEEP:-}
command_timeout_secs=15
smoke_label=measure

work_dir=$(mktemp -d -t haychat-video-measure.XXXXXX)
samples="$work_dir/samples"
mkdir -p "$samples" "$work_dir/nolib"
client_bin="$work_dir/haychat-client"
plain_client_bin=$client_bin
faults_client_bin="$work_dir/haychat-client-faults"
nolib_client_bin="$work_dir/nolib/haychat-client"
report=(python3 -I "$repo_dir/dev/tools/video-measure-report.py")
run_tag=$(date +%s%N)
settings_changed=false
initial_settings=""
started=$SECONDS

declare -A client_pid=()
declare -A client_fd=()
declare -A user_id=()

# shellcheck source=dev/harness-lib.sh
source "$repo_dir/dev/harness-lib.sh"

restore_settings() {
	[[ "$settings_changed" == true && -n "$initial_settings" ]] || return 0
	if [[ -n "${client_pid[a]:-}" ]] && kill -0 "${client_pid[a]}" 2>/dev/null; then
		client_command a video-settings "$(settings_command "$initial_settings")" \
			>/dev/null 2>&1 || true
		echo "==> [measure] restored the server's video settings" >&2
	fi
}

on_exit() {
	local status=$? client
	restore_settings || true
	for client in "${!client_pid[@]}"; do
		kill "${client_pid[$client]}" 2>/dev/null || true
	done
	if [[ $status -ne 0 ]]; then
		print_client_output
	fi
	if [[ -n "$keep_dir" ]]; then
		mkdir -p -- "$keep_dir"
		cp -r -- "$samples" "$keep_dir/" 2>/dev/null || true
	fi
	rm -rf -- "$work_dir"
	exit "$status"
}
trap on_exit EXIT

json_number() {
	local pattern="\"$2\":(-?[0-9]+(\\.[0-9]+)?)"
	[[ "$1" =~ $pattern ]] || fail "no \"$2\" in: $1"
	printf '%s\n' "${BASH_REMATCH[1]}"
}

json_object() {
	local pattern="\"$2\":(\\{[^{}]*\\})"
	[[ "$1" =~ $pattern ]] || fail "no \"$2\" object in: $1"
	printf '%s\n' "${BASH_REMATCH[1]}"
}

# settings_command JSON: the video-settings arguments that set exactly JSON's settings.
settings_command() {
	local json=$1 camera screen on_camera=off on_screen=off on_sound=off
	[[ "$json" == *'"cameraEnabled":true'* ]] && on_camera=on
	[[ "$json" == *'"screenEnabled":true'* ]] && on_screen=on
	[[ "$json" == *'"screenSoundEnabled":true'* ]] && on_sound=on
	camera=$(json_object "$json" camera)
	screen=$(json_object "$json" screen)
	printf '%s' "camera=$on_camera screen=$on_screen sound=$on_sound"
	printf ' sound-kbps=%s' "$(json_number "$json" screenSoundMaxKbps)"
	printf ' room-streams=%s' "$(json_number "$json" maxStreamsPerRoom)"
	printf ' server-streams=%s' "$(json_number "$json" maxStreamsPerServer)"
	printf ' total-kbps=%s' "$(json_number "$json" maxTotalKbps)"
	printf ' camera-kbps=%s camera-width=%s camera-height=%s camera-fps=%s' \
		"$(json_number "$camera" maxKbps)" "$(json_number "$camera" maxWidth)" \
		"$(json_number "$camera" maxHeight)" "$(json_number "$camera" maxFps)"
	printf ' screen-kbps=%s screen-width=%s screen-height=%s screen-fps=%s\n' \
		"$(json_number "$screen" maxKbps)" "$(json_number "$screen" maxWidth)" \
		"$(json_number "$screen" maxHeight)" "$(json_number "$screen" maxFps)"
}

lines() {
	wc -l <"$work_dir/$1.out"
}

# quiet CLIENT COMMAND...: like expect_ok without echoing the result.
quiet() {
	local client=$1 result
	shift
	result=$(client_command "$client" "$@") || fail "client $client: no result for \`$*\`"
	[[ "$result" == '{"ok":true,'* ]] || fail "client $client: \`$*\` failed: $result"
	last_result=$result
}

connect() {
	local client=$1 line
	expect_connected "$client" >/dev/null
	line=$(wait_for_line "$client" '{"event":"connected",' 0) || fail "client $client never connected"
	user_id[$client]=$(json_number "$line" userID)
}

# join CLIENT: joins the measuring room's voice, muted, with no audio device.
join() {
	local client=$1 start
	quiet "$client" voice-source silence
	quiet "$client" voice-sink null
	start=$(lines "$client")
	quiet "$client" voice-join "$room"
	wait_for_match "$client" \
		"^\\{\"event\":\"voice_status\",.*\"roomID\":$room,.*\"status\":\"joined\"," \
		"$start" >/dev/null || fail "$client never joined voice"
	quiet "$client" voice-mute on
}

# cpu_sample PID FILE: one line per thread, TID NAME TICKS (utime + stime).
cpu_sample() {
	local pid=$1 file=$2 task stat comm rest
	local -a fields
	: >"$file"
	for task in /proc/"$pid"/task/*; do
		stat=$(<"$task/stat") 2>/dev/null || continue
		comm=${stat#*(}
		comm=${comm%)*}
		rest=${stat##*) }
		read -r -a fields <<<"$rest"
		# rest starts with field 3 (state): utime is field 14, stime 15.
		printf '%s %s %s\n' "${task##*/}" "${comm// /_}" "$((fields[11] + fields[12]))" >>"$file"
	done
}

# snapshot NAME CLIENT...: the time, every listed client's video-stats and CPU, the server's CPU.
snapshot() {
	local name=$1 client
	shift
	for client in "$@"; do
		quiet "$client" video-stats
		printf '%s\n' "$last_result" >"$samples/$name.$client.stats"
	done
	for client in "$@"; do
		cpu_sample "${client_pid[$client]}" "$samples/$name.$client.cpu"
	done
	if [[ -n "$server_pid" ]]; then
		cpu_sample "$server_pid" "$samples/$name.server.cpu"
	fi
	monotonic_ns >"$samples/$name.time"
}

monotonic_ns() {
	python3 -I -c 'import time; print(time.monotonic_ns())'
}

now_ms() {
	echo $(($(date +%s%N) / 1000000))
}

# set_settings ARGS...: A changes the server's video settings and waits for the answer.
set_settings() {
	local start
	start=$(lines a)
	settings_changed=true
	quiet a video-settings "$@"
	wait_for_match a '^\{"event":"admin_result",.*"action":"video-settings"' "$start" \
		>/dev/null || fail "no admin_result for video-settings $*"
}

# start_stream KIND SPEC: A shares SPEC as KIND and waits for its first target (a screen
# nobody watches yet starts paused).
start_stream() {
	local kind=$1 spec=$2 start
	quiet a video-source "$kind" "$spec"
	start=$(lines a)
	quiet a video-start "$kind"
	wait_for_match a "^\\{\"event\":\"video_bitrate\",.*\"kind\":\"$kind\"," "$start" \
		>/dev/null || fail "A's $kind never got a target"
}

stop_stream() {
	quiet a video-stop "$1"
}

# watch KIND VIEWER...: each viewer reads A's KIND with a synthetic sink at Full.
watch() {
	local kind=$1 viewer
	shift
	for viewer in "$@"; do
		quiet "$viewer" video-sink "${user_id[a]}" "$kind" synthetic
		quiet "$viewer" video-watch "${user_id[a]}" "$kind" full
	done
}

unwatch() {
	local kind=$1 viewer
	shift
	for viewer in "$@"; do
		quiet "$viewer" video-unwatch "${user_id[a]}" "$kind"
	done
}

# measure LABEL KIND VIEWER...: settles, starts the viewers' latency over, measures a window.
measure() {
	local label=$1 kind=$2 tag viewer viewers
	shift 2
	tag=$(printf '%s' "$label" | tr -c 'a-zA-Z0-9' '-')
	sleep 5
	for viewer in "$@"; do
		quiet "$viewer" video-sink "${user_id[a]}" "$kind" synthetic
	done
	snapshot "$tag.before" a "$@"
	sleep "$window_secs"
	snapshot "$tag.after" a "$@"
	viewers=$(
		IFS=,
		echo "$*"
	)
	"${report[@]}" window "$samples" "$tag.before" "$tag.after" "$label" a "$kind" \
		"${user_id[a]}" "$viewers"
}

# wants_stage N: whether HAYCHAT_VIDEO_MEASURE_STAGES names it.
wants_stage() {
	[[ "$stages" == *" $1 "* ]]
}

# loss_run LABEL KIND LOSS DELAY_MS [open]: B gets its video DELAY_MS later throughout, and drops
# LOSS of the datagrams for the window, then none. With "open" B starts watching only then, so the
# stream's first keyframe, its largest, has to come through the loss.
loss_run() {
	local label=$1 kind=$2 loss=$3 delay=$4 when=${5:-} file astart heard deadline line recovered
	file="$samples/loss-$kind-$loss-$delay$when.samples"
	: >"$file"
	[[ "$when" == open ]] && unwatch "$kind" b
	quiet b video-sink "${user_id[a]}" "$kind" synthetic
	quiet b video-delay "$delay"
	sleep 3
	astart=$(lines a)
	quiet b video-loss "$loss"
	[[ "$when" == open ]] && watch "$kind" b
	for _ in $(seq 0 "$window_secs"); do
		quiet b video-stats
		printf '%s loss %s\n' "$(now_ms)" "$last_result" >>"$file"
		sleep 1
	done
	quiet b video-loss 0
	heard=$(tail -n "+$((astart + 1))" "$work_dir/a.out" |
		grep -c "^{\"event\":\"video_keyframe_request\",.*\"kind\":\"$kind\"" || true)
	deadline=$((SECONDS + 45))
	while ((SECONDS < deadline)); do
		quiet b video-stats
		line=$last_result
		printf '%s recovery %s\n' "$(now_ms)" "$line" >>"$file"
		recovered="\\{\"userID\":${user_id[a]},\"kind\":\"$kind\",[^{}]*\"layer\":2,"
		recovered+="[^{}]*\"waitingForKeyframe\":false"
		[[ "$line" =~ $recovered ]] && break
		sleep 0.5
	done
	quiet b video-delay 0
	"${report[@]}" loss "$samples" "$label" "$loss" "$file" "${user_id[a]}" "$kind" "$heard" \
		"$delay"
}

# bitrate_run LABEL KIND KEY FULL HALF: B watches; A's cap goes to HALF and back to FULL.
bitrate_run() {
	local label=$1 kind=$2 key=$3 full=$4 half=$5 file phase target
	file="$samples/bitrate-$kind.samples"
	: >"$file"
	sleep 3
	for phase in full half back; do
		target=$full
		case "$phase" in
			half)
				target=$half
				set_settings "$(settings_command "$initial_settings" |
					sed -E "s/(^| )$key=[0-9]+/\\1$key=$half/")"
				;;
			back) set_settings "$(settings_command "$initial_settings")" ;;
		esac
		for _ in $(seq 1 15); do
			quiet a video-stats
			printf '%s %s %s %s\n' "$(now_ms)" "$phase" "$target" "$last_result" >>"$file"
			sleep 1
		done
	done
	"${report[@]}" bitrate "$samples" "$label" "$kind" "$file"
}

# detail_run LABEL FPS: A shares a 3840x2160 screen at FPS and 50 Mbit/s, and B watches it from the
# start for the window.
detail_run() {
	local label=$1 fps=$2 file deadline
	file="$samples/detail-$(printf '%s' "$label" | tr -c 'a-zA-Z0-9' '-').samples"
	: >"$file"
	set_settings "$(settings_command "$initial_settings" | sed -E \
		-e 's/(^| )screen-kbps=[0-9]+/\1screen-kbps=50000/' \
		-e 's/(^| )screen-width=[0-9]+/\1screen-width=3840/' \
		-e 's/(^| )screen-height=[0-9]+/\1screen-height=2160/' \
		-e "s/(^| )screen-fps=[0-9]+/\1screen-fps=$fps/")"
	start_stream screen "synthetic:screen:3840x2160@$fps"
	# An unwatched screen is paused, so the first keyframe comes now.
	printf '%s start {}\n' "$(now_ms)" >>"$file"
	watch screen b
	deadline=$((SECONDS + window_secs))
	while ((SECONDS < deadline)); do
		quiet b video-stats
		printf '%s viewer %s\n' "$(now_ms)" "$last_result" >>"$file"
		quiet a video-stats
		printf '%s sender %s\n' "$(now_ms)" "$last_result" >>"$file"
		sleep 0.25
	done
	"${report[@]}" detail "$samples" "$label" "$file" "${user_id[a]}" screen
	unwatch screen b
	stop_stream screen
	sleep 1
}

machine() {
	local model cores memory kernel vpx yuv
	model=$(grep -m1 'model name' /proc/cpuinfo | sed 's/.*: //')
	cores=$(nproc)
	memory=$(awk '/MemTotal/ {printf "%.0f GiB", $2 / 1048576}' /proc/meminfo)
	kernel=$(uname -r)
	vpx=$(rpm -q libvpx 2>/dev/null || echo "libvpx (version unknown)")
	yuv=$(rpm -q libyuv 2>/dev/null || echo "libyuv (version unknown)")
	echo "==> [measure] machine: $model, $cores logical CPUs, $memory, Linux $kernel; $vpx, $yuv"
	echo "==> [measure] $(odin version 2>/dev/null || echo 'odin'), clients and server -o:speed"
}

cd "$repo_dir"
machine
[[ -n "$server_pid" ]] || echo "==> [measure] no HAYCHAT_MEASURE_SERVER_PID: server CPU is left out"
echo "==> [measure] building the clients (-o:speed) and the video wrapper"
odin build client -o:speed -out:"$client_bin"
odin build client -o:speed -define:HAYCHAT_TEST_FAULTS=true -out:"$faults_client_bin"
cp -- "$client_bin" "$nolib_client_bin"
deploy/build-linux-video.sh "$work_dir" >/dev/null
[[ -f "$work_dir/libhaychat-video.so" ]] || fail "deploy/build-linux-video.sh built no library"
unset HAYCHAT_VIDEO_LIBRARY

start_client a "measure-a-$run_tag"
client_bin=$faults_client_bin
start_client b "measure-b-$run_tag"
client_bin=$plain_client_bin
start_client c "measure-c-$run_tag"
start_client d "measure-d-$run_tag"
for client in a b c d; do
	connect "$client"
done
make_admin "measure-a-$run_tag" >/dev/null
reconnect_client a >/dev/null
quiet a video-settings
initial_settings=$last_result
echo "==> [measure] server settings: $(settings_command "$initial_settings")"
start=$(lines a)
quiet a room-create "both,public" "measure-$run_tag"
created=$(wait_for_match a "^\\{\"event\":\"room_created\",.*\"name\":\"measure-$run_tag\"" \
	"$start") || fail "A never got room_created"
[[ "$created" =~ \"roomID\":([0-9]+) ]] || fail "no roomID in: $created"
room=${BASH_REMATCH[1]}
for client in a b c d; do
	join "$client"
done

# ── 1. idle ─────────────────────────────────────────────────────────
if wants_stage 1; then
	echo "==> [measure] 1. idle in voice, nothing streaming (${window_secs} s)"
	sleep 3
	snapshot idle.before a b c d
	sleep "$window_secs"
	snapshot idle.after a b c d
	"${report[@]}" idle "$samples" idle.before idle.after a b c d server
fi

# ── 2. streams ──────────────────────────────────────────────────────
if wants_stage 2; then
	echo "==> [measure] 2. streams (${window_secs} s windows after 5 s to settle)"
	# Cameras arrive at Low without asking: C and D stay off until the three-viewer case.
	start_stream camera synthetic:camera:1280x720@30
	unwatch camera c d
	watch camera b
	measure "camera 1280x720@30, 1 viewer" camera b
	watch camera c d
	measure "camera 1280x720@30, 3 viewers" camera b c d
	stop_stream camera

	start_stream screen synthetic:screen:1920x1080@15
	watch screen b
	measure "screen 1920x1080@15, 1 viewer" screen b
	stop_stream screen
	start_stream screen synthetic:screen:1920x1080@30
	watch screen b
	measure "screen 1920x1080@30, 1 viewer" screen b
	stop_stream screen
fi

# ── 3. loss ─────────────────────────────────────────────────────────
if wants_stage 3; then
	echo "==> [measure] 3. loss at B (${window_secs} s each, then up to 45 s to recover)"
	start_stream camera synthetic:camera:1280x720@30
	unwatch camera c d
	watch camera b
	for delay in 0 $delays; do
		for loss in 0.01 0.05 0.10; do
			loss_run "camera 1280x720@30" camera "$loss" "$delay"
		done
	done
	stop_stream camera
	start_stream screen synthetic:screen:1920x1080@15
	watch screen b
	for delay in 0 $delays; do
		for loss in 0.01 0.05 0.10; do
			loss_run "screen 1920x1080@15" screen "$loss" "$delay"
		done
	done
	stop_stream screen
fi

# ── 4. bitrate ──────────────────────────────────────────────────────
if wants_stage 4; then
	echo "==> [measure] 4. bitrate: the cap at half and back (15 s per phase)"
	camera_kbps=$(json_number "$(json_object "$initial_settings" camera)" maxKbps)
	screen_kbps=$(json_number "$(json_object "$initial_settings" screen)" maxKbps)
	start_stream camera synthetic:camera:1280x720@30
	unwatch camera c d
	watch camera b
	bitrate_run "camera 1280x720@30" camera camera-kbps "$camera_kbps" "$((camera_kbps / 2))"
	stop_stream camera
	start_stream screen synthetic:screen:1920x1080@30
	watch screen b
	bitrate_run "screen 1920x1080@30" screen screen-kbps "$screen_kbps" "$((screen_kbps / 2))"
	stop_stream screen
fi

# ── 5. relay ────────────────────────────────────────────────────────
if wants_stage 5; then
	echo "==> [measure] 5. relay: 2 senders x (camera + 30 fps screen) to $relay_viewers viewers"
	quiet c voice-leave
	quiet d voice-leave
	client_bin=$nolib_client_bin
	relay_list=()
	for index in $(seq 1 "$relay_viewers"); do
		start_client "v$index" "measure-v$index-$run_tag"
		relay_list+=("v$index")
	done
	client_bin=$plain_client_bin
	for viewer in "${relay_list[@]}"; do
		connect "$viewer"
		join "$viewer"
	done
	start_stream camera synthetic:camera:1280x720@30
	start_stream screen synthetic:screen:1920x1080@30
	# B shares as well: the faults build with no loss.
	for kind in camera screen; do
		size=1920x1080
		[[ "$kind" == camera ]] && size=1280x720
		quiet b video-source "$kind" "synthetic:$kind:$size@30"
		start=$(lines b)
		quiet b video-start "$kind"
		wait_for_match b "^\\{\"event\":\"video_bitrate\",.*\"kind\":\"$kind\"," "$start" \
			>/dev/null || fail "B's $kind never got a target"
	done
	quiet a video-unwatch "${user_id[b]}" camera
	quiet b video-unwatch "${user_id[a]}" camera
	for viewer in "${relay_list[@]}"; do
		for sender in a b; do
			quiet "$viewer" video-watch "${user_id[$sender]}" camera full
			quiet "$viewer" video-watch "${user_id[$sender]}" screen full
		done
	done
	sleep 8
	snapshot relay.before a b "${relay_list[@]}"
	sleep "$window_secs"
	snapshot relay.after a b "${relay_list[@]}"
	"${report[@]}" relay "$samples" relay.before relay.after a,b "$(
		IFS=,
		echo "${relay_list[*]}"
	)"
	for viewer in "${relay_list[@]}"; do
		stop_client "$viewer"
	done
	quiet a video-stop camera
	quiet a video-stop screen
	quiet b video-stop camera
	quiet b video-stop screen
fi

# ── 6. large ────────────────────────────────────────────────────────
if wants_stage 6; then
	echo "==> [measure] 6. a 20 Mbit/s screen with loss at B (${window_secs} s each)"
	set_settings "$(settings_command "$initial_settings" | sed -E \
		-e 's/(^| )screen-kbps=[0-9]+/\1screen-kbps=20000/' \
		-e 's/(^| )screen-width=[0-9]+/\1screen-width=2560/' \
		-e 's/(^| )screen-height=[0-9]+/\1screen-height=1440/' \
		-e 's/(^| )screen-fps=[0-9]+/\1screen-fps=30/')"
	start_stream screen synthetic:screen:2560x1440@30
	watch screen b
	for loss in 0.01 0.05; do
		loss_run "screen 2560x1440@30, 20 Mbit/s" screen "$loss" 50
	done
	for loss in 0.01 0.05; do
		loss_run "the same, opened under loss" screen "$loss" 50 open
	done
	stop_stream screen
	set_settings "$(settings_command "$initial_settings")"
fi

# ── 7. detail ───────────────────────────────────────────────────────
if wants_stage 7; then
	echo "==> [measure] 7. a 3840x2160 screen at 50 Mbit/s (${window_secs} s each)"
	detail_run "3840x2160@30" 30
	detail_run "3840x2160@60" 60
	# A needs B's key to add B to an encrypted room.
	quiet a user-keys "${user_id[b]}"
	sleep 2
	start=$(lines a)
	quiet a room-create "both,admin-invite,encrypted,managers=none" "detail-$run_tag"
	created=$(wait_for_match a "^\\{\"event\":\"room_created\",.*\"name\":\"detail-$run_tag\"" \
		"$start") || fail "A never got room_created"
	[[ "$created" =~ \"roomID\":([0-9]+) ]] || fail "no roomID in $created"
	main_room=$room
	room=${BASH_REMATCH[1]}
	sleep 2
	quiet a room-add "$room" "${user_id[b]}"
	sleep 3
	for client in a b; do
		quiet "$client" voice-leave
	done
	sleep 1
	for client in a b; do
		join "$client"
	done
	sleep 2
	detail_run "3840x2160@30, encrypted room" 30
	for client in a b; do
		quiet "$client" voice-leave
	done
	room=$main_room
	set_settings "$(settings_command "$initial_settings")"
fi

echo
echo "==> [measure] summary (CPU in % of one core)"
"${report[@]}" summary "$samples"
for client in a b c d; do
	stop_client "$client"
done
echo "==> [measure] done in $((SECONDS - started)) s"
