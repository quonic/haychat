#!/usr/bin/env bash
set -euo pipefail

# Live video proof (#89 design 11.2, #207) between headless client processes through a real
# server. It builds the client (and a -define:HAYCHAT_TEST_FAULTS=true build for the viewer),
# the video wrapper next to both (deploy/build-linux-video.sh), and drives the clients over
# named pipes (dev/harness-lib.sh). Every picture is the test pattern at 320x180@15, whose frame
# number the viewer reads back from the decoded picture (video-sink ... pattern); at 640x360 a
# frame is a few fragments, so 5 % of the datagrams lost is over 10 % of the frames.
#
#   1. plaintext camera: admin A creates a public room for chat and voice; A and B join its
#      voice. A starts a pattern camera; B receives it without asking (cameras start at Low),
#      with increasing pattern numbers and no decode error, and at Low only base-layer frames
#      (layer 0, about a quarter of what A sends). Watching it at Full brings every layer.
#   2. screen: A shares a pattern screen; B receives nothing of it until video-watch, and then
#      the first frame it gets is a keyframe (nothing skipped, no decode error).
#   3. loss: B drops 5 % of its video datagrams (video-loss, the faults build): it keeps decoding,
#      its layer falls, the server coalesces its keyframe requests (A hears at most two a second
#      per stream), and once the loss stops B's layer climbs back to the top (the time is
#      printed).
#   4. limits (video-settings as an admin, restored on exit, also after a failure): one stream per
#      room refuses a second start; turning camera video off ends the camera stream; a lower
#      camera bitrate reaches A as video_bitrate and A's sent bitrate follows; a small total
#      budget scales the targets (and the admin's video-load shows the two streams, the
#      scaling and measured egress, while B, no admin, is refused), and a stream nobody watches
#      is paused.
#   5. permissions: taking ShareScreen from the room's everyone grants ends the running share and
#      refuses a new one; the grant comes back.
#   6. leaving voice: A leaves; B's stream list empties.
#   7. encrypted: A creates an encrypted Admin invite room and adds B and C; all three join its
#      voice. A's camera opens for B and C (sealed, no open failure); frames whose clear header A
#      forges (video-forge) fail to open at both (what depends on them waits for a keyframe), and
#      both recover; A removes C: C leaves voice and receives
#      nothing more, while B keeps decoding A's stream under the new epoch's key.
#
# dev/live-proof.sh --video runs it against its throwaway server (and --all, so CI does too).
# HAYCHAT_VIDEO_PROOF_ENCRYPTED=0 skips the encrypted stage (it needs psql to make A an admin,
# like the whole proof), HAYCHAT_VIDEO_PROOF_LOSS sets the injected loss (default 0.05).
#
# Usage: dev/video-proof.sh [HOST:PORT]   (default 127.0.0.1:12345)

repo_dir=$(cd -- "$(dirname -- "$0")/.." >/dev/null 2>&1 && pwd)
server_address=${1:-127.0.0.1:12345}
command_timeout_secs=15
run_encrypted=${HAYCHAT_VIDEO_PROOF_ENCRYPTED:-1}
loss=${HAYCHAT_VIDEO_PROOF_LOSS:-0.05}
pattern_spec="pattern:640x360@15"
smoke_label=video

work_dir=$(mktemp -d -t haychat-video.XXXXXX)
client_bin="$work_dir/haychat-client"
plain_client_bin=$client_bin
faults_client_bin="$work_dir/haychat-client-faults"
run_tag=$(date +%s%N)
settings_changed=false
initial_settings=""
proof_started=$SECONDS

declare -A client_pid=()
declare -A client_fd=()

# shellcheck source=dev/harness-lib.sh
source "$repo_dir/dev/harness-lib.sh"

# The settings this proof changed go back to what they were, also after a failure: through A
# when it still runs, else through a new client on A's profile.
restore_settings() {
	[[ "$settings_changed" == true && -n "$initial_settings" ]] || return 0
	local restore
	restore=$(settings_command "$initial_settings")
	if [[ -n "${client_pid[a]:-}" ]] && kill -0 "${client_pid[a]}" 2>/dev/null; then
		client_command a video-settings "$restore" >/dev/null 2>&1 && return 0
		kill "${client_pid[a]}" 2>/dev/null || true
		wait "${client_pid[a]}" 2>/dev/null || true
		unset "client_pid[a]"
	fi
	[[ -d "$work_dir/profile-a" ]] || return 0
	client_bin=$plain_client_bin
	start_client restore "video-a-$run_tag" a
	if wait_for_line restore '{"event":"connected",' 0 >/dev/null 2>&1; then
		client_command restore video-settings "$restore" >/dev/null 2>&1 || true
		sleep 0.5
	fi
	echo "==> [video] restored the server's video settings" >&2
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
	rm -rf -- "$work_dir"
	exit "$status"
}
trap on_exit EXIT

# json_number JSON KEY: the first number under "KEY" in a compact JSON line.
json_number() {
	local pattern="\"$2\":(-?[0-9]+(\\.[0-9]+)?)"
	[[ "$1" =~ $pattern ]] || fail "no \"$2\" in: $1"
	printf '%s\n' "${BASH_REMATCH[1]}"
}

# json_object JSON KEY: the first {...} (without nested objects) under "KEY".
json_object() {
	local pattern="\"$2\":(\\{[^{}]*\\})"
	[[ "$1" =~ $pattern ]] || fail "no \"$2\" object in: $1"
	printf '%s\n' "${BASH_REMATCH[1]}"
}

# settings_command JSON: the video-settings arguments that set exactly JSON's settings.
settings_command() {
	local json=$1 camera screen on_camera=off on_screen=off
	[[ "$json" == *'"cameraEnabled":true'* ]] && on_camera=on
	[[ "$json" == *'"screenEnabled":true'* ]] && on_screen=on
	camera=$(json_object "$json" camera)
	screen=$(json_object "$json" screen)
	printf '%s' "camera=$on_camera screen=$on_screen"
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

connected_user_id() {
	local line
	line=$(wait_for_line "$1" '{"event":"connected",' 0) || fail "client $1 never connected"
	json_number "$line" userID
}

# expect_event CLIENT REGEX START WHAT: waits for an event line after START, echoes it.
expect_event() {
	local client=$1 pattern=$2 start=$3 what=$4 line
	line=$(wait_for_match "$client" "$pattern" "$start") || fail "client $client: $what"
	echo "    $client< $line"
}

lines() {
	wc -l <"$work_dir/$1.out"
}

# join_voice CLIENT ROOM: voice-join and wait for voice_status joined.
join_voice() {
	local client=$1 room=$2 start
	start=$(lines "$client")
	expect_ok "$client" voice-join "$room"
	expect_event "$client" \
		"^\\{\"event\":\"voice_status\",.*\"roomID\":$room,.*\"status\":\"joined\"," \
		"$start" "voice never reached joined in room $room"
}

# remote_stats CLIENT USER KIND: the client's video-stats entry for USER's stream of KIND.
remote_stats() {
	local client=$1 user=$2 kind=$3 pattern
	expect_ok "$client" video-stats >/dev/null
	pattern="\\{\"userID\":$user,\"kind\":\"$kind\",[^{}]*\\}"
	[[ "$last_result" =~ $pattern ]] || fail "$client lists no $kind stream of $user: $last_result"
	printf '%s\n' "${BASH_REMATCH[0]}"
}

# local_stats CLIENT KIND: the client's video-stats entry for its own stream of KIND.
local_stats() {
	local client=$1 kind=$2 pattern
	expect_ok "$client" video-stats >/dev/null
	pattern="\\{\"kind\":\"$kind\",\"status\":[^{}]*\\}"
	[[ "$last_result" =~ $pattern ]] || fail "$client has no local $kind entry: $last_result"
	printf '%s\n' "${BASH_REMATCH[0]}"
}

# video_settings_event CLIENT START: waits for video_settings after START.
video_settings_event() {
	expect_event "$1" '^\{"event":"video_settings",' "$2" "no video_settings"
}

# restore_video_settings: A puts back the settings the proof found.
restore_video_settings() {
	set_video_settings "$(settings_command "$initial_settings")"
	settings_changed=false
}

# set_video_settings ARGS...: A sets the server's video settings and waits until A and B hear
# the change.
set_video_settings() {
	local astart bstart
	astart=$(lines a)
	bstart=$(lines b)
	settings_changed=true
	expect_ok a video-settings "$@"
	expect_event a '^\{"event":"admin_result",.*"action":"video-settings"' "$astart" \
		"no admin_result for video-settings"
	video_settings_event a "$astart"
	video_settings_event b "$bstart"
}

cd "$repo_dir"
echo "==> [video] building the client, its faults build and the video wrapper"
odin build client -out:"$client_bin"
odin build client -define:HAYCHAT_TEST_FAULTS=true -out:"$faults_client_bin"
# libhaychat-video.so next to both, as the release ships it.
deploy/build-linux-video.sh "$work_dir" >/dev/null
[[ -f "$work_dir/libhaychat-video.so" ]] || fail "deploy/build-linux-video.sh built no library"
grep -q HAYCHAT_TEST_VIDEO_LOSS "$plain_client_bin" &&
	fail "the normal client build contains the video fault hook"
grep -q HAYCHAT_TEST_VIDEO_LOSS "$faults_client_bin" ||
	fail "the HAYCHAT_TEST_FAULTS build lacks the video fault hook"

start_client a "video-a-$run_tag"
client_bin=$faults_client_bin
start_client b "video-b-$run_tag"
client_bin=$plain_client_bin
expect_connected a
expect_connected b
user_a=$(connected_user_id a)
user_b=$(connected_user_id b)
make_admin "video-a-$run_tag"
reconnect_client a
expect_ok a video-settings
initial_settings=$last_result

start=$(lines a)
expect_ok a room-create "both,public" "video-$run_tag"
created=$(wait_for_match a "^\\{\"event\":\"room_created\",.*\"name\":\"video-$run_tag\"" \
	"$start") || fail "A never got room_created"
[[ "$created" =~ \"roomID\":([0-9]+) ]] || fail "no roomID in: $created"
room=${BASH_REMATCH[1]}
echo "==> [video] room $room"

# ── 1. plaintext camera ─────────────────────────────────────────────
echo "==> [video] 1. A's pattern camera reaches B at Low without asking"
expect_ok b video-sink "$user_a" camera pattern
expect_ok b video-sink "$user_a" screen pattern
join_voice b "$room"
join_voice a "$room"
expect_ok a video-source camera "$pattern_spec"
astart=$(lines a)
bstart=$(lines b)
expect_ok a video-start camera
expect_event a '^\{"event":"video_bitrate",.*"kind":"camera",.*"paused":false\}' "$astart" \
	"A's camera never got a target"
expect_event b \
	"^\\{\"event\":\"video_streams\",.*\"roomID\":$room,.*\"userID\":$user_a,\"kind\":\"camera\"" \
	"$bstart" "B never listed A's camera"
sleep 4
sent_line=$(local_stats a camera)
low_line=$(remote_stats b "$user_a" camera)
echo "    A camera: $sent_line"
echo "    B camera: $low_line"
sent_frames=$(json_number "$sent_line" framesSent)
decoded=$(json_number "$low_line" framesDecoded)
((decoded >= 8)) || fail "[1] B decoded only $decoded frames of A's camera at Low"
(($(json_number "$low_line" decodeErrors) == 0)) || fail "[1] B had decode errors: $low_line"
(($(json_number "$low_line" patternOutOfOrder) == 0)) || fail "[1] pattern numbers went back"
(($(json_number "$low_line" patternUnreadable) == 0)) || fail "[1] unreadable pattern pictures"
(($(json_number "$low_line" patternLast) > $(json_number "$low_line" patternFirst))) ||
	fail "[1] the pattern numbers did not increase"
(($(json_number "$low_line" layer) == 0)) || fail "[1] B got layers above the base at Low"
# L1T3: the base layer is every fourth frame; a few in flight either way.
((decoded * 4 <= sent_frames + 12)) ||
	fail "[1] B decoded $decoded of $sent_frames frames at Low: more than the base layer"
echo "==> [video] 1. B decoded $decoded base-layer frames of the $sent_frames A sent"
expect_ok b video-watch "$user_a" camera full
sleep 3
full_line=$(remote_stats b "$user_a" camera)
(($(json_number "$full_line" layer) == 2)) ||
	fail "[1] B never got the top layer at Full: $full_line"
(($(json_number "$full_line" decodeErrors) == 0)) || fail "[1] decode errors at Full"
echo "==> [video] 1. at Full B gets layer 2:" \
	"$(json_number "$full_line" framesDecoded) frames decoded"

# ── 2. screen: opt-in ───────────────────────────────────────────────
echo "==> [video] 2. A's screen reaches B only after video-watch, from a keyframe"
expect_ok a video-source screen "$pattern_spec"
astart=$(lines a)
bstart=$(lines b)
expect_ok a video-start screen
expect_event a '^\{"event":"video_bitrate",.*"kind":"screen",' "$astart" \
	"A's screen never got a target"
expect_event b "^\\{\"event\":\"video_streams\",.*\"userID\":$user_a,\"kind\":\"screen\"" \
	"$bstart" "B never listed A's screen"
sleep 2
unwatched=$(remote_stats b "$user_a" screen)
(($(json_number "$unwatched" fragments) == 0)) || fail "[2] B received an unwatched screen"
astart=$(lines a)
expect_ok b video-watch "$user_a" screen
expect_event a '^\{"event":"video_keyframe_request",.*"kind":"screen"' "$astart" \
	"A got no keyframe request for the newly watched screen"
sleep 3
watched=$(remote_stats b "$user_a" screen)
echo "    B screen: $watched"
(($(json_number "$watched" framesDecoded) >= 10)) || fail "[2] B decoded too few screen frames"
(($(json_number "$watched" framesSkipped) == 0)) ||
	fail "[2] the first screen frame was no keyframe"
(($(json_number "$watched" decodeErrors) == 0)) || fail "[2] screen decode errors"
(($(json_number "$watched" keyframes) >= 1)) || fail "[2] no keyframe counted"
echo "==> [video] 2. B decoded $(json_number "$watched" framesDecoded) screen frames" \
	"from a keyframe"

# ── 3. loss ─────────────────────────────────────────────────────────
echo "==> [video] 3. B under ${loss} loss keeps decoding, drops a layer, recovers"
expect_ok b video-unwatch "$user_a" screen
before=$(remote_stats b "$user_a" camera)
astart=$(lines a)
loss_started=$SECONDS
expect_ok b video-loss "$loss"
lowest=2
for _ in 1 2 3 4 5 6 7 8; do
	sleep 1
	line=$(remote_stats b "$user_a" camera)
	layer=$(json_number "$line" layer)
	((layer >= 0 && layer < lowest)) && lowest=$layer
done
lossy=$(remote_stats b "$user_a" camera)
loss_seconds=$((SECONDS - loss_started))
echo "    B camera under loss: $lossy"
expect_ok b video-loss 0
decoded_lossy=$(($(json_number "$lossy" framesDecoded) - $(json_number "$before" framesDecoded)))
((decoded_lossy >= 10)) || fail "[3] B decoded only $decoded_lossy frames under loss"
((lowest < 2)) || fail "[3] B's layer never fell under loss"
(($(json_number "$lossy" framesLost) > $(json_number "$before" framesLost))) ||
	fail "[3] no frame counted lost"
requests_sent=$(($(json_number "$lossy" keyframeRequests) -
	$(json_number "$before" keyframeRequests)))
requests_heard=$(tail -n "+$((astart + 1))" "$work_dir/a.out" |
	grep -c '^{"event":"video_keyframe_request",.*"kind":"camera"' || true)
((requests_heard <= 2 * loss_seconds + 2)) ||
	fail "[3] A heard $requests_heard keyframe requests in ${loss_seconds} s: not coalesced"
echo "==> [video] 3. under loss B decoded $decoded_lossy frames, lowest layer $lowest," \
	"asked for $requests_sent keyframes, A heard $requests_heard in ${loss_seconds} s"
recovery_started=$SECONDS
recovered=false
for _ in $(seq 1 30); do
	sleep 1
	line=$(remote_stats b "$user_a" camera)
	if (($(json_number "$line" layer) == 2)) &&
		[[ "$line" == *'"waitingForKeyframe":false'* ]]; then
		recovered=true
		break
	fi
done
[[ "$recovered" == true ]] || fail "[3] B's layer never came back after the loss stopped: $line"
echo "==> [video] 3. B back at layer 2 $((SECONDS - recovery_started)) s after the loss stopped"

# ── 4. limits ───────────────────────────────────────────────────────
echo "==> [video] 4. limits: streams per room, camera off, bitrate, budget"
expect_ok a video-stop screen
set_video_settings room-streams=1
astart=$(lines a)
expect_ok a video-start screen
full_room='"reason":"This room has as many video streams as it allows"'
expect_event a "^\\{\"event\":\"video_rejected\",.*\"kind\":\"screen\",.*$full_room" \
	"$astart" "a second stream was not refused at one per room"
restore_video_settings

astart=$(lines a)
bstart=$(lines b)
set_video_settings camera=off
camera_off='"reason":"Camera video is turned off on this server"'
expect_event a "^\\{\"event\":\"video_ended\",.*\"kind\":\"camera\",.*$camera_off" \
	"$astart" "turning camera video off did not end A's camera"
expect_event b "^\\{\"event\":\"video_streams\",.*\"roomID\":$room,\"streams\":\\[\\]\\}" \
	"$bstart" "B still lists A's camera"
restore_video_settings

astart=$(lines a)
bstart=$(lines b)
expect_ok a video-start camera
expect_event a '^\{"event":"video_bitrate",.*"kind":"camera",.*"paused":false\}' "$astart" \
	"A's restarted camera never got a target"
expect_event b "^\\{\"event\":\"video_streams\",.*\"userID\":$user_a,\"kind\":\"camera\"" \
	"$bstart" "B never listed A's restarted camera"
expect_ok b video-watch "$user_a" camera full
sleep 3
baseline=$(local_stats a camera)
baseline_kbps=$(json_number "$baseline" sentKbps)
astart=$(lines a)
set_video_settings camera-kbps=100
expect_event a '^\{"event":"video_bitrate",.*"kind":"camera","targetKbps":100,' "$astart" \
	"the lower camera bitrate never reached A"
sleep 4
lowered=$(local_stats a camera)
lowered_kbps=$(json_number "$lowered" sentKbps)
echo "    A camera at 100 kbps: $lowered"
(($(json_number "$lowered" encoderKbps) == 100)) || fail "[4] A's encoder did not follow the target"
((lowered_kbps <= 150)) || fail "[4] A still sends $lowered_kbps kbps at a 100 kbps target"
echo "==> [video] 4. A's camera went from $baseline_kbps to $lowered_kbps kbps at a 100 kbps target"
restore_video_settings

bstart=$(lines b)
expect_ok a video-start screen
expect_event b "^\\{\"event\":\"video_streams\",.*\"userID\":$user_a,\"kind\":\"screen\"" \
	"$bstart" "B never listed A's restarted screen"
expect_ok b video-watch "$user_a" screen
sleep 1
astart=$(lines a)
set_video_settings total-kbps=600
expect_event a '^\{"event":"video_bitrate",.*"kind":"screen","targetKbps":[0-9]+,' "$astart" \
	"the small budget sent A no new screen target"
sleep 2
budget=$(local_stats a screen)
budget_camera=$(local_stats a camera)
(($(json_number "$budget" targetKbps) + $(json_number "$budget_camera" targetKbps) <= 600)) ||
	fail "[4] the targets exceed the 600 kbps budget: $budget $budget_camera"
echo "==> [video] 4. at 600 kbps total: camera $(json_number "$budget_camera" targetKbps)," \
	"screen $(json_number "$budget" targetKbps) kbps"
# The admin's load (protocol 37, #237): both streams watched, lowered to fit the budget, and
# video on the wire; B, no admin, is refused.
astart=$(lines a)
expect_ok a video-load
load_line=$(wait_for_match a '^\{"event":"video_load",' "$astart") || fail "[4] A got no video_load"
echo "    a< $load_line"
(($(json_number "$load_line" cameraStreams) == 1 &&
	$(json_number "$load_line" screenStreams) == 1 &&
	$(json_number "$load_line" pausedStreams) == 0 &&
	$(json_number "$load_line" viewers) == 2 &&
	$(json_number "$load_line" maxTotalKbps) == 600)) ||
	fail "[4] the video load does not list the two watched streams: $load_line"
(($(json_number "$load_line" scaledStreams) >= 1 &&
	$(json_number "$load_line" allocatedKbps) <= 600 &&
	$(json_number "$load_line" demandKbps) > 600)) ||
	fail "[4] the video load does not show the budget scaling: $load_line"
(($(json_number "$load_line" measuredKbps) > 0)) ||
	fail "[4] the video load measured no egress: $load_line"
bstart=$(lines b)
expect_ok b video-load
expect_event b '^\{"event":"protocol_error",.*"message":"Admin permission required"' "$bstart" \
	"B's video-load was not refused"
echo "==> [video] 4. the admin's video load shows the streams, the scaling and the egress"
astart=$(lines a)
expect_ok b video-unwatch "$user_a" screen
expect_event a '^\{"event":"video_bitrate",.*"kind":"screen",.*"paused":true\}' "$astart" \
	"the screen nobody watches was not paused"
restore_video_settings
echo "==> [video] 4. the unwatched screen is paused"

# ── 5. permissions ──────────────────────────────────────────────────
# B shares (admins hold every room permission, so A would keep its share).
echo "==> [video] 5. taking ShareScreen from the room ends B's share and refuses a new one"
expect_ok b video-source screen "$pattern_spec"
bstart=$(lines b)
expect_ok b video-start screen
expect_event b '^\{"event":"video_bitrate",.*"kind":"screen",' "$bstart" \
	"B's screen never got a target"
bstart=$(lines b)
expect_ok a room-permissions-set "$room" send,speak,attach-files,share-camera
no_longer='"reason":"You may no longer share your screen in this room"'
expect_event b "^\\{\"event\":\"video_ended\",.*\"kind\":\"screen\",.*$no_longer" \
	"$bstart" "losing ShareScreen did not end B's screen"
expect_event b "^\\{\"event\":\"room_list\"," "$bstart" "B got no new room list"
bstart=$(lines b)
result=$(client_command b video-start screen) || fail "[5] no result for B's video-start"
echo "    b> video-start screen"
echo "    b< $result"
if [[ "$result" == '{"ok":true,'* ]]; then
	no_grant='"reason":"You may not share your screen in this room"'
	expect_event b "^\\{\"event\":\"video_rejected\",.*\"kind\":\"screen\",.*$no_grant" \
		"$bstart" "a screen start without ShareScreen was not refused"
else
	[[ "$result" == *'You may not share your screen in this room'* ]] ||
		fail "[5] unexpected refusal: $result"
fi
expect_ok a room-permissions-set "$room" send,speak,attach-files,share-camera,share-screen
echo "==> [video] 5. without ShareScreen B's share ended and a new one was refused; restored"

# ── 6. leaving voice ────────────────────────────────────────────────
echo "==> [video] 6. A leaves voice; its streams end for B"
bstart=$(lines b)
expect_ok a voice-leave
expect_event b "^\\{\"event\":\"video_streams\",.*\"roomID\":$room,\"streams\":\\[\\]\\}" \
	"$bstart" "B still lists A's streams after A left voice"
expect_ok b voice-leave

# ── 7. encrypted ────────────────────────────────────────────────────
if [[ "$run_encrypted" == 1 ]]; then
	echo "==> [video] 7. encrypted room: A's camera opens for B and C; a forged header fails"
	start_client c "video-c-$run_tag"
	expect_connected c
	user_c=$(connected_user_id c)
	for user in "$user_b" "$user_c"; do
		start=$(lines a)
		expect_ok a user-keys "$user"
		expect_event a "^\\{\"event\":\"user_keys\",.*\"userID\":$user," "$start" \
			"A got no keys for user $user"
	done
	start=$(lines a)
	expect_ok a room-create "both,admin-invite,encrypted,managers=none" "video-e2ee-$run_tag"
	created=$(wait_for_match a "^\\{\"event\":\"room_created\",.*\"name\":\"video-e2ee-$run_tag\"" \
		"$start") || fail "A never got room_created for the encrypted room"
	[[ "$created" =~ \"roomID\":([0-9]+) ]] || fail "no roomID in: $created"
	e2ee_room=${BASH_REMATCH[1]}
	log_pattern() {
		printf '%s' "^\\{\"event\":\"room_log\",\"serverID\":[0-9]+,\"roomID\":$e2ee_room,"
		printf '%s' "\"status\":\"verified\",\"logVersion\":$1,"
	}
	expect_event a "$(log_pattern 1)" "$start" "the encrypted room's log never verified"
	bstart=$(lines b)
	expect_ok a room-add "$e2ee_room" "$user_b"
	expect_event b "$(log_pattern 2)" "$bstart" "B never verified the log at version 2"
	cstart=$(lines c)
	expect_ok a room-add "$e2ee_room" "$user_c"
	expect_event c "$(log_pattern 3)" "$cstart" "C never verified the log at version 3"
	expect_event b "$(log_pattern 3)" "$bstart" "B never verified the log at version 3"
	expect_ok b video-sink "$user_a" camera pattern
	expect_ok c video-sink "$user_a" camera pattern
	join_voice b "$e2ee_room"
	join_voice c "$e2ee_room"
	join_voice a "$e2ee_room"
	astart=$(lines a)
	expect_ok a video-start camera
	expect_event a '^\{"event":"video_bitrate",.*"kind":"camera",.*"paused":false\}' "$astart" \
		"A's encrypted camera never got a target"
	expect_ok b video-watch "$user_a" camera full
	expect_ok c video-watch "$user_a" camera full
	sleep 4
	for client in b c; do
		line=$(remote_stats "$client" "$user_a" camera)
		echo "    $client camera (encrypted): $line"
		(($(json_number "$line" framesDecoded) >= 20)) || fail "[7] $client decoded too few frames"
		(($(json_number "$line" openFailures) == 0)) || fail "[7] $client had frames fail to open"
		(($(json_number "$line" notSealed) == 0)) || fail "[7] $client got unsealed frames"
		(($(json_number "$line" decodeErrors) == 0)) || fail "[7] $client had decode errors"
	done
	expect_ok a video-stats
	[[ "$last_result" == *'"encrypted":true'* ]] || fail "[7] A's video-stats do not say encrypted"
	declare -A forged_before=()
	for client in b c; do
		forged_before[$client]=$(remote_stats "$client" "$user_a" camera)
	done
	expect_ok a video-forge camera 3
	sleep 3
	for client in b c; do
		line=$(remote_stats "$client" "$user_a" camera)
		before=${forged_before[$client]}
		failed=$(($(json_number "$line" openFailures) - $(json_number "$before" openFailures)))
		skipped=$(($(json_number "$line" framesSkipped) - $(json_number "$before" framesSkipped)))
		# A forged frame that fails to open breaks what depends on it: those wait for the next
		# keyframe unopened, so at least one of the three fails and the rest may be skipped.
		((failed >= 1)) || fail "[7] $client opened frames whose header A forged: $line"
		(($(json_number "$line" patternOutOfOrder) == 0)) ||
			fail "[7] $client showed a forged frame"
		[[ "$line" == *'"waitingForKeyframe":false'* ]] ||
			fail "[7] $client did not recover from the forged frames: $line"
		echo "    [7] $client: $failed forged frames failed to open, $skipped skipped after them"
	done
	echo "==> [video] 7. B and C opened A's sealed camera; the forged frames failed at both"
	before_b=$(remote_stats b "$user_a" camera)
	cstart=$(lines c)
	expect_ok a room-remove "$e2ee_room" "$user_c"
	expect_event c '^\{"event":"voice_status",.*"status":"idle",' "$cstart" \
		"C stayed in the encrypted room's voice after its removal"
	sleep 4
	after_b=$(remote_stats b "$user_a" camera)
	decoded_after=$(($(json_number "$after_b" framesDecoded) -
		$(json_number "$before_b" framesDecoded)))
	((decoded_after >= 20)) || fail "[7] B decoded only $decoded_after frames after C's removal"
	expect_ok c video-stats
	[[ "$last_result" == *'"remote":[]'* ]] || fail "[7] C still receives video: $last_result"
	echo "==> [video] 7. after C's removal B decoded $decoded_after more frames; C receives nothing"
	expect_ok a voice-leave
	expect_ok b voice-leave
	stop_client c
fi

stop_client a
stop_client b
echo "==> [video] video proof passed in $((SECONDS - proof_started)) s"
