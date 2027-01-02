#!/usr/bin/env bash
set -euo pipefail

# Shared sound proof (#226, docs/plan/2027-01-02-shared-sound.md section 8): three headless clients
# on one server, in a plain and then in an encrypted room. S shares a pattern as its screen and two
# tones as its sound, 440 Hz left and 660 Hz right. A, an admin, watches and listens. N is in the
# room and watches nothing at first. All of them reach the server through dev/tools/udp-tap, which
# writes down every datagram.
#
#   1. hear     A's recording has each tone on its own side, 40 dB above the other one, for 10 s
#               without a gap, and the sound has a known distance to the picture.
#   2. others   Nothing at all reaches N on the video channel, and the server sends no more than one
#               sound takes.
#   3. stop     Deafening, muting the sound and Stop watching end what reaches A within a second,
#               while S goes on sending because N listens by then; when the last listener leaves, S
#               is told that nobody listens. Looking at another room ends nothing.
#   4. end      The admin's switch, a lost permission, the end of the screen and a moderator's stop
#               end the sound, for S and in A's list.
#   5. loss     5 % lost between server and A at a round trip of 40 ms: A buffers 75 ms or more and
#               gets at least 80 % of them again. 5 % lost between S and server at the same time:
#               the copies leave at most 10 % of them to N, and nothing comes twice.
#   6. silence  Three seconds of silence inside a file: S sends nothing after the first of them, and
#               A's recording has a pause of three seconds. In the encrypted room the capture
#               delivers nothing in the silence, as PipeWire does, and S sends nothing at all in it.
#   7. network  No packet of S's sound is readable in what went through the tap, and the server
#               refused none for not being sealed.
#   8. echo     A's echo canceller takes the sound, which A plays into its own microphone, out of
#               A's voice: at least 20 dB (1 and 8 are measured at the same time).
#
# The sharer's own canceller (row 9 there) comes with the real capture. dev/video-proof.sh has the
# server's rules for starting and asking on made-up frames.
#
# No sound device is opened: every client says which file, tone or nothing it speaks with and plays
# to, `sound-source system` stands nowhere here, and SDL gets its driver without devices.
#
# A listens with the HAYCHAT_TEST_FAULTS build for the loss, and S sends with it.
# dev/live-proof.sh --sound runs it against its throwaway server (and --all, so CI does too).
# HAYCHAT_SOUND_PROOF_ROOMS names the kinds of room ("plain encrypted").
#
# Usage: dev/sound-proof.sh [HOST:PORT]   (default 127.0.0.1:12345)

repo_dir=$(cd -- "$(dirname -- "$0")/.." >/dev/null 2>&1 && pwd)
server_address=${1:-127.0.0.1:12345}
command_timeout_secs=15
rooms=${HAYCHAT_SOUND_PROOF_ROOMS:-plain encrypted}
loss=0.05
round_trip_ms=40
screen_spec="pattern:320x180@5"
left_hz=440
right_hz=660
amplitude=0.5
# Enough of a room's life to tell a rule from luck: about 30 lost frames each way.
loss_seconds=12
smoke_label=sound

work_dir=$(mktemp -d -t haychat-sound.XXXXXX)
client_bin="$work_dir/haychat-client"
plain_client_bin=$client_bin
faults_client_bin="$work_dir/haychat-client-faults"
check_bin="$work_dir/voice-check"
tap_bin="$work_dir/udp-tap"
tap_pid=""
run_tag=$(date +%s%N)
initial_sound=""
proof_started=$SECONDS
# Nothing below asks for a device. If something did, it would get none.
export SDL_AUDIO_DRIVER=dummy

declare -A client_pid=()
declare -A client_fd=()

# shellcheck source=dev/harness-lib.sh
source "$repo_dir/dev/harness-lib.sh"

on_exit() {
	local status=$? client
	# The admin's switch goes back to what it was, also after a failure.
	if [[ -n "$initial_sound" && -n "${client_pid[a]:-}" ]]; then
		client_command a video-settings "sound=$initial_sound" >/dev/null 2>&1 || true
	fi
	for client in "${!client_pid[@]}"; do
		kill "${client_pid[$client]}" 2>/dev/null || true
	done
	[[ -z "$tap_pid" ]] || kill "$tap_pid" 2>/dev/null || true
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

# holds COMPARISON: of numbers that may have a fraction.
holds() {
	awk "BEGIN { exit !($1) }"
}

# passed TEXT...: a row, and when it was done.
passed() {
	echo "==> [sound] $kind $* ($((SECONDS - room_started)) s)"
}

lines() {
	wc -l <"$work_dir/$1.out"
}

# expect_event CLIENT REGEX START WHAT: waits for an event line after START, echoes it.
expect_event() {
	local client=$1 pattern=$2 start=$3 what=$4 line
	line=$(wait_for_match "$client" "$pattern" "$start") || fail "client $client: $what"
	echo "    $client< $line"
}

connected_user_id() {
	local line
	line=$(wait_for_line "$1" '{"event":"connected",' 0) || fail "client $1 never connected"
	json_number "$line" userID
}

join_voice() {
	local start
	start=$(lines "$1")
	expect_ok "$1" voice-join "$room"
	expect_event "$1" "^\\{\"event\":\"voice_status\",.*\"roomID\":$room,.*\"status\":\"joined\"," \
		"$start" "voice never reached joined in room $room"
}

# ── What the clients count ──────────────────────────────────────────

# stats_of CLIENT: its video-stats, without printing them.
stats_of() {
	last_result=$(client_command "$1" video-stats) || fail "client $1: no result for video-stats"
	[[ "$last_result" == '{"ok":true,'* ]] || fail "client $1: $last_result"
}

# heard [CLIENT]: what the client has of S's sound, in heard. false when it listens to none.
heard() {
	local pattern="\\{\"userID\":$user_s,\"kind\":\"sound\",[^{}]*"
	stats_of "${1:-a}"
	heard=""
	[[ "$last_result" =~ $pattern ]] || return 1
	heard=${BASH_REMATCH[0]}
}

# sent: what S has of its own sound, in sent. false when it shares none.
sent() {
	local pattern='\{"kind":"sound","status":[^{}]*'
	stats_of "$sharer"
	sent=""
	[[ "$last_result" =~ $pattern ]] || return 1
	sent=${BASH_REMATCH[0]}
}

# keep_packet: the beginning of S's last packet before it was sealed, for the search at the end. A
# packet of silence could begin like anything.
keep_packet() {
	[[ "$sent" =~ \"lastPacket\":\"([0-9a-f]{16})\" ]] || fail "S names no packet: $sent"
	packets+=("${BASH_REMATCH[1]}")
}

# not_played CLIENT: how many frames of sound have reached it that it does not listen to.
not_played() {
	stats_of "$1"
	[[ "$last_result" =~ \"SoundNotPlayed\":([0-9]+) ]] || BASH_REMATCH=(x 0)
	printf '%s\n' "${BASH_REMATCH[1]}"
}

# wait_until WHAT COMMAND...: runs COMMAND until it succeeds.
wait_until() {
	local what=$1 deadline=$((SECONDS + command_timeout_secs))
	shift
	until "$@"; do
		((SECONDS < deadline)) || fail "$what: $last_result"
		sleep 0.1
	done
}

# plays: A plays S's sound, and knows how far it is from the picture.
plays() {
	heard a && [[ "$heard" == *'"playing":true'* && "$heard" == *'"hasOffset":true'* ]]
}

no_sound_at_a() {
	! heard a
}

no_sound_at_s() {
	! sent
}

# paused_is true|false: whether S was told that nobody listens.
paused_is() {
	sent && [[ "$sent" == *"\"paused\":$1"* ]]
}

# ── Sharing ─────────────────────────────────────────────────────────

# share_sound SOURCE: S starts its sound beside its screen, and A plays it.
share_sound() {
	expect_ok "$sharer" sound-source "$1"
	expect_ok "$sharer" sound-start
	wait_until "A never played S's sound" plays
	wait_until "S was never told that somebody listens" paused_is false
}

# share_screen: S starts its screen, and A watches it.
share_screen() {
	local start
	start=$(lines a)
	expect_ok "$sharer" video-start screen
	expect_event a \
		"^\\{\"event\":\"video_streams\",.*\"roomID\":$room,.*\"userID\":$user_s,\"kind\":\"screen\"" \
		"$start" "A never listed S's screen"
	expect_ok a video-sink "$user_s" screen pattern
	expect_ok a video-watch "$user_s" screen full
}

# ── The rows ────────────────────────────────────────────────────────

# level FILE HZ SECONDS [OPTION...]: how loud HZ is in FILE's last SECONDS, in dBFS.
level() {
	local file=$1 hz=$2 seconds=$3 line
	shift 3
	line=$("$check_bin" "$file" --freq "$hz" --tone-level "$seconds" "$@") || fail "$line"
	echo "    $line" >&2
	[[ "$line" =~ at\ (-?[0-9]+\.[0-9]+)\ dBFS ]] || fail "no level in: $line"
	printf '%s\n' "${BASH_REMATCH[1]}"
}

# Rows 1, 2 and 8: A listens while its microphone hears what A plays, first without its echo
# canceller and then with it. S records what A says.
row_hear() {
	local before after played gaps=0 key attempt off_db on_db own other side hz offset
	for attempt in 1 2 3; do
		expect_ok a voice-echo off
		heard a || fail "[1] A stopped listening"
		before=$heard
		sleep 5
		expect_ok "$sharer" voice-flush
		off_db=$(level "$voice_file" "$left_hz" 2)
		expect_ok a voice-echo on
		sleep 6
		expect_ok "$sharer" voice-flush
		on_db=$(level "$voice_file" "$left_hz" 2)
		heard a || fail "[1] A stopped listening"
		after=$heard
		gaps=0
		for key in framesConcealed framesHeld pauses; do
			gaps=$((gaps + $(json_number "$after" "$key") - $(json_number "$before" "$key")))
		done
		((gaps != 0)) || break
		# A machine that is too busy makes gaps of its own.
		echo "    [1] attempt $attempt had $gaps gap(s): $after"
	done
	echo "    A hears: $after"
	((gaps == 0)) || fail "[1] A never heard ten seconds without a gap"
	played=$(($(json_number "$after" framesPlayed) - $(json_number "$before" framesPlayed)))
	((played >= 500)) || fail "[1] A played only $played frames in over ten seconds"
	for side in 1 2; do
		hz=$left_hz other=$right_hz
		((side == 1)) || hz=$right_hz other=$left_hz
		"$check_bin" "$sound_file.$user_s" --channels 2 --channel "$side" --freq "$hz" \
			--min-seconds 10 --amplitude "$amplitude" ||
			fail "[1] voice-check rejected side $side of A's recording"
		own=$(level "$sound_file.$user_s" "$hz" 5 --channels 2 --channel "$side")
		other=$(level "$sound_file.$user_s" "$other" 5 --channels 2 --channel "$side")
		holds "$own - $other >= 40" ||
			fail "[1] side $side has $own dBFS of its own tone and $other dBFS of the other one"
	done
	offset=$(json_number "$after" offsetMS)
	holds "$offset * $offset < 1000000" || fail "[1] the sound is $offset ms from the picture"
	passed "1. A heard both tones, each on its side; $played frames without a gap," \
		"and $(awk "BEGIN { printf \"%.0f ms %s\", ($offset < 0 ? -1 : 1) * $offset,
			$offset < 0 ? \"after\" : \"before\" }") the picture"

	stats_of n
	(($(json_number "$last_result" datagramsReceived) == n_received)) ||
		fail "[2] something of what N does not watch reached it: $last_result"
	local start load kbps
	start=$(lines a)
	expect_ok a video-load
	load=$(wait_for_match a '^\{"event":"video_load",' "$start") || fail "[2] no video_load"
	echo "    a< $load"
	(($(json_number "$load" viewers) == 1)) || fail "[2] the server counts others than A"
	# One sound is 150 kbit/s on its way out and the pattern some 20, so two sounds are above 300.
	kbps=$(json_number "$load" measuredKbps)
	((kbps >= 100 && kbps < 300)) || fail "[2] the server sends $kbps kbit/s, not one sound"
	passed "2. nothing reached N, who does not watch; the server sends $kbps kbit/s"

	holds "$off_db >= -24" || fail "[8] A's microphone hardly heard the sound: $off_db dBFS"
	holds "$off_db - $on_db >= 20" ||
		fail "[8] the echo of the sound fell from $off_db to $on_db dBFS only"
	passed "8. A's echo canceller took the sound out of A's voice:" \
		"$off_db -> $on_db dBFS"
}

# stops_reaching_a HOW: A does not play S's sound any more, and nothing of it arrives a second later,
# although S goes on.
stops_reaching_a() {
	local first second from to
	wait_until "[3] $1: A still listens" no_sound_at_a
	sleep 1
	first=$(not_played a)
	sent || fail "[3] S stopped sharing"
	from=$(json_number "$sent" framesSent)
	sleep 1
	second=$(not_played a)
	sent || fail "[3] S stopped sharing"
	to=$(json_number "$sent" framesSent)
	((to - from >= 30)) || fail "[3] $1: S sent only $((to - from)) frames meanwhile"
	((second == first)) ||
		fail "[3] $1: $((second - first)) frames still reached A after a second"
	echo "    $1: nothing reached A, while S sent $((to - from)) frames"
}

row_stop() {
	local before
	expect_ok n sound-sink null
	expect_ok n video-sink "$user_s" screen pattern
	expect_ok n video-watch "$user_s" screen full
	wait_until "[3] N never listened" heard n
	# Looking at another room stops the pictures only.
	expect_ok a video-viewing 1
	sleep 0.5
	heard a || fail "[3] A looked away, and the sound ended"
	before=$(json_number "$heard" framesPlayed)
	sleep 1
	heard a || fail "[3] A looked away, and the sound ended"
	(($(json_number "$heard" framesPlayed) - before >= 30)) ||
		fail "[3] A looked away, and the sound stood still: $heard"
	expect_ok a video-viewing "$room"

	expect_ok a voice-deafen on
	stops_reaching_a "deafened"
	expect_ok a voice-deafen off
	wait_until "[3] the sound did not come back after deafening" plays
	expect_ok a sound-mute "$user_s" on
	stops_reaching_a "muted"
	expect_ok a sound-mute "$user_s" off
	wait_until "[3] the sound did not come back after muting" plays
	expect_ok a video-unwatch "$user_s" screen
	stops_reaching_a "Stop watching"
	expect_ok a video-watch "$user_s" screen full
	wait_until "[3] the sound did not come back with the screen" plays

	expect_ok n sound-mute "$user_s" on
	paused_is false || fail "[3] S stopped although A listens: $sent"
	expect_ok a voice-leave
	wait_until "[3] S was not told that the last listener left" paused_is true
	join_voice a
	expect_ok a video-watch "$user_s" screen full
	wait_until "[3] the sound did not come back after joining again" plays
	passed "3. deafening, muting, Stop watching and leaving stopped the sound;" \
		"looking away did not"
}

# change BEFORE AFTER KEY: how much KEY went up.
change() {
	printf '%s\n' "$(($(json_number "$2" "$3") - $(json_number "$1" "$3")))"
}

# lost_so_far: what was lost in row 5 up to now, judged on all of it. Sets again and filled (what A
# got again and what not, of the frames that the server had), lost (on the way to the server) and
# gone (of those, the ones that N had to fill). false while that is too much.
lost_so_far() {
	heard a || fail "[5] A stopped listening"
	a_after=$heard
	heard n || fail "[5] N stopped listening"
	n_after=$heard
	sent || fail "[5] S stopped sharing"
	lost=$(change "$s_before" "$sent" framesLost)
	gone=$(change "$n_before" "$n_after" framesConcealed)
	again=$(change "$a_before" "$a_after" fragmentsRepaired)
	filled=$(($(change "$a_before" "$a_after" framesConcealed) - gone))
	((again * 100 >= (again + filled) * 80 && gone * 100 <= lost * 10))
}

# Both ways at once: A loses what the server sends it, N nothing, so N shows what the copies leave.
row_loss() {
	local a_before a_after n_before n_after s_before lost gone again filled twice depth window
	# A begins anew on the long way, as it would with a server that is far off.
	expect_ok a sound-mute "$user_s" on
	expect_ok n sound-mute "$user_s" off
	wait_until "[5] A still listens" no_sound_at_a
	expect_ok a video-delay "$round_trip_ms"
	expect_ok a video-loss "$loss" even
	expect_ok a sound-mute "$user_s" off
	# The first repairs say how much has to be buffered for them, and the buffer grows slowly.
	wait_until "[5] A never buffered enough for the repairs" buffers 75
	a_before=$heard
	heard n || fail "[5] N does not listen"
	n_before=$heard
	expect_ok "$sharer" sound-loss "$loss"
	sent || fail "[5] S stopped sharing"
	s_before=$sent
	# A request or its answer may be lost as well, each with 5 %, so a few frames more or less decide
	# after one window. Then it goes on.
	for window in 1 2 3; do
		sleep "$loss_seconds"
		! lost_so_far || break
		echo "    [5] window $window: A got $again again and $filled not; N missed $gone of $lost"
	done
	expect_ok "$sharer" sound-loss 0
	expect_ok a video-loss 0
	expect_ok a video-delay 0
	echo "    S sends: $sent"
	echo "    A hears: $a_after"
	echo "    N hears: $n_after"

	depth=$(json_number "$a_after" depthMS)
	((again + filled >= loss_seconds)) ||
		fail "[5] only $((again + filled)) frames were lost on the way to A"
	holds "$depth >= 75" || fail "[5] A buffers $depth ms"
	((again * 100 >= (again + filled) * 80)) ||
		fail "[5] A got $again lost frames again and filled $filled"
	passed "5. lost on the way to A: $again of $((again + filled)) came again," \
		"with $(printf '%.0f' "$depth") ms buffered"

	((lost >= loss_seconds)) || fail "[5] only $lost frames were lost on the way to the server"
	((gone * 100 <= lost * 10)) ||
		fail "[5] the copies left $gone of $lost lost frames to be filled"
	twice=$(change "$a_before" "$a_after" duplicates)
	twice=$((twice + $(change "$n_before" "$n_after" duplicates)))
	((twice == 0)) || fail "[5] $twice frames came twice"
	passed "5. lost on the way to the server: the copies replaced all but $gone of $lost"
	expect_ok n sound-mute "$user_s" on
}

# buffers MS: A has that much of the sound in its buffer.
buffers() {
	heard a && holds "$(json_number "$heard" depthMS) >= $1"
}

# still_for MS: S has sent sound, and then nothing for that long.
still_for() {
	local count now=${EPOCHREALTIME/./}
	sent || return 1
	count=$(json_number "$sent" framesSent)
	if ((count != still_count)); then
		still_count=$count
		still_since=$now
		return 1
	fi
	((count > 50 && now - still_since >= $1 * 1000))
}

# One try of row 6: plays the file and echoes what was wrong with the pause at A, if anything.
pause_kept() {
	local at_start reached reached_end still_count=0 still_since=0
	sound_file="$work_dir/pause-$kind-$1.f32"
	expect_ok a sound-sink "file:$sound_file"
	expect_ok "$sharer" sound-source "$quiet_spec:$work_dir/pause-$quiet_spec.f32"
	expect_ok "$sharer" sound-start
	wait_until "[6] S never left silence out" still_for 500
	at_start=$still_count
	heard a || fail "[6] A stopped listening"
	reached=$(json_number "$heard" fragments)
	wait_until "[6] S did not stay silent" still_for 1200
	heard a || fail "[6] A stopped listening"
	reached_end=$(json_number "$heard" fragments)
	((still_count == at_start && reached_end == reached)) ||
		fail "[6] in the silence S sent $((still_count - at_start)) frames," \
			"$((reached_end - reached)) came"
	# Until the second tone has ended, too.
	wait_until "[6] S never sent the second tone" sent_since "$at_start" 90
	wait_until "[6] S never ended the second tone" still_for 500
	expect_ok "$sharer" sound-stop
	wait_until "[6] S's sound did not end" no_sound_at_s
	"$check_bin" "$sound_file.$user_s" --channels 2 --freq "$left_hz" --min-seconds 1.9 \
		--amplitude "$amplitude" --pause 3
}

# sent_since COUNT MORE: S has sent that many frames more than COUNT.
sent_since() {
	sent && (($(json_number "$sent" framesSent) >= $1 + $2))
}

row_silence() {
	local attempt quiet_spec=file
	# Both are right for a capture: Windows delivers silence, and PipeWire nothing.
	[[ "$kind" == plain ]] || quiet_spec=gaps
	expect_ok "$sharer" sound-stop
	wait_until "[6] S's sound did not end" no_sound_at_s
	for attempt in 1 2 3; do
		if pause_kept "$attempt"; then
			passed "6. nothing was sent in the silence ($quiet_spec), and it kept its length"
			return
		fi
		# A machine that stands still right before the pause moves its beginning.
		echo "    [6] attempt $attempt: the pause at A is not three seconds long"
	done
	fail "[6] the pause at A is not three seconds long"
}

# ended HOW REASON START: S's sound ended for REASON, and nobody lists it.
ended() {
	expect_event "$sharer" "^\\{\"event\":\"video_ended\",.*\"kind\":\"sound\",.*$2" "$3" \
		"[4] $1 did not end the sound"
	wait_until "[4] $1: S still shares its sound" no_sound_at_s
	wait_until "[4] $1: A still listens" no_sound_at_a
	echo "    $1 ended the sound"
}

row_end() {
	local start astart only_screen no_sound
	share_sound "tone:$left_hz:$right_hz:$amplitude"
	start=$(lines "$sharer")
	astart=$(lines a)
	expect_ok a video-settings sound=off
	ended "the admin's switch" 'Sharing sound is turned off on this server' "$start"
	only_screen="\\[\\{\"userID\":$user_s,\"kind\":\"screen\",[^{}]*\\}\\]"
	expect_event a "^\\{\"event\":\"video_streams\",.*\"streams\":$only_screen\\}" "$astart" \
		"[4] A's list is not S's screen alone"
	expect_ok a video-settings sound=on

	wait_until "[4] the switch is still off" sound_allowed
	share_sound "tone:$left_hz:$right_hz:$amplitude"
	start=$(lines "$sharer")
	expect_ok a room-permissions-set "$room" send,speak,attach-files,share-camera
	ended "the lost permission" 'You may no longer share your screen in this room' "$start"
	start=$(lines "$sharer")
	expect_ok a room-permissions-set "$room" send,speak,attach-files,share-camera,share-screen
	expect_event "$sharer" '^\{"event":"room_list",' "$start" "[4] S heard of no new permission"

	share_screen
	share_sound "tone:$left_hz:$right_hz:$amplitude"
	astart=$(lines a)
	expect_ok "$sharer" video-stop screen
	no_sound="^\\{\"event\":\"video_streams\",.*\"roomID\":$room,\"streams\":\\[\\]\\}"
	expect_event a "$no_sound" "$astart" "[4] the sound outlived its screen"
	wait_until "[4] S still shares sound without a screen" no_sound_at_s
	wait_until "[4] A still listens without a screen" no_sound_at_a
	echo "    the end of the screen ended the sound"

	share_screen
	share_sound "tone:$left_hz:$right_hz:$amplitude"
	start=$(lines "$sharer")
	expect_ok a admin-stop-video "$user_s"
	ended "a moderator" 'A moderator stopped your video' "$start"
	passed "4. the switch, a lost permission, the end of the screen and a moderator" \
		"each ended the sound"
}

# sound_allowed: S has heard that sound may be shared again.
sound_allowed() {
	tail -n "+$((start + 1))" "$work_dir/$sharer.out" |
		grep -q '^{"event":"video_settings",.*"screenSoundEnabled":true'
}

row_network() {
	local direction packet found
	stats_of "$sharer"
	((${#packets[@]} >= 3)) || fail "[7] only ${#packets[@]} packets to look for"
	for direction in to-server to-client; do
		(($(wc -c <"$work_dir/tap.$direction") > 1000000)) ||
			fail "[7] the tap has recorded next to nothing $direction"
		for packet in "${packets[@]}"; do
			found=$(od -An -v -tx1 "$work_dir/tap.$direction" | tr -d ' \n' | grep -cF "$packet" || true)
			((found == 0)) || fail "[7] packet $packet can be read $direction"
		done
	done
	# The server tells S what it refused of its streams, and why.
	if grep '^{"event":"video_drops",.*"NotSealed":' "$work_dir/$sharer.out"; then
		fail "[7] S sent something that was not sealed"
	fi
	passed "7. none of ${#packets[@]} packets is readable on the network, and the server" \
		"refused none as not sealed"
}

# ── The clients ─────────────────────────────────────────────────────

# start_quiet NAME NICKNAME: a client behind the tap that opens no device.
start_quiet() {
	start_client_at "$1" "$2" "$tap_address"
	expect_connected "$1"
	expect_ok "$1" voice-source none
	expect_ok "$1" voice-sink null
}

# make_room: A makes this kind of room, and S and N may enter it.
make_room() {
	local start created user version=1 name="sound-$kind-$run_tag" log
	start=$(lines a)
	if [[ "$kind" == plain ]]; then
		expect_ok a room-create "both,public" "$name"
	else
		for user in "$user_s" "$user_n"; do
			expect_ok a user-keys "$user"
			expect_event a "^\\{\"event\":\"user_keys\",.*\"userID\":$user," "$start" \
				"A got no keys for user $user"
		done
		expect_ok a room-create "both,admin-invite,encrypted,managers=none" "$name"
	fi
	created=$(wait_for_match a "^\\{\"event\":\"room_created\",.*\"name\":\"$name\"" "$start") ||
		fail "A never got room_created"
	room=$(json_number "$created" roomID)
	[[ "$kind" == encrypted ]] || return 0
	log="^\\{\"event\":\"room_log\",\"serverID\":[0-9]+,\"roomID\":$room,\"status\":\"verified\""
	expect_event a "$log,\"logVersion\":1," "$start" "the room's log never verified"
	for user in "$user_s" "$user_n"; do
		version=$((version + 1))
		expect_ok a room-add "$room" "$user"
		expect_event a "$log,\"logVersion\":$version," "$start" "A never verified the log"
	done
	for user in "$sharer" n; do
		expect_event "$user" "$log,\"logVersion\":$version," 0 "$user never verified the log"
	done
}

prove_room() {
	kind=$1
	room_started=$SECONDS
	sharer="s$kind"
	packets=()
	echo "==> [sound] $kind room"
	# A new one each time: a moderator's stop lasts ten minutes.
	client_bin=$faults_client_bin
	start_quiet "$sharer" "sound-s${kind:0:1}-$run_tag"
	client_bin=$plain_client_bin
	user_s=$(connected_user_id "$sharer")
	make_room
	sound_file="$work_dir/sound-$kind.f32"
	expect_ok a sound-sink "file:$sound_file"
	# A hears itself: what it plays comes back into its microphone, which is otherwise silent.
	expect_ok a voice-source silence
	expect_ok a voice-gate open
	expect_ok a voice-echo-sim 120 0.5
	expect_ok a video-viewing "$room"
	join_voice a
	join_voice n
	# What A says, for row 8.
	voice_file="$work_dir/voice-$kind.f32"
	expect_ok "$sharer" voice-sink "file:$voice_file"
	join_voice "$sharer"
	stats_of n
	n_received=$(json_number "$last_result" datagramsReceived)
	expect_ok "$sharer" video-source screen "$screen_spec"
	share_screen
	share_sound "tone:$left_hz:$right_hz:$amplitude"
	keep_packet
	row_hear
	row_stop
	sent && keep_packet
	row_loss
	sent && keep_packet
	row_silence
	row_end
	row_network
	expect_ok a voice-leave
	expect_ok n voice-leave
	stop_client "$sharer"
	echo "==> [sound] $kind room passed in $((SECONDS - room_started)) s"
}

cd "$repo_dir"
echo "==> [sound] building the client, its faults build, the tools and the libraries"
odin build client -out:"$client_bin"
odin build client -define:HAYCHAT_TEST_FAULTS=true -out:"$faults_client_bin"
odin build dev/tools/voice-check -out:"$check_bin"
odin build dev/tools/udp-tap -out:"$tap_bin"
# Next to both clients, as the release ships them: the pictures' codec and the echo canceller.
deploy/build-linux-video.sh "$work_dir" >/dev/null
deploy/build-linux-webrtc-apm.sh "$work_dir" >/dev/null

# Two seconds of tone, three of silence, two of tone. For the capture that delivers no silence the
# first tone ends in the middle of a frame; where the silence is delivered, all three keep to the
# frames, or the second one would begin inside of one and its first moment could not be told.
"$check_bin" --write-tone "$work_dir/two.f32" --freq "$left_hz" --seconds 2 --channels 2 \
	--amplitude "$amplitude" >/dev/null
for quiet in file:0 gaps:480; do
	{
		cat "$work_dir/two.f32"
		head -c $((${quiet#*:} * 2 * 4)) "$work_dir/two.f32"
		head -c $((3 * 48000 * 2 * 4)) /dev/zero
		cat "$work_dir/two.f32"
	} >"$work_dir/pause-${quiet%:*}.f32"
done

"$tap_bin" "$server_address" "$work_dir/tap" >"$work_dir/tap.log" &
tap_pid=$!
last_result="the tap did not start"
wait_until "no tap" grep -q '^listening ' "$work_dir/tap.log"
tap_address=$(sed -n 's/^listening //p' "$work_dir/tap.log")

client_bin=$faults_client_bin
start_quiet a "sound-a-$run_tag"
client_bin=$plain_client_bin
start_quiet n "sound-n-$run_tag"
user_n=$(connected_user_id n)
make_admin "sound-a-$run_tag"
reconnect_client a
expect_ok a video-settings
initial_sound=off
[[ "$last_result" == *'"screenSoundEnabled":false'* ]] || initial_sound=on
expect_ok a video-settings sound=on

for room_kind in $rooms; do
	prove_room "$room_kind"
done
expect_ok a video-settings "sound=$initial_sound"
initial_sound=""
stop_client a
stop_client n
echo "==> [sound] sound proof passed in $((SECONDS - proof_started)) s"
